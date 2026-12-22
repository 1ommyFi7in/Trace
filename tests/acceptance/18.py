#!/usr/bin/env python3
"""Exercise adaptive native panels in a signed app on temporary PostgreSQL."""
import argparse
import contextlib
import json
import os
from pathlib import Path
import runpy
import subprocess
import tempfile

ROOT = Path(__file__).resolve().parents[2]
QA = ROOT / "build/qa/18/after"
LAYOUT = runpy.run_path(str(ROOT / "tests/acceptance/11.py"))
TRACE = LAYOUT["TRACE"]
SUPPORT = runpy.run_path(str(ROOT / "tests/acceptance/04.py"))
Cluster, core, require = (SUPPORT[key] for key in ("Cluster", "core", "require"))
INBOX_ID = "18000000-0000-0000-0000-000000000001"
PERSON_ID = "18000000-0000-0000-0000-000000000002"
OTHER_PERSON_ID = "18000000-0000-0000-0000-000000000005"
PROJECT_ID = "18000000-0000-0000-0000-000000000003"
PERSON = "Вымышленный специалист по подготовке испытаний адаптивного интерфейса"
PROJECT = "Синтетический проект по проверке адаптивных списков и карточек"
INBOX = "Синтетическая запись для проверки адаптивного редактора"
EDITED = "**Синтетический черновик**"
PERSONAL = "**Синтетическая личная заметка**"
MEETING = "**Синтетический итог встречи один на один**"


def seed(binary, cluster):
    with core(binary, cluster) as client:
        client.request("people.create", id=PERSON_ID, name=PERSON)
        client.request("people.create", id=OTHER_PERSON_ID, name="Синтетический второй собеседник")
        client.request("projects.create", id=PROJECT_ID, title=PROJECT, leadId=PERSON_ID)
        for index in range(10, 34):
            client.request("entries.create", id=f"18000000-0000-0000-0000-{index:012d}",
                           kind="inbox", body=f"Синтетическая строка для прокрутки {index}")
        client.request("entries.create", id=INBOX_ID, kind="inbox", body=INBOX)
        client.request("entries.create", id="18000000-0000-0000-0000-000000000004",
                       kind="inbox", body=PERSONAL, private=True)


def check_persisted(binary, cluster):
    with core(binary, cluster) as client:
        item = client.request("entries.get", id=INBOX_ID)
        require(item["body"] == EDITED and item["revision"] == 2,
                "Черновик не сохранился в исходной записи ровно один раз")
        meetings = client.request("entries.list", filters={"kind": "meeting"})["items"]
        people = {person["id"]: person["name"] for person in client.request("people.list")["items"]}
        require(len(meetings) == 1 and meetings[0]["body"] == MEETING and not meetings[0]["private"]
                and meetings[0]["projectId"] is None and meetings[0]["participants"] == [PERSON_ID]
                and people[PERSON_ID] == PERSON,
                "Не создалась единственная общая встреча с выбранным человеком и точным исходником")
        personal = client.request("entries.list", filters={"private": True})["items"]
        require(len(personal) == 1 and personal[0]["body"] == PERSONAL and personal[0]["private"],
                "Просмотр личной карточки изменил исходник Markdown или приватность")


def check_images(artifacts):
    names = ("inbox-wide-light", "inbox-wide-dark", "inbox-compact-light", "inbox-compact-dark",
             "inbox-empty-compact-light", "person-compact-dark", "project-wide-light",
             "personal-compact-dark", "meeting-compact-dark", "person-meeting-compact-dark")
    images = {name: LAYOUT["describe"](artifacts / "adaptive-workspace" / f"{name}.png") for name in names}
    for layout in ("wide", "compact"):
        light, dark = (images[f"inbox-{layout}-{theme}"] for theme in ("light", "dark"))
        require(light["width"] == dark["width"] and light["height"] == dark["height"]
                and light["sha256"] != dark["sha256"], f"Снимки тем {layout} не различаются")
    require(images["inbox-wide-light"]["width"] > images["inbox-compact-light"]["width"] * 1.4,
            "Снимки не показывают две ширины окна")
    return images


def run(artifacts):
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
        cluster = Cluster("test", root / "Adaptive Workspace")
        stack.callback(SUPPORT["dispose_and_check"], cluster)
        cluster.start()
        SUPPORT["inspect_storage"](cluster)
        files = root / "Fixture files"
        files.mkdir()
        seed(binary, cluster)
        checks = TRACE["launch_smoke"](app, cluster, files, "adaptive-workspace", host, artifacts)
        require(checks == dict(inbox="pinned-search+empty+open+back+draft-guard+save",
                               cards="person+project+personal+meeting",
                               actions="edit+project-meeting+person-meeting-saved+inbox-save",
                               keyboard="find+return+escape+resize-focus",
                               size="wide+compact", theme="light+dark"), "Неполный UI сценарий")
        check_persisted(binary, cluster)

    (artifacts / "report.json").write_text(
        json.dumps(dict(checks=checks, images=check_images(artifacts), sdk=sdk),
                   indent=2, ensure_ascii=False) + "\n", encoding="utf-8",
    )
    print("PASS: signed adaptive native window, pinned search, exact draft, cards and reachable actions")


if __name__ == "__main__":
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--artifacts", type=Path, default=QA)
    args = parser.parse_args()
    run(args.artifacts.resolve())
