<#
  07-migrate-to-vault.ps1 - move an existing VM (default: redlab) onto the encrypted-vault system.

  1. Reverts it to its clean checkpoint (01-clean) and powers it off
  2. Seals that state as a SHA-256-verified golden template (default name: kali)
  3. Renames the old VM to <name>-legacy
  4. Creates a NEW <name> from the template inside a fresh AES-256 vault with its own key
  5. Removes the legacy VM and overwrites + deletes its old unencrypted files
  6. Optionally wipes free space on C: (cipher /w) so old deleted blocks are overwritten too

  Run elevated, after 06-install-vault.ps1.   Example:  .\07-migrate-to-vault.ps1 -WipeFreeSpace
#>
#Requires -RunAsAdministrator
param(
    [string]$Name = 'redlab',
    [string]$Template = 'kali',
    [string]$CleanCheckpoint = '01-clean',
    [switch]$WipeFreeSpace
)
$ErrorActionPreference = 'Stop'
$mod = 'C:\ProgramData\labctl\app\LabCtl.psm1'
if (-not (Test-Path $mod)) { throw "Run 06-install-vault.ps1 first." }
Import-Module $mod -Force

$vm = Get-VM -Name $Name -ErrorAction SilentlyContinue
if (-not $vm) { throw "No VM '$Name'." }
if ((Get-LabState).Contains($Name)) { throw "'$Name' is already vault-managed." }

Write-Host @"
This will:
  - revert '$Name' to '$CleanCheckpoint' and seal it as template '$Template'
  - create a new encrypted '$Name' from that template
  - destroy the old unencrypted '$Name' and its files
Anything in '$Name' that is NOT in '$CleanCheckpoint' will be lost.
"@ -ForegroundColor Yellow
if ((Read-Host "Type MIGRATE to continue") -ne 'MIGRATE') { throw "Cancelled." }

Write-Host "== 1. Clean state" -ForegroundColor Cyan
if ($vm.State -ne 'Off') { Stop-VM -VM $vm -TurnOff -Force }
$cp = Get-VMSnapshot -VM $vm -Name $CleanCheckpoint -ErrorAction SilentlyContinue
if ($cp) { Restore-VMSnapshot -VMSnapshot $cp -Confirm:$false; Write-Host "   reverted to $CleanCheckpoint" }
else { Write-Warning "No '$CleanCheckpoint' checkpoint - sealing the VM's current disk state." }
$vm = Get-VM -Name $Name
if ($vm.State -ne 'Off') { Stop-VM -VM $vm -TurnOff -Force }

Write-Host "== 2. Seal golden template '$Template'" -ForegroundColor Cyan
Save-LabTemplate -VMName $Name -Template $Template

Write-Host "== 3. Rename old VM" -ForegroundColor Cyan
$legacy = "$Name-legacy"
Rename-VM -VM $vm -NewName $legacy

Write-Host "== 4. Create encrypted '$Name'" -ForegroundColor Cyan
New-LabVM -Name $Name -Template $Template

Write-Host "== 5. Destroy legacy VM and files" -ForegroundColor Cyan
& (Join-Path (Split-Path $mod) 'labctl.ps1') wipe-legacy -Name $legacy -Force

if ($WipeFreeSpace) {
    Write-Host "== 6. Overwriting free space on C: (this takes a while)" -ForegroundColor Cyan
    cipher /w:C:\ | Out-Null
}

Write-Host @"

Done. '$Name' now lives in an encrypted vault:
  .\labctl\labctl.ps1 vaults
Start it from Hyper-V Manager or the bot. Its IP may have changed (ip -4 addr in the console).
Wipe for real from now on: Telegram 'Wipe & rebuild', or  .\labctl\labctl.ps1 rebuild -Name $Name
"@ -ForegroundColor Green
