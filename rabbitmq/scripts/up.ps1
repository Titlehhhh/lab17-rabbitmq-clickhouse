#requires -Version 5.1
# Поднимает 3 узла RabbitMQ и собирает их в кластер.
# Идемпотентен: повторный запуск не ломает уже собранный кластер.
$ErrorActionPreference = "Stop"

. (Join-Path (Split-Path -Parent (Split-Path -Parent $PSScriptRoot)) 'scripts\_env.ps1')
Import-LabEnv

$root = Split-Path -Parent $PSScriptRoot
Set-Location $root

Write-Host "== Проверка Docker =="
docker info --format '{{.ServerVersion}} | {{.OperatingSystem}} | {{.OSType}}' | Out-Host
if ($LASTEXITCODE -ne 0) {
    throw "Docker daemon недоступен. Запустите Docker Desktop и повторите."
}

Write-Host "== docker compose up =="
docker compose up -d --wait
if ($LASTEXITCODE -ne 0) {
    throw "docker compose up завершился с ошибкой. Смотрите 'docker compose logs'."
}

function Join-RabbitNode {
    param(
        [Parameter(Mandatory = $true)][string]$Container,
        [Parameter(Mandatory = $true)][string]$Seed
    )
    Write-Host "== join $Container -> $Seed =="
    $out = docker exec $Container rabbitmqctl join_cluster $Seed 2>&1 | Out-String
    $code = $LASTEXITCODE
    Write-Host $out.Trim()
    if ($code -ne 0 -and $out -notmatch 'already_member') {
        throw "Не удалось присоединить $Container к $Seed (exit $code)."
    }
}

Join-RabbitNode -Container "lab17-rabbit2" -Seed "rabbit@rabbit1"
Join-RabbitNode -Container "lab17-rabbit3" -Seed "rabbit@rabbit1"

# Новые очереди в vhost "/" по умолчанию кворумные (дублирует rabbitmq.conf, но наглядно).
docker exec lab17-rabbit1 rabbitmqctl update_vhost_metadata / --default-queue-type quorum | Out-Host

Write-Host "== cluster_status =="
docker exec lab17-rabbit1 rabbitmqctl cluster_status | Out-Host

Write-Host ""
Write-Host "Готово. Management UI: http://127.0.0.1:15672"
Write-Host "Логин и пароль — значения RABBITMQ_USER / RABBITMQ_PASS из вашего .env."
Write-Host "Проверка: .\scripts\verify.ps1"
