---
name: autopost
description: Use when Azriel says "autopost", "upload otomatis", "jadwalkan video", or when produksi-harian has rendered its films. Checks the Chrome logins first (asks Azriel to log in if missing), then schedules each film on YouTube, TikTok and Instagram at 07:00/12:00/17:00 (3 films) or 07:00/10:00/13:00/15:00/18:00 (5 films) with tools/autopost/autopost.py.
argument-hint: "[folder film, default: semua film hari ini]"
---

# Autopost

Schedules finished films on YouTube Studio, TikTok Studio and Meta Business Suite (Instagram Reels) by driving a real Chrome with its own profile (`.autopost-profile`, gitignored; cookies stay after one manual login). No passwords or API keys. Tool: `tools/autopost/autopost.py` (Python 3.14 + `pip install playwright`, no browser download needed).

Arguments: `$ARGUMENTS`. A film folder limits the run to it; empty means every film of today's `shorts/out/<yyyy-mm-dd>/` that has a `post.json`.

## 1. Login check (always first)

```powershell
python tools/autopost/autopost.py check
```

- `ALL_LOGGED_IN` (exit 0): go on.
- `NOT_LOGGED_IN: yt,tt,ig` (exit 2): Chrome is open with a tab for each missing platform. Tell Azriel which ones ("Login dulu di Chrome yang terbuka: <platform>") and end the turn there. This is the one place this skill waits for him, even inside produksi-harian's no-approval rule. When he says it is done, run `check` again. Never type his password, never pass a captcha, never click a consent button (e.g. TikTok's "Allow scheduled posting", the first time only) for him.
- Instagram-only accounts: log in at instagram.com in that Chrome first, then open Business Suite and choose "Log in with Instagram" (the Meta login popup fails otherwise).

## 2. Each film needs `post.json`

In `shorts/out/<date>/<slug>/` next to the mp4 (and `cover.jpg`). Layout: `tools/autopost/post.example.json` (`video`, `youtube{title,description,tags,altered}`, `tiktok{caption}`, `instagram{caption}`). The film session writes it with the captions it also puts in its final message, following `.claude/skills/sekitar/UPLOAD.md`. `video` is the newest `_vN` mp4. If it is missing, build it from the film session's final message; if that is gone too, stop and say so, never invent captions.

## 3. Slots and dates

Two modes = films per day (toggle, Azriel 3 Dec 2026): `--mode 3` (default) or `--mode 5` (holiday).

| Slot | Mode 3 (WIB) | Mode 5 (WIB) |
|---|---|---|
| 1 | 07:00 | 07:00 |
| 2 | 12:00 | 10:00 |
| 3 | 17:00 | 13:00 |
| 4 | - | 15:00 |
| 5 | - | 18:00 |

Mode = how many films the day has (3 or fewer: mode 3; 4-5: mode 5). A film gets the slot its row in `shorts/ide/jadwal-<yyyy-mm>.md` names; otherwise films take slots 1, 2, ... in the order produksi-harian picked them. More films than the mode has slots: only the first ones are scheduled, say which are left. Date is automatic (Azriel, 2 Dec 2026): made at night (06:00 or later) posts the next day, made before 06:00 posts the same day. `--date YYYY-MM-DD` overrides.

## 4. Run, one film at a time

```powershell
python tools/autopost/autopost.py post "shorts/out/<date>/<slug>" --mode <3|5> --slot <1-5> --submit
```

Sequential only: all films share one Chrome. Each run does login check, fills YouTube (title, description, thumbnail, not-for-kids, tags, language Indonesian, category Education with Type Concept overview, altered content No, schedule), TikTok (caption plus `#fyp` added automatically, schedule) and Instagram (caption, schedule). Without `--submit` it is a dry run that stops before the final click. A successful platform closes its tab; when every platform is `ok` Chrome closes itself to free RAM.

The script prints a JSON of `ok` / `FAILED: ...` per platform and exits 0 only if all are ok.

## 5. Failures

- Read the failing platform's message and its screenshot in `tools/autopost/debug/`. Chrome stays open on failure.
- Never rerun the whole film blindly: platforms that succeeded would be scheduled twice. Rerun only the failed ones with `-p yt`, `-p tt` or `-p ig`.
- A step that fails with "set it by hand" means the page changed. Tell Azriel what is left to click in that tab; fix the selector in `autopost.py` later.
- Platform UIs change. Selectors were tested on 2 Dec 2026.

## 6. Report

One table: film, slot and date, YouTube / TikTok / Instagram result. Add: scheduled posts can still be edited or cancelled (YouTube Studio Content, TikTok Posts, Business Suite planner), and nobody has heard the sound yet, so Azriel should listen before the slot.

## Notes

- **Verified 2 Dec 2026:** a real `--submit` of mandi-malam showed up as scheduled on all three platforms (YouTube Shorts list, TikTok Posts, Business Suite Content, all Dec 2 17:00). After any run, check the platform lists once before trusting a "submitted" log line: YouTube once logged "submitted" while a popup blocked Done.
- **Account check (2 Dec 2026):** the autopost Chrome had a different TikTok account (3 posts) than Azriel's main one (79 posts); the first three films went there. After login, confirm Posts count matches his main account before the first run.
- TikTok "Continue to post? We're still checking your video" dialog blocks Post; the script now clicks "Post now" and fails if it is still on the upload page. Logged "submitted" earlier did NOT mean scheduled; verify in TikTok Posts.
- Dry runs leave a private draft on YouTube each time; delete them in Studio.
- TikTok `#fyp` is added to every caption and no AI label is set on TikTok or Instagram (Azriel, 2 Dec 2026); `UPLOAD.md` was updated to match.
- Instagram "also share to Facebook" is whatever Business Suite defaults to; ask Azriel if it should be off.
- The profile is only Chrome with cookies in `.autopost-profile`; never open it with another tool at the same time.
- Never navigate or reload the YouTube Studio tab while an upload dialog is open (Chrome's "Reload site?" prompt blocks every script). Close the dialog or restart the autopost Chrome first.
- Instagram: "Next" appears twice (thumbnail carousel arrow and footer); the script uses the last one and waits for the copyright check, which can take minutes.
- YouTube: after Done a popup "We're still checking your content" appears when checks are still running; the script clicks "Got it". The schedule fields are read back before Done and the run aborts if they differ.
