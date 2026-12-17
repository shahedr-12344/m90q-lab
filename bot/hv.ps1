<#
  hv.ps1 - the ONLY thing labbot can run. Fixed actions, JSON out.
  Called as: powershell -File hv.ps1 -Action <action> [-Name <vm>] [-Arg <value>]
  (-File passes arguments literally, so VM names can't inject commands.)
#>
param(
    [Parameter(Mandatory)]
    [ValidateSet('list','status','start','shutdown','kill','reboot','isolate','reconnect',
                 'checkpoints','checkpoint','revert','host')]
    [string]$Action,
    [ValidatePattern('^[\w .\-]{1,64}$')][string]$Name,
    [ValidatePattern('^[\w .\-]{1,64}$')][string]$Arg
)
$ErrorActionPreference = 'Stop'
[Console]::OutputEncoding = [Text.Encoding]::UTF8

function Done($data) { [pscustomobject]@{ ok = $true;  data  = $data } | ConvertTo-Json -Depth 5 -Compress; exit 0 }
function Fail($msg)  { [pscustomobject]@{ ok = $false; error = "$msg" } | ConvertTo-Json -Compress; exit 0 }

function Get-TheVM {
    if (-not $Name) { throw "VM name required" }
    $vm = Get-VM -Name $Name -ErrorAction SilentlyContinue
    if (-not $vm) { throw "No VM called '$Name'" }
    return $vm
}
function Summary($vm) {
    $nics = @(Get-VMNetworkAdapter -VM $vm)
    [pscustomobject]@{
        name      = $vm.Name
        state     = "$($vm.State)"
        uptimeMin = [int]$vm.Uptime.TotalMinutes
        memMB     = [int]($vm.MemoryAssigned / 1MB)
        cpu       = $vm.CPUUsage
        heartbeat = "$($vm.Heartbeat)"
        network   = @($nics | ForEach-Object { if ($_.SwitchName) { $_.SwitchName } else { '(disconnected)' } })
        ips       = @($nics | ForEach-Object { $_.IPAddresses } | Where-Object { $_ -match '^\d+\.' })
    }
}

try {
    switch ($Action) {
        'list'        { Done (@(Get-VM | Sort-Object Name | ForEach-Object { Summary $_ })) }
        'status'      {
            $vm = Get-TheVM
            $s = Summary $vm
            $s | Add-Member -NotePropertyName checkpoints -NotePropertyValue @(Get-VMSnapshot -VM $vm | Sort-Object CreationTime |
                    ForEach-Object { "$($_.Name)  ($($_.CreationTime.ToString('yyyy-MM-dd HH:mm')))" })
            Done $s
        }
        'start'       { $vm = Get-TheVM; Start-VM -VM $vm; Done (Summary (Get-VM -Name $vm.Name)) }
        'shutdown'    { $vm = Get-TheVM; Stop-VM -VM $vm -Force; Done (Summary (Get-VM -Name $vm.Name)) }
        'kill'        { $vm = Get-TheVM; Stop-VM -VM $vm -TurnOff -Force; Done (Summary (Get-VM -Name $vm.Name)) }
        'reboot'      {
            $vm = Get-TheVM
            try { Restart-VM -VM $vm -Type Reboot -Force -ErrorAction Stop }
            catch { Stop-VM -VM $vm -Force; Start-VM -VM $vm }
            Done (Summary (Get-VM -Name $vm.Name))
        }
        'isolate'     {
            $vm = Get-TheVM
            $prev = @(Get-VMNetworkAdapter -VM $vm | Where-Object SwitchName | ForEach-Object SwitchName) | Select-Object -Unique
            Get-VMNetworkAdapter -VM $vm | Disconnect-VMNetworkAdapter
            Done ([pscustomobject]@{ previousSwitches = @($prev); vm = (Summary (Get-VM -Name $vm.Name)) })
        }
        'reconnect'   {
            $vm = Get-TheVM
            $sw = if ($Arg) { $Arg } else { 'Default Switch' }
            if (-not (Get-VMSwitch -Name $sw -ErrorAction SilentlyContinue)) { throw "No virtual switch '$sw'" }
            Get-VMNetworkAdapter -VM $vm | Connect-VMNetworkAdapter -SwitchName $sw
            Done (Summary (Get-VM -Name $vm.Name))
        }
        'checkpoints' { $vm = Get-TheVM; Done (@(Get-VMSnapshot -VM $vm | Sort-Object CreationTime | ForEach-Object Name)) }
        'checkpoint'  {
            $vm = Get-TheVM
            $cp = if ($Arg) { $Arg } else { "labbot-$(Get-Date -Format yyyyMMdd-HHmm)" }
            Checkpoint-VM -VM $vm -SnapshotName $cp
            Done "Checkpoint '$cp' created"
        }
        'revert'      {
            $vm = Get-TheVM
            if (-not $Arg) { throw "Checkpoint name required" }
            $snap = Get-VMSnapshot -VM $vm -Name $Arg -ErrorAction SilentlyContinue
            if (-not $snap) { throw "No checkpoint '$Arg' on $($vm.Name)" }
            if ($vm.State -ne 'Off') { Stop-VM -VM $vm -TurnOff -Force }
            Restore-VMSnapshot -VMSnapshot $snap -Confirm:$false
            Done (Summary (Get-VM -Name $vm.Name))
        }
        'host'        {
            $os  = Get-CimInstance Win32_OperatingSystem
            $c   = Get-PSDrive C
            $svc = foreach ($n in 'Tailscale','SunshineService','vmms') {
                $s = Get-Service -Name $n -ErrorAction SilentlyContinue
                "$n=$(if ($s) { $s.Status } else { 'missing' })"
            }
            Done ([pscustomobject]@{
                host       = $env:COMPUTERNAME
                uptimeHrs  = [int]((Get-Date) - $os.LastBootUpTime).TotalHours
                ramFreeGB  = [math]::Round($os.FreePhysicalMemory / 1MB, 1)
                ramTotalGB = [math]::Round($os.TotalVisibleMemorySize / 1MB, 1)
                diskFreeGB = [math]::Round($c.Free / 1GB)
                services   = @($svc)
            })
        }
    }
} catch {
    Fail $_.Exception.Message
}
