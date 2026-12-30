#!/usr/bin/env python3
"""Apple Calendar via the signed app with an isolated calendar and real PostgreSQL."""
from datetime import datetime, timezone
import plistlib
import subprocess

from signed_workspace import require, run


def uid(n):
    return f"32000000-0000-4000-8000-{n:012d}"


def exercise(client, launch, files, app, cluster):
    bundle = app / "Contents"
    info = plistlib.loads((bundle / "Info.plist").read_bytes())
    require(info.get("NSCalendarsFullAccessUsageDescription"), "Пропущено описание разрешения")
    libs = subprocess.check_output(["otool", "-L", bundle / "MacOS/Trace"], text=True)
    require("/EventKit.framework/" not in libs, "Тестовая сборка не должна запрашивать живые события")
    date = datetime.now().astimezone().replace(day=9, hour=10, minute=0, second=0, microsecond=0)
    stamp = date.astimezone(timezone.utc).isoformat()
    with client() as rpc:
        rpc.request("people.create", id=uid(1), name="Автор макета")
        for index, title in [(2, "Рабочая сессия\nНе передавать эту заметку"), (3, "Личная встреча")]:
            rpc.request("entries.create", id=uid(index), kind="meeting", body=title,
                        dueAt=stamp, durationMinutes=40, private=index == 3)
    require(launch("apple-calendar") == {"calendar": "denied+changed+import+update+export"},
            "Проверьте отказ, отмену и повторное сохранение")
    with client() as rpc:
        rows = rpc.request("entries.list", filters=dict(kind="meeting", private=False))["items"]
        require(len(rows) == 2, "Лишняя встреча в общей базе")
        imported = next(row for row in rows if row["id"] != uid(2))
        require(imported["body"] == "Сверка прототипа" and imported["participants"] == [uid(1)]
                and imported["revision"] == 2 and imported["durationMinutes"] == 55 and imported["dueAt"],
                "Перенос должен обновлять ту же встречу и сохранять участников")
        require(rpc.request("entries.get", id=uid(2))["revision"] == 1, "Экспорт изменил исходную запись")
        require(rpc.request("entries.get", id=uid(3), private=True)["revision"] == 1, "Изменена личная запись")
    print("PASS: synthetic Apple Calendar, signed client, denied access, conflict, import, update, export")


if __name__ == "__main__":
    run(32, exercise, __doc__)
