#!/usr/bin/env python3
"""Exercise manual and scheduled brief creation inside the signed app, without calendar services."""
import argparse
import contextlib
import datetime as dt
import os
from pathlib import Path
import runpy
import tempfile

ROOT = Path(__file__).resolve().parents[2]
QA = ROOT / "build/qa/28/after"
TRACE = runpy.run_path(str(ROOT / "tests/acceptance/11.py"))["TRACE"]
SUPPORT = runpy.run_path(str(ROOT / "tests/acceptance/04.py"))
Cluster, core, require = (SUPPORT[key] for key in ("Cluster", "core", "require"))


def uid(n):
    return f"28000000-0000-4000-8000-{n:012d}"


def seed(client):
    now = dt.datetime.now(dt.timezone.utc).replace(microsecond=0)

    def at(minutes):
        return (now + dt.timedelta(minutes=minutes)).isoformat().replace("+00:00", "Z")

    client.request("people.create", id=uid(1), name="Автор макета")
    client.request("people.create", id=uid(2), name="Оператор стенда")
    client.request("meeting.createWithActions",
                   meeting=dict(id=uid(3), body="Первая версия макета", dueAt=at(-1440),
                                participants=[uid(1)], meetingType="oneOnOne"),
                   actions=[dict(id=uid(4), body="Сверить цвета", dueAt=at(-20)),
                            dict(id=uid(5), body="Передать исходники", ownerId=uid(1)),
                            dict(id=uid(6), body="Обновить таблицу", ownerId=uid(1))])
    client.request("entries.complete", id=uid(6), expectedRevision=1, result="Таблица обновлена")
    client.request("entries.create", id=uid(7), kind="inbox", body="Когда готово демо?", participants=[uid(1)])
    client.request("entries.create", id=uid(8), kind="meeting", body="Показ стенда", participants=[uid(2)],
                   meetingType="oneOnOne", dueAt=at(6))
    client.request("entries.create", id=uid(9), kind="action", body="Согласовать формат демо", ownerId=uid(2))
    client.request("entries.create", id=uid(10), kind="inbox", body="ИСКЛЮЧИТЬ личное?", private=True,
                   participants=[uid(1)])
    client.request("entries.create", id=uid(11), kind="meeting", body="ИСКЛЮЧИТЬ будущее",
                   participants=[uid(1)], meetingType="oneOnOne", dueAt=at(2800))
    return at(6)


def check_saved(client, scheduled_at):
    scheduled = client.request("entries.get", id=uid(8))
    require(scheduled["revision"] == 2 and scheduled["dueAt"] == scheduled_at
            and scheduled["body"].startswith("Показ стенда") and "Согласовать формат демо" in scheduled["body"]
            and len(client.request("meeting.agenda", personId=uid(2))["past"]) == 1,
            "Подготовка по времени должна обновить единственную исходную встречу")
    agenda = client.request("meeting.agenda", personId=uid(1))
    meetings = [e for e in agenda["past"] if e["kind"] == "meeting" and e["id"] not in (uid(3), uid(11))]
    require(len(meetings) == 1 and meetings[0]["meetingType"] == "oneOnOne"
            and meetings[0]["participants"] == [uid(1)], "Новая встреча не попала в историю человека")
    body = meetings[0]["body"]
    require("ИСКЛЮЧИТЬ" not in body and "Согласовать формат демо" not in body
            and all(s in body for s in ("Сверить цвета", "Таблица обновлена", "Передать исходники",
                                        "Когда готово демо?", "Уточнили требования к макету.")),
            "В повестку попали чужие сведения или потерялись правки")
    require([e["id"] for e in agenda["mine"]] == [uid(4)] and [e["id"] for e in agenda["theirs"]] == [uid(5)],
            "При записи встречи созданы повторные поручения")


def run(artifacts, *, built=False):
    os.umask(0o077)
    host = TRACE["local_docker"]()
    app = TRACE["signed_smoke"](built=built)
    binary = app / "Contents/Helpers/trace-core"
    with tempfile.TemporaryDirectory(prefix="trace-core-test-") as temporary, contextlib.ExitStack() as stack:
        root = Path(temporary).resolve()
        cluster = Cluster("test", root / "One on one")
        stack.callback(SUPPORT["dispose_and_check"], cluster)
        cluster.start()
        SUPPORT["inspect_storage"](cluster)
        files = root / "Fixture files"
        files.mkdir()
        with core(binary, cluster) as client:
            scheduled = seed(client)
        checks = TRACE["launch_smoke"](app, cluster, files, "one-to-one", host, artifacts)
        require(checks == {"oneOnOne": "scheduled+manual+edited+history"}, "Неполная проверка повестки")
        with core(binary, cluster) as client:
            check_saved(client, scheduled)
    print("PASS: real 1:1 preparation, update existing meeting, manual draft, privacy, history, no duplicates")


if __name__ == "__main__":
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--artifacts", type=Path, default=QA)
    parser.add_argument("--built", action="store_true", help="Use the already built signed smoke app")
    args = parser.parse_args()
    run(args.artifacts.resolve(), built=args.built)
