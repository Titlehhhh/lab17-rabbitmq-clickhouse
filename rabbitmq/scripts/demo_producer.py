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
        os.environ["RABBITMQ_USER"], os.environ["RABBITMQ_PASS"]
    )
    connection = pika.BlockingConnection(
        pika.ConnectionParameters(host=HOST, port=port, credentials=credentials)
    )
    channel = connection.channel()

    channel.exchange_declare(exchange=EXCHANGE, exchange_type="direct", durable=True)
    channel.queue_declare(queue=QUEUE, durable=True, arguments={"x-queue-type": "quorum"})
    channel.queue_bind(queue=QUEUE, exchange=EXCHANGE, routing_key=ROUTING_KEY)

    channel.confirm_delivery()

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
        if (i + 1) % 1000 == 0:
            print(f"confirmed {i + 1}/{count}", flush=True)

    print(f"PUBLISHED {count}", flush=True)
    connection.close()


if __name__ == "__main__":
    main()
