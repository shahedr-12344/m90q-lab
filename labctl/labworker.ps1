<#
  labworker.ps1 - privileged job runner (runs as SYSTEM, started at boot by the 'labworker' task).

  The Telegram bot runs as the low-privilege 'labbot' account and cannot do anything privileged itself.
  It drops a JSON job into  C:\ProgramData\labctl\queue\in\<32-hex-id>.json :
      { "action": "vm.rebuild", "params": { "name": "redlab" }, "requested": "<ISO time>" }
  This worker validates it against the registry below (unknown action / bad param = rejected),
  runs it, and writes  queue\out\<id>.json  ({ ok, result | error }) plus  queue\out\<id>.progress.

  Scalable: to add a capability, write a function in LabCtl.psm1 and add ONE entry to $Actions.
#>
$ErrorActionPreference = 'Stop'
Import-Module (Join-Path $PSScriptRoot 'LabCtl.psm1') -Force

$Q     = 'C:\ProgramData\labctl\queue'
$In    = Join-Path $Q 'in'
$Out   = Join-Path $Q 'out'
$IdRx  = '^[0-9a-f]{32}$'
$NameRx = '^[A-Za-z0-9][A-Za-z0-9_\-]{0,30}$'

# ---------------------------------------------------------------- action registry
# params: name -> regex the value must match. 'optional' lists params that may be absent.
$Actions = [ordered]@{
    'vm.create'     = @{ params = @{ name = $NameRx; template = $NameRx; ephemeral = '^(true|false)$' }; optional = @('ephemeral')
                         run = { param($p) New-LabVM -Name $p.name -Template $p.template -Ephemeral:($p.ephemeral -eq 'true') } }
    'vm.wipe'       = @{ params = @{ name = $NameRx }
                         run = { param($p) Remove-LabVM -Name $p.name } }
    'vm.rebuild'    = @{ params = @{ name = $NameRx }
                         run = { param($p) Reset-LabVM -Name $p.name } }
    'template.seal' = @{ params = @{ vm = $NameRx; template = $NameRx }
                         run = { param($p) Save-LabTemplate -VMName $p.vm -Template $p.template } }
    'template.list' = @{ params = @{}
                         run = { param($p) Get-LabTemplates } }
    'vault.list'    = @{ params = @{}
                         run = { param($p) Get-LabVaults } }
    'ping'          = @{ params = @{}
                         run = { param($p) "labworker alive on $env:COMPUTERNAME" } }
}

function Write-Result([string]$Id, $Obj) {
    $tmp = Join-Path $Out "$Id.tmp"
    $Obj | ConvertTo-Json -Depth 6 -Compress | Set-Content $tmp -Encoding UTF8
    Move-Item $tmp (Join-Path $Out "$Id.json") -Force
}

function Invoke-Job([System.IO.FileInfo]$File) {
    $id = $File.BaseName
    if ($id -notmatch $IdRx) { Remove-Item $File.FullName -Force; Write-LabLog "Dropped badly named job $($File.Name)" 'WARN'; return }
    try {
        $raw = Get-Content $File.FullName -Raw
        Remove-Item $File.FullName -Force
        if ($raw.Length -gt 4096) { throw "Job too large" }
        $job = $raw | ConvertFrom-Json
        $action = "$($job.action)"
        if (-not $Actions.Contains($action)) { throw "Unknown action '$action'" }
        $spec = $Actions[$action]

        $requested = [datetime]::Parse("$($job.requested)").ToUniversalTime()
        if (((Get-Date).ToUniversalTime() - $requested).TotalMinutes -gt 5) { throw "Job is stale (older than 5 minutes) - ignored" }

        $p = @{}
        $given = @()
        if ($job.params) { $given = @($job.params.PSObject.Properties | ForEach-Object Name) }
        foreach ($g in $given) { if (-not $spec.params.ContainsKey($g)) { throw "Unexpected parameter '$g'" } }
        foreach ($k in $spec.params.Keys) {
            $v = if ($given -contains $k) { "$($job.params.$k)" } else { $null }
            if ($null -eq $v) {
                if ($spec.ContainsKey('optional') -and $spec.optional -contains $k) { continue }
                throw "Missing parameter '$k'"
            }
            if ($v -notmatch $spec.params[$k]) { throw "Invalid value for '$k'" }
            $p[$k] = $v
        }

        Write-LabLog "JOB $id $action $(($p.GetEnumerator() | ForEach-Object { "$($_.Key)=$($_.Value)" }) -join ' ')"
        Set-LabProgressFile (Join-Path $Out "$id.progress")
        $result = & $spec.run $p
        Write-Result $id @{ ok = $true; result = $result }
        Write-LabLog "JOB $id OK"
    } catch {
        $msg = $_.Exception.Message
        Write-LabLog "JOB $id FAILED: $msg" 'ERROR'
        Write-Result $id @{ ok = $false; error = $msg }
    } finally {
        Set-LabProgressFile $null
        Remove-Item (Join-Path $Out "$id.progress") -Force -ErrorAction SilentlyContinue
    }
}

# ---------------------------------------------------------------- startup
Write-LabLog "labworker starting"
New-Item -ItemType Directory -Force -Path $In, $Out | Out-Null
try {
    foreach ($m in (Restore-LabVaults)) { Send-LabEvent $m }
} catch {
    Send-LabEvent "Vault restore at startup failed: $($_.Exception.Message)" 'error'
}
Send-LabEvent "labworker online on $env:COMPUTERNAME"

# ---------------------------------------------------------------- main loop
$lastClean = Get-Date
while ($true) {
    try {
        Get-ChildItem $In -Filter '*.json' -File -ErrorAction SilentlyContinue |
            Sort-Object LastWriteTime | ForEach-Object { Invoke-Job $_ }
        if (((Get-Date) - $lastClean).TotalHours -ge 1) {
            Get-ChildItem $Out, $In -File -ErrorAction SilentlyContinue |
                Where-Object { $_.LastWriteTime -lt (Get-Date).AddDays(-1) } | Remove-Item -Force -ErrorAction SilentlyContinue
            $lastClean = Get-Date
        }
    } catch {
        Write-LabLog "worker loop: $($_.Exception.Message)" 'ERROR'
    }
    Start-Sleep -Seconds 2
}
