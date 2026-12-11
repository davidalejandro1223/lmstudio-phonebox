# Stops and removes the collector's scheduled task. Add -Purge to also delete the config (which holds the webhook
# key) and the daily counters. A task installed with -AtStartup needs PowerShell run as administrator to remove.
[CmdletBinding()]
param([switch]$Purge)
$ErrorActionPreference = "Stop"
$TaskName = "lmstudio-phonebox"

if (Get-ScheduledTask -TaskName $TaskName -ErrorAction SilentlyContinue) {
    Stop-ScheduledTask -TaskName $TaskName -ErrorAction SilentlyContinue
    Unregister-ScheduledTask -TaskName $TaskName -Confirm:$false
}
# the task stops pythonw; make sure no collector is left running
Get-CimInstance Win32_Process -Filter "Name like 'python%'" |
    Where-Object { $_.CommandLine -like "*lmstudio_phonebox.py*" } |
    ForEach-Object { Stop-Process -Id $_.ProcessId -Force -ErrorAction SilentlyContinue }

Remove-Item -Recurse -Force (Join-Path $env:LOCALAPPDATA "lmstudio-phonebox") -ErrorAction SilentlyContinue
if ($Purge) {
    Remove-Item -Recurse -Force (Join-Path $HOME ".config\lmstudio-phonebox") -ErrorAction SilentlyContinue
    Remove-Item -Recurse -Force (Join-Path $HOME ".cache\lmstudio-phonebox") -ErrorAction SilentlyContinue
}
Write-Host "Removed the LM Studio -> PhoneBox collector."
