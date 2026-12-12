<#
  02-remote-access.ps1  -  Sunshine reachable ONLY over Tailscale (nothing open on LAN/internet)
  Run elevated, after 01-harden-host.ps1 and a reboot.
#>
#Requires -RunAsAdministrator
$ErrorActionPreference = 'Stop'

Write-Host "== Installing Tailscale and Sunshine with winget" -ForegroundColor Cyan
winget install --id Tailscale.Tailscale -e --accept-source-agreements --accept-package-agreements
winget install --id LizardByte.Sunshine -e --accept-source-agreements --accept-package-agreements

Write-Host "`n>> Sign in to Tailscale now (tray icon), then press Enter." -ForegroundColor Yellow
Read-Host | Out-Null

Write-Host "== Allowing Sunshine ports only from tailnet addresses (100.64.0.0/10)" -ForegroundColor Cyan
$ts = '100.64.0.0/10'
Get-NetFirewallRule -DisplayName 'LAB Sunshine*' -ErrorAction SilentlyContinue | Remove-NetFirewallRule
New-NetFirewallRule -DisplayName 'LAB Sunshine TCP (Tailscale only)' -Direction Inbound -Action Allow `
    -Protocol TCP -LocalPort 47984,47989,48010 -RemoteAddress $ts -Profile Any | Out-Null
New-NetFirewallRule -DisplayName 'LAB Sunshine UDP (Tailscale only)' -Direction Inbound -Action Allow `
    -Protocol UDP -LocalPort 47998,47999,48000,48002,48010 -RemoteAddress $ts -Profile Any | Out-Null

# Only now remove Sunshine's own (LAN-wide) rules, so a failure above never locks you out
Write-Host "== Removing Sunshine installer's LAN-wide allow rules" -ForegroundColor Cyan
Get-NetFirewallRule | Where-Object { $_.DisplayName -match 'Sunshine' -and $_.DisplayName -notlike 'LAB*' -and $_.Direction -eq 'Inbound' } |
    Remove-NetFirewallRule
# 47990 (Sunshine web admin) gets NO rule - it stays localhost-only.

Write-Host "== Locking down Sunshine config" -ForegroundColor Cyan
$conf = "$env:ProgramFiles\Sunshine\config\sunshine.conf"
$want = @{
    'origin_web_ui_allowed' = 'pc'        # admin UI from this PC only
    'upnp'                  = 'disabled'  # never ask the router to open ports
    'address_family'        = 'ipv4'
}
$lines = if (Test-Path $conf) { Get-Content $conf } else { @() }
foreach ($k in $want.Keys) {
    $lines = @($lines | Where-Object { $_ -notmatch "^\s*$k\s*=" }) + "$k = $($want[$k])"
}
$lines | Set-Content $conf -Encoding ascii
Restart-Service SunshineService -ErrorAction SilentlyContinue

Write-Host "`nThis machine's Tailscale IP:" -ForegroundColor Green
& "$env:ProgramFiles\Tailscale\tailscale.exe" ip -4
Write-Host @"

Next:
 1. On THIS PC open https://localhost:47990 and set the Sunshine admin username/password.
 2. On the MSI Claw: install Tailscale + Moonlight, sign in to the same tailnet,
    add host by the Tailscale IP above, enter the PIN in the Sunshine web UI here.
 3. Apply tailscale-acl.hujson in the Tailscale admin console.
 4. In the Tailscale admin console, disable key expiry ONLY if you accept that risk.
"@
