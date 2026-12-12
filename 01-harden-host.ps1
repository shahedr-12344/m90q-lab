<#
  01-harden-host.ps1  -  M90q red-team lab: host lockdown
  Run in an elevated PowerShell:  Set-ExecutionPolicy -Scope Process Bypass; .\01-harden-host.ps1
  Safe to re-run. Reboot when it finishes.
#>
#Requires -RunAsAdministrator
$ErrorActionPreference = 'Stop'

Write-Host "== Checking Windows edition (Hyper-V / WSL2 need Pro or better)" -ForegroundColor Cyan
$ed = (Get-CimInstance Win32_OperatingSystem).Caption
Write-Host "   $ed"
if ($ed -match 'Home') { Write-Warning "Windows Home: Docker Desktop (WSL2) works, but Hyper-V/Windows Sandbox will not." }

Write-Host "== Firewall: block ALL inbound on every profile, allow outbound" -ForegroundColor Cyan
Set-NetFirewallProfile -Profile Domain,Private,Public `
    -Enabled True -DefaultInboundAction Block -DefaultOutboundAction Allow `
    -AllowInboundRules True -NotifyOnListen True -LogBlocked True `
    -LogFileName '%SystemRoot%\System32\LogFiles\Firewall\pfirewall.log' -LogMaxSizeKilobytes 16384

# Treat the LAN as Public so Windows never relaxes rules for "home" networks
Get-NetConnectionProfile | Where-Object { $_.InterfaceAlias -notlike '*Tailscale*' } |
    Set-NetConnectionProfile -NetworkCategory Public

# Disable the built-in inbound allow rules for services we never want reachable
$groups = 'File and Printer Sharing','Network Discovery','Remote Desktop','Remote Assistance',
          'Windows Remote Management','Remote Event Log Management','Remote Service Management',
          'Remote Scheduled Tasks Management','Windows Management Instrumentation (WMI)',
          'Cast to Device functionality','DIAL protocol server','Wireless Display',
          'Proximity Sharing','Media Center Extenders','mDNS'
foreach ($g in $groups) {
    Get-NetFirewallRule -DisplayGroup $g -Direction Inbound -ErrorAction SilentlyContinue |
        Disable-NetFirewallRule -ErrorAction SilentlyContinue
}

Write-Host "== Turning off remote-access services" -ForegroundColor Cyan
# RDP off (you use Sunshine/Moonlight instead)
Set-ItemProperty 'HKLM:\System\CurrentControlSet\Control\Terminal Server' -Name fDenyTSConnections -Value 1
# Remote Assistance off
Set-ItemProperty 'HKLM:\System\CurrentControlSet\Control\Remote Assistance' -Name fAllowToGetHelp -Value 0
# WinRM off
Stop-Service WinRM -ErrorAction SilentlyContinue; Set-Service WinRM -StartupType Disabled
# Remote Registry off
Stop-Service RemoteRegistry -ErrorAction SilentlyContinue; Set-Service RemoteRegistry -StartupType Disabled
# SMB: no SMBv1, and stop this box acting as a file server
Disable-WindowsOptionalFeature -Online -FeatureName SMB1Protocol -NoRestart -ErrorAction SilentlyContinue | Out-Null
Set-SmbServerConfiguration -EnableSMB1Protocol $false -Force
Stop-Service LanmanServer -Force -ErrorAction SilentlyContinue; Set-Service LanmanServer -StartupType Disabled
# LLMNR / NetBIOS off (classic Responder bait)
New-Item 'HKLM:\SOFTWARE\Policies\Microsoft\Windows NT\DNSClient' -Force | Out-Null
Set-ItemProperty 'HKLM:\SOFTWARE\Policies\Microsoft\Windows NT\DNSClient' -Name EnableMulticast -Value 0
Get-CimInstance Win32_NetworkAdapterConfiguration -Filter 'IPEnabled=true' |
    ForEach-Object { $_ | Invoke-CimMethod -MethodName SetTcpipNetbios -Arguments @{TcpipNetbiosOptions = 2} | Out-Null }

Write-Host "== Defender: keep it ON, turn up protections" -ForegroundColor Cyan
Set-MpPreference -DisableRealtimeMonitoring $false -PUAProtection Enabled -MAPSReporting Advanced `
    -SubmitSamplesConsent SendSafeSamples -EnableNetworkProtection Enabled
# Controlled Folder Access protects Documents/Desktop etc. from ransomware-style writes
Set-MpPreference -EnableControlledFolderAccess Enabled

Write-Host "== Enabling WSL2 + Virtual Machine Platform (+ Hyper-V and Sandbox on Pro)" -ForegroundColor Cyan
Enable-WindowsOptionalFeature -Online -FeatureName Microsoft-Windows-Subsystem-Linux -All -NoRestart | Out-Null
Enable-WindowsOptionalFeature -Online -FeatureName VirtualMachinePlatform -All -NoRestart | Out-Null
if ($ed -notmatch 'Home') {
    Enable-WindowsOptionalFeature -Online -FeatureName Microsoft-Hyper-V-All -All -NoRestart -ErrorAction SilentlyContinue | Out-Null
    Enable-WindowsOptionalFeature -Online -FeatureName Containers-DisposableClientVM -All -NoRestart -ErrorAction SilentlyContinue | Out-Null
}

Write-Host "== WSL2 resource cap (leave RAM for Windows + Sunshine encoding)" -ForegroundColor Cyan
@"
[wsl2]
memory=9GB
processors=4
swap=4GB
localhostForwarding=true
"@ | Set-Content -Path "$env:USERPROFILE\.wslconfig" -Encoding ascii

Write-Host "== BitLocker status (turn it on if it is off)" -ForegroundColor Cyan
Get-BitLockerVolume -MountPoint C: | Select-Object MountPoint, VolumeStatus, ProtectionStatus | Format-Table

Write-Host "`nDone. Reboot, then run 02-remote-access.ps1." -ForegroundColor Green
