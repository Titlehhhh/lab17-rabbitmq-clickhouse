import json
import os
import sys
import time

import pika

HOST = "127.0.0.1"
EXCHANGE = "orders"
QUEUE = "orders.q"
ROUTING_KEY = "order.created"


def main():
    port = int(sys.argv[1]) if len(sys.argv) > 1 else 5672
    count = int(sys.argv[2]) if len(sys.argv) > 2 else 1000

    credentials = pika.PlainCredentials(
        os.environ.get("RABBITMQ_USER", "labadmin"),
        os.environ.get("RABBITMQ_PASS", "labpass17"),
    )
    connection = pika.BlockingConnection(
        pika.ConnectionParameters(host=HOST, port=port, credentials=credentials)
    )
    channel = connection.channel()

    channel.exchange_declare(exchange=EXCHANGE, exchange_type="direct", durable=True)
    channel.queue_declare(queue=QUEUE, durable=True, arguments={"x-queue-type": "quorum"})
    channel.queue_bind(queue=QUEUE, exchange=EXCHANGE, routing_key=ROUTING_KEY)

    channel.confirm_delivery()

    step = min(1000, count)
    for i in range(count):
        channel.basic_publish(
            exchange=EXCHANGE,
            routing_key=ROUTING_KEY,
            body=json.dumps({"order_id": i, "amount": (i % 100) + 1, "ts": time.time()}),
            properties=pika.BasicProperties(
                delivery_mode=pika.DeliveryMode.Persistent,
                content_type="application/json",
            ),
        )
        if (i + 1) % step == 0:
            print(f"confirmed {i + 1}/{count}", flush=True)

    print(f"PUBLISHED {count}", flush=True)
    connection.close()


if __name__ == "__main__":
    main()
