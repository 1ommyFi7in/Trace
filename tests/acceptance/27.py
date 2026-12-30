#!/usr/bin/env python3
"""Check commitment history and completion in a signed test build on disposable PostgreSQL."""
import argparse
import contextlib
import os
from pathlib import Path
import runpy
import tempfile

ROOT = Path(__file__).resolve().parents[2]
QA = ROOT / "build/qa/27/after"
TRACE = runpy.run_path(str(ROOT / "tests/acceptance/11.py"))["TRACE"]
SUPPORT = runpy.run_path(str(ROOT / "tests/acceptance/04.py"))
Cluster, core, require = (SUPPORT[key] for key in ("Cluster", "core", "require"))


def identifier(index):
    return f"27000000-0000-4000-8000-{index:012d}"


PERSON, MEETING, ACTION, WAITING, OTHER, SENSITIVE = (identifier(i) for i in range(25, 31))
DUE = "2027-01-17T17:00:00Z"
MOVED = "2027-01-18T17:00:00Z"
RESULT = "**Готово**\n\n- Проверили подсветку стенда"
MARKER = "TRACE-27-SYNTHETIC-PRIVATE"


def history(client, entry):
    return client.request("entries.history", id=entry)["items"]


def check_meeting(client, cluster):
    client.request("people.create", id=PERSON, name="Координатор стенда")
    client.request("people.create", id=OTHER, name="Проверяющий стенда")
    meeting = dict(id=MEETING, body="Обсуждение макета стенда", participants=[PERSON])
    action = dict(id=ACTION, body="Сверить макет стенда", ownerId=PERSON, dueAt=DUE)
    client.request("meeting.createWithActions", meeting=meeting, actions=[
        action, dict(id=identifier(32), body="Неверная связь", ownerId=identifier(33))], error="VALIDATION")
    database = cluster.state()["database"]
    require(cluster.sql(f"SELECT count(*) FROM public.preferences WHERE key LIKE "
                        f"'system.entries.history.{ACTION}.%';", database) == "0",
            "Откат встречи оставил событие создания")
    for _ in range(2):
        client.request("meeting.createWithActions", meeting=meeting, actions=[action])
    item = client.request("entries.update", id=ACTION, expectedRevision=1, patch={"dueAt": MOVED})
    require(item["parentId"] == MEETING and item["ownerId"] == PERSON and item["revision"] == 2,
            "Перенос потерял встречу или ответственного")
    client.request("entries.update", id=ACTION, expectedRevision=1, patch={"dueAt": None}, error="CONFLICT")
    client.request("entries.complete", id=ACTION, expectedRevision=1, result=RESULT, error="CONFLICT")
    events = history(client, ACTION)
    require([(e["revision"], e["event"]) for e in events] == [(2, "changed"), (1, "created")]
            and events[0]["fromDueAt"] == DUE == events[1]["dueAt"] and events[0]["dueAt"] == MOVED
            and events[0]["at"] == item["updatedAt"] and events[1]["ownerId"] == PERSON,
            "Повтор или конфликт исказил историю переноса")
    client.request("entries.history", id=MEETING, error="NOT_FOUND")
    client.request("entries.history", id=identifier(99), error="NOT_FOUND")
    client.request("entries.complete", id=MEETING, expectedRevision=1, result=RESULT, error="VALIDATION")


def check_waiting(client):
    client.request("entries.create", id=WAITING, kind="waiting", body="Проверка подсветки",
                   ownerId=PERSON, followUpAt=DUE)
    client.request("entries.update", id=WAITING, expectedRevision=1,
                   patch={"ownerId": OTHER, "followUpAt": MOVED})
    client.request("entries.update", id=WAITING, expectedRevision=2, patch={"body": "Повторная проверка"})
    for result in (None, " ", "а" * 2001, "a\0b"):
        client.request("entries.complete", id=WAITING, expectedRevision=3, result=result, error="VALIDATION")
    done = client.request("entries.complete", id=WAITING, expectedRevision=3, result=RESULT)
    require(done["doneAt"] and "result" not in done and done["revision"] == 4,
            "Завершение изменило формат записи")
    require(client.request("entries.complete", id=WAITING, expectedRevision=4) == done,
            "Повторное завершение создало новую ревизию")
    client.request("entries.complete", id=WAITING, expectedRevision=4, result=RESULT, error="VALIDATION")
    client.request("entries.reopen", id=WAITING, expectedRevision=4, result=RESULT, error="VALIDATION")
    client.request("entries.reopen", id=WAITING, expectedRevision=4)
    first = client.request("entries.history", id=WAITING, limit=2)
    cursor = first["nextCursor"]
    client.request("entries.complete", id=WAITING, expectedRevision=5)
    tail = client.request("entries.history", id=WAITING, limit=2, cursor=cursor)
    events = first["items"] + tail["items"]
    require(not tail.get("nextCursor") and
            [(e["revision"], e["event"]) for e in events] == [
                (5, "reopened"), (4, "completed"), (2, "changed"), (1, "created")]
            and events[1]["result"] == RESULT and events[2]["fromOwnerId"] == PERSON
            and events[2]["ownerId"] == OTHER and events[2]["fromFollowUpAt"] == DUE
            and events[2]["followUpAt"] == MOVED,
            "Нарушена пагинация, потерян ответственный, результат или дата проверки")
    latest = history(client, WAITING)
    require(latest[1:] == events and latest[0]["revision"] == 6 and "result" not in latest[0],
            "Переоткрытие перенесло старый результат на повторное завершение")
    for invalid in (dict(limit=0), dict(limit=101), dict(cursor=cursor), dict(private=True)):
        client.request("entries.history", id=ACTION, error="VALIDATION", **invalid)


def check_privacy(client, cluster):
    converted = identifier(41)
    client.request("entries.create", id=converted, kind="action", body="Согласовать цвета")
    client.request("entries.complete", id=converted, expectedRevision=1, result=RESULT)
    prior = history(client, converted)
    client.request("entries.update", id=converted, expectedRevision=2, patch={"kind": "inbox"})
    client.request("entries.history", id=converted, error="NOT_FOUND")
    client.request("entries.update", id=converted, expectedRevision=3, patch={"kind": "action"})
    require(history(client, converted)[1:] == prior, "Смена вида общей записи потеряла результат")
    client.request("entries.update", id=converted, expectedRevision=4, patch={"kind": "inbox"})
    client.request("entries.update", id=converted, expectedRevision=5, patch={"private": True})
    client.request("entries.update", id=converted, expectedRevision=6, private=True,
                   patch={"kind": "action", "private": False})
    require([e["revision"] for e in history(client, converted)] == [7],
            "Переход в личную область через другой вид сохранил прежнюю историю")

    client.request("entries.create", id=SENSITIVE, kind="action", body="Временная запись")
    client.request("entries.complete", id=SENSITIVE, expectedRevision=1, result=MARKER)
    cursor = client.request("entries.history", id=SENSITIVE, limit=1)["nextCursor"]
    client.request("entries.update", id=SENSITIVE, expectedRevision=2, patch={"private": True})
    client.request("entries.history", id=SENSITIVE, cursor=cursor, error="NOT_FOUND")
    client.request("entries.reopen", id=SENSITIVE, expectedRevision=3, private=True)
    client.request("entries.update", id=SENSITIVE, expectedRevision=4, private=True,
                   patch={"ownerId": OTHER, "dueAt": DUE, "body": MARKER})
    client.request("entries.complete", id=SENSITIVE, expectedRevision=5, private=True, result=MARKER,
                   error="VALIDATION")
    require(cluster.sql(f"SELECT count(*) FROM public.preferences WHERE key LIKE "
                        f"'system.entries.history.{SENSITIVE}.%';", cluster.state()["database"]) == "0",
            "Служебное хранилище сохранило историю личной записи")
    item = client.request("entries.update", id=SENSITIVE, expectedRevision=5, private=True,
                          patch={"private": False, "ownerId": None, "dueAt": None, "body": "Общий текст"})
    require(history(client, SENSITIVE) == [dict(revision=6, event="created", at=item["updatedAt"])]
            and client.request("entries.history", id=SENSITIVE, cursor=cursor)["items"] == [],
            "Повторная публикация раскрыла данные прежнего периода")
    client.request("entries.complete", id=SENSITIVE, expectedRevision=6)


def check_core(binary, cluster, root):
    with core(binary, cluster, forbidden_stderr=(RESULT.encode(), MARKER.encode())) as client:
        check_meeting(client, cluster)
        check_waiting(client)
        check_privacy(client, cluster)
        before = {entry: history(client, entry) for entry in (ACTION, WAITING, SENSITIVE)}
        exports = root / "Exports"
        exports.mkdir()
        archive = client.request("backup.export", directory=str(exports))["path"]
        client.request("entries.complete", id=ACTION, expectedRevision=2, result=RESULT)
        preview = client.request("backup.inspect", path=archive)
        client.request("backup.restore", path=archive, fingerprint=preview["fingerprint"], confirmed=True)
    with core(binary, cluster, forbidden_stderr=(RESULT.encode(), MARKER.encode())) as client:
        require(before == {entry: history(client, entry) for entry in before},
                "Перенос копии и перезапуск изменили историю")
        action = client.request("entries.get", id=ACTION)
        require(not action["doneAt"] and action["revision"] == 2 and action["dueAt"] == MOVED,
                "После восстановления действие не вернулось к перенесённому сроку")
    print("PASS: commitments, conflicts, private scope, pagination, Markdown result and backup", flush=True)


def check_ui(app, cluster, files, artifacts, host):
    checks = TRACE["launch_smoke"](app, cluster, files, "commitments", host, artifacts)
    require(checks == {"commitments": "source+rescheduled+completed"}, "Неполный сценарий договорённостей")
    with core(app / "Contents/Helpers/trace-core", cluster) as client:
        item = client.request("entries.get", id=ACTION)
        events = history(client, ACTION)
        require(item["doneAt"] and item["parentId"] == MEETING and item["dueAt"] == MOVED
                and item["revision"] == 3 and [e["revision"] for e in events] == [3, 2, 1]
                and events[0]["event"] == "completed" and events[0]["result"] == "Макет **проверен**",
                "Редактор не сохранил результат, срок или исходную встречу")
    print("PASS: signed Focus UI, source meeting, reschedule, completion with Markdown, completed list")


def run(artifacts, *, built=False):
    os.umask(0o077)
    host = TRACE["local_docker"]()
    artifacts.mkdir(parents=True, exist_ok=True)
    app = TRACE["signed_smoke"](built=built)
    binary = app / "Contents/Helpers/trace-core"
    with tempfile.TemporaryDirectory(prefix="trace-core-test-") as temporary, contextlib.ExitStack() as stack:
        root = Path(temporary).resolve()
        cluster = Cluster("test", root / "Commitments")
        stack.callback(SUPPORT["dispose_and_check"], cluster)
        cluster.start()
        SUPPORT["inspect_storage"](cluster)
        files = root / "Fixture files"
        files.mkdir()
        check_core(binary, cluster, root)
        check_ui(app, cluster, files, artifacts, host)


if __name__ == "__main__":
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--artifacts", type=Path, default=QA)
    parser.add_argument("--built", action="store_true", help="Use the already built signed smoke app")
    args = parser.parse_args()
    run(args.artifacts.resolve(), built=args.built)
