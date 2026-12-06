import argparse
import base64
import json
import os
import re
import subprocess
import sys
import time
from datetime import datetime
from pathlib import Path
from urllib.error import URLError
from urllib.request import Request, urlopen

SCRIPT_DIR = Path(__file__).resolve().parent
RABBIT_DIR = SCRIPT_DIR.parent
REPO_ROOT = RABBIT_DIR.parent

sys.path.insert(0, str(REPO_ROOT / "scripts"))

from _env import get, load

QUEUE = "orders.q"
LOG_DIR = REPO_ROOT / "logs" / "rabbitmq"
CONTAINERS = ("lab17-rabbit1", "lab17-rabbit2", "lab17-rabbit3")
API_PORTS = {"lab17-rabbit1": 15672, "lab17-rabbit2": 15673, "lab17-rabbit3": 15674}

NARRATIVE = None


def docker(*args, timeout=120):
    return subprocess.run(
        ["docker", *args],
        capture_output=True,
        text=True,
        encoding="utf-8",
        errors="replace",
        timeout=timeout,
    )


def output(proc):
    return ((proc.stdout or "") + (proc.stderr or "")).strip()


def say(text):
    line = f"[{datetime.now():%H:%M:%S.%f}"[:13] + f"] {text}"
    with open(NARRATIVE, "a", encoding="utf-8") as fh:
        fh.write(line + "\n")
    print(line, flush=True)


def save(name, body):
    text = body()
    path = LOG_DIR / name
    path.write_text(text, encoding="utf-8")
    return text


def extract_json(text, opening):
    start = text.find(opening)
    if start < 0:
        return None
    closing = "}" if opening == "{" else "]"
    end = text.rfind(closing)
    if end <= start:
        return None
    try:
        return json.loads(text[start : end + 1])
    except json.JSONDecodeError:
        return None


def quorum_status(container):
    proc = docker(
        "exec", container, "rabbitmq-queues", "quorum_status", QUEUE, "--formatter", "json"
    )
    return extract_json((proc.stdout or "") + (proc.stderr or ""), "[")


def leader_node(container):
    proc = docker("exec", container, "rabbitmqctl", "list_queues", "name", "leader")
    for line in (proc.stdout or "").splitlines():
        if re.match(r"^orders\.q\s", line):
            match = re.search(r"rabbit@[A-Za-z0-9\-]+", line)
            if match:
                return match.group(0)
    return None


def api_queue(port, user, password, timeout=30):
    url = f"http://127.0.0.1:{port}/api/queues/%2F/{QUEUE}"
    token = base64.b64encode(f"{user}:{password}".encode("utf-8")).decode("ascii")
    request = Request(url, headers={"Authorization": f"Basic {token}"})
    try:
        with urlopen(request, timeout=timeout) as response:
            return response.read().decode("utf-8", "replace")
    except (URLError, OSError) as exc:
        return f"ERROR: {exc}"


def secs(value):
    return "n/a" if value is None else f"{value:.2f}"


def parse_args(argv=None):
    parser = argparse.ArgumentParser(
        description="Отказ лидера кворумной очереди RabbitMQ: пауза или остановка контейнера."
    )
    parser.add_argument(
        "--action",
        choices=("pause", "stop"),
        default="pause",
        help="pause — docker pause (по умолчанию), stop — docker stop",
    )
    parser.add_argument(
        "--skip-consumer",
        action="store_true",
        help="не запускать медленного потребителя demo_consumer.py",
    )
    return parser.parse_args(argv)


def main(argv=None) -> int:
    global NARRATIVE

    args = parse_args(argv)
    load(required=True)
    rabbit_user = get("RABBITMQ_USER", required=True)
    rabbit_pass = get("RABBITMQ_PASS", required=True)

    tag = args.action
    LOG_DIR.mkdir(parents=True, exist_ok=True)
    NARRATIVE = LOG_DIR / f"20-{tag}-scenario.txt"
    consumer_out = LOG_DIR / f"20-{tag}-consumer-stdout.txt"
    consumer_err = Path(str(consumer_out) + ".err")
    for path in (NARRATIVE, consumer_out, consumer_err):
        if path.exists():
            path.unlink()

    say(f"СЦЕНАРИЙ: {args.action}. Папка логов: {LOG_DIR}")

    consumer = None
    consumer_files = []
    if not args.skip_consumer:
        out_fh = open(consumer_out, "w", encoding="utf-8")
        err_fh = open(consumer_err, "w", encoding="utf-8")
        consumer_files = [out_fh, err_fh]
        kwargs = {}
        if os.name == "nt":
            kwargs["creationflags"] = subprocess.CREATE_NO_WINDOW
        consumer = subprocess.Popen(
            [sys.executable, "-u", "demo_consumer.py", "5673", "0", "20"],
            cwd=SCRIPT_DIR,
            stdout=out_fh,
            stderr=err_fh,
            **kwargs,
        )
        say(
            f"Медленный потребитель запущен: PID={consumer.pid}, "
            f"порт 5673 (rabbit2), задержка 20 мс"
        )
        time.sleep(12)

    def queue_before():
        proc = docker(
            "exec",
            "lab17-rabbit1",
            "rabbitmqctl",
            "list_queues",
            "name",
            "type",
            "messages",
            "messages_ready",
            "messages_unacknowledged",
            "consumers",
            "leader",
            "members",
        )
        qs = docker(
            "exec",
            "lab17-rabbit1",
            "rabbitmq-queues",
            "quorum_status",
            QUEUE,
            "--formatter",
            "json",
        )
        return (
            "== list_queues ПЕРЕД отказом ==\n"
            + output(proc)
            + "\n\n== quorum_status ПЕРЕД отказом (json) ==\n"
            + output(qs)
        )

    save(f"21-queue-before-{tag}.txt", queue_before)
    say(f"Состояние до отказа зафиксировано (21-queue-before-{tag}.txt)")

    leader = leader_node("lab17-rabbit1")
    if not leader:
        raise SystemExit("Не удалось определить лидера orders.q")
    leader_container = "lab17-" + leader.replace("rabbit@", "")
    say(f"Лидер очереди: {leader} ({leader_container})")
    survivor = next(c for c in CONTAINERS if c != leader_container)
    say(f"Узел для наблюдения за кластером: {survivor}")

    qs_before = quorum_status(leader_container)
    term_before = None
    for record in qs_before or []:
        if record.get("Node Name") == leader:
            term_before = record.get("Term")
            break
    say(f"Raft term до отказа: {term_before}")

    api_leader = API_PORTS[leader_container]
    api_survivor = API_PORTS[survivor]

    def api_before():
        return (
            f"== HTTP API /api/queues/%2F/{QUEUE} ПЕРЕД отказом (порт {api_leader}) ==\n"
            + api_queue(api_leader, rabbit_user, rabbit_pass)
        )

    save(f"21b-http-api-queue-before-{tag}.json", api_before)
    say(f"Метрики API до отказа сохранены (21b, порт {api_leader})")

    started = time.monotonic()
    say(f"ВЫПОЛНЯЕМ: docker {args.action} {leader_container}")
    proc = docker(args.action, leader_container, timeout=300)
    t_action = time.monotonic() - started
    say(
        f"Команда docker {args.action} завершена за {t_action:.2f} с: {output(proc).strip()}"
    )

    stamp = time.monotonic()
    new_leader = None
    term_after = None
    elapsed = None
    for _ in range(120):
        status = quorum_status(survivor)
        if status:
            for record in status:
                if record.get("Raft State") == "leader" and record.get("Node Name") != leader:
                    new_leader = record.get("Node Name")
                    term_after = record.get("Term")
                    elapsed = time.monotonic() - stamp
                    say(
                        f"НОВЫЙ ЛИДЕР: {new_leader}, term {term_before} -> {term_after}, "
                        f"обнаружен через {elapsed:.2f} с после отказа"
                    )
                    break
        if new_leader:
            break
        time.sleep(0.5)
    if not new_leader:
        say("ОШИБКА: новый лидер не появился за 60 с")

    def quorum_after():
        proc = docker(
            "exec",
            survivor,
            "rabbitmq-queues",
            "quorum_status",
            QUEUE,
            "--formatter",
            "json",
        )
        table = docker("exec", survivor, "rabbitmq-queues", "quorum_status", QUEUE)
        return (
            f"== quorum_status сразу после отказа ({args.action} {leader_container}) ==\n"
            + output(proc)
            + "\n\n== то же в табличном виде ==\n"
            + output(table)
        )

    save(f"22-quorum-status-after-{tag}.json.txt", quorum_after)
    say(f"quorum_status после отказа сохранён (22-quorum-status-after-{tag}.json.txt)")

    def cluster_after():
        proc = docker("exec", survivor, "rabbitmqctl", "cluster_status")
        return (
            f"== cluster_status после отказа ({args.action} {leader_container}) ==\n"
            + output(proc)
        )

    cluster_text = save(f"23-cluster-status-after-{tag}.txt", cluster_after)
    run_nodes = len(re.findall(r"(?m)^rabbit@rabbit\d\s*$", cluster_text))
    say(f"cluster_status сохранён; строк rabbit@rabbitN в выводе: {run_nodes}")

    time.sleep(5)

    def queue_during():
        proc = docker(
            "exec",
            survivor,
            "rabbitmqctl",
            "list_queues",
            "name",
            "type",
            "messages",
            "messages_ready",
            "messages_unacknowledged",
            "consumers",
            "leader",
            "members",
        )
        return (
            "== list_queues ВО ВРЕМЯ отказа ==\n"
            + output(proc)
            + f"\n\n== HTTP API /api/queues/%2F/{QUEUE} — метрики во время отказа "
            f"(порт {api_survivor}) ==\n"
            + api_queue(api_survivor, rabbit_user, rabbit_pass)
        )

    save(f"24-queue-during-{tag}.txt", queue_during)
    say(f"Состояние во время отказа сохранено (24-queue-during-{tag}.txt)")

    recovery_started = time.monotonic()
    if args.action == "pause":
        say(f"ВЫПОЛНЯЕМ: docker unpause {leader_container}")
        proc = docker("unpause", leader_container, timeout=300)
        say("unpause: " + output(proc).strip())
    else:
        say(f"ВЫПОЛНЯЕМ: docker start {leader_container}")
        proc = docker("start", leader_container, timeout=300)
        say("start: " + output(proc).strip())

    healthy_at = None
    for _ in range(180):
        proc = docker(
            "inspect", "--format", "{{.State.Health.Status}}", leader_container, timeout=60
        )
        if output(proc).strip() == "healthy":
            healthy_at = time.monotonic() - recovery_started
            say(f"Узел {leader_container} снова healthy через {healthy_at:.2f} с")
            break
        time.sleep(1)
    if healthy_at is None:
        say("ОШИБКА: узел не стал healthy за 180 с")

    member_at = None
    for _ in range(120):
        status = quorum_status(survivor)
        if status:
            record = next((r for r in status if r.get("Node Name") == leader), None)
            states = ",".join(str(r.get("Raft State")) for r in status)
            if record and record.get("Raft State") not in (
                "noconnection",
                "candidate",
                "leader",
            ):
                member_at = time.monotonic() - recovery_started
                say(
                    f"Узел {leader} вернулся в Raft как follower через {member_at:.2f} с "
                    f"(состояния: {states})"
                )
                break
        time.sleep(1)

    for record in quorum_status(survivor) or []:
        say(
            "  после возврата: {0} = {1}, term {2}, last log {3}, commit {4}".format(
                record.get("Node Name"),
                record.get("Raft State"),
                record.get("Term"),
                record.get("Last Log Index"),
                record.get("Commit Index"),
            )
        )

    def quorum_recovered():
        proc = docker(
            "exec",
            survivor,
            "rabbitmq-queues",
            "quorum_status",
            QUEUE,
            "--formatter",
            "json",
        )
        return "== quorum_status ПОСЛЕ возврата узла ==\n" + output(proc)

    def cluster_recovered():
        proc = docker("exec", survivor, "rabbitmqctl", "cluster_status")
        return "== cluster_status ПОСЛЕ возврата узла ==\n" + output(proc)

    def queue_recovered():
        proc = docker(
            "exec",
            survivor,
            "rabbitmqctl",
            "list_queues",
            "name",
            "type",
            "messages",
            "messages_ready",
            "messages_unacknowledged",
            "consumers",
            "leader",
            "members",
        )
        return "== list_queues ПОСЛЕ возврата ==\n" + output(proc)

    def api_recovered():
        return (
            f"== HTTP API /api/queues/%2F/{QUEUE} (метрики deliver/ack/redeliver), "
            f"порт {api_survivor} ==\n"
            + api_queue(api_survivor, rabbit_user, rabbit_pass)
        )

    save(f"25-quorum-status-after-recovery-{tag}.json.txt", quorum_recovered)
    save(f"26-cluster-status-after-recovery-{tag}.txt", cluster_recovered)
    save(f"27-queue-after-recovery-{tag}.txt", queue_recovered)
    save(f"28-http-api-queue-after-recovery-{tag}.json", api_recovered)
    say("Финальные состояния сохранены (25..28)")

    if consumer is not None:
        alive = consumer.poll() is None
        say(f"Потребитель жив: {alive}, PID={consumer.pid}")
        if alive:
            consumer.terminate()
            try:
                consumer.wait(timeout=10)
            except subprocess.TimeoutExpired:
                consumer.kill()
                consumer.wait(timeout=10)
        for fh in consumer_files:
            fh.close()
        time.sleep(1)
        lines = consumer_out.read_text(encoding="utf-8", errors="replace").splitlines()
        last = lines[-1] if lines else ""
        say(f"Строк в логе потребителя: {len(lines)}; последняя: {last}")

    say(
        f"ИТОГО: обнаружение нового лидера {secs(elapsed)} с, "
        f"healthy {secs(healthy_at)} с, возврат в Raft {secs(member_at)} с"
    )
    return 0


if __name__ == "__main__":
    sys.exit(main())
