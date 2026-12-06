# lab17

Скрипты и конфигурации, использованные при выполнении лабораторного проекта №17:
кластер RabbitMQ из трёх узлов с кворумной очередью.

Это не готовый лабораторный стенд и не отчёт — только вспомогательные скрипты.

## Структура

```
lab17-rabbitmq-clickhouse/
├─ .env.example
└─ rabbitmq/
   ├─ docker-compose.yml
   ├─ rabbitmq.conf
   └─ scripts/
      ├─ demo_producer.py
      ├─ demo_consumer.py
      └─ requirements.txt
```

## Лицензия

MIT, см. [LICENSE](LICENSE).
