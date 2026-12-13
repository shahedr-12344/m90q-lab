<#
  04-hyperv-lab.ps1  -  Move the lab into a Hyper-V VM (Kali) with host integration switched off.
  Run in an elevated *Windows PowerShell* (5.1, the default admin one) after 01-03.

  What it does:
    1. Optionally removes Docker Desktop + its WSL VMs from Windows (frees RAM, removes WSL attack path)
    2. Downloads the official Kali Hyper-V image, verifies its SHA256
    3. Creates VM "redlab": Gen 2, 8 GB RAM, 4 vCPU, Default Switch (NAT), no Enhanced Session,
       Guest Services / KVP / VSS integration OFF, standard checkpoints, no auto-checkpoints
    4. Takes checkpoint "00-fresh-image" so you can always get back to a pristine Kali

  Then, inside the VM, run vm-setup.sh (see README) and take checkpoint "01-clean".
#>
#Requires -RunAsAdministrator
param(
    [string]$VmName    = 'redlab',
    [string]$VmRoot    = 'C:\Hyper-V\redlab',
    [int64] $MemoryGB  = 8,
    [int]   $Cpus      = 4,
    [switch]$KeepDockerDesktop
)
$ErrorActionPreference = 'Stop'
$ProgressPreference    = 'SilentlyContinue'   # makes Invoke-WebRequest much faster

# --- 0. Pre-flight --------------------------------------------------------------
if (-not (Get-Command Get-VM -ErrorAction SilentlyContinue)) {
    throw "Hyper-V PowerShell module not found. Needs Windows 11 Pro and 01-harden-host.ps1 + reboot."
}
if (Get-VM -Name $VmName -ErrorAction SilentlyContinue) {
    throw "A VM called '$VmName' already exists. Delete it in Hyper-V Manager first, or pass -VmName."
}
$freeGB = [math]::Round((Get-PSDrive C).Free / 1GB)
if ($freeGB -lt 60) { throw "Only $freeGB GB free on C:. Need ~60 GB (download + extracted disk + growth)." }

# --- 1. Remove Docker Desktop from the host -----------------------------------
if (-not $KeepDockerDesktop) {
    $dd = Test-Path "$env:ProgramFiles\Docker\Docker\Docker Desktop.exe"
    if ($dd) {
        Write-Host "== Removing Docker Desktop and its WSL VMs from Windows" -ForegroundColor Cyan
        $ErrorActionPreference = 'Continue'      # native tools write to stderr; don't treat that as fatal
        Get-Process 'Docker Desktop','com.docker.backend' -ErrorAction SilentlyContinue | Stop-Process -Force
        winget uninstall --id Docker.DockerDesktop -e --silent | Out-Null
        $distros = (wsl.exe -l -q 2>$null) -replace "`0",'' | Where-Object { $_ -match 'docker-desktop' }
        foreach ($d in $distros) { wsl.exe --unregister $d.Trim() | Out-Null }
        $ErrorActionPreference = 'Stop'
    } else {
        Write-Host "== Docker Desktop not installed - skipping removal" -ForegroundColor DarkGray
    }
}

# --- 2. Download + verify the Kali Hyper-V image --------------------------------
New-Item -ItemType Directory -Path $VmRoot -Force | Out-Null
$dl = Join-Path $VmRoot 'download'
New-Item -ItemType Directory -Path $dl -Force | Out-Null

Write-Host "== Finding the current Kali Hyper-V image" -ForegroundColor Cyan
$index = Invoke-WebRequest -Uri 'https://cdimage.kali.org/current/' -UseBasicParsing
# The mirror redirector may land on plain http; use the final URL so BITS doesn't refuse the redirect
$base  = $index.BaseResponse.ResponseUri.AbsoluteUri
if (-not $base.EndsWith('/')) { $base += '/' }
$file  = ($index.Links.href | Where-Object { $_ -match '^kali-linux-[\d\.]+-hyperv-amd64\.7z$' } | Select-Object -First 1)
if (-not $file) { throw "Couldn't find a *-hyperv-amd64.7z on $base. Download it manually from kali.org/get-kali and put it in $dl." }
$archive = Join-Path $dl $file
Write-Host "   $file"

if (-not (Test-Path $archive)) {
    Write-Host "== Downloading (~3 GB, BITS - resumable)" -ForegroundColor Cyan
    Start-BitsTransfer -Source ($base + $file) -Destination $archive -DisplayName 'Kali Hyper-V image'
}

Write-Host "== Verifying SHA256" -ForegroundColor Cyan
$sums     = (Invoke-WebRequest -Uri ($base + 'SHA256SUMS') -UseBasicParsing).Content
# match the exact filename at the end of the line (SHA256SUMS also lists similarly named files)
$line     = $sums -split "`n" | Where-Object { $_ -match ('^[0-9a-fA-F]{64}\s+\*?' + [regex]::Escape($file) + '\s*$') } | Select-Object -First 1
if (-not $line) { throw "No SHA256SUMS entry for $file" }
$expected = ($line -split '\s+')[0]
$actual   = (Get-FileHash $archive -Algorithm SHA256).Hash
if ($expected.Trim().ToUpper() -ne $actual.ToUpper()) {
    Rename-Item $archive "$archive.BAD" -Force
    throw "Hash mismatch - download renamed to .BAD (delete it if you don't need it). Expected $expected, got $actual."
}
Write-Host "   OK $actual" -ForegroundColor Green
Write-Host "   Extra check: compare this hash with the one shown on https://www.kali.org/get-kali/ (Hyper-V card)." -ForegroundColor Yellow
Write-Host "   (The mirror may serve over plain http, so the website is the independent source.)" -ForegroundColor Yellow
if ((Read-Host "   Hashes match? (y/n)") -ne 'y') { throw "Stopped - hash not confirmed." }

Write-Host "== Extracting (installs 7-Zip if needed)" -ForegroundColor Cyan
$7z = "$env:ProgramFiles\7-Zip\7z.exe"
if (-not (Test-Path $7z)) {
    winget install --id 7zip.7zip -e --silent --accept-source-agreements --accept-package-agreements
}
& $7z x $archive "-o$dl" -y | Out-Null
$srcVhd = Get-ChildItem $dl -Recurse -Filter *.vhdx | Sort-Object Length -Descending | Select-Object -First 1
if (-not $srcVhd) { throw "No .vhdx found inside $file" }
$vhd = Join-Path $VmRoot "$VmName.vhdx"
Move-Item $srcVhd.FullName $vhd -Force

# grow to 100 GB if the image is smaller (Kali auto-expands the partition on first boot or with growpart)
$cur = (Get-VHD $vhd).Size
if ($cur -lt 100GB) { Resize-VHD -Path $vhd -SizeBytes 100GB }

# --- 3. Create a locked-down VM ---------------------------------------------------
Write-Host "== Creating VM '$VmName'" -ForegroundColor Cyan
New-VM -Name $VmName -Generation 2 -MemoryStartupBytes ($MemoryGB * 1GB) `
       -VHDPath $vhd -Path $VmRoot -SwitchName 'Default Switch' | Out-Null

Set-VM -Name $VmName -ProcessorCount $Cpus -StaticMemory `
       -CheckpointType Standard -AutomaticCheckpointsEnabled $false `
       -AutomaticStartAction Nothing -AutomaticStopAction ShutDown
Set-VMFirmware -VMName $VmName -EnableSecureBoot Off          # Kali's Hyper-V image doesn't boot with MS Secure Boot
Set-VMFirmware -VMName $VmName -FirstBootDevice (Get-VMHardDiskDrive -VMName $VmName)

# Cut the host <-> guest side channels
Write-Host "== Disabling host integration (guest services, KVP, VSS, enhanced session)" -ForegroundColor Cyan
foreach ($svc in 'Guest Service Interface','Key-Value Pair Exchange','VSS') {
    Get-VMIntegrationService -VMName $VmName | Where-Object Name -eq $svc | Disable-VMIntegrationService
}
Set-VMHost -EnableEnhancedSessionMode $false     # no shared clipboard / drives / RDP-over-VMBus for any VM
Set-VMNetworkAdapter -VMName $VmName -MacAddressSpoofing Off -DhcpGuard On -RouterGuard On

# --- 4. Baseline checkpoint ---------------------------------------------------------
Checkpoint-VM -Name $VmName -SnapshotName '00-fresh-image'

Remove-Item $dl -Recurse -Force -ErrorAction SilentlyContinue

Write-Host @"

Done. VM '$VmName' created with checkpoint '00-fresh-image'.

Next:
  1. Open Hyper-V Manager > $VmName > Connect > Start.
     Log in: kali / kali   (vm-setup.sh makes you change it)
  2. In the VM terminal:
       git clone https://github.com/shahedr-12344/m90q-lab ~/m90q-lab
       sudo bash ~/m90q-lab/vm/vm-setup.sh
  3. Reboot the VM, check everything works, then shut it down and on the host run:
       Checkpoint-VM -Name $VmName -SnapshotName '01-clean'
  4. To wipe the lab any time:
       Restore-VMCheckpoint -VMName $VmName -Name '01-clean' -Confirm:`$false
"@ -ForegroundColor Green
