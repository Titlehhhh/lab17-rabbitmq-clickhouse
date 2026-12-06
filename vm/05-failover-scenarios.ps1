#Requires -Version 5.1
<#
    Шаг 5: сценарии отказов ClickHouse на стенде lab17 (Hyper-V + SSH).

    Сценарии (-Scenario):
      pause-ch03       пауза ВМ ch-03, запись во вторую реплику, возврат и SYNC
      pause-keeper01   пауза keeper-01, кворум 2/3, DDL и запись продолжаются
      lose-quorum      пауза keeper-01 + keeper-02, деградация DDL, возврат
      hard-stop-ch04   Stop-VM -TurnOff ch-04, работа через ch-02, догонка

    Скрипт сам создаёт vm\logs\scenario-<имя>-<дата>\
    и складывает туда снимки до/во время/после, лог и summary.txt.

    ТРЕБУЮТСЯ ПРАВА АДМИНИСТРАТОРА (Hyper-V: Suspend-VM/Resume-VM/Stop-VM).
    SSH-часть работает под пользователем lab по ключу vm\ssh\lab17_key.

    Примеры:
        powershell -ExecutionPolicy Bypass -File vm\05-failover-scenarios.ps1 -Scenario pause-ch03
        powershell -ExecutionPolicy Bypass -File vm\05-failover-scenarios.ps1 -Scenario lose-quorum
#>
[CmdletBinding()]
param(
    [ValidateSet('pause-ch03', 'pause-keeper01', 'lose-quorum', 'hard-stop-ch04')]
    [string]$Scenario = 'pause-ch03',
    [string]$KeyPath = '',
    [string]$User = 'lab',
    [int]$SyncTimeoutSec = 180,
    [int]$WaitSshSec = 300
)

$ErrorActionPreference = 'Stop'

# --- Проверка прав --------------------------------------------------------------
$identity  = [Security.Principal.WindowsIdentity]::GetCurrent()
$principal = New-Object Security.Principal.WindowsPrincipal($identity)
if (-not $principal.IsInRole([Security.Principal.WindowsBuiltInRole]::Administrator)) {
    Write-Host 'Нужны права администратора: сценарии управляют ВМ через Hyper-V.' -ForegroundColor Red
    Write-Host 'Запусти PowerShell от имени администратора и повтори команду.' -ForegroundColor Yellow
    exit 2
}

if (-not (Get-Command Suspend-VM -ErrorAction SilentlyContinue)) {
    Write-Host 'Модуль Hyper-V не найден.' -ForegroundColor Red
    exit 2
}

$Root = Split-Path -Parent $PSScriptRoot
if (-not $KeyPath) { $KeyPath = Join-Path $PSScriptRoot 'ssh\lab17_key' }
if (-not (Test-Path $KeyPath)) { throw "Не найден SSH-ключ: $KeyPath" }

$ChVms = @(
    @{ Name='ch-01'; Ip='192.168.77.11'; Shard='01'; Replica='01' },
    @{ Name='ch-02'; Ip='192.168.77.12'; Shard='02'; Replica='01' },
    @{ Name='ch-03'; Ip='192.168.77.13'; Shard='01'; Replica='02' },
    @{ Name='ch-04'; Ip='192.168.77.14'; Shard='02'; Replica='02' }
)
$KeeperVms = @(
    @{ Name='keeper-01'; Ip='192.168.77.21' },
    @{ Name='keeper-02'; Ip='192.168.77.22' },
    @{ Name='keeper-03'; Ip='192.168.77.23' }
)
$AllVms = @($ChVms) + @($KeeperVms)

$ChIp  = @{ 'ch-01'='192.168.77.11'; 'ch-02'='192.168.77.12'; 'ch-03'='192.168.77.13'; 'ch-04'='192.168.77.14' }
$KpIp  = @{ 'keeper-01'='192.168.77.21'; 'keeper-02'='192.168.77.22'; 'keeper-03'='192.168.77.23' }

$LogRoot = Join-Path $PSScriptRoot 'logs'
$RunDir  = Join-Path $LogRoot ('scenario-' + $Scenario + '-' + (Get-Date -Format 'yyyyMMdd-HHmmss'))
$null = New-Item -ItemType Directory -Force -Path $RunDir
$RunLog  = Join-Path $RunDir 'run.log'
$StartTime = Get-Date

$Utf8NoBom = New-Object System.Text.UTF8Encoding($false)

function Write-Log {
    param([string]$Message, [string]$Color = 'Gray')
    $line = '{0} {1}' -f (Get-Date -Format 'HH:mm:ss'), $Message
    Write-Host $line -ForegroundColor $Color
    [System.IO.File]::AppendAllText($RunLog, $line + "`r`n", $Utf8NoBom)
}

function Save-TextArtifact {
    param([string]$Name, [string]$Text)
    $path = Join-Path $RunDir $Name
    [System.IO.File]::WriteAllText($path, $Text, $Utf8NoBom)
    return $path
}

# --- SSH / ClickHouse -----------------------------------------------------------
$sshOpts = @(
    '-i', $KeyPath,
    '-o', 'StrictHostKeyChecking=no',
    '-o', 'UserKnownHostsFile=NUL',
    '-o', 'ConnectTimeout=5',
    '-o', 'ServerAliveInterval=15',
    '-o', 'ServerAliveCountMax=3',
    '-o', 'BatchMode=yes'
)

function Invoke-Ssh {
    param([string]$Ip, [string]$Command)
    $out = & ssh.exe @sshOpts "$User@$Ip" $Command 2>&1
    $code = $LASTEXITCODE
    $text = (@($out) | Where-Object { $null -ne $_ } | ForEach-Object { [string]$_ }) -join "`n"
    return [pscustomobject]@{ Code = $code; Out = $text.Trim() }
}

function Invoke-Ch {
    param([string]$Ip, [string]$Sql, [int]$Timeout = 30)
    $b64 = [Convert]::ToBase64String([Text.Encoding]::UTF8.GetBytes($Sql))
    $cmd = "echo $b64 | base64 -d | timeout $Timeout clickhouse-client --multiquery --format TSV"
    return Invoke-Ssh -Ip $Ip -Command $cmd
}

function Get-LocalCount {
    param([string]$Ip, [string]$Table = 'failover_events')
    $r = Invoke-Ch -Ip $Ip -Sql "SELECT count() FROM lab17.$Table" -Timeout 20
    if ($r.Code -eq 0 -and $r.Out -match '^\d+$') { return [int64]$r.Out }
    return [int64]-1
}

function Get-DistCount {
    $r = Invoke-Ch -Ip $ChIp['ch-01'] -Sql 'SELECT count() FROM lab17.failover_events_dist' -Timeout 20
    if ($r.Code -eq 0 -and $r.Out -match '^\d+$') { return [int64]$r.Out }
    return [int64]-1
}

function Get-Ruok {
    param([string]$Ip)
    $cmd = 'timeout 3 bash -c "exec 3<>/dev/tcp/127.0.0.1/9181; printf ruok >&3; cat <&3"'
    $r = Invoke-Ssh -Ip $Ip -Command $cmd
    return $r.Out.Trim()
}

function Wait-SshUp {
    param([string]$Ip, [int]$TimeoutSec)
    $deadline = (Get-Date).AddSeconds($TimeoutSec)
    while ((Get-Date) -lt $deadline) {
        & ssh.exe @sshOpts "$User@$Ip" 'true' 2>$null | Out-Null
        if ($LASTEXITCODE -eq 0) { return $true }
        Start-Sleep -Seconds 5
    }
    return $false
}

function Wait-ClickHouseUp {
    param([string]$Ip, [int]$TimeoutSec = 120)
    $deadline = (Get-Date).AddSeconds($TimeoutSec)
    while ((Get-Date) -lt $deadline) {
        $r = Invoke-Ch -Ip $Ip -Sql 'SELECT 1' -Timeout 10
        if ($r.Code -eq 0 -and $r.Out -eq '1') { return $true }
        Start-Sleep -Seconds 3
    }
    return $false
}

function Wait-ReplicaCaughtUp {
    param([string]$Ip, [int]$TimeoutSec)
    $deadline = (Get-Date).AddSeconds($TimeoutSec)
    $last = ''
    while ((Get-Date) -lt $deadline) {
        $r = Invoke-Ch -Ip $Ip -Sql "SELECT is_readonly, queue_size, absolute_delay FROM system.replicas WHERE database = 'lab17' AND table = 'failover_events'" -Timeout 15
        if ($r.Code -eq 0 -and $r.Out) {
            $last = $r.Out
            $f = $r.Out -split "`t"
            if ($f.Count -ge 3 -and $f[0] -eq '0' -and [int64]$f[1] -eq 0) { return $true }
        }
        Start-Sleep -Seconds 2
    }
    Write-Log ("  последнее состояние реплики: '$last'") 'DarkYellow'
    return $false
}

# --- Hyper-V --------------------------------------------------------------------
function Suspend-LabVm {
    param([string]$Name)
    try {
        Suspend-VM -Name $Name -ErrorAction Stop
        return 'suspended'
    } catch {
        Write-Log ("Suspend-VM {0} не удался: {1}" -f $Name, $_.Exception.Message) 'Yellow'
        Write-Log '  fallback: Stop-VM -TurnOff (жёсткая остановка)' 'Yellow'
        Stop-VM -Name $Name -TurnOff -Force -ErrorAction Stop
        return 'stopped'
    }
}

function Restore-LabVm {
    param([string]$Name)
    $vm = Get-VM -Name $Name -ErrorAction SilentlyContinue
    if (-not $vm) { throw "ВМ $Name не найдена" }
    switch ($vm.State.ToString()) {
        'Running' { return }
        'Paused'  { Resume-VM -Name $Name -ErrorAction Stop }
        'Saved'   { Start-VM -Name $Name -ErrorAction Stop }
        'Off'     { Start-VM -Name $Name -ErrorAction Stop }
        default   { Start-VM -Name $Name -ErrorAction Stop }
    }
}

function Get-VmStateSafe {
    param([string]$Name)
    $vm = Get-VM -Name $Name -ErrorAction SilentlyContinue
    if ($vm) { return $vm.State.ToString() }
    return 'NotFound'
}

# --- Результаты и артефакты -----------------------------------------------------
$script:Results = New-Object System.Collections.ArrayList

function Add-Result {
    param([string]$Name, [bool]$Ok, [string]$Detail = '', [double]$Seconds = -1)
    $status = if ($Ok) { 'OK' } else { 'FAIL' }
    $line = '[{0}] {1}' -f $status, $Name
    if ($Seconds -ge 0) { $line += (' ({0:N1} c)' -f $Seconds) }
    if ($Detail) { $line += ' — ' + $Detail }
    $color = if ($Ok) { 'Green' } else { 'Red' }
    Write-Log $line $color
    $null = $script:Results.Add([pscustomobject]@{
        Name = $Name; Ok = $Ok; Detail = $Detail; Seconds = $Seconds
    })
}

function Save-Snapshot {
    param([string]$Name)
    $lines = New-Object System.Collections.ArrayList
    $null = $lines.Add(('scenario={0} snapshot={1} at={2:o}' -f $Scenario, $Name, (Get-Date)))
    $dc = Get-DistCount
    $null = $lines.Add("distributed_count=$dc")
    foreach ($v in $ChVms) {
        $c = Get-LocalCount -Ip $v.Ip
        $null = $lines.Add(("local[{0}]={1}" -f $v.Name, $c))
        $ri = Invoke-Ch -Ip $v.Ip -Sql "SELECT is_readonly, queue_size, absolute_delay FROM system.replicas WHERE database = 'lab17' AND table = 'failover_events'" -Timeout 10
        $null = $lines.Add(("replicas[{0}]={1}" -f $v.Name, $(if ($ri.Out) { $ri.Out } else { 'no-answer' })))
    }
    foreach ($k in $KeeperVms) {
        $ruok = Get-Ruok -Ip $k.Ip
        $null = $lines.Add(("keeper[{0}]={1}" -f $k.Name, $(if ($ruok) { $ruok } else { 'no-answer' })))
    }
    $null = $lines.Add('vm_states:')
    foreach ($v in $AllVms) { $null = $lines.Add(("  {0}={1}" -f $v.Name, (Get-VmStateSafe $v.Name))) }
    $text = ($lines -join "`r`n")
    $path = Save-TextArtifact -Name ($Name + '.txt') -Text $text
    Write-Log ("Снимок: {0} (Distributed={1})" -f $path, $dc) 'DarkGray'
    return $text
}

function Ensure-Schema {
    $ddl = @"
CREATE DATABASE IF NOT EXISTS lab17 ON CLUSTER cluster_2S_2R;
CREATE TABLE IF NOT EXISTS lab17.failover_events ON CLUSTER cluster_2S_2R
(
    id UInt64,
    src String,
    ts DateTime
)
ENGINE = ReplicatedMergeTree('/clickhouse/tables/{shard}/lab17/failover_events', '{replica}')
ORDER BY id;
CREATE TABLE IF NOT EXISTS lab17.failover_events_dist ON CLUSTER cluster_2S_2R
AS lab17.failover_events
ENGINE = Distributed('cluster_2S_2R', 'lab17', 'failover_events', rand());
"@
    return Invoke-Ch -Ip $ChIp['ch-01'] -Sql $ddl -Timeout 60
}

$script:IdBase = [int64]([DateTimeOffset]::UtcNow.ToUnixTimeSeconds()) * 100000
$script:ProbeSuffix = Get-Date -Format 'yyyyMMddHHmmss'
function Insert-Batch {
    param([int]$Count, [string]$Tag)
    $from = $script:IdBase
    $script:IdBase += $Count
    $sql = "INSERT INTO lab17.failover_events_dist SELECT number + $from, '$Tag', now() FROM numbers($Count)"
    return Invoke-Ch -Ip $ChIp['ch-01'] -Sql $sql -Timeout 30
}

# --- Начало ---------------------------------------------------------------------
Write-Log ('=' * 72) 'DarkCyan'
Write-Log "Сценарий: $Scenario" 'Cyan'
Write-Log "Артефакты: $RunDir" 'Cyan'
Write-Log ('=' * 72) 'DarkCyan'

# Все ВМ должны быть живы до начала
$notUp = @()
foreach ($v in $AllVms) {
    if (-not (Wait-SshUp -Ip $v.Ip -TimeoutSec 20)) { $notUp += $v.Name }
}
if ($notUp.Count -gt 0) {
    Write-Log ("Не отвечают: {0}. Сначала поднимите стенд и выполните 03/04." -f ($notUp -join ', ')) 'Red'
    exit 3
}

$schema = Ensure-Schema
if ($schema.Code -ne 0) {
    Write-Log "Не удалось создать схему lab17: $($schema.Out)" 'Red'
    exit 3
}
Write-Log 'Схема lab17.failover_events + failover_events_dist готова' 'DarkGray'

$null = Save-Snapshot '00-initial'

try {
    switch ($Scenario) {

        'pause-ch03' {
            $before = Get-DistCount
            $i = Insert-Batch -Count 1000 -Tag 'before-pause'
            Add-Result 'Запись перед паузой ch-03' ($i.Code -eq 0) '1000 строк'

            $sw = [Diagnostics.Stopwatch]::StartNew()
            $mode = Suspend-LabVm -Name 'ch-03'
            Start-Sleep -Seconds 3
            Add-Result "ch-03 выведена из строя ($mode)" ((Get-VmStateSafe 'ch-03') -ne 'Running') ("state=" + (Get-VmStateSafe 'ch-03'))

            $null = Save-Snapshot '01-during'

            $tIns = [Diagnostics.Stopwatch]::StartNew()
            $i = Insert-Batch -Count 2000 -Tag 'during-pause'
            $tIns.Stop()
            Add-Result 'Вставка 2000 строк при паузе ch-03' ($i.Code -eq 0) $i.Out $tIns.Elapsed.TotalSeconds

            $after = Get-DistCount
            Add-Result 'Distributed count вырос' ($after -eq ($before + 3000)) ("$before -> $after")

            $c01 = Get-LocalCount -Ip $ChIp['ch-01']
            Add-Result 'ch-01 (вторая реплика) отдаёт данные' ($c01 -gt 0) ("count=$c01")

            $ssh03 = Invoke-Ssh -Ip $ChIp['ch-03'] -Command 'true'
            Add-Result 'ch-03 недоступна по SSH во время паузы' ($ssh03.Code -ne 0) ("code=$($ssh03.Code)")

            $null = Save-Snapshot '02-during-late'

            $tr = [Diagnostics.Stopwatch]::StartNew()
            Restore-LabVm -Name 'ch-03'
            $up = Wait-SshUp -Ip $ChIp['ch-03'] -TimeoutSec $WaitSshSec
            if ($up) { $up = Wait-ClickHouseUp -Ip $ChIp['ch-03'] -TimeoutSec 120 }
            Add-Result 'ch-03 вернулась и отвечает по SSH' $up ("{0:N1} c" -f $tr.Elapsed.TotalSeconds)

            if ($up) {
                $sync = Invoke-Ch -Ip $ChIp['ch-03'] -Sql 'SYSTEM SYNC REPLICA lab17.failover_events' -Timeout ([math]::Max(30, $SyncTimeoutSec))
                $caught = Wait-ReplicaCaughtUp -Ip $ChIp['ch-03'] -TimeoutSec $SyncTimeoutSec
                Add-Result 'SYSTEM SYNC REPLICA: очередь ch-03 пуста' $caught ''

                $c03 = Get-LocalCount -Ip $ChIp['ch-03']
                Add-Result 'Реплики шарда 1 сошлись' ($c03 -eq $c01 -and $c03 -gt 0) ("ch-01=$c01 ch-03=$c03")
            }
            $null = Save-Snapshot '03-after'
            break
        }

        'pause-keeper01' {
            $null = Insert-Batch -Count 500 -Tag 'before-keeper-pause'
            $sw = [Diagnostics.Stopwatch]::StartNew()
            $mode = Suspend-LabVm -Name 'keeper-01'
            Start-Sleep -Seconds 5
            Add-Result "keeper-01 выведен из строя ($mode)" ((Get-VmStateSafe 'keeper-01') -ne 'Running') ''

            $ok2 = (Get-Ruok -Ip $KpIp['keeper-02']) -eq 'imok'
            $ok3 = (Get-Ruok -Ip $KpIp['keeper-03']) -eq 'imok'
            Add-Result 'Кворум 2/3: keeper-02 и keeper-03 живы' ($ok2 -and $ok3) ("k2=$ok2 k3=$ok3")

            $before = Get-DistCount
            $t = [Diagnostics.Stopwatch]::StartNew()
            $i = Insert-Batch -Count 1000 -Tag 'keeper-down'
            $t.Stop()
            Add-Result 'Вставка при одном живом Keeper-кворуме' ($i.Code -eq 0) $i.Out $t.Elapsed.TotalSeconds

            $after = Get-DistCount
            Add-Result 'Данные записались' ($after -eq ($before + 1000)) ("$before -> $after")

            $ddl = "CREATE TABLE IF NOT EXISTS lab17.keeper_probe_$($script:ProbeSuffix) ON CLUSTER cluster_2S_2R (id UInt64) ENGINE = MergeTree ORDER BY id"
            $d = Invoke-Ch -Ip $ChIp['ch-01'] -Sql $ddl -Timeout 30
            Add-Result 'DDL ON CLUSTER при 2/3 Keeper' ($d.Code -eq 0) ($(if ($d.Code -ne 0) { $d.Out } else { 'ok' }))

            $null = Save-Snapshot '01-during'

            $tr = [Diagnostics.Stopwatch]::StartNew()
            Restore-LabVm -Name 'keeper-01'
            $up = Wait-SshUp -Ip $KpIp['keeper-01'] -TimeoutSec $WaitSshSec
            $recovered = $false
            for ($i = 0; $i -lt 30; $i++) {
                if ((Get-Ruok -Ip $KpIp['keeper-01']) -eq 'imok') { $recovered = $true; break }
                Start-Sleep -Seconds 2
            }
            Add-Result 'keeper-01 вернулся в кворум' ($up -and $recovered) ("{0:N1} c" -f $tr.Elapsed.TotalSeconds)
            $null = Save-Snapshot '02-after'
            break
        }

        'lose-quorum' {
            $null = Insert-Batch -Count 500 -Tag 'before-quorum-loss'
            $m1 = Suspend-LabVm -Name 'keeper-01'
            $m2 = Suspend-LabVm -Name 'keeper-02'
            Start-Sleep -Seconds 5
            Add-Result 'keeper-01 и keeper-02 выведены' (((Get-VmStateSafe 'keeper-01') -ne 'Running') -and ((Get-VmStateSafe 'keeper-02') -ne 'Running')) ("$m1 / $m2")

            $ruok3 = Get-Ruok -Ip $KpIp['keeper-03']
            Add-Result 'keeper-03 процесс жив, но без кворума' ($ruok3 -eq 'imok') ("ruok='$ruok3'")

            $ddl = "CREATE TABLE IF NOT EXISTS lab17.quorum_probe_$($script:ProbeSuffix) ON CLUSTER cluster_2S_2R (id UInt64) ENGINE = MergeTree ORDER BY id"
            $t = [Diagnostics.Stopwatch]::StartNew()
            $d = Invoke-Ch -Ip $ChIp['ch-01'] -Sql $ddl -Timeout 25
            $t.Stop()
            Add-Result 'DDL ON CLUSTER деградировал (ожидаемо)' ($d.Code -ne 0) ("code=$($d.Code) " + $d.Out) $t.Elapsed.TotalSeconds

            $before = Get-DistCount
            $t = [Diagnostics.Stopwatch]::StartNew()
            $i = Insert-Batch -Count 500 -Tag 'no-quorum'
            $t.Stop()
            $after = Get-DistCount
            $insertDegraded = ($i.Code -ne 0) -or ($after -lt 0) -or ($after -lt ($before + 500))
            Add-Result 'Вставка при потере кворума деградировала' $insertDegraded ("code=$($i.Code), dist $before -> $after") $t.Elapsed.TotalSeconds

            $null = Save-Snapshot '01-during'

            $tr = [Diagnostics.Stopwatch]::StartNew()
            Restore-LabVm -Name 'keeper-01'
            Restore-LabVm -Name 'keeper-02'
            $q1 = $false; $q2 = $false
            for ($i = 0; $i -lt 60; $i++) {
                $q1 = (Get-Ruok -Ip $KpIp['keeper-01']) -eq 'imok'
                $q2 = (Get-Ruok -Ip $KpIp['keeper-02']) -eq 'imok'
                if ($q1 -and $q2) { break }
                Start-Sleep -Seconds 2
            }
            Add-Result 'Оба Keeper вернулись' ($q1 -and $q2) ("{0:N1} c" -f $tr.Elapsed.TotalSeconds)

            # После возврата кворума DDL должен снова проходить
            $recovered = $false
            $lastDdl = ''
            for ($i = 0; $i -lt 30; $i++) {
                $ddl = "CREATE TABLE IF NOT EXISTS lab17.quorum_recovered ON CLUSTER cluster_2S_2R (id UInt64) ENGINE = MergeTree ORDER BY id"
                $d = Invoke-Ch -Ip $ChIp['ch-01'] -Sql $ddl -Timeout 30
                $lastDdl = "code=$($d.Code) " + $d.Out
                if ($d.Code -eq 0) { $recovered = $true; break }
                Start-Sleep -Seconds 3
            }
            Add-Result 'DDL снова проходит после возврата кворума' $recovered $lastDdl

            $null = Save-Snapshot '02-after'
            break
        }

        'hard-stop-ch04' {
            $null = Insert-Batch -Count 500 -Tag 'before-hard-stop'
            $sw = [Diagnostics.Stopwatch]::StartNew()
            Stop-VM -Name 'ch-04' -TurnOff -Force -ErrorAction Stop
            Start-Sleep -Seconds 3
            Add-Result 'ch-04 выключена жёстко (Stop-VM -TurnOff)' ((Get-VmStateSafe 'ch-04') -ne 'Running') ("state=" + (Get-VmStateSafe 'ch-04'))

            $before = Get-DistCount
            $t = [Diagnostics.Stopwatch]::StartNew()
            $i = Insert-Batch -Count 2000 -Tag 'ch04-down'
            $t.Stop()
            Add-Result 'Вставка 2000 строк при выключенной ch-04' ($i.Code -eq 0) $i.Out $t.Elapsed.TotalSeconds

            $after = Get-DistCount
            Add-Result 'Distributed count вырос' ($after -eq ($before + 2000)) ("$before -> $after")

            $c02 = Get-LocalCount -Ip $ChIp['ch-02']
            Add-Result 'Шард 2 жив через ch-02' ($c02 -gt 0) ("ch-02 count=$c02")

            $ssh04 = Invoke-Ssh -Ip $ChIp['ch-04'] -Command 'true'
            Add-Result 'ch-04 недоступна по SSH' ($ssh04.Code -ne 0) ("code=$($ssh04.Code)")

            $null = Save-Snapshot '01-during'

            $tr = [Diagnostics.Stopwatch]::StartNew()
            Start-VM -Name 'ch-04' -ErrorAction Stop
            $up = Wait-SshUp -Ip $ChIp['ch-04'] -TimeoutSec $WaitSshSec
            if ($up) { $up = Wait-ClickHouseUp -Ip $ChIp['ch-04'] -TimeoutSec 180 }
            Add-Result 'ch-04 загрузилась после жёсткого выключения' $up ("{0:N1} c" -f $tr.Elapsed.TotalSeconds)

            if ($up) {
                $sync = Invoke-Ch -Ip $ChIp['ch-04'] -Sql 'SYSTEM SYNC REPLICA lab17.failover_events' -Timeout ([math]::Max(30, $SyncTimeoutSec))
                $caught = Wait-ReplicaCaughtUp -Ip $ChIp['ch-04'] -TimeoutSec $SyncTimeoutSec
                Add-Result 'ch-04 догнала журнал (queue_size=0)' $caught ''

                $c04 = Get-LocalCount -Ip $ChIp['ch-04']
                Add-Result 'Реплики шарда 2 сошлись' ($c04 -eq $c02 -and $c04 -gt 0) ("ch-02=$c02 ch-04=$c04")
            }
            $null = Save-Snapshot '02-after'
            break
        }
    }
}
catch {
    Write-Log ("Ошибка сценария: {0}" -f $_.Exception.Message) 'Red'
    Add-Result 'Сценарий выполнен без исключений' $false $_.Exception.Message
}
finally {
    # Гарантированно возвращаем все ВМ в строй
    Write-Log 'Возврат всех ВМ в рабочее состояние...' 'DarkYellow'
    foreach ($v in $AllVms) {
        $st = Get-VmStateSafe $v.Name
        if ($st -eq 'Off' -or $st -eq 'Paused' -or $st -eq 'Saved') {
            try { Restore-LabVm -Name $v.Name; Write-Log ("  {0}: {1} -> запуск" -f $v.Name, $st) 'DarkYellow' }
            catch { Write-Log ("  {0}: не удалось вернуть: {1}" -f $v.Name, $_.Exception.Message) 'Red' }
        }
    }
}

# --- Итог -----------------------------------------------------------------------
$EndTime = Get-Date
$failed = @($script:Results | Where-Object { -not $_.Ok })
$summary = New-Object System.Collections.ArrayList
$null = $summary.Add(('Сценарий: {0}' -f $Scenario))
$null = $summary.Add(('Начало:   {0:yyyy-MM-dd HH:mm:ss}' -f $StartTime))
$null = $summary.Add(('Конец:    {0:yyyy-MM-dd HH:mm:ss}' -f $EndTime))
$null = $summary.Add(('Длительность: {0:N1} мин' -f ($EndTime - $StartTime).TotalMinutes))
$null = $summary.Add('')
$null = $summary.Add(('Проверок: {0}, успешно: {1}, провалено: {2}' -f $script:Results.Count, ($script:Results.Count - $failed.Count), $failed.Count))
$null = $summary.Add('')
$null = $summary.Add('Результаты:')
foreach ($r in $script:Results) {
    $st = if ($r.Ok) { 'OK  ' } else { 'FAIL' }
    $tail = $r.Name
    if ($r.Seconds -ge 0) { $tail += (' ({0:N1} c)' -f $r.Seconds) }
    if ($r.Detail) { $tail += ' — ' + $r.Detail }
    $null = $summary.Add(("[{0}] {1}" -f $st, $tail))
}
$summaryPath = Save-TextArtifact -Name 'summary.txt' -Text ($summary -join "`r`n")

Write-Log ''
Write-Log ('=' * 72) 'DarkCyan'
if ($failed.Count -eq 0) {
    Write-Log ("ИТОГ: OK — сценарий {0} пройден за {1:N1} мин." -f $Scenario, ($EndTime - $StartTime).TotalMinutes) 'Green'
} else {
    Write-Log ("ИТОГ: FAIL — {0} проверок не прошли." -f $failed.Count) 'Red'
}
Write-Log "Сводка: $summaryPath" 'DarkGray'
Write-Log "Логи:   $RunDir" 'DarkGray'
if ($failed.Count -eq 0) { exit 0 } else { exit 1 }
