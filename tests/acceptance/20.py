#!/usr/bin/env python3
"""Exercise Patch 20 in the signed smoke app with a disposable PostgreSQL cluster."""
import argparse
import contextlib
from datetime import datetime, time, timedelta
import json
import os
from pathlib import Path
import platform
import plistlib
import re
import runpy
import shutil
import subprocess
import sys
import tempfile
import zipfile

ROOT = Path(__file__).resolve().parents[2]
QA = ROOT / "build/qa/20/after"
LAYOUT = runpy.run_path(str(ROOT / "tests/acceptance/11.py"))
TRACE = LAYOUT["TRACE"]
SUPPORT = runpy.run_path(str(ROOT / "tests/acceptance/04.py"))
Cluster, core, require = (SUPPORT[key] for key in ("Cluster", "core", "require"))
PRIVATE = "TRACE-20-PRIVATE-SYNTHETIC"
PROJECT = "Маяк"
PERSON = "Марина Волкова"
TOPIC = "Обсуждение прототипа"


def uid(index):
    return f"20000000-0000-4000-8000-{index:012d}"


def bundles(app):
    metadata = (ROOT / "VERSION").read_text(encoding="ascii")
    require(re.fullmatch(r"(?:0|[1-9][0-9]*)(?:\.(?:0|[1-9][0-9]*)){2} [1-9][0-9]*\n?", metadata),
            "VERSION должен содержать X.Y.Z и положительный номер сборки")
    version, build = metadata.split()
    release = ROOT / "build/release"
    archive = release / f"Trace-{version}-{platform.machine()}.zip"
    with zipfile.ZipFile(archive) as package:
        info = package.read("Trace.app/Contents/Info.plist")
        require(info == (release / "Trace.app/Contents/Info.plist").read_bytes(),
                "Метаданные ZIP отличаются от сборки")
        require(package.read("Trace.app/Contents/Resources/ImportKit/scripts/app_import.py")
                == (ROOT / "scripts/app_import.py").read_bytes(), "В ZIP отсутствует актуальный импортёр")
    require((app / "Contents/Resources/ImportKit/scripts/app_import.py").read_bytes()
            == (ROOT / "scripts/app_import.py").read_bytes(), "В smoke отсутствует актуальный импортёр")
    smoke = (app / "Contents/Info.plist").read_bytes()
    for data, identifier in ((smoke, "local.trace.smoke"), (info, "local.trace")):
        plist = plistlib.loads(data)
        require((plist["CFBundleShortVersionString"], plist["CFBundleVersion"], plist["CFBundleIdentifier"])
                == (version, build, identifier), "Неверный номер сборки или профиль приложения")
    return f"{version} ({build})"


def initialize(app, cluster, host):
    home = cluster.home.resolve()
    root = home.parent
    require(root.parent == Path(tempfile.gettempdir()).resolve()
            and root.name.startswith("trace-core-test-")
            and all(path.stat().st_mode & 0o777 == 0o700 for path in (root, home))
            and re.fullmatch(r"trace_test_[a-f0-9]{12}", cluster.project)
            and cluster.port not in (55432, 55433) and not any(home.iterdir()),
            "Ожидался пустой временный профиль")
    isolated = root / "Importer Home"
    isolated.mkdir(mode=0o700)
    docker = isolated / "Docker"
    docker.mkdir(mode=0o700)
    env = dict(HOME=str(isolated), CFFIXED_USER_HOME=str(isolated), TMPDIR=str(root.parent),
               PATH="/opt/homebrew/bin:/usr/local/bin:" + TRACE["SYSTEM_PATH"]
               + ":/Applications/Docker.app/Contents/Resources/bin",
               DOCKER_HOST=host, DOCKER_CONFIG=str(docker), TRACE_TEST_HOME=str(home),
               TRACE_TEST_PORT=str(cluster.port), TRACE_TEST_PROJECT=cluster.project)
    script = app / "Contents/Resources/ImportKit/scripts/app_import.py"

    def start(**override):
        result = subprocess.run([sys.executable, "-I", "-B", script, "--test"], cwd=isolated,
                                env=env | override, input=b'{"kind":"start"}', capture_output=True,
                                check=True, timeout=165)
        return json.loads(result.stdout)

    marker = home / ".trace-test"
    require(start()["status"] == "error" and not any(home.iterdir()), "Принят профиль без маркера")
    marker.write_text(f"Trace test profile\n{cluster.port}\n", encoding="ascii")
    for override in (dict(TMPDIR=str(root)), dict(TRACE_TEST_PORT="1"), dict(TRACE_TEST_PROJECT="invalid")):
        require(start(**override)["status"] == "error" and list(home.iterdir()) == [marker],
                "Импортёр принял неверное окружение")
    require(start() == {"status": "applied"} and cluster.active.is_file(),
            "Импортёр не инициализировал пустой профиль")


def meeting(client, index, title, due=None, private=False):
    header = dict(id=uid(index), body=title, participants=[uid(1)], projectId=uid(2), private=private)
    if due:
        header["dueAt"] = due
    client.request("meeting.createWithActions", meeting=header, actions=[])
    stored = client.request("entries.get", id=uid(index), **({"private": True} if private else {}))
    require(stored["dueAt"] == due, "Время встречи не сохранено")


def calendar(client):
    # March in Berlin includes the daylight-saving transition.
    for index, due in ((10, "2036-02-29T22:59:59Z"), (11, "2036-02-29T23:00:00Z"),
                       (12, "2036-02-29T23:00:00Z"), (13, "2036-03-31T21:59:59Z"),
                       (14, "2036-03-31T22:00:00Z")):
        meeting(client, index, f"Проверка {index}\nСкрытый текст", due)
    meeting(client, 15, PRIVATE, "2036-03-07T10:00:00Z", private=True)
    client.request("entries.complete", id=uid(13), expectedRevision=1)
    params = dict(year=2036, month=3, timeZone="Europe/Berlin", limit=1)
    cursor = None
    for index in (11, 12, 13):
        page = client.request("meeting.calendar", **params, cursor=cursor)
        items = page["items"]
        require(len(items) == 1 and items[0]["id"] == uid(index)
                and items[0]["title"] == f"Проверка {index}" and items[0]["projectTitle"] == PROJECT
                and items[0]["scheduled"] and items[0]["completed"] == (index == 13),
                "Неверная граница месяца, порядок, видимость или данные встречи")
        cursor = page["nextCursor"]
        require(bool(cursor) == (index != 13), "Неверное продолжение страницы")
        if index == 11:
            for changed in (dict(month=4), dict(timeZone="UTC"), dict(private=True)):
                client.request("meeting.calendar", **(params | changed), cursor=cursor, error="VALIDATION")
    utc = client.request("meeting.calendar", year=2036, month=3, timeZone="UTC")
    require([item["id"] for item in utc["items"]] == [uid(13), uid(14)], "Границы UTC не пересчитаны")


def seed(client, files):
    client.request("people.create", id=uid(1), name=PERSON)
    client.request("projects.create", id=uid(2), title=PROJECT, jiraKey="LIGHT-20")
    calendar(client)
    today = datetime.now().date()
    chosen = today.replace(day=12 if today.day != 12 else 13)
    for index, day, hour, title in (
            (20, chosen, 10, TOPIC), (21, chosen, 14, "Проверка навигации"),
            (22, chosen, 16, "План на следующую неделю"), (23, today, 11, "Демонстрация макетов"),
            (24, chosen + timedelta(days=2), 13, "Обсуждение обратной связи")):
        due = datetime.combine(day, time(hour, 30)).astimezone().isoformat()
        client.request("meeting.createWithActions",
                       meeting=dict(id=uid(index), body=title, participants=[uid(1)], projectId=uid(2),
                                    dueAt=due), actions=[])
    client.request("meeting.createWithActions", meeting=dict(
        id=uid(25), body=PRIVATE, private=True, participants=[uid(1)],
        dueAt=datetime.combine(chosen, time(12)).astimezone().isoformat()), actions=[])
    for index, title in enumerate(("Сверить сценарии первого запуска", "Подготовить иллюстрации",
                                   "Согласовать план тестирования"), 30):
        client.request("entries.create", id=uid(index), kind="action", body=title, projectId=uid(2),
                       dueAt=datetime.combine(today, time(index - 20)).astimezone().isoformat())
    client.request("entries.create", id=uid(33), kind="inbox", body="Идеи для следующей версии")
    (files / "day.txt").write_text(chosen.isoformat())


def verify(client, files):
    shared = client.request("entries.list", filters={"projectId": uid(2)})["items"]
    summaries = [row for row in shared if row["body"].startswith("# Обсуждение выпуска")]
    require(len(summaries) == 1 and summaries[0]["kind"] == "meeting"
            and summaries[0]["participants"] == [uid(1)] and not summaries[0]["private"]
            and "Изменённый источник" not in summaries[0]["body"], "Неверный импорт саммари")
    actions = [row for row in shared if row["parentId"] == summaries[0]["id"]]
    require(len(actions) == 2 and {row["body"]: row["ownerId"] for row in actions}
            == {"Сверить макеты": uid(1), "Подготовить отчёт": None}, "Поручения или владельцы потеряны")
    require(all(row["kind"] == "action" and not row["private"] for row in actions), "Видимость поручений")
    private = client.request("entries.list", filters={"private": True})["items"]
    imported = [row for row in private if "TRACE-SYNTHETIC-OBSIDIAN-17" in row["body"]]
    require(len(imported) == 1 and imported[0]["kind"] == "meeting" and imported[0]["private"],
            "Встреча из Obsidian отсутствует или продублирована")
    related = [row for row in private if row["parentId"] == imported[0]["id"]]
    require(len(related) == 2 and all(row["kind"] == "action" and row["private"] for row in related),
            "Поручения Obsidian не перенесены")
    attachments = client.request("attachments.list", entryId=imported[0]["id"], private=True)["items"]
    require(len(attachments) == 1 and attachments[0]["filename"] == "пример.png", "Вложение не перенесено")
    client.request("entries.get", id=imported[0]["id"], error="NOT_FOUND")
    require(PRIVATE not in json.dumps(client.request("entries.list")), "Личная встреча попала в общий список")
    created = [row for row in client.request("entries.list", filters={"kind": "meeting"})["items"]
               if row["body"] == "Встреча по календарю"]
    require(len(created) == 1 and created[0]["participants"] == [uid(1)] and created[0]["dueAt"],
            "Встреча из календаря не сохранена")
    due = datetime.fromisoformat(created[0]["dueAt"].replace("Z", "+00:00")).astimezone()
    require(due.date().isoformat() == (files / "day.txt").read_text() and due.second == 0,
            "Календарь не сохранил выбранную дату и время")


def images(artifacts):
    names = [f"{section}-{size}-{theme}" for section in ("overview", "calendar", "transfer")
             for size in ("wide", "compact") for theme in ("light", "dark")]
    names.extend(["summary-wide-light", "summary-preview-wide-light", "obsidian-wide-light"])
    result = {name: LAYOUT["describe"](artifacts / "patch20" / f"{name}.png") for name in names}
    require(len({item["sha256"] for item in result.values()}) == len(names), "Повторяющиеся снимки")
    require(result["calendar-wide-light"]["width"] > result["calendar-compact-light"]["width"] * 1.4,
            "Не проверена узкая компоновка")
    return result


def run(artifacts, built):
    os.umask(0o077)
    host = TRACE["local_docker"]()
    artifacts.mkdir(parents=True, exist_ok=True)
    if not built:
        subprocess.run(["bash", "scripts/build.sh", "smoke"], cwd=ROOT,
                       env=dict(os.environ, GOTELEMETRY="off"), check=True, timeout=210)
    app = ROOT / "build/smoke/Trace Smoke.app"
    subprocess.run(["/usr/bin/codesign", "--verify", "--deep", "--strict", app], check=True, timeout=20)
    version = bundles(app)
    sdk = LAYOUT["linked_sdk"](app / "Contents/MacOS/Trace")
    binary = app / "Contents/Helpers/trace-core"
    with tempfile.TemporaryDirectory(prefix="trace-core-test-") as temporary, contextlib.ExitStack() as stack:
        root = Path(temporary).resolve()
        cluster = Cluster("test", root / "Patch 20")
        stack.callback(SUPPORT["dispose_and_check"], cluster)
        initialize(app, cluster, host)
        SUPPORT["inspect_storage"](cluster)
        files = root / "Fixture files"
        shutil.copytree(ROOT / "examples/obsidian", files / "Vault")
        with core(binary, cluster, forbidden_stderr=(PRIVATE.encode(),)) as client:
            SUPPORT["verify_health"](client, cluster)
            seed(client, files)
        print("PASS: calendar RPC, DST, pagination, privacy and bundle versions", flush=True)
        cluster.compose("stop", "db")
        checks = TRACE["launch_smoke"](app, cluster, files, "patch20", host, artifacts)
        require(checks == dict(calendar="months+day+open+return+create", overview="capture+meeting+import",
                               data="start+export+inspect+summary+obsidian", imports="preview+stale+apply+repeat",
                               settings=version, layout="wide+compact+light+dark"),
                "Неполный сценарий Patch 20")
        with core(binary, cluster, forbidden_stderr=(PRIVATE.encode(),)) as client:
            verify(client, files)
    (artifacts / "report.json").write_text(
        json.dumps(dict(checks=checks, images=images(artifacts), sdk=sdk), indent=2, ensure_ascii=False) + "\n")
    print("PASS: Patch 20 signed UI, saved meetings, imports, privacy and screenshots")


if __name__ == "__main__":
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--artifacts", type=Path, default=QA)
    parser.add_argument("--built", action="store_true", help="Use already built smoke app")
    args = parser.parse_args()
    run(args.artifacts.resolve(), args.built)
