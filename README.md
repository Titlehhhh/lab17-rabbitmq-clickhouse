# lab17: RabbitMQ + ClickHouse

Лабораторный стенд №17 по двум курсам:

- **RabbitMQ** (курс «Большие данные») — кластер из трёх узлов с кворумной
  очередью, паузой и остановкой лидера, отказом узла с потребителем.
- **ClickHouse** (курс «СК БД») — кластер 2 шарда × 2 реплики и ClickHouse
  Keeper на трёх узлах, поднимаемый на Hyper-V.

Здесь только скрипты и конфиги стенда. Отчётов, логов прогонов, скриншотов и
секретов в репозитории нет.

## Структура

```
lab17-rabbitmq-clickhouse/
├─ .env.example              # образец переменных окружения
├─ scripts/_env.ps1          # общий загрузчик .env для PowerShell
├─ rabbitmq/
│  ├─ docker-compose.yml     # 3 узла RabbitMQ, порты только на 127.0.0.1
│  ├─ rabbitmq.conf          # общий конфиг узлов
│  └─ scripts/
│     ├─ up.ps1              # поднять контейнеры и собрать кластер
│     ├─ verify.ps1/.py      # проверки кластера и кворумной очереди
│     ├─ demo_producer.py    # публикация заказов с publisher confirms
│     ├─ demo_consumer.py    # потребитель с manual ack и задержкой
│     ├─ pause_failover.ps1  # пауза/остановка лидера, замеры
│     └─ requirements.txt    # pika
└─ vm/
   ├─ 01-create-vms.ps1          # Hyper-V: коммутатор, NAT, 7 ВМ
   ├─ 02-wait-ready.ps1          # ожидание ICMP/SSH/cloud-init
   ├─ 03-install-clickhouse.ps1  # установка ClickHouse/Keeper по SSH
   ├─ 04-verify-cluster.ps1      # проверка топологии и репликации
   ├─ 05-failover-scenarios.ps1  # сценарии отказов
   └─ clickhouse/                # шаблоны node/keeper/users.xml
```

## Требования

- Windows 11, PowerShell 5.1
- Docker Desktop (для RabbitMQ)
- Python 3.10+ и `pip install -r rabbitmq/scripts/requirements.txt`
- Hyper-V и права администратора (только для стенда ClickHouse)

## Быстрый старт: RabbitMQ

```powershell
# 1. Секреты — только в .env, он не коммитится
Copy-Item .env.example .env
notepad .env    # задайте RABBITMQ_USER и RABBITMQ_PASS

# 2. Поднять три узла (из папки rabbitmq) и собрать кластер
cd rabbitmq
docker compose --env-file ..\.env up -d --wait
.\scripts\up.ps1

# 3. Проверки
python .\scripts\verify.py
```

`up.ps1` и `verify.ps1` сами читают `.env` из корня репозитория.
Management UI: http://127.0.0.1:15672 (логин и пароль — из `.env`).

Демонстрация публикации и потребления (скрипты берут учётку из окружения):

```powershell
$env:RABBITMQ_USER = 'labadmin'
$env:RABBITMQ_PASS = '<ваш пароль>'
python .\scripts\demo_producer.py 5672 1000
python .\scripts\demo_consumer.py 5673 0 20
```

Сценарий отказа лидера: `.\scripts\pause_failover.ps1` (пауза) или
`.\scripts\pause_failover.ps1 -Action stop` (жёсткая остановка).

## ClickHouse на Hyper-V (experimental)

> **Experimental.** Скрипты `vm\01…05` написаны и разобраны, но на чистой
> машине не прогонялись: ВМ не создавались, прогонов нет. Считайте это
> заготовкой автоматизации, а не проверенным продуктом.

Порядок строго по номерам:

1. `01-create-vms.ps1` — от администратора. Создаёт внутренний коммутатор
   `lab17-int`, NAT `192.168.77.0/24` и 7 ВМ (4 ClickHouse + 3 Keeper).
2. `02-wait-ready.ps1` — ждёт загрузку Ubuntu и cloud-init.
3. `03-install-clickhouse.ps1` — ставит ClickHouse 26.8 из официального
   репозитория и раскладывает конфиги.
4. `04-verify-cluster.ps1` — 20+ проверок: топология, Keeper, репликация.
5. `05-failover-scenarios.ps1` — пауза реплики, пауза Keeper, потеря кворума,
   жёсткое выключение узла.

Требования: Hyper-V, права администратора, ~14 ГБ RAM и ~200 ГБ диска на
хост-машине (4 ВМ × 3 ГБ + 3 ВМ × 1 ГБ, диски 40/20 ГБ). Базовый образ
`vm\images\ubuntu-26.04-base.vhdx` в репозиторий не входит — подготовьте его
сами (Ubuntu cloud image, преобразованный в VHDX).

### SSH-ключ

Приватный ключ не коммитится, в `.gitignore` исключены `vm/ssh/`, `*.vhdx`,
`.env` и логи. Ключ создаётся локально:

```powershell
ssh-keygen -t ed25519 -f .\vm\ssh\lab17_key -N '""'
```

Публичная часть (`lab17_key.pub`) попадёт в cloud-init при создании ВМ.
Если ключ лежит в другом месте, передайте путь параметром `-KeyPath`
(есть у `03`, `04`, `05`).

## Безопасность

- Пароли и логины — только в `.env` (образец — `.env.example`); `.env`
  исключён из git.
- Порты RabbitMQ опубликованы на `127.0.0.1`, стенд недоступен из сети.
- SSH-ключи и образы дисков не коммитятся.

## Лицензия

MIT, см. [LICENSE](LICENSE).
