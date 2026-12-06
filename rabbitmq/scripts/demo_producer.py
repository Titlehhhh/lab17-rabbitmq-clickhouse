"""Публикация заказов в кворумную очередь RabbitMQ с publisher confirms.

Использование:
    python demo_producer.py [port] [count]

По умолчанию: port=5672 (rabbit1), count=1000.
"""
import json
import os
import sys
import time

import pika

HOST = "127.0.0.1"
EXCHANGE = "orders"
QUEUE = "orders.q"
ROUTING_KEY = "order.created"


def env_required(name: str) -> str:
    value = os.environ.get(name)
    if not value:
        raise SystemExit(
            f"Переменная {name} не задана. Создайте .env (см. .env.example) "
            f"и задайте её в окружении, например: $env:{name}='...'"
        )
    return value


def main() -> None:
    port = int(sys.argv[1]) if len(sys.argv) > 1 else 5672
    count = int(sys.argv[2]) if len(sys.argv) > 2 else 1000

    user = env_required("RABBITMQ_USER")
    password = env_required("RABBITMQ_PASS")

    credentials = pika.PlainCredentials(user, password)
    parameters = pika.ConnectionParameters(
        host=HOST, port=port, credentials=credentials, heartbeat=30
    )
    connection = pika.BlockingConnection(parameters)
    channel = connection.channel()

    channel.exchange_declare(exchange=EXCHANGE, exchange_type="direct", durable=True)
    channel.queue_declare(
        queue=QUEUE, durable=True, arguments={"x-queue-type": "quorum"}
    )
    channel.queue_bind(queue=QUEUE, exchange=EXCHANGE, routing_key=ROUTING_KEY)

    # Publisher confirms: basic_publish блокируется до подтверждения брокером.
    channel.confirm_delivery()

    published = 0
    for i in range(count):
        body = json.dumps(
            {"order_id": i, "amount": (i % 100) + 1, "ts": time.time()}
        )
        channel.basic_publish(
            exchange=EXCHANGE,
            routing_key=ROUTING_KEY,
            body=body,
            properties=pika.BasicProperties(
                delivery_mode=2, content_type="application/json"
            ),
        )
        published += 1
        if published % 1000 == 0:
            print(f"confirmed {published}/{count}", flush=True)

    print(f"PUBLISHED {published}", flush=True)
    connection.close()


if __name__ == "__main__":
    main()
