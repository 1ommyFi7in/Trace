#!/usr/bin/env python3
"""Signed Trace starts PostgreSQL, survives a restart without it and merges both sides."""
import json
from datetime import datetime
from signed_workspace import require, run


def uid(n):
    return f"34000000-0000-4000-8000-{n:012d}"


DUE = "2031-02-20T14:00:00Z"
PRIVATE = "Личная запись вне копии"


def persisted(files, pending):
    directory = files / "Offline"
    path, = directory.glob("*.json")
    require(directory.stat().st_mode & 0o777 == 0o700 and path.stat().st_mode & 0o777 == 0o600,
            "Неверные права каталога или копии")
    content = path.read_text()
    require(PRIVATE not in content and uid(3) not in content, "Попала личная запись")
    book, = json.loads(content)
    rows = book["items"]
    require(sum(item.get("base") != item["values"] for item in rows) == pending, "Неверный размер очереди")
    return rows


def replay(rpc):
    health = rpc.request("health")
    payload = dict(workspace=health["workspace"], database=health["database"], kind="action",
                   id=uid(5), expectedRevision=0, body="Закрытая задача", dueAt=None, completed=True)
    def apply(**kwargs):
        return rpc.request("offline.apply", **{**payload, **kwargs})

    apply(workspace=uid(9), error="CONFLICT")
    apply(database="trace_0000000000000000", error="CONFLICT")
    apply(id=uid(3), expectedRevision=1, kind="inbox", error="NOT_FOUND")
    apply(private=True, error="VALIDATION")
    first = apply()
    require(first["revision"] == 2 and first["doneAt"] and apply() == first, "Повтор создал дубль")
    patch = dict(expectedRevision=2, body="Изменённый текст")
    edited = apply(**patch)
    require(edited["revision"] == 3 and edited["doneAt"] == first["doneAt"] and edited["body"] == patch["body"],
            "Не сохранились текст и исходная дата закрытия")
    apply(**patch, error="CONFLICT")
    apply(error="CONFLICT")


def exercise(client, launch, files, app, cluster):
    with client() as rpc:
        rpc.request("entries.create", id=uid(1), kind="action", body="Проверить сборку")
        rpc.request("entries.create", id=uid(2), kind="inbox", body="План проверки")
        rpc.request("entries.create", id=uid(3), kind="inbox", body=PRIVATE, private=True)

    def phase(name):
        require(launch(name) == {"offline": name}, "Неверная фаза приложения")

    cluster.compose("stop", "db")
    phase("offline-cache")
    require(len(persisted(files, 0)) == 2, "Отсутствует общая запись")
    cluster.compose("stop", "db")
    phase("offline-edit")
    require(len(persisted(files, 3)) == 3, "Офлайн-правки не пережили выход")
    cluster.start()
    with client() as rpc:
        rpc.request("entries.update", id=uid(1), expectedRevision=1, patch={"dueAt": DUE})
        rpc.request("entries.update", id=uid(2), expectedRevision=1, patch={"body": "План из базы"})
        rpc.request("entries.create", id=uid(4), kind="inbox", body="Новая запись в базе")
    phase("offline-reconcile")
    cache = persisted(files, 0)
    require(len(cache) == 5 and not any(i.get("attempted") or i.get("conflict") for i in cache),
            "Незавершённое слияние")
    with client() as rpc:
        rows = rpc.request("entries.list", filters={})["items"]
        require(len(rows) == 5 and {r["body"] for r in rows} == {
            "План из базы", "План с этого Mac", "Проверить сборку на Mac", "Подготовить отчёт", "Новая запись в базе"
        }, "Дубль или потеря записи")
        action = rpc.request("entries.get", id=uid(1))
        require(action["revision"] == 3 and datetime.fromisoformat(action["dueAt"].replace("Z", "+00:00")) ==
                datetime.fromisoformat(DUE.replace("Z", "+00:00")), "Конкурирующий срок потерян")
        require(rpc.request("entries.get", id=uid(2))["revision"] == 2, "Общая версия затёрта при конфликте")
        replay(rpc)
        require(rpc.request("entries.get", id=uid(3), private=True)["body"] == PRIVATE, "Изменена личная запись")
    print("PASS: signed database startup, offline restart, two-way merge, explicit conflict, privacy, replay")


if __name__ == "__main__":
    run(34, exercise, __doc__)
