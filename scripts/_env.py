import os
from pathlib import Path

REPO_ROOT = Path(__file__).resolve().parent.parent
ENV_FILE = REPO_ROOT / ".env"


def parse(path):
    values = {}
    text = Path(path).read_text(encoding="utf-8-sig")
    for raw in text.splitlines():
        line = raw.strip()
        if not line or line.startswith("#"):
            continue
        key, sep, value = line.partition("=")
        if not sep:
            continue
        key = key.strip()
        value = value.strip()
        if len(value) >= 2 and value[0] == value[-1] and value[0] in "\"'":
            value = value[1:-1]
        if key:
            values[key] = value
    return values


def load(path=None, required=False):
    path = Path(path) if path else ENV_FILE
    if not path.is_file():
        if required:
            raise SystemExit(
                f"Не найден .env: {path}. "
                f"Скопируйте .env.example в .env и заполните значения."
            )
        return {}
    values = parse(path)
    for key, value in values.items():
        os.environ[key] = value
    return values


def get(name, default=None, required=False):
    value = os.environ.get(name)
    if not value:
        if required:
            raise SystemExit(
                f"Переменная {name} не задана. Заполните .env (образец — .env.example)."
            )
        return default
    return value
