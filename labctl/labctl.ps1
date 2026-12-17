<#
  labctl.ps1 - admin command line for the vault system (run in an elevated PowerShell).

    .\labctl.ps1 templates                              list templates / golden images
    .\labctl.ps1 vaults                                 list vault-managed VMs
    .\labctl.ps1 seal    -VM redlab -Template kali      make/refresh a golden image from a shut-down VM
    .\labctl.ps1 create  -Name redlab -Template kali    new VM in a fresh encrypted vault
    .\labctl.ps1 create  -Name burner -Template kali -Ephemeral   key lives only in RAM (worker) - gone at reboot
    .\labctl.ps1 rebuild -Name redlab                   crypto-wipe + recreate from the verified template
    .\labctl.ps1 wipe    -Name redlab                   crypto-wipe, nothing left
    .\labctl.ps1 wipe-legacy -Name oldvm                remove a NON-vault VM: unregister + overwrite + delete its files

  Ephemeral VMs should be created through the bot/worker (the key must live in the worker's memory).
  From this CLI, -Ephemeral works but the key dies with this PowerShell window.
#>
#Requires -RunAsAdministrator
param(
    [Parameter(Mandatory, Position = 0)]
    [ValidateSet('templates', 'vaults', 'seal', 'create', 'rebuild', 'wipe', 'wipe-legacy')]
    [string]$Command,
    [string]$Name,
    [string]$VM,
    [string]$Template,
    [switch]$Ephemeral,
    [switch]$Force
)
$ErrorActionPreference = 'Stop'
$mod = 'C:\ProgramData\labctl\app\LabCtl.psm1'
if (-not (Test-Path $mod)) { $mod = Join-Path $PSScriptRoot 'LabCtl.psm1' }
Import-Module $mod -Force

function Confirm-Danger([string]$What) {
    if ($Force) { return }
    $a = Read-Host "$What`nType the VM name to confirm"
    if ($a -ne $Name) { throw "Cancelled." }
}

switch ($Command) {
    'templates' { Get-LabTemplates | Format-Table -AutoSize }
    'vaults'    { Get-LabVaults | Format-Table -AutoSize }
    'seal'      { Save-LabTemplate -VMName $VM -Template $Template }
    'create'    { New-LabVM -Name $Name -Template $Template -Ephemeral:$Ephemeral }
    'rebuild'   { Confirm-Danger "Crypto-wipe '$Name' and rebuild it from its template."; Reset-LabVM -Name $Name }
    'wipe'      { Confirm-Danger "Crypto-wipe '$Name'. This cannot be undone."; Remove-LabVM -Name $Name }
    'wipe-legacy' {
        Assert-Name $Name 'VM name'
        if ((Get-LabState).Contains($Name)) { throw "'$Name' is vault-managed - use 'wipe'." }
        $v = Get-VM -Name $Name -ErrorAction SilentlyContinue
        if (-not $v) { throw "No VM '$Name'" }
        Confirm-Danger "Remove legacy VM '$Name' and overwrite+delete its files under $($v.Path)."
        $vhds  = @(Get-VMHardDiskDrive -VM $v | ForEach-Object Path)
        $snaps = @(Get-VMSnapshot -VM $v | ForEach-Object { Get-VMHardDiskDrive -VMSnapshot $_ | ForEach-Object Path })
        $files = @($vhds + $snaps | Where-Object { $_ } | Sort-Object -Unique)
        $dirs  = @(@($v.Path) + @($vhds | ForEach-Object { Split-Path $_ }) + @($v.SnapshotFileLocation, $v.SmartPagingFilePath) |
                   Where-Object { $_ } | ForEach-Object { [IO.Path]::GetFullPath($_).TrimEnd('\') } | Sort-Object -Unique)
        $others = @(Get-VM | Where-Object Name -ne $v.Name | ForEach-Object {
                        $_.Path; Get-VMHardDiskDrive -VM $_ | ForEach-Object Path } | Where-Object { $_ })
        Get-VMNetworkAdapter -VM $v | Disconnect-VMNetworkAdapter
        if ($v.State -ne 'Off') { Stop-VM -VM $v -TurnOff -Force }
        Remove-VM -VM $v -Force
        $shared = { param($d) $d.Length -le 3 -or @($others | Where-Object { $_.StartsWith($d + '\', 'OrdinalIgnoreCase') -or $_ -eq $d }).Count -gt 0 -or $d -match '\\ProgramData\\Microsoft\\Windows\\Hyper-V' -or $d -match '\\Users\\Public\\' }
        foreach ($d in $dirs) {
            if (& $shared $d) { Write-Warning "Shared folder $d - only this VM's own disk files there will be wiped"; continue }
            if (Test-Path $d) { Remove-LabPathSecure -Path $d }
        }
        foreach ($f in $files) { if (Test-Path $f) { Remove-LabPathSecure -Path $f } }   # disks that lived in shared folders
        "Legacy VM '$Name' removed and its files overwritten. For SSD-level certainty rely on host disk encryption; optionally run: cipher /w:C:\"
    }
}
