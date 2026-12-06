#Requires -Version 5.1
<#
    Шаг 4: проверка собранного кластера ClickHouse.

    Проверяет:
      1. SSH и версию ClickHouse на каждом узле;
      2. system.clusters — 2 шарда x 2 реплики;
      3. Keeper: ruok/mntr по 4-буквенным командам на всех 3 узлах;
      4. system.zookeeper — узел видит координацию;
      5. создание БД/таблиц ReplicatedMergeTree + Distributed через ON CLUSTER;
      6. вставку через Distributed и чтение со всех узлов;
      7. internal_replication=true (по счётчикам, без двойной записи);
      8. репликацию прямой вставки на вторую реплику шарда;
      9. system.replicas — нет readonly, очередь пуста.

    Права администратора НЕ нужны.
    Код возврата: 0 — все проверки прошли, 1 — есть FAIL.

    Запуск:
        powershell -ExecutionPolicy Bypass -File vm\04-verify-cluster.ps1
#>
[CmdletBinding()]
param(
    [string]$KeyPath = '',
    [string]$User = 'lab',
    [int]$TimeoutSec = 60,
    [switch]$KeepData
)

$ErrorActionPreference = 'Stop'

$Root   = Split-Path -Parent $PSScriptRoot
$LogDir = Join-Path $PSScriptRoot 'logs'
if (-not $KeyPath) { $KeyPath = Join-Path $PSScriptRoot 'ssh\lab17_key' }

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

$null = New-Item -ItemType Directory -Force -Path $LogDir
$LogFile = Join-Path $LogDir ('verify-' + (Get-Date -Format 'yyyyMMdd-HHmmss') + '.log')

if (-not (Test-Path $KeyPath)) { throw "Не найден SSH-ключ: $KeyPath" }

$sshOpts = @(
    '-i', $KeyPath,
    '-o', 'StrictHostKeyChecking=no',
    '-o', 'UserKnownHostsFile=NUL',
    '-o', 'ConnectTimeout=10',
    '-o', 'ServerAliveInterval=15',
    '-o', 'BatchMode=yes'
)

$script:Checks = New-Object System.Collections.ArrayList

function Write-Line {
    param([string]$Text, [string]$Color = 'Gray')
    Write-Host $Text -ForegroundColor $Color
    Add-Content -Path $LogFile -Value $Text -Encoding UTF8
}

function Add-Check {
    param([string]$Name, [bool]$Ok, [string]$Detail = '')
    $status = if ($Ok) { 'OK' } else { 'FAIL' }
    $color  = if ($Ok) { 'Green' } else { 'Red' }
    $line = '[{0}] {1}' -f $status, $Name
    if ($Detail) { $line += " — $Detail" }
    Write-Line $line $color
    $null = $script:Checks.Add([pscustomobject]@{ Name = $Name; Ok = $Ok; Detail = $Detail })
}

function Invoke-Ssh {
    param([string]$Ip, [string]$Command, [int]$Timeout = 30)
    $out = & ssh.exe @sshOpts "$User@$Ip" $Command 2>&1
    $code = $LASTEXITCODE
    $text = (@($out) | Where-Object { $null -ne $_ } | ForEach-Object { [string]$_ }) -join "`n"
    return [pscustomobject]@{ Code = $code; Out = $text.Trim() }
}

function Invoke-Ch {
    param([string]$Ip, [string]$Sql, [int]$Timeout = 30)
    $b64 = [Convert]::ToBase64String([Text.Encoding]::UTF8.GetBytes($Sql))
    $cmd = "echo $b64 | base64 -d | timeout $Timeout clickhouse-client --multiquery --format TSV"
    return Invoke-Ssh -Ip $Ip -Command $cmd -Timeout $Timeout
}

function Get-Ruok {
    param([string]$Ip)
    $cmd = 'timeout 3 bash -c "exec 3<>/dev/tcp/127.0.0.1/9181; printf ruok >&3; cat <&3"'
    $r = Invoke-Ssh -Ip $Ip -Command $cmd
    return $r.Out.Trim()
}

function Get-MntrState {
    param([string]$Ip)
    $cmd = 'timeout 3 bash -c "exec 3<>/dev/tcp/127.0.0.1/9181; printf mntr\n >&3; cat <&3" | grep zk_server_state | awk "{print \$2}"'
    $r = Invoke-Ssh -Ip $Ip -Command $cmd
    return $r.Out.Trim()
}

Write-Line ('=' * 72) 'DarkCyan'
Write-Line 'Проверка кластера ClickHouse lab17' 'Cyan'
Write-Line ("Журнал: {0}" -f $LogFile) 'DarkGray'
Write-Line ('=' * 72) 'DarkCyan'

# --- 1. SSH и версия ------------------------------------------------------------
Write-Line ''
Write-Line '1. Узлы ClickHouse: SSH и версия' 'Cyan'
$versions = @{}
foreach ($v in $ChVms) {
    $r = Invoke-Ch -Ip $v.Ip -Sql 'SELECT version()' -Timeout $TimeoutSec
    $ok = ($r.Code -eq 0 -and $r.Out -match '^\d+\.\d+')
    if ($ok) { $versions[$v.Name] = $r.Out }
    Add-Check ("$($v.Name) отвечает") $ok ($(if ($ok) { "version $($r.Out)" } else { $r.Out }))
}
$verList = @($versions.Values | Sort-Object -Unique)
Add-Check 'Версия ClickHouse одинаковая на всех узлах' ($verList.Count -eq 1) (($verList -join ', '))

# --- 2. system.clusters ---------------------------------------------------------
Write-Line ''
Write-Line '2. Топология system.clusters' 'Cyan'
$clustersSql = "SELECT shard_num, replica_num, host_name, is_local FROM system.clusters WHERE cluster = 'cluster_2S_2R' ORDER BY shard_num, replica_num"
$r = Invoke-Ch -Ip '192.168.77.11' -Sql $clustersSql -Timeout $TimeoutSec
$rows = @()
if ($r.Code -eq 0) {
    $rows = @($r.Out -split "`n" | Where-Object { $_.Trim() } | ForEach-Object { ,($_ -split "`t") })
}
$shards = @($rows | ForEach-Object { $_[0] } | Sort-Object -Unique)
$replicaCount = $rows.Count
Add-Check 'Кластер cluster_2S_2R виден' ($r.Code -eq 0 -and $rows.Count -gt 0) ("узлов: $replicaCount")
Add-Check 'Два шарда' ($shards.Count -eq 2) ("шарды: " + ($shards -join ', '))
Add-Check 'Четыре реплики (2 x 2)' ($replicaCount -eq 4) ("строк: $replicaCount")

# --- 3. Keeper 4lw --------------------------------------------------------------
Write-Line ''
Write-Line '3. ClickHouse Keeper: 4-буквенные команды' 'Cyan'
$keeperStates = @{}
foreach ($k in $KeeperVms) {
    $ruok = Get-Ruok -Ip $k.Ip
    $state = Get-MntrState -Ip $k.Ip
    $keeperStates[$k.Name] = $state
    Add-Check ("$($k.Name) ruok") ($ruok -eq 'imok') ("ответ: '$ruok'")
    Add-Check ("$($k.Name) mntr") ($state -match 'leader|follower') ("state: '$state'")
}
$leaders = @($keeperStates.Values | Where-Object { $_ -eq 'leader' }).Count
Add-Check 'В кворуме ровно один лидер' ($leaders -eq 1) ("лидеров: $leaders")

# --- 4. system.zookeeper --------------------------------------------------------
Write-Line ''
Write-Line '4. Связь ClickHouse с Keeper (system.zookeeper)' 'Cyan'
foreach ($v in $ChVms) {
    $r = Invoke-Ch -Ip $v.Ip -Sql "SELECT count() FROM system.zookeeper WHERE path = '/'" -Timeout $TimeoutSec
    Add-Check ("$($v.Name) видит / в Keeper") ($r.Code -eq 0 -and [int]$r.Out -gt 0) ("записей: $($r.Out)")
}

# --- 5. Тестовая схема ----------------------------------------------------------
Write-Line ''
Write-Line '5. Создание БД и таблиц через ON CLUSTER' 'Cyan'
$ddl = @"
CREATE DATABASE IF NOT EXISTS lab17 ON CLUSTER cluster_2S_2R;
DROP TABLE IF EXISTS lab17.verify_events ON CLUSTER cluster_2S_2R;
DROP TABLE IF EXISTS lab17.verify_events_dist ON CLUSTER cluster_2S_2R;
CREATE TABLE lab17.verify_events ON CLUSTER cluster_2S_2R
(
    id UInt64,
    src String,
    ts DateTime
)
ENGINE = ReplicatedMergeTree('/clickhouse/tables/{shard}/lab17/verify_events', '{replica}')
ORDER BY id;
CREATE TABLE lab17.verify_events_dist ON CLUSTER cluster_2S_2R
AS lab17.verify_events
ENGINE = Distributed('cluster_2S_2R', 'lab17', 'verify_events', rand());
"@
$r = Invoke-Ch -Ip '192.168.77.11' -Sql $ddl -Timeout $TimeoutSec
Add-Check 'DDL ON CLUSTER выполнен' ($r.Code -eq 0) ($(if ($r.Code -ne 0) { $r.Out } else { 'ok' }))

Start-Sleep -Seconds 2
$r = Invoke-Ch -Ip '192.168.77.11' -Sql "SELECT count() FROM system.tables WHERE database = 'lab17' AND name IN ('verify_events','verify_events_dist')" -Timeout $TimeoutSec
Add-Check 'Таблицы созданы на всех узлах' ($r.Code -eq 0 -and [int]$r.Out -eq 2) ("найдено таблиц: $($r.Out)")

# --- 6. Вставка и чтение --------------------------------------------------------
Write-Line ''
Write-Line '6. Вставка через Distributed и чтение' 'Cyan'
$insertSql = "INSERT INTO lab17.verify_events_dist SELECT number, 'verify', now() FROM numbers(1000)"
$r = Invoke-Ch -Ip '192.168.77.11' -Sql $insertSql -Timeout $TimeoutSec
Add-Check 'Вставка 1000 строк через Distributed' ($r.Code -eq 0) ($(if ($r.Code -ne 0) { $r.Out } else { 'ok' }))

Start-Sleep -Seconds 2
$r = Invoke-Ch -Ip '192.168.77.11' -Sql 'SELECT count() FROM lab17.verify_events_dist' -Timeout $TimeoutSec
$distCount = 0
if ($r.Code -eq 0) { $distCount = [int64]$r.Out }
Add-Check 'Distributed показывает ровно 1000 строк' ($r.Code -eq 0 -and $distCount -eq 1000) ("count = $distCount")

# internal_replication=true: Distributed не дублирует, а полный счёт по всем репликам = 2000
$perNode = @{}
$sumLocal = [int64]-1
$deadline = (Get-Date).AddSeconds(60)
do {
    foreach ($v in $ChVms) {
        $r = Invoke-Ch -Ip $v.Ip -Sql "SELECT count() FROM lab17.verify_events" -Timeout $TimeoutSec
        if ($r.Code -eq 0 -and $r.Out -match '^\d+$') { $perNode[$v.Name] = [int64]$r.Out }
        else { $perNode[$v.Name] = [int64]-1 }
    }
    $sumLocal = ($perNode.Values | Measure-Object -Sum).Sum
    $pairsOk = ($perNode['ch-01'] -eq $perNode['ch-03']) -and ($perNode['ch-02'] -eq $perNode['ch-04']) -and
               ($perNode['ch-01'] -ge 0) -and ($perNode['ch-02'] -ge 0)
    if ($sumLocal -eq 2 * $distCount -and $pairsOk) { break }
    Start-Sleep -Seconds 2
} while ((Get-Date) -lt $deadline)

foreach ($v in $ChVms) {
    Add-Check ("$($v.Name) local count") ($perNode[$v.Name] -ge 0) ("$($perNode[$v.Name])")
}
Add-Check 'internal_replication=true (нет двойной вставки)' ($sumLocal -eq 2 * $distCount) ("сумма по 4 узлам: $sumLocal при Distributed=$distCount")

# Пары реплик должны совпадать
Add-Check 'Реплики шарда 1 совпадают' ($perNode['ch-01'] -eq $perNode['ch-03'] -and $perNode['ch-01'] -ge 0) ("ch-01=$($perNode['ch-01']) ch-03=$($perNode['ch-03'])")
Add-Check 'Реплики шарда 2 совпадают' ($perNode['ch-02'] -eq $perNode['ch-04'] -and $perNode['ch-02'] -ge 0) ("ch-02=$($perNode['ch-02']) ch-04=$($perNode['ch-04'])")

# --- 7. Репликация прямой вставки ----------------------------------------------
Write-Line ''
Write-Line '7. Прямая вставка на ch-02 и её появление на ch-04' 'Cyan'
$r = Invoke-Ch -Ip '192.168.77.12' -Sql "INSERT INTO lab17.verify_events VALUES (1000001, 'direct', now())" -Timeout $TimeoutSec
Add-Check 'Вставка напрямую в ch-02' ($r.Code -eq 0) ($(if ($r.Code -ne 0) { $r.Out } else { 'ok' }))

$replicated = $false
for ($i = 0; $i -lt 20; $i++) {
    $r = Invoke-Ch -Ip '192.168.77.14' -Sql "SELECT count() FROM lab17.verify_events WHERE id = 1000001" -Timeout $TimeoutSec
    if ($r.Code -eq 0 -and [int]$r.Out -eq 1) { $replicated = $true; break }
    Start-Sleep -Seconds 1
}
Add-Check 'Строка доехала до ch-04' $replicated ''

# --- 8. system.replicas ---------------------------------------------------------
Write-Line ''
Write-Line '8. Состояние реплик (system.replicas)' 'Cyan'
$replSql = "SELECT hostName(), is_readonly, queue_size, absolute_delay FROM clusterAllReplicas('cluster_2S_2R', system.replicas) WHERE database = 'lab17' AND table = 'verify_events' ORDER BY hostName()"
$replOk = $false
$replLines = @()
$deadline = (Get-Date).AddSeconds(60)
do {
    $r = Invoke-Ch -Ip '192.168.77.11' -Sql $replSql -Timeout $TimeoutSec
    $replLines = @($r.Out -split "`n" | Where-Object { $_.Trim() })
    $replOk = ($r.Code -eq 0 -and $replLines.Count -eq 4)
    if ($replOk) {
        foreach ($line in $replLines) {
            $f = $line -split "`t"
            if ($f.Count -lt 3 -or $f[1] -ne '0' -or [int64]$f[2] -ne 0) { $replOk = $false; break }
        }
    }
    if ($replOk) { break }
    Start-Sleep -Seconds 2
} while ((Get-Date) -lt $deadline)

foreach ($line in $replLines) { Write-Line ("    " + $line) 'DarkGray' }
Add-Check 'Все реплики активны, очередь пуста' $replOk ("строк: $($replLines.Count)")

# --- 9. Уборка ------------------------------------------------------------------
if (-not $KeepData) {
    Write-Line ''
    $r = Invoke-Ch -Ip '192.168.77.11' -Sql "DROP DATABASE IF EXISTS lab17 ON CLUSTER cluster_2S_2R SYNC" -Timeout $TimeoutSec
    Write-Line ("Уборка тестовой БД lab17: " + $(if ($r.Code -eq 0) { 'ok' } else { $r.Out })) 'DarkGray'
} else {
    Write-Line 'Тестовая БД lab17 оставлена (-KeepData)' 'DarkGray'
}

# --- Итог -----------------------------------------------------------------------
$failed = @($script:Checks | Where-Object { -not $_.Ok })
Write-Line ''
Write-Line ('=' * 72) 'DarkCyan'
if ($failed.Count -eq 0) {
    Write-Line ("ИТОГ: OK — {0} проверок пройдено." -f $script:Checks.Count) 'Green'
    Write-Line "Журнал: $LogFile" 'DarkGray'
    exit 0
} else {
    Write-Line ("ИТОГ: FAIL — {0} из {1} проверок не прошли:" -f $failed.Count, $script:Checks.Count) 'Red'
    foreach ($f in $failed) { Write-Line ("  - " + $f.Name) 'Red' }
    Write-Line "Журнал: $LogFile" 'DarkGray'
    exit 1
}
