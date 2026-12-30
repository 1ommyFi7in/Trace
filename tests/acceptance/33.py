#!/usr/bin/env python3
"""Exercise manual transcript review and verify the signed kit's writes through the real test helper."""
from datetime import datetime, timezone
import json
from pathlib import Path
import subprocess
import sys
import tempfile

from signed_workspace import TRACE, require, run


PERSON = "33000000-0000-4000-8000-000000000001"
PROJECT = "33000000-0000-4000-8000-000000000002"
SOURCE = """Проект: Атлас
Алёна Соколова: Я разверну стенд до пятницы.
Алёна Соколова: Я проверю лог, если успею.
Решили ли мы согласовать проект?
Решили: Сохранить фильтры."""
UNCLEAR = "Алёна Соколова: Я обновлю инструкцию до пятницы или понедельника."
FRIDAY = datetime(2031, 2, 21, tzinfo=timezone.utc)


def summary_kit(app, cluster, files, health):
    home = files.parent / "Kit"
    home.mkdir()
    env = dict(HOME=str(home), CFFIXED_USER_HOME=str(home), TMPDIR=str(Path(tempfile.gettempdir()).resolve()),
               PATH=TRACE["SYSTEM_PATH"], DOCKER_HOST=TRACE["local_docker"](), TRACE_TEST_HOME=str(cluster.home),
               TRACE_TEST_PORT=str(cluster.port), TRACE_TEST_PROJECT=cluster.project)
    script = app / "Contents/Resources/ImportKit/scripts/app_import.py"
    request = dict(kind="summary", sourceId="transcript-33", project="", timeZone="UTC", meetingDate="2031-02-17",
                   workspace=health["workspace"], database=health["database"], private=False, createMissing=False)

    def invoke(source, **options):
        reply = subprocess.run([sys.executable, "-I", "-B", script, "--test"], env=env, cwd=home, timeout=60,
                               input=json.dumps(request | dict(source=source) | options).encode(),
                               capture_output=True, check=True)
        return json.loads(reply.stdout)

    return invoke


def instant(value):
    return datetime.fromisoformat(value.replace("Z", "+00:00"))


def check_preview(reply, expected):
    require(reply["status"] == "preview" and reply.get("fingerprint"), "Подсказки помешали проверить встречу")
    plan = reply["plan"]
    require(plan["project"]["id"] == PROJECT and plan["meeting"]["participants"] == [PERSON],
            "Потерян проект или говорящий")
    hints = plan["reviewHints"]
    require(sorted(h["line"] for h in hints) == sorted(expected) and
            all(expected[h["line"]] in h["text"].lower() and h["reason"].strip() for h in hints),
            "Нужны исходные фразы с верными номерами строк и пояснениями")
    require(len(plan["actions"]) == 1 and len(plan["decisions"]) == 1,
            "Неявная фраза попала в поручения или решения")
    action = plan["actions"][0]
    require(action["line"] == 2 and action["ownerId"] == PERSON and action["body"] == "Развернуть стенд"
            and instant(action["dueAt"]) == FRIDAY, "Прямое обещание, говорящий или относительный срок разобраны неверно")
    require(plan["decisions"][0]["body"] == "Сохранить фильтры", "Явное решение не распознано")


def exercise(client, launch, files, app, cluster):
    with client() as rpc:
        rpc.request("people.create", id=PERSON, name="Алёна Соколова")
        rpc.request("projects.create", id=PROJECT, title="Атлас", jiraKey="ATL")
        health = rpc.request("health")

    (files / "transcript-33.txt").write_text(SOURCE, encoding="utf-8")
    require(launch("precise-meeting-analysis") == {"analysis": "date+hints+edit+cancel"},
            "Не проверены ручной разбор и возврат к тексту")

    invoke = summary_kit(app, cluster, files, health)
    expected = {3: "проверю лог", 4: "согласовать проект"}
    check_preview(invoke(SOURCE), expected)
    source = SOURCE + "\n" + UNCLEAR
    preview = invoke(source)
    check_preview(preview, expected | {6: "обновлю инструкцию"})
    approved = preview["fingerprint"]
    require(invoke(source, meetingDate="2031-02-24", fingerprint=approved)["status"] == "error",
            "При смене даты встречи принят прежний отпечаток")
    with client() as rpc:
        require(not rpc.request("entries.list", filters={})["items"], "Отмена или проверка записала данные")

    require(invoke(source, fingerprint=approved)["status"] == "applied", "Подтверждённая встреча не сохранена")
    with client() as rpc:
        rows = rpc.request("entries.list", filters={})["items"]
        require(not rpc.request("entries.list", filters={"private": True})["items"], "Изменились личные записи")
        require(sorted(row["kind"] for row in rows) == ["action", "decision", "meeting"],
                "В базе появились лишние записи или потеряно подтверждённое действие")
        saved = {row["kind"]: row for row in rows}
        meeting, action, decision = (saved[kind] for kind in ("meeting", "action", "decision"))
        require(all(row["projectId"] == PROJECT for row in rows) and meeting["participants"] == [PERSON]
                and meeting["body"] == source and not meeting.get("dueAt"),
                "Потерян текст, проект, собеседник или дата разбора стала датой календаря")
        require(action["parentId"] == decision["parentId"] == meeting["id"] and action["ownerId"] == PERSON
                and instant(action["dueAt"]) == FRIDAY and action["body"] == "Развернуть стенд"
                and decision["body"] == "Сохранить фильтры", "В базе неверные связи, срок или результаты")
    print("PASS: signed review, retained transcript, relative deadline, only explicit action and decision persisted")


if __name__ == "__main__":
    run(33, exercise, __doc__)
