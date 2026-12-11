# Installs the LM Studio -> PhoneBox collector on Windows as a scheduled task that starts by itself and
# restarts if it stops.
#
#   .\install.ps1                 # runs when you log in (no administrator rights needed)
#   .\install.ps1 -AtStartup      # runs at boot, even with nobody logged in (run PowerShell as administrator)
#   .\install.ps1 -PhoneBoxUrl https://192.168.1.10:8766 -CertSha256 <fingerprint>   # asks only for the key
#   .\install.ps1 -PhoneBoxUrl http://127.0.0.1:8765  # PhoneBox on this same computer: no key or certificate
#
# If scripts are blocked:  powershell -ExecutionPolicy Bypass -File .\install.ps1
[CmdletBinding()]
param(
    [string]$PhoneBoxUrl = "",
    [string]$CertSha256 = "",
    [switch]$AtStartup
)
$ErrorActionPreference = "Stop"

$TaskName = "lmstudio-phonebox"
$Here = Split-Path -Parent $MyInvocation.MyCommand.Path
$AppDir = Join-Path $env:LOCALAPPDATA "lmstudio-phonebox"
$CfgDir = Join-Path $HOME ".config\lmstudio-phonebox"
$Cfg = Join-Path $CfgDir "config.json"
$LogFile = Join-Path $AppDir "lmstudio-phonebox.log"
$Script = Join-Path $AppDir "lmstudio_phonebox.py"

function Find-Python {
    # the py launcher first (python.org installs), then python on PATH; the Microsoft Store stub is skipped
    foreach ($c in @(@("py", "-3"), @("python"))) {
        $exe = Get-Command $c[0] -ErrorAction SilentlyContinue
        if (-not $exe) { continue }
        try {
            $args2 = @($c | Select-Object -Skip 1) + @("-c", "import sys; print(sys.executable if sys.version_info >= (3, 9) else '')")
            $out = & $exe.Source @args2 2>$null
            if ($LASTEXITCODE -eq 0 -and $out -and (Test-Path $out.Trim())) { return $out.Trim() }
        } catch { }
    }
    return $null
}

$Python = Find-Python
if (-not $Python) { throw "Python 3.9 or newer not found. Install it from https://www.python.org/downloads/ (tick 'Add python.exe to PATH')." }
# pythonw runs without a console window
$PythonW = Join-Path (Split-Path -Parent $Python) "pythonw.exe"
if (-not (Test-Path $PythonW)) { $PythonW = $Python }
Write-Host "Python: $Python"

$Lms = Join-Path $HOME ".lmstudio\bin\lms.exe"
if (-not (Test-Path $Lms) -and -not (Get-Command lms -ErrorAction SilentlyContinue)) {
    Write-Warning "lms not found: open LM Studio once, or set lms_path in $Cfg"
}

New-Item -ItemType Directory -Force -Path $AppDir, $CfgDir | Out-Null
Copy-Item -Force (Join-Path $Here "lmstudio_phonebox.py") $Script

if (-not (Test-Path $Cfg)) {
    if (-not $PhoneBoxUrl) { $PhoneBoxUrl = Read-Host "PhoneBox address (e.g. https://192.168.1.10:8766)" }
    $PhoneBoxUrl = $PhoneBoxUrl.TrimEnd("/")
    $key = ""; $fp = ""
    if ($PhoneBoxUrl -like "https://*") {
        $sec = Read-Host "PhoneBox webhook key (Settings > General > Wi-Fi & Tailscale)" -AsSecureString
        $key = [Runtime.InteropServices.Marshal]::PtrToStringBSTR([Runtime.InteropServices.Marshal]::SecureStringToBSTR($sec))
        $fp = (& $Python $Script --fingerprint $PhoneBoxUrl).Trim()
        if ($LASTEXITCODE -ne 0 -or -not $fp) { throw "Could not reach $PhoneBoxUrl" }
        Write-Host "PhoneBox certificate SHA-256: $fp"
        Write-Host "  (check it on the PhoneBox PC: echo | openssl s_client -connect 127.0.0.1:8766 2>/dev/null | openssl x509 -noout -fingerprint -sha256)"
        $want = ($CertSha256.ToLower() -replace "[^0-9a-f]", "")
        if ($want) {
            if ($want -ne $fp) { throw "Certificate does not match -CertSha256. Stopped." }
        } else {
            $yn = Read-Host "Pin this certificate? [y/N]"
            if ($yn -notmatch "^[Yy]") { throw "Stopped, nothing pinned." }
        }
    } elseif ($PhoneBoxUrl -notmatch "^http://(127\.0\.0\.1|localhost):") {
        throw "Use https://<PhoneBox PC>:8766 (or http://127.0.0.1:8765 when PhoneBox runs on this computer)."
    }
    $json = [ordered]@{ phonebox_url = $PhoneBoxUrl; webhook_key = $key; cert_sha256 = $fp; push_key = "lmstudio"; notify_model_changes = $true } |
        ConvertTo-Json
    # UTF-8 without a BOM (Python's json does not accept one)
    [IO.File]::WriteAllText($Cfg, $json, (New-Object Text.UTF8Encoding $false))
    # only you (and SYSTEM / administrators) may read the file: it holds the webhook key
    & icacls $Cfg /inheritance:r /grant:r "$($env:USERNAME):F" "*S-1-5-18:F" "*S-1-5-32-544:F" | Out-Null
    Write-Host "Config written to $Cfg"
} else {
    Write-Host "Keeping existing config $Cfg"
}

$action = New-ScheduledTaskAction -Execute $PythonW `
    -Argument "`"$Script`" --config `"$Cfg`" --log-file `"$LogFile`"" -WorkingDirectory $AppDir
$settings = New-ScheduledTaskSettingsSet -AllowStartIfOnBatteries -DontStopIfGoingOnBatteries -StartWhenAvailable `
    -ExecutionTimeLimit ([TimeSpan]::Zero) -RestartCount 999 -RestartInterval (New-TimeSpan -Minutes 1) `
    -MultipleInstances IgnoreNew
$user = "$env:USERDOMAIN\$env:USERNAME"
if ($AtStartup) {
    $isAdmin = ([Security.Principal.WindowsPrincipal][Security.Principal.WindowsIdentity]::GetCurrent()).IsInRole(
        [Security.Principal.WindowsBuiltInRole]::Administrator)
    if (-not $isAdmin) { throw "-AtStartup needs PowerShell run as administrator." }
    $trigger = New-ScheduledTaskTrigger -AtStartup
    # S4U: runs as you without storing your password (no access to network shares, which it does not need)
    $principal = New-ScheduledTaskPrincipal -UserId $user -LogonType S4U -RunLevel Limited
} else {
    $trigger = New-ScheduledTaskTrigger -AtLogOn -User $user
    $principal = New-ScheduledTaskPrincipal -UserId $user -LogonType Interactive -RunLevel Limited
}

if (Get-ScheduledTask -TaskName $TaskName -ErrorAction SilentlyContinue) {
    Stop-ScheduledTask -TaskName $TaskName -ErrorAction SilentlyContinue
    Unregister-ScheduledTask -TaskName $TaskName -Confirm:$false
}
Register-ScheduledTask -TaskName $TaskName -Action $action -Trigger $trigger -Settings $settings -Principal $principal `
    -Description "Pushes LM Studio stats to a PhoneBox panel" | Out-Null
Start-ScheduledTask -TaskName $TaskName

Write-Host "Installed and started (scheduled task '$TaskName'). Log: $LogFile"
Write-Host "Test a single push:  & `"$Python`" `"$Script`" --config `"$Cfg`" --once"
