# Unattended produksi-harian for the semester break (no one at the PC).
# Started by Task Scheduler task "Produksi Harian Liburan" (register-task.ps1), or by hand:
#   powershell -NoProfile -ExecutionPolicy Bypass -File run-unattended.ps1 [-Films 3] [-NoPost] [-NoSleep]
# Flow: pick session (research + choose topics) -> one headless Claude session per film -> autopost -> Temp cleanup
#       -> ntfy summary -> sleep. Every step is resumable: markers/files on disk say what is already done, so a run
#       that is killed (power loss, limit) is simply started again and continues.
# Keep this file ASCII only (Windows PowerShell 5.1 reads BOM-less files as ANSI).
param([int]$Films = 0, [switch]$NoPost, [switch]$NoSleep, [string]$Day = '', [switch]$SleepAlways)

$ErrorActionPreference = 'Continue'
$utf8 = New-Object Text.UTF8Encoding $false
$root = (Resolve-Path (Join-Path $PSScriptRoot '..\..\..')).Path
$shorts = Join-Path $root 'shorts'
# Films per day toggle (Azriel, 3 Dec 2026): -Films wins; else shorts\.films-per-day (3 or 5); else 3.
# 3 films -> slots 07:00 12:00 17:00. 4-5 films -> mode 5: 07:00 10:00 13:00 15:00 18:00 (max 5).
if ($Films -le 0) {
  $ff = Join-Path $shorts '.films-per-day'
  $Films = 3
  if (Test-Path $ff) { $v = 0; if ([int]::TryParse((Get-Content $ff -Raw).Trim(), [ref]$v) -and $v -ge 1) { $Films = $v } }
}
$Films = [math]::Min($Films, 5)
$mode = if ($Films -gt 3) { 5 } else { 3 }
$slotTimes = if ($mode -eq 5) { '1=07.00, 2=10.00, 3=13.00, 4=15.00, 5=18.00' } else { '1=07.00, 2=12.00, 3=17.00' }
$logDir = Join-Path $shorts 'log'
New-Item -ItemType Directory -Force -Path $logDir | Out-Null
$now = Get-Date
$stamp = $now.ToString('yyyy-MM-dd_HHmm')
# A run that starts before 06:00 still belongs to the previous production day (same rule as autopost.py).
$dayDate = if ($Day) { [datetime]::ParseExact($Day, 'yyyy-MM-dd', $null) } elseif ($now.Hour -lt 6) { $now.Date.AddDays(-1) } else { $now.Date }
$day = $dayDate.ToString('yyyy-MM-dd')
$postDate = $dayDate.AddDays(1).ToString('yyyy-MM-dd')
$runLog = Join-Path $logDir "liburan-$stamp.log"
$lock = Join-Path $shorts '.liburan.lock'
# Did this task's own timer wake the PC from sleep just before this run? Windows logs it (Power-Troubleshooter 1, the wake
# source names the task). Only then does the PC go back to sleep at the end; a PC that was already on stays on
# (Azriel, 2 Dec 2026), unless -SleepAlways (semester break: nobody home, so sleep after every run).
$wokenByTask = $false
try {
  $wk = Get-WinEvent -FilterHashtable @{ LogName = 'System'; ProviderName = 'Microsoft-Windows-Power-Troubleshooter'; Id = 1; StartTime = (Get-Date).AddMinutes(-15) } -MaxEvents 1 -ErrorAction Stop
  if ($wk.Message -match 'Produksi Harian Liburan') { $wokenByTask = $true }
} catch {}

function Log([string]$m) {
  [IO.File]::AppendAllText($runLog, ("[{0}] {1}`n" -f (Get-Date -Format 'HH:mm:ss'), $m), $utf8)
}

# ntfy push to the phone. Topic from shorts\.ntfy-topic (gitignored) or the default topic used by the deploy skill.
$topicFile = Join-Path $shorts '.ntfy-topic'
$topic = if (Test-Path $topicFile) { (Get-Content $topicFile -Raw).Trim() } else { 'rielcode-deploy' }
function Send-Notify([string]$title, [string]$msg, [string]$prio = 'default') {
  Log "NOTIFY [$prio] $title :: $msg"
  try {
    Invoke-RestMethod -Uri "https://ntfy.sh/$topic" -Method Post -Body ($utf8.GetBytes($msg)) `
      -ContentType 'text/plain; charset=utf-8' -Headers @{ Title = $title; Priority = $prio } -TimeoutSec 20 | Out-Null
  } catch { Log "ntfy failed: $($_.Exception.Message)" }
}

Add-Type @'
using System; using System.Runtime.InteropServices;
public static class Win {
  [DllImport("kernel32.dll")] public static extern uint SetThreadExecutionState(uint f);
  [StructLayout(LayoutKind.Sequential)] struct LII { public uint cbSize; public uint dwTime; }
  [DllImport("user32.dll")] static extern bool GetLastInputInfo(ref LII p);
  public static uint IdleSeconds() { var l = new LII(); l.cbSize = (uint)Marshal.SizeOf(l); GetLastInputInfo(ref l); return ((uint)Environment.TickCount - l.dwTime) / 1000; }
}
'@

# One run at a time. A lock older than 7 hours is stale (the task limit is 6 hours).
if ((Test-Path $lock) -and ((Get-Date) - (Get-Item $lock).LastWriteTime).TotalHours -lt 7) {
  Log 'Another run holds .liburan.lock; exiting.'
  exit 0
}
New-Item -ItemType File -Force -Path $lock | Out-Null
# Keep Windows awake while this process runs (unattended wake otherwise sleeps again after ~2 minutes).
[void][Win]::SetThreadExecutionState([uint32]2147483649)   # ES_CONTINUOUS | ES_SYSTEM_REQUIRED

$env:GEMINI_API_KEY = [Environment]::GetEnvironmentVariable('GEMINI_API_KEY', 'User')
$env:PYTHONIOENCODING = 'utf-8'
$env:CLAUDE_CODE_DISABLE_CLAUDE_MDS = '1'
$env:CLAUDE_CODE_DISABLE_BUNDLED_SKILLS = '1'
$claude = Join-Path $env:USERPROFILE '.local\bin\claude.exe'
if (-not (Test-Path $claude)) { $claude = (Get-Command claude -ErrorAction SilentlyContinue).Source }
$lean = @('--setting-sources', 'project,local', '--settings', "`"$PSScriptRoot\headless-settings.json`"",
  '--strict-mcp-config', '--mcp-config', "`"$PSScriptRoot\headless-mcp.json`"",
  '--append-system-prompt-file', "`"$PSScriptRoot\headless-context.md`"")

# Runs one headless session with the prompt on stdin. Returns @{ ok; limit; code }.
# A Claude usage limit ("hit your ... limit") is retried every 15 minutes, up to 6 times, before giving up.
function Invoke-Claude([string]$tag, [string]$prompt, [int]$maxTurns) {
  $pf = Join-Path $logDir "liburan-$stamp-$tag.prompt.txt"
  [IO.File]::WriteAllText($pf, $prompt, $utf8)
  $out = Join-Path $logDir "liburan-$stamp-$tag.log"
  $err = Join-Path $logDir "liburan-$stamp-$tag.err.log"
  $attempt = 0
  while ($true) {
    $cargs = @('-p', '--dangerously-skip-permissions') + $lean + @('--max-turns', "$maxTurns")
    $p = Start-Process -FilePath $claude -WorkingDirectory $shorts -NoNewWindow -Wait -PassThru -ArgumentList $cargs `
      -RedirectStandardInput $pf -RedirectStandardOutput $out -RedirectStandardError $err
    $limit = $p.ExitCode -ne 0 -and ((Get-Content $out, $err -Raw -ErrorAction SilentlyContinue) -match 'hit your .*limit')
    if (-not $limit -or $attempt -ge 6) { break }
    $attempt++
    Log "$tag hit the Claude limit; waiting 15 min (retry $attempt/6)"
    Start-Sleep -Seconds 900
  }
  Log "$tag exit code $($p.ExitCode)$(if ($limit) { ' (LIMIT)' })"
  return @{ ok = ($p.ExitCode -eq 0); limit = $limit; code = $p.ExitCode }
}

function Test-Remotion {
  [bool](Get-CimInstance Win32_Process -ErrorAction SilentlyContinue | Where-Object { $_.CommandLine -match 'remotion' })
}

function Invoke-Cleanup {
  if (Test-Remotion) { Log 'cleanup skipped: a Remotion process is still running'; return 'cleanup skipped (render running)' }
  $r = & powershell -NoProfile -ExecutionPolicy Bypass -File (Join-Path $PSScriptRoot 'cleanup-temp.ps1') 2>&1 | Out-String
  # empty slug folders directly in out\ (day folders, .render-lock and anything with files stay)
  $outDir = Join-Path $shorts 'out'
  if (Test-Path $outDir) {
    Get-ChildItem $outDir -Directory | Where-Object { $_.Name -notmatch '^\d{4}-\d{2}-\d{2}$' -and $_.Name -ne '.render-lock' -and -not (Get-ChildItem $_.FullName -Recurse -File -Force) } |
      ForEach-Object { Remove-Item $_.FullName -Recurse -Force; Log "removed empty out\$($_.Name)" }
  }
  Log "cleanup: $($r.Trim())"
  return $r.Trim()
}

function Get-FreeGB { [math]::Round((Get-PSDrive -Name $root.Substring(0, 1)).Free / 1GB, 1) }

# Complete = an mp4 plus post.json that names an mp4 which exists, AND the slug's row in ide\log.md says "dibuat".
# The film session sets "dibuat" only after check.py passes; a session cut off by the Claude limit can exit 0 with a
# half-done film (mp4 present, gates unfinished), so files alone are not proof (2 Dec 2026 test: nasi-dingin).
function Test-FilmComplete([string]$folder) {
  $pj = Join-Path $folder 'post.json'
  if (-not (Test-Path $pj)) { return $false }
  try { $d = Get-Content $pj -Raw -Encoding UTF8 | ConvertFrom-Json } catch { return $false }
  if (-not ($d.video -and (Test-Path (Join-Path $folder $d.video)))) { return $false }
  # selesai.txt is written by the film session only when both reviewer gates and check.py passed.
  if (-not (Test-Path (Join-Path $folder 'selesai.txt'))) { return $false }
  $slug = Split-Path $folder -Leaf
  $row = Get-Content (Join-Path $shorts 'ide\log.md') -Encoding UTF8 | Where-Object { $_ -match "\|\s*$([regex]::Escape($slug))\s*\|" } | Select-Object -Last 1
  if (-not ($row -and (($row.TrimEnd().TrimEnd('|').Split('|')[-1]).Trim() -eq 'dibuat'))) { return $false }
  # "dibuat" is also written early by a session that is later cut off, so re-run the objective check on the final mp4.
  $chk = Join-Path $root '.claude\skills\sekitar\tools\check.py'
  $piece = Join-Path $shorts "src\pieces\$slug"
  & python3.13 $chk (Join-Path $folder $d.video) $piece 2>&1 | Out-Null
  return ($LASTEXITCODE -eq 0)
}

function Stop-AutopostChrome {
  Get-CimInstance Win32_Process -Filter "Name='chrome.exe'" -ErrorAction SilentlyContinue |
    Where-Object { $_.CommandLine -match '\.autopost-profile' } |
    ForEach-Object { Stop-Process -Id $_.ProcessId -Force -ErrorAction SilentlyContinue }
}

$summary = New-Object Collections.Generic.List[string]
$anyFail = $false
$exit = 0
try {
  Log "start: day=$day postDate=$postDate films=$Films mode=$mode free=$(Get-FreeGB)GB"

  # ---- 0. Disk guard ----
  if ((Get-FreeGB) -lt 25) { [void](Invoke-Cleanup) }
  if ((Get-FreeGB) -lt 8) {
    Send-Notify 'Produksi: DISK PENUH' "Sisa disk $(Get-FreeGB) GB, run dibatalkan. Hapus file besar." 'high'
    $exit = 1
    throw 'disk full'
  }

  # ---- 1. Pick session (research + choose) ----
  $pickFile = Join-Path $logDir "pick-$day.json"
  function Read-Picks {
    if (-not (Test-Path $pickFile)) { return @() }
    try { return @(Get-Content $pickFile -Raw -Encoding UTF8 | ConvertFrom-Json) } catch { return @() }
  }
  $picks = Read-Picks
  if ($picks.Count -lt $Films) {
    $need = $Films - $picks.Count
    $have = if ($picks.Count -gt 0) { "Sudah dipilih untuk hari ini (jangan dipilih lagi): $(($picks | ForEach-Object { $_.slug }) -join ', '), slot terpakai $(($picks | ForEach-Object { $_.slot }) -join ', '). Pilih $need film TAMBAHAN dengan slot yang masih kosong, lalu tulis ulang log/pick-$day.json berisi SEMUA film (lama dan baru)." } else { '' }
    $pp = @"
Tanggal acuan (hari produksi) = $day. Tidak ada orang di PC, jangan bertanya apa pun. $have
Baca ../.claude/skills/riset-sekitar/SKILL.md dan ../.claude/skills/produksi-harian/SKILL.md, hanya langkah '1. Research' dan '2. Pick the films' di file kedua. Jalankan keduanya penuh untuk $need film:
- Riset stok sesuai riset-sekitar (cukup ide siap, blok disimpan di ide/saran-$day.md, update ide/log.md dan rencana bulan). Kalau ide/jadwal-<yyyy-mm>.md bulan ini belum ada, buat dengan header yang sama seperti bulan sebelumnya. Lewati langkah 'Say how long'.
- Pilih $need film dengan aturan langkah 2.
- Slot posting besok ($Films film hari ini, mode $mode): $slotTimes. Pakai slot dari baris jadwal-<yyyy-mm>.md kalau ada dan nomornya masih dalam daftar ini, kalau tidak urut pilihan (1, 2, ...).
Jangan membuat film, jangan menjalankan autopost, jangan memulai session lain.
Terakhir, tulis file log/pick-$day.json dengan Write tool (UTF-8 tanpa BOM), isinya array JSON, satu objek per film: {"slug": "...", "file": "nama file saran, mis. saran-$day.md", "heading": "judul blok persis tanpa tanda ###", "slot": 1, "moment": "momen kalender atau string kosong"}. Verifikasi file itu valid JSON sebelum selesai.
"@
    $r = Invoke-Claude 'pick' $pp 100
    $picks = Read-Picks
    if ($picks.Count -lt 1) {
      $why = if ($r.limit) { 'kena limit Claude' } else { "exit $($r.code), cek shorts\log\liburan-$stamp-pick.log" }
      Send-Notify 'Produksi GAGAL: riset/pilih' "Tidak ada pick-$day.json ($why). Run berhenti." 'high'
      $exit = 1
      throw 'pick failed'
    }
  }
  $picks = @($picks | Select-Object -First $Films)
  Log "picks: $(($picks | ForEach-Object { $_.slug }) -join ', ')"

  # ---- 2. One session per film ----
  $consecFail = 0
  $i = 0
  $made = @()
  foreach ($pk in $picks) {
    $i++
    $slug = "$($pk.slug)"
    $maxSlot = $mode
    $slot = if ([int]$pk.slot -ge 1 -and [int]$pk.slot -le $maxSlot) { [int]$pk.slot } else { [math]::Min($i, $maxSlot) }
    $folder = Join-Path $shorts "out\$day\$slug"
    $rec = @{ slug = $slug; slot = $slot; folder = $folder; made = $false; note = '' }
    $made += $rec
    if (Test-FilmComplete $folder) { $rec.made = $true; $rec.note = 'sudah ada'; Log "$slug already complete"; continue }
    if ($consecFail -ge 2) { $rec.note = 'dilewati (2 film gagal berturut-turut)'; continue }
    $heading = ("$($pk.heading)" -replace '"', "'")
    $moment = if ($pk.moment) { " Film ini tayang $($pk.moment)." } else { '' }
    $fp = @"
Tidak ada orang di PC dan tidak ada persetujuan sama sekali (aturan Azriel 19 Nov 2026): semua pilihan (naskah, hook, look, perbaikan) pakai rekomendasimu sendiri dan langsung lanjut sampai render. Jangan akhiri giliran dengan pertanyaan.
Baca ../.claude/skills/sekitar/SKILL.md dan ikuti (mode otomatis). Ide konten @intipbaliknya, slug: $slug. Blok ide lengkap (pertanyaan, kejutan, pembuka, gambar 3D, fakta yang sudah dicek beserta URL, dan hal yang belum pasti) ada di ide/$($pk.file) di bawah judul '### $heading'. Baca blok itu dan perlakukan isinya persis seperti blok yang ditempel; jangan riset ulang fakta yang sudah dicek.$moment
Output di out/$day/$slug/ (folder hari ini $day, jangan pakai tanggal lain).
Hanya satu session yang berjalan, jadi tidak perlu kunci render.
Kalau out/$day/$slug/ atau src/pieces/$slug sudah berisi hasil session sebelumnya yang terputus (kena limit), JANGAN mulai dari nol: baca yang ada (piece.tsx, script.json, sumber.md, review/), cari gate (fakta atau look) yang belum lulus atau belum dijalankan, lanjutkan dari situ, dan render ke _v2 kalau ada perubahan gambar.
Selesai berarti: mp4 ada di folder itu, tools/check.py lolos semua (kalau ada yang gagal, perbaiki sesuai rekomendasimu dan render ulang ke _v2), cover ada, post.json ada di folder film (format ../tools/autopost/post.example.json; 'video' = nama mp4 terbaru; caption Instagram, TikTok, YouTube sesuai ../.claude/skills/sekitar/UPLOAD.md), status slug di ide/log.md jadi dibuat. TERAKHIR, hanya kalau gate fakta DAN gate look lulus, check.py lolos semua pada mp4 final, dan upload_check lulus: tulis file out/$day/$slug/selesai.txt (isi: tanggal, nama mp4 final, skor gate). Kalau ada gate yang belum lulus atau kamu kehabisan batas, JANGAN buat selesai.txt; tulis alasannya di pesan akhir. Hanya ubah folder piece milikmu dan baris slug ini di log. Jangan menjalankan autopost. Tutup dengan pesan akhir singkat: hasil check.py dan hal yang disederhanakan.
"@
    $r = Invoke-Claude "film-$slug" $fp 160
    if (Test-FilmComplete $folder) { $rec.made = $true; $consecFail = 0 }
    else {
      $consecFail++
      $anyFail = $true
      $rec.note = if ($r.limit) { 'kena limit Claude' } else { "gagal (exit $($r.code))" }
      if ($r.limit) { Log 'limit persists; no more films this run'; break }
    }
  }
  foreach ($m in $made) { $summary.Add("$($m.slug): film $(if ($m.made) { 'OK' } else { 'GAGAL' })$(if ($m.note) { ' (' + $m.note + ')' })") }

  # ---- 3. Autopost (one film at a time, platforms retried separately) ----
  if (-not $NoPost) {
    $ap = Join-Path $root 'tools\autopost\autopost.py'
    $loginMissing = $false
    foreach ($m in $made) {
      if (-not $m.made) { continue }
      if ($loginMissing) { $summary.Add("$($m.slug): post ditunda (login habis)"); continue }
      $plat = @{ yt = 'YouTube'; tt = 'TikTok'; ig = 'Instagram' }
      $todo = @('yt', 'tt', 'ig') | Where-Object { -not (Test-Path (Join-Path $m.folder ".posted-$_")) }
      if (-not $todo) { $summary.Add("$($m.slug): sudah terjadwal semua"); continue }
      $postNote = $null
      for ($try = 1; $try -le 3 -and $todo; $try++) {
        Log "autopost $($m.slug) slot $($m.slot) date $postDate platforms $($todo -join ',') try $try"
        $text = (& python $ap post $m.folder -p ($todo -join ',') --mode $mode --slot $m.slot --date $postDate --submit 2>&1 | ForEach-Object { "$_" }) -join "`n"
        $code = $LASTEXITCODE
        Log "autopost exit $code`n$text"
        if ($code -eq 2 -and $text -match 'NOT_LOGGED_IN:\s*([a-z,]+)') {
          $loginMissing = $true
          Send-Notify 'Produksi: LOGIN HABIS' "Login $($Matches[1]) habis di Chrome autopost. Film dibuat tapi BELUM terjadwal. Login manual lalu jalankan skill autopost." 'high'
          $postNote = "post gagal (login $($Matches[1]) habis)"
          break
        }
        $json = [regex]::Matches($text, '(?s)\{\s*"(?:yt|tt|ig)".*?\}') | Select-Object -Last 1
        if (-not $json) {
          # No result block: the run may have crashed after submitting, so a retry could post twice. Do not retry.
          $postNote = 'post TIDAK PASTI (tidak ada hasil), cek manual'
          break
        }
        $res = $json.Value | ConvertFrom-Json
        foreach ($k in @($todo)) {
          if ($res.$k -eq 'ok') { New-Item -ItemType File -Force -Path (Join-Path $m.folder ".posted-$k") | Out-Null }
        }
        $todo = @(@('yt', 'tt', 'ig') | Where-Object { -not (Test-Path (Join-Path $m.folder ".posted-$_")) })
        if ($todo) { Start-Sleep -Seconds 60 }
      }
      if ($postNote) {
        $summary.Add("$($m.slug): $postNote"); $anyFail = $true
      } elseif ($todo) {
        $names = (@($todo) | ForEach-Object { $plat[$_] }) -join ','
        $summary.Add("$($m.slug): post gagal di $names"); $anyFail = $true
      } else {
        $summary.Add("$($m.slug): terjadwal $postDate slot $($m.slot) di YT, TikTok, IG")
      }
    }
    Stop-AutopostChrome
  }
} catch {
  if ("$_" -notmatch '^(disk full|pick failed)$') {
    Log "UNEXPECTED: $($_ | Out-String)"
    Send-Notify 'Produksi: ERROR skrip' "$_" 'high'
    $exit = 1
  }
} finally {
  # ---- 4. Cleanup + summary ----
  $clean = ''
  try { $clean = Invoke-Cleanup } catch { Log "cleanup error: $_" }
  $free = Get-FreeGB
  if ($summary.Count -gt 0) {
    $prio = if ($anyFail) { 'high' } else { 'default' }
    Send-Notify "Produksi $day" (($summary -join "`n") + "`nDisk bebas: $free GB`n$clean") $prio
  }
  if ($anyFail -and $exit -eq 0) { $exit = 1 }
  Remove-Item $lock -ErrorAction SilentlyContinue
  [void][Win]::SetThreadExecutionState([uint32]2147483648)  # ES_CONTINUOUS only: release
}

# ---- 5. Back to sleep (only when nobody is using the PC) ----
$idle = [Win]::IdleSeconds()
if (-not $NoSleep -and ($wokenByTask -or $SleepAlways) -and $idle -ge 600) {
  Log "sleeping (idle ${idle}s, wokenByTask=$wokenByTask, SleepAlways=$SleepAlways)"
  Start-Sleep -Seconds 60
  Add-Type -AssemblyName System.Windows.Forms
  [void][System.Windows.Forms.Application]::SetSuspendState('Suspend', $false, $false)
  Log 'resumed from sleep'
} else {
  Log "not sleeping (NoSleep=$NoSleep wokenByTask=$wokenByTask SleepAlways=$SleepAlways idle=${idle}s)"
}
exit $exit
