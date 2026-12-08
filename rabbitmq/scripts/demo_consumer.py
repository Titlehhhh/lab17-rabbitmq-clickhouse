import os
import sys
import time

import pika

HOST = "127.0.0.1"
QUEUE = "orders.q"


def main():
    port = int(sys.argv[1]) if len(sys.argv) > 1 else 5673
    limit = int(sys.argv[2]) if len(sys.argv) > 2 else 0
    delay_ms = int(sys.argv[3]) if len(sys.argv) > 3 else 0

    credentials = pika.PlainCredentials(
        os.environ.get("RABBITMQ_USER", "labadmin"),
        os.environ.get("RABBITMQ_PASS", "labpass17"),
    )
    connection = pika.BlockingConnection(
        pika.ConnectionParameters(host=HOST, port=port, credentials=credentials)
    )
    channel = connection.channel()
    channel.queue_declare(queue=QUEUE, durable=True, arguments={"x-queue-type": "quorum"})

    received = 0
    started = time.time()

    def on_message(ch, method, properties, body):
        nonlocal received
        received += 1
        if received <= 5 or received % 100 == 0:
            print(
                f"[+{time.time() - started:7.2f}s] received {received}: {body.decode()[:100]}",
                flush=True,
            )
        time.sleep(delay_ms / 1000)
        ch.basic_ack(method.delivery_tag)
        if limit and received >= limit:
            ch.stop_consuming()

    channel.basic_qos(prefetch_count=100)
    channel.basic_consume(queue=QUEUE, on_message_callback=on_message)
    print(f"consuming {QUEUE} on port {port}, delay {delay_ms} ms", flush=True)

    try:
        channel.start_consuming()
    except KeyboardInterrupt:
        channel.stop_consuming()

    print(f"CONSUMED {received}", flush=True)
    connection.close()


if __name__ == "__main__":
    main()
