import base64
import json
import os
import subprocess
import sys
from urllib.error import URLError
from urllib.request import Request, urlopen

CONTAINER = "lab17-rabbit1"
NODES = ("rabbit@rabbit1", "rabbit@rabbit2", "rabbit@rabbit3")
QUEUE = "orders.q"

results = []


def docker_exec(*args):
    return subprocess.run(
        ["docker", "exec", CONTAINER, *args],
        capture_output=True,
        text=True,
        encoding="utf-8",
        errors="replace",
        timeout=180,
    )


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


def check(ok, title, detail=""):
    results.append(bool(ok))
    status = "OK  " if ok else "FAIL"
    line = f"[{status}] {title}"
    if detail:
        line += f": {detail}"
    print(line)


def short(text, limit=300):
    text = " ".join(text.split())
    return text[:limit] + ("..." if len(text) > limit else "")


def print_section(title):
    print()
    print(f"== {title} ==")


def http_overview():
    print_section("HTTP API overview")
    user = os.environ.get("RABBITMQ_USER")
    password = os.environ.get("RABBITMQ_PASS")
    if not user or not password:
        print("RABBITMQ_USER / RABBITMQ_PASS не заданы — раздел пропущен.")
        return
    token = base64.b64encode(f"{user}:{password}".encode()).decode("ascii")
    request = Request(
        "http://127.0.0.1:15672/api/overview",
        headers={"Authorization": f"Basic {token}"},
    )
    try:
        with urlopen(request, timeout=10) as response:
            overview = json.loads(response.read().decode("utf-8", "replace"))
    except (URLError, OSError, json.JSONDecodeError) as exc:
        print(f"HTTP API недоступен: {exc}")
        return
    for key in ("rabbitmq_version", "cluster_name", "erlang_version"):
        print(f"{key}: {overview.get(key, '?')}")


def main():
    print("Проверка стенда RabbitMQ: lab17-rabbit1/2/3")
    print(f"Узел управления: {CONTAINER}, очередь: {QUEUE}")

    print_section("cluster_status")
    proc = docker_exec("rabbitmqctl", "cluster_status", "--formatter", "json")
    cluster = extract_json(proc.stdout, "{") if proc.returncode == 0 else None
    if proc.returncode != 0:
        check(False, "cluster_status выполнен", short(proc.stderr or proc.stdout))
    elif cluster is None:
        check(False, "cluster_status разобран как JSON", short(proc.stdout))
    else:
        check(True, "cluster_status выполнен и разобран")

    if cluster is None:
        print()
        print(f"Сырой вывод: {short(proc.stdout)}")
        print(f"Сырой stderr: {short(proc.stderr)}")
        return finish()

    running = cluster.get("running_nodes", [])
    disk = cluster.get("disk_nodes", [])
    alarms = cluster.get("alarms", [])
    partitions = cluster.get("partitions", {})

    print(f"running_nodes: {', '.join(running) if running else '(пусто)'}")
    print(f"disk_nodes   : {', '.join(disk) if disk else '(пусто)'}")
    print(f"alarms       : {', '.join(map(str, alarms)) if alarms else '(none)'}")
    print(f"partitions   : {', '.join(map(str, partitions)) if partitions else '(none)'}")

    check(len(running) == 3, "running-узлов 3", f"{len(running)}")
    check(len(disk) == 3, "disk-узлов 3", f"{len(disk)}")
    check(not alarms, "алармов нет", f"{len(alarms)}")
    check(not partitions, "разделений кластера нет", f"{len(partitions)}")

    print_section("Версии узлов")
    versions = cluster.get("versions", {})
    seen = []
    for node in NODES:
        info = versions.get(node)
        if not isinstance(info, dict):
            check(False, f"версия узла {node}", "нет данных")
            continue
        rabbit = info.get("rabbitmq_version") or "?"
        erlang = info.get("erlang_version") or "?"
        seen.append((rabbit, erlang))
        check(
            rabbit != "?" and erlang != "?",
            f"версия узла {node}",
            f"RabbitMQ {rabbit} / Erlang {erlang}",
        )
    check(
        len(seen) == 3 and len(set(seen)) == 1,
        "версии на всех трёх узлах совпадают",
        ", ".join(f"{r}/{e}" for r, e in seen) if seen else "нет данных",
    )

    print_section("Khepri")
    flags = cluster.get("feature_flags", [])
    khepri = next((f for f in flags if f.get("name") == "khepri_db"), None)
    state = khepri.get("state") if khepri else None
    print(f"khepri_db    : {state or '(нет флага)'}")
    check(state == "enabled", "khepri_db включён", state or "нет флага")

    print_section("list_queues")
    proc = docker_exec(
        "rabbitmqctl", "list_queues", "name", "type", "messages", "consumers", "leader"
    )
    if proc.returncode != 0:
        check(False, "list_queues выполнен", short(proc.stderr or proc.stdout))
        return finish()

    rows = []
    header_found = False
    for raw in proc.stdout.splitlines():
        line = raw.strip()
        if not line:
            continue
        parts = [p.strip() for p in line.split("\t")]
        if not header_found:
            if parts and parts[0] == "name":
                header_found = True
            continue
        rows.append(parts)

    queue = next((r for r in rows if r and r[0] == QUEUE), None)
    if queue is None:
        check(False, f"очередь {QUEUE} существует", "не найдена")
        return finish()

    q_name, q_type, q_messages, q_consumers, q_leader = (queue + [""] * 5)[:5]
    print(
        f"{q_name}\t{q_type}\t{q_messages}\t{q_consumers}\t{q_leader or '(нет лидера)'}"
    )
    check(True, f"очередь {QUEUE} существует")
    check(q_type == "quorum", "тип очереди quorum", q_type or "?")
    check(bool(q_leader), "лидер очереди известен", q_leader or "нет лидера")
    check(q_messages.isdigit(), "сообщений в очереди", f"{q_messages or '?'}")

    print_section("quorum_status")
    proc = docker_exec("rabbitmq-queues", "quorum_status", QUEUE, "--formatter", "json")
    if proc.returncode != 0:
        check(
            False,
            f"quorum_status {QUEUE} выполнен",
            short(proc.stderr or proc.stdout)
            + " (возможно, очередь ещё не создана — запустите demo_producer.py)",
        )
        return finish()

    members = extract_json(proc.stdout, "[")
    if members is None:
        check(False, "quorum_status разобран как JSON", short(proc.stdout))
        return finish()

    check(True, "quorum_status выполнен и разобран")
    leaders = []
    followers = []
    for member in members:
        node = member.get("Node Name", "?")
        raft = member.get("Raft State", "?")
        role = member.get("Membership", "?")
        print(f"{node}\t{raft}\t{role}")
        if raft == "leader":
            leaders.append(node)
        elif raft == "follower":
            followers.append(node)

    check(len(leaders) == 1, "ровно один leader", ", ".join(leaders) or "нет")
    check(len(followers) == 2, "ровно два follower", ", ".join(followers) or "нет")
    check(len(members) == 3, "участников кворума 3", f"{len(members)}")
    if len(leaders) == 1 and q_leader and leaders[0] != q_leader:
        check(
            False,
            "лидер list_queues и quorum_status совпадают",
            f"{q_leader} != {leaders[0]}",
        )
    elif len(leaders) == 1 and q_leader:
        check(True, "лидер list_queues и quorum_status совпадают", q_leader)

    http_overview()
    return finish()


def finish():
    print()
    if all(results) and results:
        print("ПРОВЕРКА ПРОЙДЕНА")
        return 0
    print("ЕСТЬ ОШИБКИ")
    return 1


if __name__ == "__main__":
    sys.exit(main())
