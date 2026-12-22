#!/usr/bin/env python3
"""Exercise Markdown and Focus in a signed native window on temporary PostgreSQL."""
import argparse
import contextlib
from datetime import datetime, time, timedelta, timezone
import json
import os
from pathlib import Path
import runpy
import subprocess
import tempfile

ROOT = Path(__file__).resolve().parents[2]
QA = ROOT / "build/qa/16"
LAYOUT = runpy.run_path(str(ROOT / "tests/acceptance/11.py"))
TRACE = LAYOUT["TRACE"]
SUPPORT = runpy.run_path(str(ROOT / "tests/acceptance/04.py"))
Cluster, core, require = (SUPPORT[key] for key in ("Cluster", "core", "require"))
PERSON = "16000000-0000-0000-0000-000000000001"
PROJECT = "16000000-0000-0000-0000-000000000002"
PRIVATE_MARKER = "TRACE-16-PRIVATE-SYNTHETIC"
PRIVATE = f"    {PRIVATE_MARKER}  \n"
QUICK = "**Согласовать план демонстрации**"
ACTION = "**Собрать замечания к макетам и подготовить список решений для следующего обсуждения с командой**"
WAITING = "**Дождаться подтверждения времени встречи**"


def seed(binary, cluster):
    with core(binary, cluster, forbidden_stderr=(PRIVATE_MARKER.encode(),)) as client:
        client.request("people.create", id=PERSON, name="Мария Ветрова")
        client.request("projects.create", id=PROJECT, title="Подготовка демонстрации", leadId=PERSON)


def check_persisted(binary, cluster, before_date, after_date):
    with core(binary, cluster, forbidden_stderr=(PRIVATE_MARKER.encode(),)) as client:
        public = client.request("entries.list")["items"]
        require(len(public) == 3 and {entry["body"] for entry in public} == {QUICK, ACTION, WAITING},
                "Публичный источник Markdown не совпал с введённым")
        quick, action, waiting = (next(entry for entry in public if entry["body"] == body)
                                  for body in (QUICK, ACTION, WAITING))
        require(quick["kind"] == "inbox" and action["kind"] == "action" and waiting["kind"] == "waiting",
                "Введены неверные типы записи")
        require(action["dueAt"] and action["doneAt"] is None and waiting["doneAt"],
                "Перенос исходного срока или завершение не сохранены")
        due = datetime.fromisoformat(action["dueAt"].replace("Z", "+00:00"))
        expected_days = {date + timedelta(days=1) for date in (before_date, after_date)}
        require(due.date() in expected_days and due.time() == time(18), "Быстрый перенос не назначил завтра в 18:00 UTC")
        require(waiting["projectId"] == PROJECT and waiting["ownerId"] == PERSON,
                "Связи проекта и ответственного из формы не сохранились")
        personal = client.request("entries.list", filters={"private": True})["items"]
        require(len(personal) == 1 and personal[0]["body"] == PRIVATE and personal[0]["private"],
                "Личный источник Markdown потерял форматирование или приватность")
        entry_id = personal[0]["id"]
        client.request("entries.get", id=entry_id, error="NOT_FOUND")
        replay = client.request("entries.create", id=entry_id, kind="inbox", body=PRIVATE, private=True)
        require(replay["revision"] == personal[0]["revision"], "Повтор Markdown изменил ревизию записи")
        client.request("entries.create", id=entry_id, kind="inbox", body=PRIVATE_MARKER, private=True, error="CONFLICT")


def run(artifacts, before):
    os.umask(0o077)
    host = TRACE["local_docker"]()
    artifacts.mkdir(parents=True, exist_ok=True)
    subprocess.run(["bash", "scripts/build.sh", "smoke"], cwd=ROOT,
                   env=dict(os.environ, GOTELEMETRY="off"), check=True, timeout=210)
    app = ROOT / "build/smoke/Trace Smoke.app"
    subprocess.run(["/usr/bin/codesign", "--verify", "--deep", "--strict", app], check=True, timeout=20)
    TRACE["check_app_icon"](app)
    sdk = LAYOUT["linked_sdk"](app / "Contents/MacOS/Trace")
    binary = app / "Contents/Helpers/trace-core"
    with tempfile.TemporaryDirectory(prefix="trace-core-test-") as temporary, contextlib.ExitStack() as stack:
        root = Path(temporary).resolve()
        cluster = Cluster("test", root / "Focus Markdown")
        stack.callback(SUPPORT["dispose_and_check"], cluster)
        cluster.start()
        SUPPORT["inspect_storage"](cluster)
        files = root / "Fixture files"
        files.mkdir()
        seed(binary, cluster)
        before_date = datetime.now(timezone.utc).date()
        snapshot = TRACE["launch_smoke"](app, cluster, files, "focus-markdown", host, artifacts)
        require(snapshot == dict(markdown="keyboard+selection+preview+exact-source", quick="public+private-indented-code",
                                 focus="action+waiting+move+complete", links="project+owner",
                                 size="wide+narrow", theme="light+dark"), "Неполный UI сценарий")
        check_persisted(binary, cluster, before_date, datetime.now(timezone.utc).date())

    names = ("focus-wide-light", "focus-filled-wide-light", "focus-narrow-dark", "focus-editor-light",
             "quick-entry-markdown-edit-light", "quick-entry-markdown-light", "quick-entry-markdown-dark")
    images = {name: LAYOUT["describe"](artifacts / "focus-markdown" / f"{name}.png") for name in names}
    require(images["focus-wide-light"]["width"] > images["focus-narrow-dark"]["width"] * 1.4,
            "Снимки не покрывают две компоновки окна")
    require(images["quick-entry-markdown-light"]["sha256"] != images["quick-entry-markdown-dark"]["sha256"],
            "Светлый и тёмный быстрый ввод совпали")
    baseline = {}
    for source, target in (
        ("usability/quick-entry-first.png", "quick-entry-markdown-light"),
        ("focus-reminders.png", "focus-wide-light"),
    ):
        old = before / source
        if old.is_file():
            baseline[source] = LAYOUT["describe"](old)
            require(baseline[source]["sha256"] != images[target]["sha256"], "Снимок исходного интерфейса не изменился")
    (artifacts / "report.json").write_text(
        json.dumps(dict(checks=snapshot, images=images, baseline=baseline, sdk=sdk),
                   indent=2, ensure_ascii=False) + "\n", encoding="utf-8",
    )
    print("PASS: signed native Markdown selection and preview, exact persisted source, private entry, Focus actions and links")


if __name__ == "__main__":
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--artifacts", type=Path, default=QA / "after")
    parser.add_argument("--before", type=Path, default=QA / "before")
    args = parser.parse_args()
    run(args.artifacts.resolve(), args.before.resolve())
