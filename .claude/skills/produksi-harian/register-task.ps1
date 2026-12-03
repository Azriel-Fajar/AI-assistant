# Registers the Task Scheduler task "Produksi Harian Liburan" that wakes the PC every day and runs run-unattended.ps1.
# Registered DISABLED by default so it cannot fire while Azriel is still at the PC making films by hand.
#   .\register-task.ps1                  register (disabled), daily 17:00, 3 films
#   .\register-task.ps1 -Enable          turn it on (do this before leaving)
#   .\register-task.ps1 -Disable         turn it off (when back home)
#   .\register-task.ps1 -Remove          delete it
#   .\register-task.ps1 -At 16:30 -Films 3   change time or film count (re-registers)
# Keep this file ASCII only (Windows PowerShell 5.1).
param([switch]$Enable, [switch]$Disable, [switch]$Remove, [string]$At = '17:00', [int]$Films = 0, [switch]$SleepAlways)
# $Films = 0 (default): the task passes no -Films, so run-unattended.ps1 reads shorts\.films-per-day (3 or 5; toggle by editing that file).

$name = 'Produksi Harian Liburan'
$script = Join-Path $PSScriptRoot 'run-unattended.ps1'
$existing = Get-ScheduledTask -TaskName $name -ErrorAction SilentlyContinue

# Changing or deleting a Running task kills it; refuse.
if ($existing -and $existing.State -eq 'Running') { throw "Task '$name' is Running right now. Wait until it finishes." }

if ($Remove) {
  if ($existing) { Unregister-ScheduledTask -TaskName $name -Confirm:$false; 'removed' } else { 'not registered' }
  return
}
if (($Enable -or $Disable) -and -not $PSBoundParameters.ContainsKey('At') -and -not $PSBoundParameters.ContainsKey('Films')) {
  if (-not $existing) { throw "Task '$name' is not registered yet. Run without switches first." }
  if ($Enable) { Enable-ScheduledTask -TaskName $name | Out-Null } else { Disable-ScheduledTask -TaskName $name | Out-Null }
} else {
  $action = New-ScheduledTaskAction -Execute 'powershell.exe' `
    -Argument "-NoProfile -ExecutionPolicy Bypass -WindowStyle Hidden -File `"$script`"$(if ($Films -gt 0) { " -Films $Films" })$(if ($SleepAlways) { ' -SleepAlways' })"
  $trigger = New-ScheduledTaskTrigger -Daily -At $At
  $settings = New-ScheduledTaskSettingsSet -WakeToRun -StartWhenAvailable -AllowStartIfOnBatteries -DontStopIfGoingOnBatteries `
    -RunOnlyIfNetworkAvailable -ExecutionTimeLimit (New-TimeSpan -Hours 6) -MultipleInstances IgnoreNew
  $principal = New-ScheduledTaskPrincipal -UserId "$env:USERDOMAIN\$env:USERNAME" -LogonType Interactive -RunLevel Limited
  Register-ScheduledTask -TaskName $name -Action $action -Trigger $trigger -Settings $settings -Principal $principal `
    -Description 'Semester-break unattended production: research, films, autopost, cleanup, sleep.' -Force | Out-Null
  # StopExisting is not in the cmdlet's enum, so patch the XML: the script puts the PC to sleep inside its own process,
  # so at the next trigger that old (sleeping) instance must be replaced, not block the new run.
  $xml = (Export-ScheduledTask -TaskName $name) -replace '<MultipleInstancesPolicy>IgnoreNew</MultipleInstancesPolicy>', '<MultipleInstancesPolicy>StopExisting</MultipleInstancesPolicy>'
  Register-ScheduledTask -TaskName $name -Xml $xml -Force | Out-Null
  if ($Enable) { Enable-ScheduledTask -TaskName $name | Out-Null } else { Disable-ScheduledTask -TaskName $name | Out-Null }
}
$t = Get-ScheduledTask -TaskName $name
$info = Get-ScheduledTaskInfo -TaskName $name
"{0}: state={1} wake={2} nextRun={3}" -f $name, $t.State, $t.Settings.WakeToRun, $info.NextRunTime
