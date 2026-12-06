"""Потребитель кворумной очереди RabbitMQ с ручным подтверждением (manual ack).

Использование:
    python demo_consumer.py [port] [max_messages] [delay_ms]

По умолчанию: port=5673 (rabbit2), max_messages=0 (без ограничения), delay_ms=0.
delay_ms имитирует время обработки сообщения — нужен, чтобы очередь не пустела
во время демонстрации отказа лидера.
"""
import os
import sys
import time

import pika

HOST = "127.0.0.1"
EXCHANGE = "orders"
QUEUE = "orders.q"
ROUTING_KEY = "order.created"

count = 0
started_at = time.time()


def env_required(name: str) -> str:
    value = os.environ.get(name)
    if not value:
        raise SystemExit(
            f"Переменная {name} не задана. Создайте .env (см. .env.example) "
            f"и задайте её в окружении, например: $env:{name}='...'"
        )
    return value


def main() -> None:
    global count
    port = int(sys.argv[1]) if len(sys.argv) > 1 else 5673
    max_messages = int(sys.argv[2]) if len(sys.argv) > 2 else 0
    delay_ms = int(sys.argv[3]) if len(sys.argv) > 3 else 0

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

    def on_message(ch, method, properties, body) -> None:
        global count
        count += 1
        elapsed = time.time() - started_at
        # Метка времени нужна, чтобы по логу было видно паузу в доставке
        # при отказе лидера (см. отчёт по отказоустойчивости).
        if count <= 5 or count % 100 == 0:
            print(
                f"[+{elapsed:7.2f}s] received {count}: {body.decode()[:100]}",
                flush=True,
            )
        # Имитация обработки: сообщение считается неподтверждённым, пока не ack.
        if delay_ms:
            time.sleep(delay_ms / 1000.0)
        # Ручной ack: сообщение удаляется из очереди только после обработки.
        ch.basic_ack(delivery_tag=method.delivery_tag)
        if max_messages and count >= max_messages:
            ch.stop_consuming()

    channel.basic_qos(prefetch_count=100)
    channel.basic_consume(queue=QUEUE, on_message_callback=on_message)

    print(f"consuming from port {port}, delay={delay_ms}ms ... Ctrl+C to stop", flush=True)
    try:
        channel.start_consuming()
    except KeyboardInterrupt:
        channel.stop_consuming()

    print(f"CONSUMED {count}", flush=True)
    connection.close()


if __name__ == "__main__":
    main()
