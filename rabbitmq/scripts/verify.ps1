#requires -Version 5.1
# Базовые проверки кластера RabbitMQ 4.4.x и кворумной очереди.
# Для 4.4: quorum_status читаем в JSON (ANSI-таблица не годится для логов),
# лидера берём из list_queues, схему метаданных — из feature flags (Khepri).
$ErrorActionPreference = "Stop"

Write-Host "== cluster_status (rabbit1, json) =="
$cluster = docker exec lab17-rabbit1 rabbitmqctl cluster_status --formatter json 2>&1 | Out-String
$ci = $cluster.IndexOf("{"); $cj = $cluster.LastIndexOf("}")
if ($ci -ge 0 -and $cj -gt $ci) {
    $c = $cluster.Substring($ci, $cj - $ci + 1) | ConvertFrom-Json
    Write-Host ("running_nodes : " + ($c.running_nodes -join ", "))
    Write-Host ("disk_nodes    : " + ($c.disk_nodes -join ", "))
    foreach ($n in $c.versions.PSObject.Properties) {
        Write-Host ("version       : {0} = RabbitMQ {1} / Erlang {2}" -f $n.Name, $n.Value.rabbitmq_version, $n.Value.erlang_version)
    }
    $alarms = if ($c.alarms.Count -eq 0) { "(none)" } else { $c.alarms -join ", " }
    Write-Host ("alarms        : " + $alarms)
    $khepri = $c.feature_flags | Where-Object { $_.name -eq "khepri_db" }
    Write-Host ("khepri_db     : " + $khepri.state)
}

Write-Host ""
Write-Host "== list_queues name type messages consumers leader =="
docker exec lab17-rabbit1 rabbitmqctl list_queues name type messages consumers leader | Out-Host

Write-Host ""
Write-Host "== quorum_status orders.q --formatter json =="
$q = docker exec lab17-rabbit1 rabbitmq-queues quorum_status orders.q --formatter json 2>&1 | Out-String
if ($LASTEXITCODE -ne 0) {
    Write-Host "Очередь orders.q ещё не создана. Сначала запустите demo_producer.py."
} else {
    Write-Host $q.Trim()
}

Write-Host ""
Write-Host "== HTTP API overview =="
try {
    . (Join-Path (Split-Path -Parent (Split-Path -Parent $PSScriptRoot)) 'scripts\_env.ps1')
    Import-LabEnv
    $user = Get-LabEnvValue -Name 'RABBITMQ_USER'
    $pass = Get-LabEnvValue -Name 'RABBITMQ_PASS'
    $overview = curl.exe -s -u "${user}:${pass}" http://127.0.0.1:15672/api/overview | ConvertFrom-Json
    $overview | Select-Object rabbitmq_version, cluster_name, erlang_version | Format-List | Out-Host
} catch {
    Write-Host "HTTP API недоступен: $($_.Exception.Message)"
}
