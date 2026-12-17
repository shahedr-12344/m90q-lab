<#
  LabCtl.psm1 - encrypted, crypto-erasable Hyper-V lab VMs.

  Model
  -----
  * Every managed VM lives entirely inside its OWN VeraCrypt container ("vault"):
    disks, config, checkpoints, saved memory, smart paging. Nothing of the VM touches C: in the clear.
  * Each vault has its own random 64-char key, stored DPAPI(LocalMachine)-encrypted in a SYSTEM-only
    folder - or, for "ephemeral" VMs, kept only in the worker's RAM.
  * WIPE = cryptographic erase (NIST SP 800-88 "Purge" by crypto erase): power off, unregister,
    dismount, destroy the key, overwrite both VeraCrypt header areas with random data, delete the file.
    Without key + headers the data is AES-256 noise. This works on SSDs, where overwriting files does not.
  * New VMs are cloned from SHA-256-verified "golden" template VHDX files (C:\LabGolden).
  * Everything that changes state runs under a machine-wide mutex, so the bot worker and the admin CLI
    can never step on each other.

  Extend: add a function here, then register it as an action in labworker.ps1 (and a button in labbot).
#>
Set-StrictMode -Version 2
$ErrorActionPreference = 'Stop'

$script:Root      = 'C:\ProgramData\labctl'
$script:CfgFile   = Join-Path $script:Root 'config.json'
$script:KeyDir    = Join-Path $script:Root 'keys'
$script:StateFile = Join-Path $script:Root 'state\vms.json'
$script:LogDir    = Join-Path $script:Root 'logs'
$script:EventDir  = Join-Path $script:Root 'queue\events'
$script:VC        = Join-Path $env:ProgramFiles 'VeraCrypt\VeraCrypt.exe'
$script:VCF       = Join-Path $env:ProgramFiles 'VeraCrypt\VeraCrypt Format.exe'
$script:EphemeralKeys = @{}
$script:ProgressFile  = $null
$script:NameRx = '^[A-Za-z0-9][A-Za-z0-9_\-]{0,30}$'

Add-Type -AssemblyName System.Security

# ------------------------------------------------------------------ helpers
function Write-LabLog([string]$Msg, [string]$Level = 'INFO') {
    New-Item -ItemType Directory -Force -Path $script:LogDir | Out-Null
    $line = "{0} {1} {2}" -f (Get-Date -Format 'yyyy-MM-dd HH:mm:ss'), $Level, $Msg
    Add-Content -Path (Join-Path $script:LogDir 'labctl.log') -Value $line -Encoding UTF8
}
function Set-LabProgressFile([string]$Path) { $script:ProgressFile = $Path }
function Write-LabProgress([string]$Msg) {
    Write-LabLog $Msg
    Write-Host "   $Msg"
    if ($script:ProgressFile) { Set-Content -Path $script:ProgressFile -Value $Msg -Encoding UTF8 }
}
function Send-LabEvent([string]$Text, [string]$Level = 'info') {
    try {
        New-Item -ItemType Directory -Force -Path $script:EventDir | Out-Null
        $id = [guid]::NewGuid().ToString('N')
        $tmp = Join-Path $script:EventDir "$id.tmp"
        @{ level = $Level; text = $Text; at = (Get-Date).ToString('o') } | ConvertTo-Json -Compress |
            Set-Content -Path $tmp -Encoding UTF8
        Move-Item $tmp (Join-Path $script:EventDir "$id.json")
    } catch { Write-LabLog "event failed: $_" 'WARN' }
}
function ConvertTo-HT($o) {
    if ($null -eq $o) { return $null }
    if ($o -is [System.Collections.IDictionary]) { return $o }
    if ($o -is [System.Management.Automation.PSCustomObject]) {
        $h = [ordered]@{}
        foreach ($p in $o.PSObject.Properties) { $h[$p.Name] = ConvertTo-HT $p.Value }
        return $h
    }
    if ($o -is [array]) { return , @($o | ForEach-Object { ConvertTo-HT $_ }) }
    return $o
}
function Assert-Name([string]$Name, [string]$What = 'name') {
    if ($Name -notmatch $script:NameRx) { throw "Invalid $What '$Name' (letters, digits, - and _, max 31)" }
}
function Use-LabLock([scriptblock]$Body) {
    $m = New-Object System.Threading.Mutex($false, 'Global\labctl')
    $got = $false
    try {
        try { $got = $m.WaitOne([TimeSpan]::FromMinutes(30)) } catch [System.Threading.AbandonedMutexException] { $got = $true }
        if (-not $got) { throw "Timed out waiting for another labctl operation" }
        & $Body
    } finally {
        if ($got) { $m.ReleaseMutex() }
        $m.Dispose()
    }
}
function New-Secret([int]$Bytes = 48) {
    $b = New-Object byte[] $Bytes
    $rng = [Security.Cryptography.RandomNumberGenerator]::Create()
    $rng.GetBytes($b); $rng.Dispose()
    -join ($b | ForEach-Object { 'ABCDEFGHJKLMNPQRSTUVWXYZabcdefghijkmnopqrstuvwxyz23456789'[$_ % 57] })
}
function Protect-Text([string]$Plain) {
    $b = [Text.Encoding]::UTF8.GetBytes($Plain)
    [Convert]::ToBase64String([Security.Cryptography.ProtectedData]::Protect($b, $null, 'LocalMachine'))
}
function Unprotect-Text([string]$B64) {
    [Text.Encoding]::UTF8.GetString([Security.Cryptography.ProtectedData]::Unprotect([Convert]::FromBase64String($B64), $null, 'LocalMachine'))
}
function Overwrite-Random([string]$Path, [long]$Offset, [int]$Count) {
    $fs = [IO.File]::Open($Path, 'Open', 'Write', 'None')
    try {
        $start = [Math]::Max(0, [Math]::Min($Offset, $fs.Length - $Count))
        $buf = New-Object byte[] $Count
        $rng = [Security.Cryptography.RandomNumberGenerator]::Create()
        $rng.GetBytes($buf); $rng.Dispose()
        $fs.Seek($start, 'Begin') | Out-Null
        $fs.Write($buf, 0, $Count)
        $fs.Flush($true)
    } finally { $fs.Dispose() }
}

# ------------------------------------------------------------------ config / state
function Get-LabConfig {
    if (-not (Test-Path $script:CfgFile)) { throw "labctl not installed ($script:CfgFile missing)" }
    ConvertTo-HT (Get-Content $script:CfgFile -Raw | ConvertFrom-Json)
}
function Save-LabConfig($Cfg) {
    $tmp = "$script:CfgFile.tmp"
    $Cfg | ConvertTo-Json -Depth 8 | Set-Content $tmp -Encoding UTF8
    Move-Item $tmp $script:CfgFile -Force
}
function Get-LabState {
    if (-not (Test-Path $script:StateFile)) { return [ordered]@{} }
    $raw = Get-Content $script:StateFile -Raw
    if (-not $raw.Trim()) { return [ordered]@{} }
    $h = ConvertTo-HT ($raw | ConvertFrom-Json)
    if ($null -eq $h) { return [ordered]@{} }
    return $h
}
function Save-LabState($State) {
    New-Item -ItemType Directory -Force -Path (Split-Path $script:StateFile) | Out-Null
    $tmp = "$script:StateFile.tmp"
    $State | ConvertTo-Json -Depth 6 | Set-Content $tmp -Encoding UTF8
    Move-Item $tmp $script:StateFile -Force
}

# ------------------------------------------------------------------ keys
function Set-VaultKey([string]$Name, [string]$Secret, [bool]$Ephemeral) {
    if ($Ephemeral) { $script:EphemeralKeys[$Name] = $Secret; return }
    New-Item -ItemType Directory -Force -Path $script:KeyDir | Out-Null
    Set-Content -Path (Join-Path $script:KeyDir "$Name.key") -Value (Protect-Text $Secret) -Encoding ASCII
}
function Get-VaultKey([string]$Name) {
    if ($script:EphemeralKeys.ContainsKey($Name)) { return $script:EphemeralKeys[$Name] }
    $f = Join-Path $script:KeyDir "$Name.key"
    if (-not (Test-Path $f)) { return $null }
    Unprotect-Text (Get-Content $f -Raw).Trim()
}
function Remove-VaultKey([string]$Name) {
    if ($script:EphemeralKeys.ContainsKey($Name)) {
        $script:EphemeralKeys[$Name] = $null
        $script:EphemeralKeys.Remove($Name)
    }
    $f = Join-Path $script:KeyDir "$Name.key"
    if (Test-Path $f) {
        $len = [int](Get-Item $f).Length
        for ($i = 0; $i -lt 3; $i++) { Overwrite-Random $f 0 ([Math]::Max($len, 512)) }
        Remove-Item $f -Force
    }
}

# ------------------------------------------------------------------ VeraCrypt
function Assert-VeraCrypt {
    if (-not (Test-Path $script:VC) -or -not (Test-Path $script:VCF)) { throw "VeraCrypt not installed - run 06-install-vault.ps1" }
}
function Invoke-VC([string]$Exe, [string]$ArgLine) {
    $p = Start-Process -FilePath $Exe -ArgumentList $ArgLine -Wait -PassThru -WindowStyle Hidden
    return $p.ExitCode
}
function Get-FreeLetter {
    $cfg = Get-LabConfig
    $pool = if ($cfg.Contains('letters')) { @($cfg.letters) } else { @('V','W','X','Y','Z','U','T','S','R','Q','P','O','N') }
    $used = @((Get-CimInstance Win32_LogicalDisk).DeviceID | ForEach-Object { $_.Substring(0, 1).ToUpper() })
    $used += @((Get-LabState).Values | ForEach-Object { $_.letter })
    foreach ($l in $pool) { if ($used -notcontains $l.ToUpper()) { return $l.ToUpper() } }
    throw "No free drive letters for vaults (pool: $($pool -join ','))"
}
function Test-VaultMounted([string]$Letter) {
    if (-not $Letter) { return $false }
    return [bool](Get-CimInstance Win32_LogicalDisk -Filter "DeviceID='${Letter}:'" -ErrorAction SilentlyContinue)
}
function Test-VaultReady([string]$Name, [string]$Letter) {
    if (-not (Test-VaultMounted $Letter)) { return $false }
    return (Test-Path "${Letter}:\.labctl-$Name")
}
function New-Vault([string]$Name, [int]$SizeGB, [bool]$Ephemeral) {
    Assert-VeraCrypt
    $cfg  = Get-LabConfig
    $file = Join-Path $cfg.vaultDir "$Name.hc"
    if (Test-Path $file) { throw "Vault file already exists: $file" }
    New-Item -ItemType Directory -Force -Path $cfg.vaultDir | Out-Null
    $secret = New-Secret
    Write-LabProgress "Creating encrypted vault ($SizeGB GB, AES-256 / SHA-512)"
    $rc = Invoke-VC $script:VCF "/create `"$file`" /size ${SizeGB}G /password $secret /pim 0 /hash sha512 /encryption AES /filesystem NTFS /dynamic /silent"
    if ($rc -ne 0 -or -not (Test-Path $file)) { throw "VeraCrypt Format failed (exit $rc)" }
    Set-VaultKey $Name $secret $Ephemeral
    Remove-Variable secret
    return $file
}
function Mount-Vault([string]$Name) {
    Assert-VeraCrypt
    $state = Get-LabState
    if (-not $state.Contains($Name)) { throw "No vault registered for '$Name'" }
    $e = $state[$Name]
    if ($e.letter -and (Test-VaultReady $Name $e.letter)) { return $e.letter }
    $secret = Get-VaultKey $Name
    if (-not $secret) { throw "Key for '$Name' is gone (ephemeral VM after restart?) - wipe it" }
    # A vault keeps its drive letter for life - the VM's config and disk paths point at it.
    $letter = if ($e.letter) { $e.letter } else { Get-FreeLetter }
    if (Test-VaultMounted $letter) { throw "Drive ${letter}: is in use by something else - free it so the '$Name' vault can mount" }
    Write-LabProgress "Mounting vault for $Name on ${letter}:"
    $rc = Invoke-VC $script:VC "/volume `"$($e.vault)`" /letter $letter /password $secret /pim 0 /cache n /quit /silent /nowaitdlg y"
    Remove-Variable secret
    for ($i = 0; $i -lt 30 -and -not (Test-VaultMounted $letter); $i++) { Start-Sleep 1 }
    if (-not (Test-VaultMounted $letter)) { throw "Vault mount failed for $Name (exit $rc)" }
    $marker = "${letter}:\.labctl-$Name"
    if (-not (Test-Path $marker)) {
        if (@(Get-ChildItem "${letter}:\" -Force -ErrorAction SilentlyContinue | Where-Object Name -ne 'System Volume Information').Count -eq 0) {
            Set-Content $marker $Name -Encoding ASCII      # brand-new vault
        } else {
            Invoke-VC $script:VC "/dismount $letter /force /quit /silent" | Out-Null
            throw "Vault for $Name mounted but its marker is missing - dismounted for safety"
        }
    }
    $state[$Name].letter = $letter
    Save-LabState $state
    return $letter
}
function Dismount-Vault([string]$Name) {
    $state = Get-LabState
    if (-not $state.Contains($Name)) { return }
    $l = $state[$Name].letter
    if ($l -and (Test-VaultMounted $l)) {
        Write-LabProgress "Dismounting vault ${l}:"
        Invoke-VC $script:VC "/dismount $l /force /quit /silent" | Out-Null
        for ($i = 0; $i -lt 30 -and (Test-VaultMounted $l); $i++) { Start-Sleep 1 }
        if (Test-VaultMounted $l) { throw "Could not dismount ${l}: for $Name" }
    }
}
function Remove-VaultFile([string]$File) {
    if (-not (Test-Path $File)) { return }
    Write-LabProgress "Destroying vault headers"
    $len = (Get-Item $File).Length
    Overwrite-Random $File 0 1048576                       # primary + hidden volume headers (first 128 KB, 1 MB to be generous)
    Overwrite-Random $File ($len - 1048576) 1048576        # backup headers (last 128 KB)
    Remove-Item $File -Force
}

# ------------------------------------------------------------------ templates
function Get-LabTemplates {
    $cfg = Get-LabConfig
    $out = @()
    foreach ($k in @($cfg.templates.Keys)) {
        $t = $cfg.templates[$k]
        $vhd = Join-Path $cfg.goldenDir "$k.vhdx"
        $out += [pscustomobject]@{
            name = $k; ready = (Test-Path $vhd); memoryGB = $t.memoryGB; cpus = $t.cpus
            generation = $t.generation; secureBoot = $t.secureBoot; vtpm = $t.vtpm; vaultGB = $t.vaultGB
            sealed = if (Test-Path $vhd) { (Get-Item $vhd).LastWriteTime.ToString('yyyy-MM-dd HH:mm') } else { $null }
        }
    }
    return , $out
}
function Test-Golden([string]$Template) {
    $cfg = Get-LabConfig
    $vhd = Join-Path $cfg.goldenDir "$Template.vhdx"
    $sum = "$vhd.sha256"
    if (-not (Test-Path $vhd) -or -not (Test-Path $sum)) { throw "Template '$Template' has no sealed golden image. Seal one first." }
    Write-LabProgress "Verifying golden image '$Template' (SHA-256)"
    $want = (Get-Content $sum -Raw).Trim().ToUpper()
    $have = (Get-FileHash $vhd -Algorithm SHA256).Hash.ToUpper()
    if ($want -ne $have) { throw "Golden image '$Template' FAILED integrity check - refusing to use it" }
    return $vhd
}
function Save-LabTemplate {
    param([Parameter(Mandatory)][string]$VMName, [Parameter(Mandatory)][string]$Template)
    Assert-Name $Template 'template name'
    Use-LabLock {
        $vm = Get-VM -Name $VMName -ErrorAction SilentlyContinue
        if (-not $vm) { throw "No VM '$VMName'" }
        if ($vm.State -ne 'Off') { throw "Shut '$VMName' down first (it's $($vm.State))" }
        $cfg = Get-LabConfig
        New-Item -ItemType Directory -Force -Path $cfg.goldenDir | Out-Null
        $disk = (Get-VMHardDiskDrive -VMName $VMName | Select-Object -First 1).Path
        $dst  = Join-Path $cfg.goldenDir "$Template.vhdx"
        $tmp  = "$dst.tmp.vhdx"
        if (Test-Path $tmp) { Remove-Item $tmp -Force }
        Write-LabProgress "Merging '$VMName' disk chain into a standalone golden image"
        Convert-VHD -Path $disk -DestinationPath $tmp -VHDType Dynamic
        Write-LabProgress "Hashing golden image"
        $hash = (Get-FileHash $tmp -Algorithm SHA256).Hash
        if (Test-Path $dst) { Remove-Item $dst -Force }
        Move-Item $tmp $dst
        Set-Content "$dst.sha256" $hash -Encoding ASCII

        $fw = if ($vm.Generation -eq 2) { Get-VMFirmware -VMName $VMName } else { $null }
        $sec = Get-VMSecurity -VMName $VMName -ErrorAction SilentlyContinue
        $nic = Get-VMNetworkAdapter -VMName $VMName | Select-Object -First 1
        $existing = if ($cfg.templates.Contains($Template)) { $cfg.templates[$Template] } else { @{} }
        $cfg.templates[$Template] = [ordered]@{
            generation         = $vm.Generation
            memoryGB           = [int][Math]::Ceiling($vm.MemoryStartup / 1GB)
            cpus               = $vm.ProcessorCount
            secureBoot         = [bool]($fw -and $fw.SecureBoot -eq 'On')
            secureBootTemplate = if ($fw) { "$($fw.SecureBootTemplate)" } else { $null }
            vtpm               = [bool]($sec -and $sec.TpmEnabled)
            switch             = if ($nic -and $nic.SwitchName) { $nic.SwitchName } elseif ($existing.Contains('switch')) { $existing.switch } else { 'Default Switch' }
            vaultGB            = if ($existing.Contains('vaultGB')) { $existing.vaultGB } else { 150 }
            disableIntegration = if ($existing.Contains('disableIntegration')) { $existing.disableIntegration } else { @('Guest Service Interface', 'Key-Value Pair Exchange', 'VSS') }
            cleanCheckpoint    = if ($existing.Contains('cleanCheckpoint')) { $existing.cleanCheckpoint } else { '01-clean' }
        }
        Save-LabConfig $cfg
        Write-LabLog "Sealed template $Template from $VMName ($hash)"
        "Template '$Template' sealed from '$VMName' (SHA-256 $($hash.Substring(0,16))...)"
    }
}

# ------------------------------------------------------------------ VMs
function Get-LabVaults {
    $state = Get-LabState
    $out = @()
    foreach ($k in @($state.Keys)) {
        $e = $state[$k]
        $vm = Get-VM -Name $k -ErrorAction SilentlyContinue
        $out += [pscustomobject]@{
            name = $k; template = $e.template; ephemeral = [bool]$e.ephemeral
            mounted = (Test-VaultReady $k $e.letter); letter = $e.letter
            vmState = if ($vm) { "$($vm.State)" } else { 'missing' }; created = $e.created
        }
    }
    return , $out
}
function New-LabVM {
    param([Parameter(Mandatory)][string]$Name, [Parameter(Mandatory)][string]$Template, [switch]$Ephemeral)
    Assert-Name $Name 'VM name'
    Use-LabLock {
        if (Get-VM -Name $Name -ErrorAction SilentlyContinue) { throw "A VM called '$Name' already exists" }
        $cfg = Get-LabConfig
        if (-not $cfg.templates.Contains($Template)) { throw "Unknown template '$Template'" }
        $t = $cfg.templates[$Template]
        $golden = Test-Golden $Template

        $state = Get-LabState
        if ($state.Contains($Name)) { throw "'$Name' is still registered in labctl state - wipe it first" }
        $vault = New-Vault $Name $t.vaultGB ([bool]$Ephemeral)
        $state[$Name] = [ordered]@{ template = $Template; vault = $vault; letter = $null; ephemeral = [bool]$Ephemeral; created = (Get-Date).ToString('o') }
        Save-LabState $state
        try {
            $L = Mount-Vault $Name
            $base = "${L}:\"
            $vmDir = Join-Path $base $Name
            $vhdDir = Join-Path $vmDir 'Virtual Hard Disks'
            New-Item -ItemType Directory -Force -Path $vhdDir, (Join-Path $vmDir 'Snapshots') | Out-Null
            $vhd = Join-Path $vhdDir "$Name.vhdx"
            Write-LabProgress "Copying golden image into the vault"
            Copy-Item $golden $vhd

            Write-LabProgress "Creating VM '$Name'"
            New-VM -Name $Name -Generation $t.generation -MemoryStartupBytes ([int64]$t.memoryGB * 1GB) `
                   -VHDPath $vhd -Path $base -SwitchName $t.switch | Out-Null
            Set-VM -Name $Name -ProcessorCount $t.cpus -StaticMemory -CheckpointType Standard `
                   -AutomaticCheckpointsEnabled $false -AutomaticStartAction Nothing -AutomaticStopAction ShutDown `
                   -SnapshotFileLocation (Join-Path $vmDir 'Snapshots') -SmartPagingFilePath $vmDir
            if ($t.generation -eq 2) {
                if ($t.secureBoot) {
                    $tpl = if ($t.secureBootTemplate) { $t.secureBootTemplate } else { 'MicrosoftWindows' }
                    Set-VMFirmware -VMName $Name -EnableSecureBoot On -SecureBootTemplate $tpl
                } else {
                    Set-VMFirmware -VMName $Name -EnableSecureBoot Off
                }
                Set-VMFirmware -VMName $Name -FirstBootDevice (Get-VMHardDiskDrive -VMName $Name)
                if ($t.vtpm) {
                    Set-VMKeyProtector -VMName $Name -NewLocalKeyProtector
                    Enable-VMTPM -VMName $Name
                }
            }
            foreach ($svc in @($t.disableIntegration)) {
                Get-VMIntegrationService -VMName $Name | Where-Object Name -eq $svc | Disable-VMIntegrationService
            }
            Set-VMNetworkAdapter -VMName $Name -MacAddressSpoofing Off -DhcpGuard On -RouterGuard On
            $cp = if ($t.cleanCheckpoint) { $t.cleanCheckpoint } else { '01-clean' }
            Checkpoint-VM -Name $Name -SnapshotName $cp
            Write-LabLog "Created $Name from $Template (ephemeral=$([bool]$Ephemeral))"
            $kind = if ($Ephemeral) { 'ephemeral (key in RAM only - gone at reboot)' } else { 'persistent' }
            "VM '$Name' created from '$Template' in a fresh encrypted vault ($kind). Checkpoint '$cp' taken."
        } catch {
            $err = $_.Exception.Message
            Write-LabLog "Create $Name failed: $err - rolling back" 'ERROR'
            try { Remove-LabVMInternal $Name } catch { Write-LabLog "Rollback problem: $_" 'ERROR' }
            throw "Create failed and was rolled back: $err"
        }
    }
}
function Remove-LabVMInternal([string]$Name) {
    $state = Get-LabState
    if (-not $state.Contains($Name)) { throw "'$Name' isn't a vault-managed VM - refusing to crypto-wipe it (use labctl wipe-legacy)" }
    $vm = Get-VM -Name $Name -ErrorAction SilentlyContinue
    if ($vm) {
        Write-LabProgress "Cutting network and powering off '$Name'"
        Get-VMNetworkAdapter -VM $vm | Disconnect-VMNetworkAdapter -ErrorAction SilentlyContinue
        if ($vm.State -ne 'Off') { Stop-VM -VM $vm -TurnOff -Force }
        Write-LabProgress "Unregistering '$Name' from Hyper-V"
        Remove-VM -VM $vm -Force
    }
    Write-LabProgress "Destroying encryption key"
    Remove-VaultKey $Name                                   # first: even if anything below fails, the data is already unrecoverable after dismount/reboot
    Dismount-Vault $Name
    Remove-VaultFile $state[$Name].vault
    $state = Get-LabState
    $state.Remove($Name)
    Save-LabState $state
    Write-LabLog "Crypto-wiped $Name"
}
function Remove-LabVM {
    param([Parameter(Mandatory)][string]$Name)
    Assert-Name $Name 'VM name'
    Use-LabLock { Remove-LabVMInternal $Name }
    "VM '$Name' crypto-wiped: key destroyed, headers overwritten, vault deleted. Unrecoverable."
}
function Reset-LabVM {
    param([Parameter(Mandatory)][string]$Name)
    Assert-Name $Name 'VM name'
    $state = Get-LabState
    if (-not $state.Contains($Name)) { throw "'$Name' isn't a vault-managed VM" }
    $tpl = $state[$Name].template
    $eph = [bool]$state[$Name].ephemeral
    Remove-LabVM -Name $Name | Out-Null
    $r = New-LabVM -Name $Name -Template $tpl -Ephemeral:$eph
    "Fresh start for '$Name': old vault crypto-wiped, new vault + new key, cloned from verified '$tpl'. $r"
}
function Restore-LabVaults {
    # Called by the worker at boot: remount persistent vaults, re-register VMs, wipe orphaned ephemeral ones.
    $state = Get-LabState
    $msgs = @()
    $mounted = $false
    foreach ($k in @($state.Keys)) {
        $e = $state[$k]
        try {
            if (Test-VaultReady $k $e.letter) { continue }
            if ($e.ephemeral -and -not $script:EphemeralKeys.ContainsKey($k)) {
                Use-LabLock { Remove-LabVMInternal $k }
                $msgs += "Ephemeral VM '$k' auto-wiped after restart (key was RAM-only)."
                continue
            }
            Use-LabLock { Mount-Vault $k | Out-Null }
            $mounted = $true
        } catch { $msgs += "Vault '$k' problem at startup: $($_.Exception.Message)" }
    }
    if ($mounted) {
        Restart-Service vmms -Force
        Start-Sleep 5
        foreach ($k in @((Get-LabState).Keys)) {
            if (-not (Get-VM -Name $k -ErrorAction SilentlyContinue)) {
                $L = (Get-LabState)[$k].letter
                $vmcx = Get-ChildItem "${L}:\$k\Virtual Machines\*.vmcx" -ErrorAction SilentlyContinue | Select-Object -First 1
                if ($vmcx) {
                    try { Import-VM -Path $vmcx.FullName -Register | Out-Null; $msgs += "Re-registered '$k'." }
                    catch { $msgs += "Could not re-register '$k': $($_.Exception.Message)" }
                }
            }
        }
        $msgs += "Vaults mounted: " + ((Get-LabVaults | Where-Object mounted | ForEach-Object name) -join ', ')
    }
    return , $msgs
}

# ------------------------------------------------------------------ legacy (non-vault) cleanup
function Remove-LabPathSecure {
    # Best-effort for files that were never inside a vault: overwrite with random data, then delete.
    # On SSDs this is NOT a guarantee (wear levelling) - host full-disk encryption covers the rest.
    param([Parameter(Mandatory)][string]$Path)
    if (-not (Test-Path $Path)) { return "Nothing at $Path" }
    $files = @(Get-ChildItem $Path -Recurse -File -Force)
    $buf = New-Object byte[] 4194304
    $rng = [Security.Cryptography.RandomNumberGenerator]::Create()
    foreach ($f in $files) {
        Write-LabProgress "Overwriting $($f.Name) ($([Math]::Round($f.Length/1GB,1)) GB)"
        $fs = [IO.File]::Open($f.FullName, 'Open', 'Write', 'None')
        try {
            $left = $fs.Length
            while ($left -gt 0) {
                $rng.GetBytes($buf)
                $n = [int][Math]::Min($buf.Length, $left)
                $fs.Write($buf, 0, $n)
                $left -= $n
            }
            $fs.Flush($true)
        } finally { $fs.Dispose() }
    }
    $rng.Dispose()
    Remove-Item $Path -Recurse -Force
    "Overwrote and deleted $($files.Count) file(s) under $Path"
}

Export-ModuleMember -Function Write-LabLog, Set-LabProgressFile, Write-LabProgress, Send-LabEvent, Get-LabConfig, `
    Get-LabState, Get-LabTemplates, Get-LabVaults, Save-LabTemplate, New-LabVM, Remove-LabVM, Reset-LabVM, `
    Restore-LabVaults, Mount-Vault, Dismount-Vault, Remove-LabPathSecure, Use-LabLock, Assert-Name
