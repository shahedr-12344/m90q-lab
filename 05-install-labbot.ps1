<#
  05-install-labbot.ps1  -  Telegram control for every Hyper-V VM on this host.
  Run in an elevated Windows PowerShell from C:\Lab. Safe to re-run (updates code, keeps or replaces secrets).

  Before you start:
    - Create a NEW bot with @BotFather and copy its token
    - Get your Telegram numeric user ID from @userinfobot
    - Have an authenticator app ready (Microsoft/Google Authenticator, Aegis, 2FAS...)
#>
#Requires -RunAsAdministrator
$ErrorActionPreference = 'Stop'

$Root    = 'C:\ProgramData\labbot'
$AppDir  = Join-Path $Root 'app'
$Venv    = Join-Path $Root 'venv'
$BotUser = 'labbot'
$Task    = 'labbot'
$Src     = Join-Path $PSScriptRoot 'bot'

function Grant-UserRight([string]$Right, [string]$Sid) {
    $inf = Join-Path $env:TEMP "labbot-rights.inf"
    $db  = Join-Path $env:TEMP "labbot-rights.sdb"
    secedit /export /cfg $inf /areas USER_RIGHTS | Out-Null
    $lines = [System.Collections.Generic.List[string]](Get-Content $inf)
    $i = $lines.FindIndex([Predicate[string]]{ param($l) $l -match "^$Right\s*=" })
    if ($i -ge 0) {
        if ($lines[$i] -match [regex]::Escape("*$Sid")) { return }
        $lines[$i] = $lines[$i].TrimEnd() + ",*$Sid"
    } else {
        $p = $lines.IndexOf('[Privilege Rights]')
        $lines.Insert($p + 1, "$Right = *$Sid")
    }
    Set-Content -Path $inf -Value $lines -Encoding Unicode
    secedit /configure /db $db /cfg $inf /areas USER_RIGHTS | Out-Null
    Remove-Item $inf, $db -Force -ErrorAction SilentlyContinue
}
function Protect([string]$plain) {
    Add-Type -AssemblyName System.Security
    $b = [Text.Encoding]::UTF8.GetBytes($plain)
    [Convert]::ToBase64String([Security.Cryptography.ProtectedData]::Protect($b, $null, 'LocalMachine'))
}

# --- 1. Python (machine-wide) -------------------------------------------------------
Write-Host "== Python" -ForegroundColor Cyan
$py = Get-ChildItem "$env:ProgramFiles\Python3*\python.exe" -ErrorAction SilentlyContinue |
      Sort-Object FullName -Descending | Select-Object -First 1 -ExpandProperty FullName
if (-not $py) {
    winget install --id Python.Python.3.12 -e --scope machine --silent --accept-source-agreements --accept-package-agreements
    $py = "$env:ProgramFiles\Python312\python.exe"
}
if (-not (Test-Path $py)) { throw "Python not found at $py" }
Write-Host "   $py"

# --- 2. App files + venv ------------------------------------------------------------------
Write-Host "== Installing bot to $Root" -ForegroundColor Cyan
New-Item -ItemType Directory -Force -Path $AppDir | Out-Null
Copy-Item "$Src\labbot.py", "$Src\hv.ps1", "$Src\requirements.txt" -Destination $AppDir -Force
if (-not (Test-Path "$Venv\Scripts\python.exe")) { & $py -m venv $Venv }
& "$Venv\Scripts\python.exe" -m pip install --quiet --upgrade pip
& "$Venv\Scripts\python.exe" -m pip install --quiet -r "$AppDir\requirements.txt"

# --- 3. Secrets / config ----------------------------------------------------------------
$cfgPath = Join-Path $Root 'config.json'
$cfg = if (Test-Path $cfgPath) { Get-Content $cfgPath -Raw | ConvertFrom-Json } else { $null }
$redo = $true
if ($cfg) { $redo = (Read-Host "Existing config found. Replace token / owner / authenticator? (y/N)") -eq 'y' }

if ($redo) {
    Write-Host "== Bot settings" -ForegroundColor Cyan
    $tokSec = Read-Host "Bot token from @BotFather" -AsSecureString
    $token  = [Runtime.InteropServices.Marshal]::PtrToStringAuto([Runtime.InteropServices.Marshal]::SecureStringToBSTR($tokSec))
    if ($token -notmatch '^\d+:[\w-]{30,}$') { throw "That doesn't look like a bot token." }
    $owner = Read-Host "Your Telegram numeric user ID (from @userinfobot)"
    if ($owner -notmatch '^\d{5,15}$') { throw "User ID should be digits only." }

    Write-Host "== Authenticator setup" -ForegroundColor Cyan
    $secret = (& "$Venv\Scripts\python.exe" -c "import pyotp;print(pyotp.random_base32())").Trim()
    $uri = "otpauth://totp/labbot:$($env:COMPUTERNAME)?secret=$secret&issuer=labbot"
    & "$Venv\Scripts\python.exe" -c "import qrcode,sys;q=qrcode.QRCode(border=2);q.add_data(sys.argv[1]);q.print_ascii(invert=True)" $uri
    Write-Host "Scan the QR with your authenticator app (or enter this key manually: $secret)" -ForegroundColor Yellow
    $ok = $false
    for ($i = 0; $i -lt 3 -and -not $ok; $i++) {
        $code = Read-Host "Enter the 6-digit code it shows"
        $ok = ((& "$Venv\Scripts\python.exe" -c "import pyotp,sys;print(pyotp.TOTP(sys.argv[1]).verify(sys.argv[2],valid_window=1))" $secret $code).Trim() -eq 'True')
        if (-not $ok) { Write-Host "   Code didn't match, try again." -ForegroundColor Red }
    }
    if (-not $ok) { throw "Authenticator not confirmed - nothing saved." }

    $cfg = [ordered]@{
        token                    = Protect $token
        totp                     = Protect $secret
        owner_id                 = [int64]$owner
        default_clean_checkpoint = '01-clean'
        vms                      = @{ redlab = @{ clean = '01-clean'; switch = 'Default Switch' } }
        hidden_vms               = @()
    }
    $cfg | ConvertTo-Json -Depth 5 | Set-Content $cfgPath -Encoding UTF8
    Remove-Variable token, secret -ErrorAction SilentlyContinue
}

# --- 4. Low-privilege service account -------------------------------------------------
Write-Host "== Account '$BotUser' (Hyper-V Administrators only)" -ForegroundColor Cyan
Add-Type -AssemblyName System.Web
$pw = [System.Web.Security.Membership]::GeneratePassword(32, 6)
$pwSec = ConvertTo-SecureString $pw -AsPlainText -Force
if (Get-LocalUser -Name $BotUser -ErrorAction SilentlyContinue) {
    Set-LocalUser -Name $BotUser -Password $pwSec -PasswordNeverExpires $true
} else {
    New-LocalUser -Name $BotUser -Password $pwSec -PasswordNeverExpires -AccountNeverExpires `
                  -UserMayNotChangePassword -Description 'Telegram Hyper-V control bot' | Out-Null
}
Add-LocalGroupMember -Group 'Hyper-V Administrators' -Member $BotUser -ErrorAction SilentlyContinue
$sid = (Get-LocalUser -Name $BotUser).SID.Value
Grant-UserRight 'SeBatchLogonRight'                 $sid   # may run as a scheduled task
Grant-UserRight 'SeDenyInteractiveLogonRight'       $sid   # can't log in at the console
Grant-UserRight 'SeDenyRemoteInteractiveLogonRight' $sid   # can't log in over RDP
Grant-UserRight 'SeDenyNetworkLogonRight'           $sid   # can't log in over the network

# --- 5. Lock down the folder ----------------------------------------------------------
Write-Host "== Folder permissions" -ForegroundColor Cyan
icacls $Root /inheritance:r /grant:r 'SYSTEM:(OI)(CI)F' 'Administrators:(OI)(CI)F' "${BotUser}:(OI)(CI)RX" | Out-Null
$data = Join-Path $Root 'data'
New-Item -ItemType Directory -Force -Path $data | Out-Null
icacls $data /grant "${BotUser}:(OI)(CI)M" | Out-Null   # logs + state only

# --- 6. Scheduled task: start at boot, restart on failure -----------------------------
Write-Host "== Scheduled task '$Task'" -ForegroundColor Cyan
Unregister-ScheduledTask -TaskName $Task -Confirm:$false -ErrorAction SilentlyContinue
$action   = New-ScheduledTaskAction -Execute "$Venv\Scripts\pythonw.exe" -Argument "`"$AppDir\labbot.py`"" -WorkingDirectory $AppDir
$trigger  = New-ScheduledTaskTrigger -AtStartup
$trigger.Delay = 'PT30S'
$settings = New-ScheduledTaskSettingsSet -AllowStartIfOnBatteries -DontStopIfGoingOnBatteries `
            -ExecutionTimeLimit ([TimeSpan]::Zero) -RestartCount 999 -RestartInterval (New-TimeSpan -Minutes 1) `
            -StartWhenAvailable -MultipleInstances IgnoreNew
Register-ScheduledTask -TaskName $Task -Action $action -Trigger $trigger -Settings $settings `
    -User "$env:COMPUTERNAME\$BotUser" -Password $pw -RunLevel Limited | Out-Null
Remove-Variable pw, pwSec -ErrorAction SilentlyContinue
Start-ScheduledTask -TaskName $Task

Start-Sleep 8
Write-Host @"

Done. You should get "labbot online" in Telegram within a few seconds.
Send /vms to your bot.

Logs:      $Root\data\labbot.log
Config:    $Root\config.json   (per-VM clean checkpoint, switch, hidden VMs)
Restart:   Stop-ScheduledTask $Task; Start-ScheduledTask $Task
Update:    cd C:\Lab; git pull; .\05-install-labbot.ps1   (answer N to keep secrets)
Remove:    Unregister-ScheduledTask $Task; Remove-LocalUser $BotUser; Remove-Item $Root -Recurse
"@ -ForegroundColor Green
