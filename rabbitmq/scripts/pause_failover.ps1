#requires -Version 5.1
# Сценарий отказоустойчивости: пауза контейнера-лидера кворумной очереди orders.q.
# Пауза (docker pause) замораживает процессы точно так же, как пауза ВМ:
# TCP-соединения остаются открытыми, но узел перестаёт отвечать.
#
# Использование:
#   .\pause_failover.ps1                  # пауза лидера
#   .\pause_failover.ps1 -Action stop     # жёсткий отказ (docker stop)
#   .\pause_failover.ps1 -SkipConsumer    # без запуска потребителя
param(
    [ValidateSet("pause", "stop")][string]$Action = "pause",
    [switch]$SkipConsumer
)

$ErrorActionPreference = "Continue"

. (Join-Path (Split-Path -Parent (Split-Path -Parent $PSScriptRoot)) 'scripts\_env.ps1')
Import-LabEnv
$rabbitUser = Get-LabEnvValue -Name 'RABBITMQ_USER'
$rabbitPass = Get-LabEnvValue -Name 'RABBITMQ_PASS'

$root      = Split-Path -Parent $PSScriptRoot
$logDir    = Join-Path (Split-Path -Parent (Split-Path -Parent $PSScriptRoot)) "logs\rabbitmq"
$tag       = if ($Action -eq "pause") { "pause" } else { "stop" }
$narrative = Join-Path $logDir ("20-" + $tag + "-scenario.txt")
$consumerOut = Join-Path $logDir ("20-" + $tag + "-consumer-stdout.txt")

New-Item -ItemType Directory -Force -Path $logDir | Out-Null
if (Test-Path $narrative) { Remove-Item $narrative -Force }
if (Test-Path $consumerOut) { Remove-Item $consumerOut -Force }

function Say {
    param([string]$Text)
    $line = "[{0}] {1}" -f (Get-Date -Format "HH:mm:ss.fff"), $Text
    $line | Out-File -FilePath $narrative -Append -Encoding utf8
    Write-Host $line
}

function Save {
    param([string]$Name, [scriptblock]$Body)
    $path = Join-Path $logDir $Name
    $raw = & $Body *>&1 | Out-String
    $raw | Out-File -FilePath $path -Encoding utf8
    return $raw
}

function Get-QuorumStatus {
    param([string]$Container)
    $txt = (docker exec $Container rabbitmq-queues quorum_status orders.q --formatter json 2>&1 | Out-String)
    $i = $txt.IndexOf("[")
    $j = $txt.LastIndexOf("]")
    if ($i -lt 0 -or $j -le $i) { return $null }
    try { return ($txt.Substring($i, $j - $i + 1) | ConvertFrom-Json) } catch { return $null }
}

function Get-LeaderNode {
    param([string]$Container)
    $line = docker exec $Container rabbitmqctl list_queues name leader 2>&1 |
        Where-Object { $_ -match "^orders\.q\s" } | Select-Object -First 1
    if (-not $line) { return $null }
    $m = [regex]::Match($line.ToString(), "rabbit@[A-Za-z0-9\-]+")
    if ($m.Success) { return $m.Value.Trim() }
    return $null
}

# ---------------------------------------------------------------- подготовка
Say "СЦЕНАРИЙ: $Action. Папка логов: $logDir"

$consumer = $null
if (-not $SkipConsumer) {
    $py = (Get-Command python).Source
    $consumer = Start-Process -FilePath $py `
        -ArgumentList "-u", "demo_consumer.py", "5673", "0", "20" `
        -WorkingDirectory (Join-Path $root "scripts") `
        -RedirectStandardOutput $consumerOut `
        -RedirectStandardError ($consumerOut + ".err") `
        -WindowStyle Hidden -PassThru
    Say "Медленный потребитель запущен: PID=$($consumer.Id), порт 5673 (rabbit2), задержка 20 мс"
    Start-Sleep -Seconds 12
}

$before = Save "21-queue-before-$tag.txt" {
    "== list_queues ПЕРЕД отказом =="
    docker exec lab17-rabbit1 rabbitmqctl list_queues name type messages messages_ready messages_unacknowledged consumers leader members
    ""
    "== quorum_status ПЕРЕД отказом (json) =="
    docker exec lab17-rabbit1 rabbitmq-queues quorum_status orders.q --formatter json
}
Say "Состояние до отказа зафиксировано (21-queue-before-$tag.txt)"

$leaderNode = Get-LeaderNode -Container "lab17-rabbit1"
if (-not $leaderNode) { throw "Не удалось определить лидера orders.q" }
$leaderContainer = "lab17-" + $leaderNode.Replace("rabbit@", "")
Say "Лидер очереди: $leaderNode ($leaderContainer)"
$survivor = @("lab17-rabbit1", "lab17-rabbit2", "lab17-rabbit3") |
    Where-Object { $_ -ne $leaderContainer } | Select-Object -First 1
Say "Узел для наблюдения за кластером: $survivor"

$qsBefore = Get-QuorumStatus -Container $leaderContainer
$termBefore = ($qsBefore | Where-Object { $_.'Node Name' -eq $leaderNode }).Term
Say "Raft term до отказа: $termBefore"

# Management API опубликован на host-порту каждого узла: 15672/15673/15674.
$apiPorts = @{ "lab17-rabbit1" = 15672; "lab17-rabbit2" = 15673; "lab17-rabbit3" = 15674 }
$apiLeader  = $apiPorts[$leaderContainer]
$apiSurvivor = $apiPorts[$survivor]

Save "21b-http-api-queue-before-$tag.json" {
    "== HTTP API /api/queues/%2F/orders.q ПЕРЕД отказом (порт $apiLeader) =="
    curl.exe -s -u "${rabbitUser}:${rabbitPass}" "http://127.0.0.1:$apiLeader/api/queues/%2F/orders.q"
}
Say "Метрики API до отказа сохранены (21b, порт $apiLeader)"

# ---------------------------------------------------------------- отказ
$sw = [System.Diagnostics.Stopwatch]::StartNew()
Say "ВЫПОЛНЯЕМ: docker $Action $leaderContainer"
$out = docker $Action $leaderContainer 2>&1 | Out-String
$sw.Stop()
$tAction = $sw.Elapsed.TotalSeconds
Say ("Команда docker {0} завершена за {1:N2} с: {2}" -f $Action, $tAction, $out.Trim())

# ---------------------------------------------------------------- новый лидер
$stamp = Get-Date
$newLeader = $null
$termAfter = $null
$elapsed = $null
for ($i = 1; $i -le 120; $i++) {
    $qs = Get-QuorumStatus -Container $survivor
    if ($qs) {
        $leaderRec = $qs | Where-Object { $_.'Raft State' -eq "leader" } | Select-Object -First 1
        if ($leaderRec -and $leaderRec.'Node Name' -ne $leaderNode) {
            $newLeader = $leaderRec.'Node Name'
            $termAfter = $leaderRec.Term
            $elapsed = ((Get-Date) - $stamp).TotalSeconds
            Say ("НОВЫЙ ЛИДЕР: {0}, term {1} -> {2}, обнаружен через {3:N2} с после отказа" -f $newLeader, $termBefore, $termAfter, $elapsed)
            break
        }
    }
    Start-Sleep -Milliseconds 500
}
if (-not $newLeader) { Say "ОШИБКА: новый лидер не появился за 60 с" }

Save "22-quorum-status-after-$tag.json.txt" {
    "== quorum_status сразу после отказа ($Action $leaderContainer) =="
    docker exec $survivor rabbitmq-queues quorum_status orders.q --formatter json
    ""
    "== то же в табличном виде =="
    docker exec $survivor rabbitmq-queues quorum_status orders.q
}
Say "quorum_status после отказа сохранён (22-quorum-status-after-$tag.json.txt)"

$clusterAfter = Save "23-cluster-status-after-$tag.txt" {
    "== cluster_status после отказа ($Action $leaderContainer) =="
    docker exec $survivor rabbitmqctl cluster_status
}
$runNodes = ([regex]::Matches($clusterAfter, "(?m)^rabbit@rabbit\d\s*$")).Count
Say "cluster_status сохранён; строк rabbit@rabbitN в выводе: $runNodes"

Start-Sleep -Seconds 5
$during = Save "24-queue-during-$tag.txt" {
    "== list_queues ВО ВРЕМЯ отказа =="
    docker exec $survivor rabbitmqctl list_queues name type messages messages_ready messages_unacknowledged consumers leader members
    ""
    "== HTTP API /api/queues/%2F/orders.q — метрики во время отказа (порт $apiSurvivor) =="
    curl.exe -s -u "${rabbitUser}:${rabbitPass}" "http://127.0.0.1:$apiSurvivor/api/queues/%2F/orders.q"
}
Say "Состояние во время отказа сохранено (24-queue-during-$tag.txt)"

# ---------------------------------------------------------------- возврат
$sw2 = [System.Diagnostics.Stopwatch]::StartNew()
if ($Action -eq "pause") {
    Say "ВЫПОЛНЯЕМ: docker unpause $leaderContainer"
    docker unpause $leaderContainer 2>&1 | Out-String | ForEach-Object { Say ("unpause: " + $_.Trim()) }
} else {
    Say "ВЫПОЛНЯЕМ: docker start $leaderContainer"
    docker start $leaderContainer 2>&1 | Out-String | ForEach-Object { Say ("start: " + $_.Trim()) }
}

$healthyAt = $null
for ($i = 1; $i -le 180; $i++) {
    $st = docker inspect --format "{{.State.Health.Status}}" $leaderContainer 2>&1 | Out-String
    if ($st.Trim() -eq "healthy") {
        $healthyAt = $sw2.Elapsed.TotalSeconds
        Say ("Узел {0} снова healthy через {1:N2} с" -f $leaderContainer, $healthyAt)
        break
    }
    Start-Sleep -Seconds 1
}
if (-not $healthyAt) { Say "ОШИБКА: узел не стал healthy за 180 с" }

$memberAt = $null
for ($i = 1; $i -le 120; $i++) {
    $qs = Get-QuorumStatus -Container $survivor
    if ($qs) {
        $rec = $qs | Where-Object { $_.'Node Name' -eq $leaderNode }
        $states = ($qs | ForEach-Object { $_.'Raft State' }) -join ","
        if ($rec -and $rec.'Raft State' -notin @("noconnection", "candidate", "leader")) {
            $memberAt = $sw2.Elapsed.TotalSeconds
            Say ("Узел {0} вернулся в Raft как follower через {1:N2} с (состояния: {2})" -f $leaderNode, $memberAt, $states)
            break
        }
    }
    Start-Sleep -Seconds 1
}

$qsAfter = Get-QuorumStatus -Container $survivor
foreach ($rec in $qsAfter) {
    Say ("  после возврата: {0} = {1}, term {2}, last log {3}, commit {4}" -f $rec.'Node Name', $rec.'Raft State', $rec.Term, $rec.'Last Log Index', $rec.'Commit Index')
}

Save "25-quorum-status-after-recovery-$tag.json.txt" {
    "== quorum_status ПОСЛЕ возврата узла =="
    docker exec $survivor rabbitmq-queues quorum_status orders.q --formatter json
}
Save "26-cluster-status-after-recovery-$tag.txt" {
    "== cluster_status ПОСЛЕ возврата узла =="
    docker exec $survivor rabbitmqctl cluster_status
}
Save "27-queue-after-recovery-$tag.txt" {
    "== list_queues ПОСЛЕ возврата =="
    docker exec $survivor rabbitmqctl list_queues name type messages messages_ready messages_unacknowledged consumers leader members
}
Save "28-http-api-queue-after-recovery-$tag.json" {
    "== HTTP API /api/queues/%2F/orders.q (метрики deliver/ack/redeliver), порт $apiSurvivor =="
    curl.exe -s -u "${rabbitUser}:${rabbitPass}" "http://127.0.0.1:$apiSurvivor/api/queues/%2F/orders.q"
}
Say "Финальные состояния сохранены (25..28)"

if ($consumer) {
    $alive = -not $consumer.HasExited
    Say "Потребитель жив: $alive, PID=$($consumer.Id)"
    if (-not $consumer.HasExited) { Stop-Process -Id $consumer.Id -Force }
    Start-Sleep -Seconds 1
    $lines = Get-Content $consumerOut -ErrorAction SilentlyContinue
    Say ("Строк в логе потребителя: {0}; последняя: {1}" -f $lines.Count, ($lines | Select-Object -Last 1))
}

Say ("ИТОГО: обнаружение нового лидера {0:N2} с, healthy {1:N2} с, возврат в Raft {2:N2} с" -f $elapsed, $healthyAt, $memberAt)
