<#
  06-install-vault.ps1 - encrypted, crypto-erasable VM storage + the privileged worker the bot talks to.
  Run in an elevated Windows PowerShell from C:\Lab. Safe to re-run (updates code, keeps keys/state/config).

  Installs:
    - VeraCrypt (per-VM AES-256 vaults)
    - C:\ProgramData\labctl   engine + worker (SYSTEM), keys (SYSTEM-only), state, logs, job queue
    - C:\LabVaults            encrypted VM containers
    - C:\LabGolden            SHA-256-verified golden template images
    - Scheduled task 'labworker' (SYSTEM, at boot, auto-restart)
#>
#Requires -RunAsAdministrator
$ErrorActionPreference = 'Stop'

$Root   = 'C:\ProgramData\labctl'
$App    = Join-Path $Root 'app'
$Vaults = 'C:\LabVaults'
$Golden = 'C:\LabGolden'
$BotUser = 'labbot'

Write-Host "== VeraCrypt" -ForegroundColor Cyan
$vc = Join-Path $env:ProgramFiles 'VeraCrypt\VeraCrypt.exe'
if (-not (Test-Path $vc)) {
    winget install --id IDRIX.VeraCrypt -e --silent --accept-source-agreements --accept-package-agreements
}
if (-not (Test-Path $vc)) { throw "VeraCrypt didn't install - install it from veracrypt.io and rerun." }
Write-Host "   $((Get-Item $vc).VersionInfo.ProductVersion)"

Write-Host "== Folders" -ForegroundColor Cyan
$dirs = 'app', 'keys', 'state', 'logs', 'queue\in', 'queue\out', 'queue\events' | ForEach-Object { Join-Path $Root $_ }
New-Item -ItemType Directory -Force -Path ($dirs + $Vaults + $Golden) | Out-Null
Copy-Item (Join-Path $PSScriptRoot 'labctl\*') $App -Force

$cfgFile = Join-Path $Root 'config.json'
if (-not (Test-Path $cfgFile)) {
    [ordered]@{
        vaultDir  = $Vaults
        goldenDir = $Golden
        letters   = @('V','W','X','Y','Z','U','T','S','R','Q','P','O','N')
        templates = [ordered]@{}
    } | ConvertTo-Json -Depth 5 | Set-Content $cfgFile -Encoding UTF8
}

Write-Host "== Permissions" -ForegroundColor Cyan
function Set-Acl2([string]$Path, [string[]]$Grants) {
    icacls $Path /inheritance:r /grant:r @Grants | Out-Null
    if ($LASTEXITCODE -ne 0) { throw "icacls failed on $Path" }
}
$botExists = [bool](Get-LocalUser -Name $BotUser -ErrorAction SilentlyContinue)
Set-Acl2 $Root    @('SYSTEM:(OI)(CI)F', 'Administrators:(OI)(CI)F')
Set-Acl2 (Join-Path $Root 'keys') @('SYSTEM:(OI)(CI)F')                       # not even admins by default
Set-Acl2 $Vaults  @('SYSTEM:(OI)(CI)F', 'Administrators:(OI)(CI)F')
Set-Acl2 $Golden  @('SYSTEM:(OI)(CI)F', 'Administrators:(OI)(CI)F')
if ($botExists) {
    # bot: may drop jobs, read results/state, collect events. Nothing else.
    icacls $Root                          /grant "${BotUser}:(RX)" | Out-Null              # traverse only (this folder)
    icacls (Join-Path $Root 'queue')      /grant "${BotUser}:(RX)" | Out-Null
    icacls (Join-Path $Root 'queue\in')   /grant "${BotUser}:(OI)(CI)M" | Out-Null
    icacls (Join-Path $Root 'queue\out')  /grant "${BotUser}:(OI)(CI)RX" | Out-Null
    icacls (Join-Path $Root 'queue\events') /grant "${BotUser}:(OI)(CI)M" | Out-Null
    icacls (Join-Path $Root 'state')      /grant "${BotUser}:(OI)(CI)RX" | Out-Null
} else {
    Write-Warning "No '$BotUser' account yet - run 05-install-labbot.ps1, then rerun this script to wire the bot in."
}

Write-Host "== Scheduled task 'labworker' (SYSTEM)" -ForegroundColor Cyan
Unregister-ScheduledTask -TaskName 'labworker' -Confirm:$false -ErrorAction SilentlyContinue
$act = New-ScheduledTaskAction -Execute 'powershell.exe' `
       -Argument "-NoProfile -NonInteractive -ExecutionPolicy Bypass -WindowStyle Hidden -File `"$App\labworker.ps1`""
$trg = New-ScheduledTaskTrigger -AtStartup
$set = New-ScheduledTaskSettingsSet -AllowStartIfOnBatteries -DontStopIfGoingOnBatteries -StartWhenAvailable `
       -ExecutionTimeLimit ([TimeSpan]::Zero) -RestartCount 999 -RestartInterval (New-TimeSpan -Minutes 1) -MultipleInstances IgnoreNew
$pri = New-ScheduledTaskPrincipal -UserId 'SYSTEM' -LogonType ServiceAccount -RunLevel Highest
Register-ScheduledTask -TaskName 'labworker' -Action $act -Trigger $trg -Settings $set -Principal $pri | Out-Null
Start-ScheduledTask -TaskName 'labworker'

Write-Host @"

Done.
  Engine & worker : $App
  Vaults          : $Vaults      (each VM = its own AES-256 container + own key)
  Golden images   : $Golden
  Logs            : $Root\logs\labctl.log
  Admin CLI       : $App\labctl.ps1   (or C:\Lab\labctl\labctl.ps1)

Next: .\07-migrate-to-vault.ps1  moves redlab into a vault and crypto-erase-ready setup.
"@ -ForegroundColor Green
