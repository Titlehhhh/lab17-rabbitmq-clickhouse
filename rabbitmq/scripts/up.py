import subprocess
import sys
import time
from pathlib import Path

SCRIPT_DIR = Path(__file__).resolve().parent
COMPOSE_DIR = SCRIPT_DIR.parent
REPO_ROOT = COMPOSE_DIR.parent

sys.path.insert(0, str(REPO_ROOT / "scripts"))

from _env import get, load

CONTAINERS = ("lab17-rabbit2", "lab17-rabbit3")
SEED = "rabbit@rabbit1"


def run(args, timeout=600):
    try:
        return subprocess.run(
            args,
            cwd=COMPOSE_DIR,
            capture_output=True,
            text=True,
            encoding="utf-8",
            errors="replace",
            timeout=timeout,
        )
    except FileNotFoundError:
        raise SystemExit(
            f"Не найдена команда {args[0]}. Установите Docker и добавьте его в PATH."
        )


def print_output(proc):
    text = (proc.stdout or "").strip()
    if text:
        print(text, flush=True)
    err = (proc.stderr or "").strip()
    if err:
        print(err, flush=True)


def main() -> int:
    load(required=True)
    get("RABBITMQ_USER", required=True)
    get("RABBITMQ_PASS", required=True)

    print("== Проверка Docker ==", flush=True)
    info = run(
        ["docker", "info", "--format", "{{.ServerVersion}} | {{.OperatingSystem}} | {{.OSType}}"]
    )
    print_output(info)
    if info.returncode != 0:
        raise SystemExit("Docker daemon недоступен. Запустите Docker Desktop и повторите.")

    print("== docker compose up ==", flush=True)
    up = run(["docker", "compose", "up", "-d", "--wait"], timeout=1800)
    print_output(up)
    if up.returncode != 0:
        raise SystemExit(
            "docker compose up завершился с ошибкой. Смотрите 'docker compose logs'."
        )

    for container in CONTAINERS:
        print(f"== join {container} -> {SEED} ==", flush=True)
        for attempt in range(20):
            proc = run(["docker", "exec", container, "rabbitmqctl", "join_cluster", SEED])
            out = ((proc.stdout or "") + (proc.stderr or "")).strip()
            if proc.returncode == 0 or "already_member" in out:
                break
            if "boot state" in out or "booting" in out:
                time.sleep(3)
                continue
            break
        print(out, flush=True)
        if proc.returncode != 0 and "already_member" not in out:
            raise SystemExit(
                f"Не удалось присоединить {container} к {SEED} (exit {proc.returncode})."
            )

    print("== update_vhost_metadata --default-queue-type quorum ==", flush=True)
    meta = run(
        [
            "docker",
            "exec",
            "lab17-rabbit1",
            "rabbitmqctl",
            "update_vhost_metadata",
            "/",
            "--default-queue-type",
            "quorum",
        ]
    )
    print_output(meta)
    if meta.returncode != 0:
        print("  предупреждение: update_vhost_metadata завершился с ошибкой", flush=True)

    print("== cluster_status ==", flush=True)
    status = run(["docker", "exec", "lab17-rabbit1", "rabbitmqctl", "cluster_status"])
    print_output(status)

    print()
    print("Готово. Management UI: http://127.0.0.1:15672")
    print("Логин и пароль — значения RABBITMQ_USER / RABBITMQ_PASS из вашего .env.")
    print("Проверка: python rabbitmq/scripts/verify.py")
    return 0 if status.returncode == 0 else 1


if __name__ == "__main__":
    sys.exit(main())
