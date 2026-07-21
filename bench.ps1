[CmdletBinding()]
param(
    [Alias('Runtime')]
    [ValidateSet('docker', 'podman')]
    [string]$Engine = 'docker',

    [ValidateRange(1, 4096)]
    [int]$Connections = 256,

    [ValidateRange(0, 256)]
    [int]$Threads = 0,

    [ValidatePattern('^\d+[smh]$')]
    [string]$Duration = '30s',

    [ValidatePattern('^\d+[smh]$')]
    [string]$WarmupDuration = '10s',

    [switch]$SkipWarmup,

    [switch]$NoLatency,

    [ValidateRange(20, 80)]
    [int]$ServerCpuPercent = 60,

    [string]$ServerCpus,
    [string]$WrkCpus,
    [string]$Path = '/plaintext',
    [string]$MachineName = 'podman-machine-default',

    [switch]$TuneMachine,

    [ValidateRange(0, 1048576)]
    [int]$MachineMemoryMB = 0,

    [switch]$NoBuild,
    [switch]$KeepContainers
)

$ErrorActionPreference = 'Stop'
Set-StrictMode -Version Latest

$ProjectRoot = $PSScriptRoot
$ServiceImage = 'localhost/volga-bench:latest'
$WrkImage = 'localhost/volga-wrk:latest'
$RunId = "volga-bench-$PID"
$NetworkName = $RunId
$ServiceName = "$RunId-server"
$ResultsRoot = Join-Path $ProjectRoot 'bench-results'
$RunTimestamp = Get-Date -Format 'yyyyMMdd-HHmmss'
$RunDirectory = Join-Path $ResultsRoot $RunTimestamp
$NetworkCreated = $false
$ServiceCreated = $false

function Invoke-ContainerEngine {
    param(
        [Parameter(Mandatory)]
        [string[]]$EngineArgs,
        [switch]$Capture
    )

    $previousErrorAction = $ErrorActionPreference
    try {
        # Windows PowerShell turns native stderr into ErrorRecord objects.
        $ErrorActionPreference = 'Continue'
        if ($Capture) {
            $output = @(& $Engine @EngineArgs 2>&1)
            $exitCode = $LASTEXITCODE
        }
        else {
            & $Engine @EngineArgs
            $exitCode = $LASTEXITCODE
        }
    }
    finally {
        $ErrorActionPreference = $previousErrorAction
    }

    if ($exitCode -ne 0) {
        if ($Capture) {
            throw "$Engine $($EngineArgs -join ' ') failed:`n$($output -join "`n")"
        }
        throw "$Engine $($EngineArgs -join ' ') failed with exit code $exitCode"
    }
    if ($Capture) {
        return ($output -join "`n")
    }
}

function Expand-CpuSet {
    param([Parameter(Mandatory)][string]$CpuSet)

    $result = [System.Collections.Generic.List[int]]::new()
    foreach ($part in $CpuSet.Split(',')) {
        $token = $part.Trim()
        if ($token -match '^(\d+)$') {
            $result.Add([int]$Matches[1])
        }
        elseif ($token -match '^(\d+)-(\d+)$') {
            $first = [int]$Matches[1]
            $last = [int]$Matches[2]
            if ($last -lt $first) {
                throw "Invalid CPU range '$token'."
            }
            foreach ($cpu in $first..$last) {
                $result.Add($cpu)
            }
        }
        else {
            throw "Invalid CPU set '$CpuSet'. Expected a list such as '0-3,8,9'."
        }
    }

    return @($result | Sort-Object -Unique)
}

function Get-AutomaticCpuSets {
    param([Parameter(Mandatory)][int]$VmCpuCount)

    $topologyOutput = $null
    try {
        $topologyOutput = Invoke-ContainerEngine -Capture -EngineArgs @(
            'run', '--rm', '--entrypoint', 'lscpu', $WrkImage,
            '-p=CPU,CORE,SOCKET'
        )
    }
    catch {
        Write-Warning 'Could not read CPU topology; falling back to a logical CPU split.'
    }

    $cpuGroups = @()
    if ($topologyOutput) {
        $topology = foreach ($line in ($topologyOutput -split "`r?`n")) {
            if ($line -match '^\s*(\d+),(\d+),(\d+)\s*$') {
                [pscustomobject]@{
                    Cpu = [int]$Matches[1]
                    CoreKey = "$($Matches[3]):$($Matches[2])"
                }
            }
        }

        $cpuGroups = @(
            $topology |
                Group-Object CoreKey |
                ForEach-Object { ,@($_.Group.Cpu | Sort-Object) } |
                Sort-Object { $_[0] }
        )
    }

    if ($cpuGroups.Count -lt 2) {
        $cpuGroups = foreach ($cpu in 0..($VmCpuCount - 1)) {
            ,@($cpu)
        }
    }

    if ($cpuGroups.Count -lt 2) {
        throw 'At least two CPUs are required to isolate the server and wrk.'
    }

    $serverGroupCount = [Math]::Floor($cpuGroups.Count * $ServerCpuPercent / 100)
    $serverGroupCount = [Math]::Max(1, [Math]::Min($cpuGroups.Count - 1, $serverGroupCount))

    $server = @($cpuGroups[0..($serverGroupCount - 1)] | ForEach-Object { $_ })
    $load = @($cpuGroups[$serverGroupCount..($cpuGroups.Count - 1)] | ForEach-Object { $_ })

    return [pscustomobject]@{
        Server = (($server | Sort-Object) -join ',')
        Wrk = (($load | Sort-Object) -join ',')
        TopologyAware = [bool]$topologyOutput
    }
}

function Wait-ForService {
    param([Parameter(Mandatory)][string]$Url)

    $deadline = (Get-Date).AddSeconds(30)
    while ((Get-Date) -lt $deadline) {
        $previousErrorAction = $ErrorActionPreference
        try {
            $ErrorActionPreference = 'SilentlyContinue'
            $null = & $Engine run --rm --network $NetworkName `
                --entrypoint /bin/busybox $WrkImage `
                wget -q -T 1 -O /dev/null $Url 2>&1
            $probeExitCode = $LASTEXITCODE
        }
        finally {
            $ErrorActionPreference = $previousErrorAction
        }
        if ($probeExitCode -eq 0) {
            return
        }
        Start-Sleep -Milliseconds 500
    }

    Write-Host 'Server logs:'
    & $Engine logs $ServiceName
    throw 'Volga did not become ready within 30 seconds.'
}

if (-not (Get-Command $Engine -ErrorAction SilentlyContinue)) {
    throw "$Engine is not available on PATH. Install/start it or use -Engine podman."
}

if ([string]::IsNullOrWhiteSpace($Path)) {
    throw 'Path cannot be empty.'
}
if (-not $Path.StartsWith('/')) {
    $Path = "/$Path"
}
if ([bool]$ServerCpus -xor [bool]$WrkCpus) {
    throw 'Specify both -ServerCpus and -WrkCpus, or omit both for automatic allocation.'
}

try {
    if ($TuneMachine -and $Engine -ne 'podman') {
        throw '-TuneMachine is available only with -Engine podman. Configure Docker Desktop resources in its settings.'
    }

    if ($TuneMachine) {
        $hostCpuCount = [Environment]::ProcessorCount
        Write-Host "Restarting '$MachineName' with $hostCpuCount host logical CPUs..."
        $previousErrorAction = $ErrorActionPreference
        try {
            $ErrorActionPreference = 'SilentlyContinue'
            $null = & $Engine machine stop $MachineName 2>&1
        }
        finally {
            $ErrorActionPreference = $previousErrorAction
        }

        $setArgs = @('machine', 'set', '--cpus', "$hostCpuCount")
        if ($MachineMemoryMB -gt 0) {
            $setArgs += @('--memory', "$MachineMemoryMB")
        }
        $setArgs += $MachineName
        Invoke-ContainerEngine -EngineArgs $setArgs
        Invoke-ContainerEngine -EngineArgs @('machine', 'start', $MachineName)
    }

    if ($Engine -eq 'podman') {
        $infoJson = Invoke-ContainerEngine -Capture -EngineArgs @('info', '--format', 'json')
        $engineInfo = $infoJson | ConvertFrom-Json
        $vmCpuCount = [int]$engineInfo.host.cpus
    }
    else {
        $cpuOutput = Invoke-ContainerEngine -Capture -EngineArgs @('info', '--format', '{{.NCPU}}')
        $vmCpuCount = [int]$cpuOutput.Trim()
    }
    if ($vmCpuCount -lt 2) {
        throw "$Engine exposes only $vmCpuCount CPU. At least two are required."
    }

    if (-not $NoBuild) {
        Write-Host 'Building Volga image...'
        Invoke-ContainerEngine -EngineArgs @(
            'build', '--tag', $ServiceImage, '--file',
            (Join-Path $ProjectRoot 'Dockerfile'), $ProjectRoot
        )

        Write-Host 'Building wrk image...'
        Invoke-ContainerEngine -EngineArgs @(
            'build', '--tag', $WrkImage, '--file',
            (Join-Path $ProjectRoot 'bench\wrk.Dockerfile'), $ProjectRoot
        )
    }

    $topologyAware = $false
    if ($ServerCpus -and $WrkCpus) {
        $serverCpuList = @(Expand-CpuSet $ServerCpus)
        $wrkCpuList = @(Expand-CpuSet $WrkCpus)
    }
    else {
        $allocation = Get-AutomaticCpuSets -VmCpuCount $vmCpuCount
        $ServerCpus = $allocation.Server
        $WrkCpus = $allocation.Wrk
        $topologyAware = $allocation.TopologyAware
        $serverCpuList = @(Expand-CpuSet $ServerCpus)
        $wrkCpuList = @(Expand-CpuSet $WrkCpus)
    }

    $overlap = @($serverCpuList | Where-Object { $_ -in $wrkCpuList })
    if ($overlap.Count -gt 0) {
        throw "Server and wrk CPU sets overlap: $($overlap -join ',')."
    }
    $invalidCpu = @($serverCpuList + $wrkCpuList | Where-Object { $_ -ge $vmCpuCount })
    if ($invalidCpu.Count -gt 0) {
        throw "CPU set references unavailable CPUs. $Engine has CPUs 0-$($vmCpuCount - 1)."
    }

    if ($Threads -eq 0) {
        $Threads = $wrkCpuList.Count
    }
    if ($Connections -lt $Threads) {
        throw "Connections ($Connections) must be greater than or equal to wrk threads ($Threads)."
    }

    $latencyArgs = @()
    if (-not $NoLatency) {
        $latencyArgs += '--latency'
    }

    Write-Host "$Engine CPUs:    $vmCpuCount"
    Write-Host "Volga CPUs:    $ServerCpus"
    Write-Host "wrk CPUs:      $WrkCpus ($Threads threads)"

    Invoke-ContainerEngine -EngineArgs @('network', 'create', $NetworkName)
    $NetworkCreated = $true

    $serviceId = Invoke-ContainerEngine -Capture -EngineArgs @(
        'run', '--detach', '--name', $ServiceName,
        '--network', $NetworkName, '--network-alias', 'volga',
        '--cpuset-cpus', $ServerCpus,
        '--ulimit', 'nofile=1048576:1048576',
        '--pids-limit', '-1',
        $ServiceImage
    )
    $ServiceCreated = $true
    Write-Host "Volga container: $serviceId"

    $url = "http://volga:7878$Path"
    Write-Host 'Waiting for Volga...'
    Wait-ForService -Url $url

    if ($SkipWarmup) {
        Write-Host 'Skipping warmup.'
    }
    else {
        Write-Host "Warming up for $WarmupDuration..."
        $warmupArgs = @(
            'run', '--rm', '--network', $NetworkName,
            '--cpuset-cpus', $WrkCpus,
            '--ulimit', 'nofile=1048576:1048576',
            '--pids-limit', '-1',
            $WrkImage, '-t', "$Threads", '-c', "$Connections",
            '-d', $WarmupDuration, '--timeout', '2s'
        )
        $warmupArgs += $latencyArgs
        $warmupArgs += $url
        Invoke-ContainerEngine -EngineArgs $warmupArgs
    }

    New-Item -ItemType Directory -Force -Path $RunDirectory | Out-Null
    $reportPath = Join-Path $RunDirectory 'wrk.txt'
    $metadataPath = Join-Path $RunDirectory 'metadata.json'

    $metadata = [ordered]@{
        timestamp = (Get-Date).ToString('o')
        engine = $Engine
        engineVersion = (Invoke-ContainerEngine -Capture -EngineArgs @('--version'))
        hostLogicalCpus = [Environment]::ProcessorCount
        vmLogicalCpus = $vmCpuCount
        topologyAwareAllocation = $topologyAware
        serverCpus = $ServerCpus
        wrkCpus = $WrkCpus
        wrkThreads = $Threads
        connections = $Connections
        latencyEnabled = -not [bool]$NoLatency
        warmupSkipped = [bool]$SkipWarmup
        warmupDuration = $(if ($SkipWarmup) { $null } else { $WarmupDuration })
        duration = $Duration
        url = $url
        serviceImage = $ServiceImage
        wrkImage = $WrkImage
    }
    $metadata | ConvertTo-Json | Set-Content -Encoding utf8 $metadataPath

    Write-Host "Running benchmark for $Duration..."
    $benchmarkArgs = @(
        'run', '--rm', '--network', $NetworkName,
        '--cpuset-cpus', $WrkCpus,
        '--ulimit', 'nofile=1048576:1048576',
        '--pids-limit', '-1',
        $WrkImage, '-t', "$Threads", '-c', "$Connections",
        '-d', $Duration, '--timeout', '2s'
    )
    $benchmarkArgs += $latencyArgs
    $benchmarkArgs += $url
    & $Engine @benchmarkArgs 2>&1 | Tee-Object -FilePath $reportPath
    if ($LASTEXITCODE -ne 0) {
        throw "wrk failed with exit code $LASTEXITCODE."
    }

    Write-Host "Results: $RunDirectory"
}
finally {
    if (-not $KeepContainers) {
        $previousErrorAction = $ErrorActionPreference
        try {
            $ErrorActionPreference = 'SilentlyContinue'
            if ($ServiceCreated) {
                $null = & $Engine rm --force $ServiceName 2>&1
            }
            if ($NetworkCreated) {
                $null = & $Engine network rm $NetworkName 2>&1
            }
        }
        finally {
            $ErrorActionPreference = $previousErrorAction
        }
    }
    else {
        Write-Host "Kept container '$ServiceName' and network '$NetworkName'."
    }
}
