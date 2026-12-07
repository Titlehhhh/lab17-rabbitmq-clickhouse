# lab17

Скрипты и конфигурации, использованные при выполнении лабораторного проекта №17:
кластер RabbitMQ из трёх узлов с кворумной очередью.


## Схемы

Схемы стенда и пути сообщения, нарисованные в редакционном стиле. Исходники — HTML со встроенным SVG, рядом растр и вектор.

Кластер из трёх узлов: лидер очереди `orders.q`, две реплики, журнал Raft на диске у каждого, кворум 2 из 3.

![Кластер RabbitMQ из трёх узлов](docs/diagrams/diagram-cluster.png)

Путь сообщения: публикация, запись в очередь, подтверждение, доставка и подтверждение потребителем.

![Путь сообщения](docs/diagrams/diagram-flow.png)

## Структура

```
lab17-rabbitmq-clickhouse/
├─ .env.example
├─ docs/diagrams/
│  ├─ diagram-cluster.html / .svg / .png
│  └─ diagram-flow.html / .svg / .png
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
