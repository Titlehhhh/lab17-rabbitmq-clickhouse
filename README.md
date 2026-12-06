# lab17

Скрипты и конфигурации кластера RabbitMQ из лабораторного проекта №17.

## Структура

```
lab17-rabbitmq-clickhouse/
├─ .env.example
├─ scripts/
│  └─ _env.py
└─ rabbitmq/
   ├─ docker-compose.yml
   ├─ rabbitmq.conf
   └─ scripts/
      ├─ up.py
      ├─ verify.py
      ├─ demo_producer.py
      ├─ demo_consumer.py
      ├─ pause_failover.py
      └─ requirements.txt
```

## Лицензия

MIT, см. [LICENSE](LICENSE).
