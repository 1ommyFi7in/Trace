#!/usr/bin/env python3
"""Check transcript analysis, explicit rescheduling and atomic decisions in the signed kit."""
import json
from pathlib import Path
import subprocess
import sys
import tempfile

from signed_workspace import TRACE, require, run


def uid(n):
    return f"29000000-0000-4000-8000-{n:012d}"


PERSON, PROJECT, OLD, OPEN, PRIVATE = [uid(i) for i in range(1, 6)]
SOURCE = """Проект: Атлас
Тема: Фильтры
Алёна Соколова: Я подготовлю макет до 2031-02-20.
Решили: Сохранить фильтры."""
OLD_DUE = "2031-02-15T00:00:00Z"
NEW_DUE = "2031-02-20T00:00:00Z"


def seed(client):
    client.request("people.create", id=PERSON, name="Алёна Соколова")
    client.request("projects.create", id=PROJECT, title="Атлас", jiraKey="ATL")
    client.request("meeting.createWithActions",
                   meeting=dict(id=OLD, participants=[PERSON], projectId=PROJECT, body="Фильтры и макет"),
                   actions=[dict(id=OPEN, body="Подготовить макет", dueAt=OLD_DUE, ownerId=PERSON)])
    client.request("entries.create", id=PRIVATE, kind="action", body="Подготовить макет",
                   projectId=PROJECT, ownerId=PERSON, private=True)
    client.request("entries.create", id=uid(6), kind="meeting", body="Фильтры. ЛИЧНЫЙ-МАРКЕР",
                   projectId=PROJECT, participants=[PERSON], private=True)
    return client.request("health")


def check_atomicity(client):
    batch = dict(meeting=dict(id=uid(10), body="Согласование", participants=[PERSON], projectId=PROJECT),
                 decisions=[dict(id=uid(11), body="Изменить подпись")],
                 actions=[dict(id=uid(12), body="Тест")])
    move = dict(id=OPEN, expectedRevision=1, dueAt=NEW_DUE)
    for problem, change in [("CONFLICT", dict(expectedRevision=42)), ("NOT_FOUND", dict(id=PRIVATE)),
                            ("VALIDATION", dict(id=OLD)), ("VALIDATION", dict(dueAt=None)),
                            ("VALIDATION", dict(id=uid(11))), ("VALIDATION", dict(body="Замена"))]:
        client.request("meeting.createWithActions", **batch, updates=[move | change], error=problem)
        for i in (10, 11, 12):
            client.request("entries.get", id=uid(i), error="NOT_FOUND")
    require(len(client.request("entries.history", id=OPEN)["items"]) == 1, "Ошибка изменила историю сроков")


def exercise(client, launch, files, app, cluster):
    with client() as rpc:
        health = seed(rpc)
        check_atomicity(rpc)
    checks = launch("meeting-analysis")
    require(checks == {"analysis": "transcript+match+review+cancel"}, "Неполная проверка мастера")
    with client() as rpc:
        require(len(rpc.request("entries.list", filters=dict(projectId=PROJECT))["items"]) == 2,
                "Отмена предпросмотра изменила базу")

    home = files.parent / "Kit"
    home.mkdir()
    env = dict(HOME=str(home), CFFIXED_USER_HOME=str(home), TMPDIR=str(Path(tempfile.gettempdir()).resolve()),
               PATH=TRACE["SYSTEM_PATH"], DOCKER_HOST=TRACE["local_docker"](), TRACE_TEST_HOME=str(cluster.home),
               TRACE_TEST_PORT=str(cluster.port), TRACE_TEST_PROJECT=cluster.project)
    script = app / "Contents/Resources/ImportKit/scripts/app_import.py"
    base = dict(kind="summary", source=SOURCE, sourceId="transcript-29", project="", timeZone="UTC",
                workspace=health["workspace"], database=health["database"], private=False, createMissing=False)

    def invoke(**kwargs):
        reply = subprocess.run([sys.executable, "-I", "-B", script, "--test"], env=env, cwd=home, timeout=60,
                               input=json.dumps(base | kwargs).encode(), capture_output=True, check=True)
        return json.loads(reply.stdout)

    blocked = invoke()
    require(blocked["status"] == "blocked" and not blocked.get("fingerprint")
            and "ЛИЧНЫЙ-МАРКЕР" not in json.dumps(blocked, ensure_ascii=False), "Неверная область совпадений")
    plan = blocked["plan"]
    require(plan["project"]["id"] == PROJECT and plan["meeting"]["participants"] == [PERSON]
            and plan["topics"] and plan["decisions"][0]["body"] == "Сохранить фильтры"
            and [i["id"] for i in plan["matches"]] == [OPEN] and plan["previous"][0]["id"] == OLD,
            "Неверный разбор речи или сравнение с историей")
    choice = {"3": "update:" + OPEN}
    review = invoke(choices=choice)
    require(review["status"] == "preview", "Выбранный перенос требует повторной проверки")
    approved = dict(choices=choice, fingerprint=review["fingerprint"])
    require(invoke(**(approved | dict(choices={"3": "create"})))["status"] == "error",
            "Отпечаток разрешил изменение выбора")
    require(invoke(**approved)["status"] == "applied", "Подтверждённый перенос не сохранился")
    require(invoke(**approved)["status"] != "applied", "Повторный импорт разрешён")
    with client() as rpc:
        saved = rpc.request("entries.get", id=OPEN)
        history = rpc.request("entries.history", id=OPEN)["items"]
        require(saved["revision"] == 2 and saved["dueAt"] == NEW_DUE and saved["parentId"] == OLD
                and history[0]["fromDueAt"] == OLD_DUE and history[0]["dueAt"] == NEW_DUE,
                "Изменены связи или потеряна история")
        rows = rpc.request("entries.list", filters=dict(projectId=PROJECT))["items"]
        require(len(rows) == 4 and len([i for i in rows if i["kind"] == "action"]) == 1 and
                any(i["kind"] == "decision" and i["parentId"] == plan["meeting"]["id"] for i in rows),
                "Повторное поручение или решение без источника")
    print("PASS: transcript, UI review and cancel, signed import kit, rollback, private scope, deadlines, decision")


if __name__ == "__main__":
    run(29, exercise, __doc__)
