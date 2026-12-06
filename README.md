# lab17

Скрипты и конфигурации, использованные при выполнении лабораторного проекта №17:
кластер RabbitMQ и стенд ClickHouse на Hyper-V.

Это не готовый лабораторный стенд и не отчёт — только вспомогательные скрипты.

## Структура

```
lab17-rabbitmq-clickhouse/
├─ .env.example
├─ scripts/_env.ps1
├─ rabbitmq/
│  ├─ docker-compose.yml
│  ├─ rabbitmq.conf
│  └─ scripts/
│     ├─ up.ps1
│     ├─ verify.ps1
│     ├─ verify.py
│     ├─ demo_producer.py
│     ├─ demo_consumer.py
│     ├─ pause_failover.ps1
│     └─ requirements.txt
└─ vm/
   ├─ 01-create-vms.ps1
   ├─ 02-wait-ready.ps1
   ├─ 03-install-clickhouse.ps1
   ├─ 04-verify-cluster.ps1
   ├─ 05-failover-scenarios.ps1
   └─ clickhouse/
      ├─ node-config.xml
      ├─ keeper-config.xml
      └─ users.xml
```

## Лицензия

MIT, см. [LICENSE](LICENSE).
