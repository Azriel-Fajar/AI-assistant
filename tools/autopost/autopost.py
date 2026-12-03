"""Browser autopost: YouTube Studio, TikTok Studio, Meta Business Suite (Instagram Reels).

Drives a REAL Chrome with a dedicated profile (.autopost-profile) over CDP, so you log in
once by hand and the cookies stay. No passwords in code.

  python tools/autopost/autopost.py login
  python tools/autopost/autopost.py post <folder-with-post.json> [-p yt,tt,ig] [--submit]

Default is DRY RUN: fills everything, stops before the final publish/schedule click.
--submit really publishes. If a schedule was requested and cannot be set, --submit aborts.
"""
import argparse
import json
import os
import re
import socket
import subprocess
import sys
import time
from datetime import date, datetime, timedelta
from pathlib import Path

from playwright.sync_api import TimeoutError as PWTimeout
from playwright.sync_api import sync_playwright

for _stream in (sys.stdout, sys.stderr):  # Windows consoles are cp1252; YouTube times contain U+202F
    try:
        _stream.reconfigure(encoding="utf-8", errors="replace")
    except Exception:
        pass

ROOT = Path(__file__).resolve().parents[2]
PROFILE = ROOT / ".autopost-profile"
DEBUG_DIR = Path(__file__).parent / "debug"
PORT = 9333
CHROME_CANDIDATES = [
    os.environ.get("CHROME_PATH", ""),
    r"C:\Program Files\Google\Chrome\Application\chrome.exe",
    r"C:\Program Files (x86)\Google\Chrome\Application\chrome.exe",
    os.path.expandvars(r"%LOCALAPPDATA%\Google\Chrome\Application\chrome.exe"),
    "/usr/bin/google-chrome-stable",
    "/usr/bin/google-chrome",
    "/usr/bin/chromium",
]
LOGIN_URLS = {
    "yt": "https://studio.youtube.com",
    "tt": "https://www.tiktok.com/tiktokstudio/upload",
    "ig": "https://business.facebook.com/latest/home",
}
# daily posting times, local (WIB). Mode = films per day: 3 (normal) or 5 (holiday, Azriel 3 Dec 2026).
SLOT_SETS = {
    3: {1: "07:00", 2: "12:00", 3: "17:00"},
    5: {1: "07:00", 2: "10:00", 3: "13:00", 4: "15:00", 5: "18:00"},
}
ID_MONTHS = ["Jan", "Feb", "Mar", "Apr", "Mei", "Jun", "Jul", "Agu", "Sep", "Okt", "Nov", "Des"]


class Skip(Exception):
    """A platform step failed; message says why."""


def log(msg):
    print(f"[autopost] {msg}", flush=True)


# ---------- chrome ----------
def port_open():
    with socket.socket() as s:
        s.settimeout(0.5)
        return s.connect_ex(("127.0.0.1", PORT)) == 0


def ensure_chrome():
    if port_open():
        return
    exe = next((c for c in CHROME_CANDIDATES if c and Path(c).exists()), None)
    if not exe:
        sys.exit("Chrome not found. Set CHROME_PATH.")
    PROFILE.mkdir(exist_ok=True)
    subprocess.Popen([exe, f"--remote-debugging-port={PORT}", f"--user-data-dir={PROFILE}",
                      "--no-first-run", "--no-default-browser-check", "--start-maximized"])
    for _ in range(40):
        if port_open():
            return
        time.sleep(0.5)
    sys.exit("Chrome did not open the debug port.")


def connect(pw):
    ensure_chrome()
    browser = pw.chromium.connect_over_cdp(f"http://127.0.0.1:{PORT}", is_local=True)
    return browser.contexts[0]


# ---------- login check ----------
LOGGED_IN = {  # platform -> (url to open, predicate on the final URL)
    "yt": ("https://studio.youtube.com", lambda u: "studio.youtube.com/channel" in u),
    "tt": ("https://www.tiktok.com/tiktokstudio/upload", lambda u: "tiktokstudio" in u and "login" not in u),
    "ig": ("https://business.facebook.com/latest/home", lambda u: "business.facebook.com/latest" in u),
}


def check_logins(ctx, keys):
    """Return platforms that are NOT logged in; their tabs stay open so the user can log in."""
    missing = []
    for k in keys:
        url, ok = LOGGED_IN[k]
        page = fresh_page(ctx, url.split("/")[2].replace("www.", ""))
        page.goto(url, wait_until="domcontentloaded")
        page.wait_for_timeout(5000)
        if ok(page.url):
            page.close()
        else:
            missing.append(k)
    return missing


# ---------- helpers ----------
def snap(page, name):
    DEBUG_DIR.mkdir(exist_ok=True)
    p = DEBUG_DIR / f"{name}-{datetime.now():%H%M%S}.png"
    try:
        page.screenshot(path=str(p))
        log(f"debug screenshot: {p}")
    except Exception:
        pass


def type_into(page, locator, text):
    locator.click()
    page.keyboard.press("Control+A")
    page.keyboard.press("Backspace")
    page.keyboard.type(text, delay=3)


def click_text(page, pattern, timeout=8000, exact_role=None):
    """Click first visible element whose text matches regex (EN + ID labels)."""
    rx = re.compile(pattern, re.I)
    loc = page.get_by_role(exact_role, name=rx) if exact_role else page.get_by_text(rx)
    loc.first.click(timeout=timeout)


def dismiss_popups(page):
    """Close tour tooltips / content-check modals that block clicks (Cancel keeps settings unchanged)."""
    for _ in range(4):
        try:  # tour tooltip: not always a real <button>
            page.get_by_text(re.compile(r"^(got it|mengerti)$", re.I)).first.click(timeout=1500)
            continue
        except PWTimeout:
            pass
        try:  # content-check modal: scope Cancel to it (a bare "Cancel" also exists = cancel upload!)
            box = page.locator("div").filter(has_text=re.compile(r"automatic content checks|pemeriksaan konten otomatis", re.I)).last
            box.get_by_text(re.compile(r"^(cancel|batal)$", re.I)).last.click(timeout=1500)
            continue
        except PWTimeout:
            pass
        try:  # if cancel-upload confirmation ever appears, keep the upload
            page.get_by_text(re.compile(r"^(no|tidak)$", re.I)).first.click(timeout=800)
        except PWTimeout:
            return


def fresh_page(ctx, host):
    """Close tabs left over from earlier runs (their 'Leave site?' dialogs crash navigation), open a new one."""
    for p in list(ctx.pages):
        if host in p.url:
            try:
                p.close()
            except Exception:
                pass
    return ctx.new_page()


def parse_when(s):
    return datetime.strptime(s, "%Y-%m-%d %H:%M") if s else None


def fmt_time(dt, sample):
    return dt.strftime("%I:%M %p") if re.search(r"[AP]M", sample or "", re.I) else dt.strftime("%H:%M")


# ---------- YouTube ----------
def yt_date(dt, sample):
    if sample and sample[:1].isdigit():  # Indonesian UI: "3 Des 2026"
        return f"{dt.day} {ID_MONTHS[dt.month - 1]} {dt.year}"
    return f"{dt.strftime('%b')} {dt.day}, {dt.year}"


def post_youtube(ctx, cfg, v, when, submit):
    page = fresh_page(ctx, "studio.youtube.com")
    page.goto("https://studio.youtube.com", wait_until="domcontentloaded")
    try:
        page.wait_for_url(re.compile(r"studio\.youtube\.com/channel/"), timeout=30000)
        base = re.match(r"(https://studio\.youtube\.com/channel/[^/?#]+)", page.url).group(1)
        page.goto(f"{base}/videos/upload?d=ud", wait_until="domcontentloaded")
        page.locator("input[type=file]").first.set_input_files(str(cfg["video"]), timeout=45000)
        title_box = page.locator("#title-textarea #textbox")
        title_box.wait_for(timeout=60000)
        type_into(page, title_box, v["title"])
        type_into(page, page.locator("#description-textarea #textbox"), v["description"])
        # close hashtag suggestions by clicking a neutral spot (Escape would close the whole dialog)
        page.locator("ytcp-video-metadata-editor-sidepanel").first.click(position={"x": 5, "y": 5}, timeout=5000)
        page.wait_for_timeout(500)
        if cfg.get("cover"):  # thumbnail (Studio may refuse it for Shorts: non-fatal)
            try:
                page.locator("input#file-loader").first.set_input_files(str(cfg["cover"]), timeout=8000)
                page.wait_for_timeout(2500)
            except PWTimeout:
                log("YT: thumbnail input not available, skipped.")
        kids = page.get_by_role("radio", name=re.compile(r"^no, it.s not made for kids|bukan dibuat untuk anak", re.I))
        kids.scroll_into_view_if_needed()
        kids.click()  # not for kids
        # more options: tags, language, category, altered content
        page.locator("#toggle-button").click()
        if v.get("tags"):
            page.locator("#tags-container input").fill(v["tags"])
        if os.environ.get("AUTOPOST_DUMP"):
            DEBUG_DIR.mkdir(exist_ok=True)
            info = page.evaluate("""() => [...document.querySelectorAll('ytcp-uploads-dialog *')]
              .filter(e => /language|category|educational|bahasa|kategori/i.test((e.id||'')+' '+(e.getAttribute('aria-label')||'')+' '+e.tagName))
              .map(e => e.tagName+'#'+e.id+' aria='+(e.getAttribute('aria-label')||'')+' | '+(e.innerText||'').replace(/\\n/g,' / ').slice(0,70))""")
            (DEBUG_DIR / "yt-dump.txt").write_text("\n".join(info), encoding="utf-8")
        def pick(trigger, text_rx, what):
            try:
                trigger.scroll_into_view_if_needed(timeout=5000)
                trigger.click(timeout=4000)
                page.wait_for_timeout(700)
                page.get_by_text(re.compile(text_rx, re.I)).first.click(timeout=5000)
                page.wait_for_timeout(500)
            except PWTimeout:
                log(f"YT: could not set {what}, set it by hand.")
                snap(page, "yt-" + what.replace(" ", "-"))

        try:  # video language: the dropdown ignores some clicks, so try several ways to open it
            box = page.locator("#language-input")
            box.scroll_into_view_if_needed(timeout=5000)
            menu = page.locator("tp-yt-paper-listbox:visible, [role=listbox]:visible, ytcp-text-menu:visible")
            for how in ("click", "label", "key"):
                if how == "click":
                    box.click(timeout=4000)
                elif how == "label":
                    page.get_by_text("Video language", exact=True).first.click(timeout=4000)
                else:
                    box.focus()
                    page.keyboard.press("Enter")
                page.wait_for_timeout(900)
                if menu.count():
                    break
            if os.environ.get("AUTOPOST_DUMP"):
                snap(page, "yt-lang-menu")
            page.get_by_text(re.compile(v.get("language", r"^(Indonesian|Indonesia)$"), re.I)).last.click(timeout=5000)
            page.wait_for_timeout(500)
        except PWTimeout:
            log("YT: could not set video language, set it by hand.")
            snap(page, "yt-video-language")
        cat = page.locator("#category")  # default is already Education; only change if not
        if cat.count() and not re.search(v.get("category", "Education|Pendidikan"), cat.inner_text(), re.I):
            pick(cat, v.get("category", r"^(Education|Pendidikan)$"), "category")
        # Education block: Type = Concept overview
        pick(page.locator("ytcp-form-education ytcp-form-select").first,
             v.get("edu_type", r"^(Concept overview|Ikhtisar konsep)$"), "education type")
        got = lambda sel: " ".join(page.locator(sel).first.inner_text().split()) if page.locator(sel).count() else "?"
        log(f"YT readback: language=[{got('#language-input')}] category=[{got('#category')}] education=[{got('ytcp-form-education')}]")
        if v.get("altered") is not None:
            name = "VIDEO_HAS_ALTERED_CONTENT_YES" if v["altered"] else "VIDEO_HAS_ALTERED_CONTENT_NO"
            page.locator(f"[name={name}]").click()
        for _ in range(3):  # details -> elements -> checks -> visibility
            page.locator("#next-button").click()
            page.wait_for_timeout(1500)
        if when:
            page.locator("#second-container-expand-button").click(timeout=8000)  # Schedule panel
            page.wait_for_timeout(800)
            trig = page.locator("#datepicker-trigger")
            sample = trig.inner_text()
            trig.click()
            page.wait_for_timeout(700)  # the popup's date field is focused on open
            page.keyboard.press("Control+A")
            page.keyboard.type(yt_date(when, sample), delay=20)
            page.keyboard.press("Enter")
            page.wait_for_timeout(700)
            tin = page.locator("#time-of-day-container input:visible").first
            want_t = fmt_time(when, tin.input_value())
            type_into(page, tin, want_t)
            page.keyboard.press("Enter")
            page.wait_for_timeout(600)
            norm = lambda x: re.sub(r"\b0(\d)", r"\1", re.sub(r"\s+", " ", x).strip().upper())  # "05:00" == "5:00"
            got_d, got_t = trig.inner_text().strip(), tin.input_value().strip()
            log(f"YT schedule fields now: {got_d} {got_t}")
            if norm(got_d) != norm(yt_date(when, sample)) or norm(got_t) != norm(want_t):
                raise Skip(f"YT date/time not set right (got {got_d} {got_t}, wanted {yt_date(when, sample)} {want_t}).")
        else:
            page.locator("[name=PUBLIC]").click()
    except PWTimeout as e:
        snap(page, "yt")
        raise Skip(f"YouTube step timed out: {str(e).splitlines()[0]}")
    if not submit:
        log("YT dry run: stopped before Save/Schedule. Check the page, close it yourself.")
        return
    page.locator("#done-button").click()
    try:  # "We're still checking your content" popup when the upload check is still running
        page.get_by_role("button", name=re.compile(r"^(got it|mengerti)$", re.I)).first.click(timeout=20000)
    except PWTimeout:
        pass
    page.wait_for_timeout(3000)
    log("YT submitted.")
    page.close()


# ---------- TikTok ----------
def tt_set_when(page, when):
    # date: open calendar, step months with the right arrow, click the day
    page.locator("[aria-label='Select date']").click()
    page.wait_for_timeout(600)
    # calendar root = nearest ancestor of the "Sun" header cell that also holds the day cells (day 15 always exists)
    cal = page.get_by_text("Sun", exact=True).first.locator("xpath=ancestor::div[.//*[normalize-space(text())='15']][1]")
    want = re.compile(when.strftime("%B") + r"\s*" + str(when.year))
    for _ in range(12):
        if want.search(cal.inner_text()):
            break
        bb = cal.bounding_box()
        page.mouse.click(bb["x"] + bb["width"] - 22, bb["y"] + 22)  # next-month arrow
        page.wait_for_timeout(400)
    days = cal.get_by_text(str(when.day), exact=True)
    (days.first if when.day <= 15 else days.last).click()  # greyed days of neighbour months sit at the ends
    page.wait_for_timeout(600)
    # time: two scroll columns, hours 00-23 then minutes in steps of 5
    page.locator("[aria-label='Select time']").click()
    page.wait_for_timeout(600)
    page.get_by_text(when.strftime("%H"), exact=True).first.click()
    page.get_by_text(when.strftime("%M"), exact=True).last.click()
    page.keyboard.press("Escape")
    page.wait_for_timeout(500)
    d = page.locator("[aria-label='Select date'] .Picker__value").inner_text()
    t = page.locator("[aria-label='Select time'] .Picker__value").inner_text()
    log(f"TT schedule fields now: {d} {t}")
    if d != f"{when.strftime('%b')} {when.day}, {when.year}" or t != when.strftime("%H:%M"):
        raise Skip(f"TT date/time not set right (got {d} {t}), fix by hand.")



def post_tiktok(ctx, cfg, v, when, submit):
    page = fresh_page(ctx, "tiktok.com")
    page.goto("https://www.tiktok.com/tiktokstudio/upload?from=webapp", wait_until="domcontentloaded")
    try:
        page.locator("input[type=file]").first.set_input_files(str(cfg["video"]), timeout=45000)
        ed = page.locator("div[contenteditable=true]").first
        ed.wait_for(timeout=60000)
        page.get_by_text(re.compile(r"^Uploaded|^Diunggah", re.I)).first.wait_for(timeout=300000)
        page.wait_for_timeout(2500)
        dismiss_popups(page)
        caption = v["caption"]
        if "#fyp" not in caption.lower():
            caption += " #fyp"
        type_into(page, ed, caption)
        page.keyboard.press("Escape")
        if when:
            page.locator("[data-e2e=schedule_container]").get_by_text(re.compile(r"^(schedule|jadwal\w*)$", re.I)).first.click(timeout=8000)
            log("TT: if a popup asks to allow scheduled posting, click ALLOW yourself in the TikTok tab (waiting up to 2 min).")
            for _ in range(120):  # consent popup: the user clicks Allow, never the script
                if page.locator("input[value=schedule]").is_checked():
                    break
                page.wait_for_timeout(1000)
            else:
                raise Skip("TT Schedule never switched on (Allow not clicked?).")
            page.wait_for_timeout(1500)
            if os.environ.get("AUTOPOST_DUMP"):
                DEBUG_DIR.mkdir(exist_ok=True)
                html = page.evaluate("""() => { const r=document.querySelector('[data-e2e=schedule_container]'); return r? r.outerHTML.replace(new RegExp('<svg.*?</svg>','g'),'').slice(0,9000):'not found'; }""")
                (DEBUG_DIR / "tt-dump.html").write_text(html, encoding="utf-8")
                snap(page, "tt-sched")
            tt_set_when(page, when)
    except PWTimeout as e:
        snap(page, "tt")
        raise Skip(f"TikTok step timed out: {str(e).splitlines()[0]}")
    if not submit:
        log("TT dry run: stopped before Post.")
        return
    page.locator('button[data-e2e="post_video_button"]').click()
    # "Continue to post? We're still checking your video" blocks the post until confirmed
    try:
        page.get_by_role("button", name="Post now").click(timeout=6000)
        log("TT: confirmed the 'Continue to post?' dialog.")
    except PWTimeout:
        pass
    page.wait_for_timeout(8000)
    if "tiktokstudio/upload" in page.url:
        snap(page, "tt-submit")
        raise Skip("TT still on the upload page after Post (a dialog may be blocking). Check TikTok Posts.")
    log("TT submitted.")
    page.close()


# ---------- Instagram (Meta Business Suite) ----------
def ig_set_when(page, when):
    page.get_by_role("button", name=re.compile(r"^(schedule|jadwalkan)$", re.I)).first.click(timeout=8000)  # tab, not the final button
    page.wait_for_timeout(800)
    d = page.locator("input[placeholder='mm/dd/yyyy']").first
    d.click()
    page.keyboard.press("Control+A")
    page.keyboard.type(when.strftime("%m/%d/%Y"), delay=30)
    page.keyboard.press("Enter")
    page.wait_for_timeout(600)
    for aria, val in (("hours", when.strftime("%I")), ("minutes", when.strftime("%M")), ("meridiem", when.strftime("%p"))):
        sp = page.locator(f"[role=spinbutton][aria-label={aria}]").first
        sp.click()
        page.keyboard.type(val[0] if aria == "meridiem" else val, delay=60)
    page.wait_for_timeout(500)
    t = page.get_by_text(re.compile(r"^\d\d:\d\d\s?[AP]M$")).first
    got = (d.input_value(), t.inner_text() if t.count() else "?")
    log(f"IG schedule fields now: {got}")
    return got



def post_instagram(ctx, cfg, v, when, submit):
    page = fresh_page(ctx, "business.facebook.com")
    page.goto("https://business.facebook.com/latest/reels_composer", wait_until="domcontentloaded")
    try:
        with page.expect_file_chooser(timeout=45000) as fc:
            click_text(page, r"^(add video|tambah video)$", exact_role="button", timeout=30000)
        fc.value.set_files(str(cfg["video"]))
        ed = page.locator("div[contenteditable=true][role=textbox]").first
        ed.wait_for(timeout=60000)
        type_into(page, ed, v["caption"])
        # make sure the Instagram account is the selected destination
        # Next stays inactive while Meta checks the video (copyright, thumbnails); click until the Share step shows
        share_step = page.get_by_text(re.compile(r"Scheduling options|Share now|Opsi penjadwalan|Bagikan sekarang", re.I)).first
        for _ in range(60):
            if share_step.is_visible():
                break
            try:
                page.get_by_role("button", name=re.compile(r"^(next|berikutnya|lanjut)$", re.I)).last.click(timeout=3000)  # last = footer button; the thumbnail carousel arrow is also called Next
            except PWTimeout:
                pass
            page.wait_for_timeout(3000)
        else:
            raise Skip("IG never reached the Share step (video check still running?).")
        if when:
            ig_set_when(page, when)
    except PWTimeout as e:
        snap(page, "ig")
        raise Skip(f"Instagram step timed out: {str(e).splitlines()[0]}")
    if not submit:
        log("IG dry run: stopped before Share.")
        return
    final = r"^(schedule|jadwalkan)$" if when else r"^(share|bagikan)$"
    page.get_by_role("button", name=re.compile(final, re.I)).last.click(timeout=10000)
    page.wait_for_timeout(8000)
    log("IG submitted.")
    page.close()


PLATFORMS = {"yt": ("youtube", post_youtube), "tt": ("tiktok", post_tiktok), "ig": ("instagram", post_instagram)}


# ---------- commands ----------
def cmd_login(_):
    with sync_playwright() as pw:
        ctx = connect(pw)
        for url in LOGIN_URLS.values():
            ctx.new_page().goto(url)
        input("Log in to all three tabs in the Chrome window, then press Enter here... ")
    log("Profile saved in .autopost-profile (cookies persist).")


def cmd_check(a):
    with sync_playwright() as pw:
        missing = check_logins(connect(pw), a.platforms.split(","))
    print(f"NOT_LOGGED_IN: {','.join(missing)}" if missing else "ALL_LOGGED_IN")
    sys.exit(2 if missing else 0)


def cmd_post(a):
    folder = Path(a.folder).resolve()
    data = json.loads((folder / "post.json").read_text(encoding="utf-8"))
    cfg = {"video": folder / data["video"]}
    cover = folder / data.get("cover", "cover.jpg")
    if cover.exists():
        cfg["cover"] = cover
    if not cfg["video"].exists():
        sys.exit(f"video not found: {cfg['video']}")
    when = parse_when(a.schedule or data.get("schedule"))
    if a.slot:
        now = datetime.now()
        # made at night -> next day's slots; made before 06:00 (dawn) -> the same day's slots
        day = a.date or (now.date() + timedelta(days=0 if now.hour < 6 else 1)).isoformat()
        slots = SLOT_SETS[a.mode]
        if a.slot not in slots:
            sys.exit(f"--slot {a.slot} does not exist in mode {a.mode} (slots 1-{len(slots)})")
        when = parse_when(f"{day} {slots[a.slot]}")
        if when <= now:
            when += timedelta(days=1)
    results = {}
    with sync_playwright() as pw:
        ctx = connect(pw)
        missing = check_logins(ctx, a.platforms.split(","))
        if missing:
            print(f"NOT_LOGGED_IN: {','.join(missing)}")
            log("Login needed. Log in to those tabs in the opened Chrome window, then run this command again.")
            sys.exit(2)
        for key in a.platforms.split(","):
            name, fn = PLATFORMS[key]
            if name not in data:
                results[key] = "no section in post.json"
                continue
            log(f"{name}: start ({'SUBMIT' if a.submit else 'dry run'}{', ' + str(when) if when else ''})")
            try:
                fn(ctx, cfg, data[name], when, a.submit)
                results[key] = "ok"
            except Skip as e:
                results[key] = f"FAILED: {e}"
                if a.submit:
                    log(f"{name}: aborted, nothing published. {e}")
                else:
                    log(f"{name}: {e}")
        all_ok = all(r == "ok" for r in results.values())
        if a.submit and all_ok:  # finished: free the RAM, close the whole profile Chrome
            try:
                ctx.browser.new_browser_cdp_session().send("Browser.close")
                log("Chrome closed.")
            except Exception:
                pass
    print(json.dumps(results, indent=2, ensure_ascii=False))
    if not a.submit:
        try:
            input("Dry run done. Inspect the tabs, then press Enter to detach (tabs stay open)... ")
        except EOFError:
            pass
    sys.exit(0 if all(r == "ok" for r in results.values()) else 1)


def main():
    ap = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    sub = ap.add_subparsers(dest="cmd", required=True)
    sub.add_parser("login", help="open Chrome profile, log in to the 3 sites once").set_defaults(fn=cmd_login)
    c = sub.add_parser("check", help="check the 3 logins (exit 2 + tabs left open if one is missing)")
    c.add_argument("-p", "--platforms", default="yt,tt,ig")
    c.set_defaults(fn=cmd_check)
    p = sub.add_parser("post", help="upload one film")
    p.add_argument("folder", help="folder containing post.json + the mp4")
    p.add_argument("-p", "--platforms", default="yt,tt,ig")
    p.add_argument("--schedule", help='local time "YYYY-MM-DD HH:MM" (overrides post.json)')
    p.add_argument("--mode", type=int, choices=[3, 5], default=3,
                   help="films per day: 3 = 07:00/12:00/17:00, 5 = 07:00/10:00/13:00/15:00/18:00")
    p.add_argument("--slot", type=int, choices=[1, 2, 3, 4, 5], help="slot number within --mode")
    p.add_argument("--date", help="YYYY-MM-DD for --slot (default: tomorrow; today if run before 06:00)")
    p.add_argument("--submit", action="store_true", help="actually publish (default: dry run)")
    p.set_defaults(fn=cmd_post)
    a = ap.parse_args()
    a.fn(a)


if __name__ == "__main__":
    main()
