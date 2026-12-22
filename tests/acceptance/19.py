#!/usr/bin/env python3
"""Check shared search with a signed Trace app and disposable PostgreSQL."""
import argparse
import contextlib
import json
import os
from pathlib import Path
import runpy
import subprocess
import tempfile

ROOT = Path(__file__).resolve().parents[2]
QA = ROOT / "build/qa/19/after"
LAYOUT = runpy.run_path(str(ROOT / "tests/acceptance/11.py"))
TRACE = LAYOUT["TRACE"]
SUPPORT = runpy.run_path(str(ROOT / "tests/acceptance/04.py"))
Cluster, core, require = (SUPPORT[key] for key in ("Cluster", "core", "require"))

QUERY = "экспедиция"
OLD_ENTRY = "Синтетическая экспедиция %_ к дальнему полигону проверки общего поиска"
PERSON = "Синтетическая экспедиция и вымышленный координатор дальнего полигона"
PROJECT = "Синтетическая экспедиция и вымышленный проект дальнего полигона"
PRIVATE_MARKER = "закрытый-синтетический-маркер"
DONE_BODY = "Отдельная синтетическая завершённая запись"


def identifier(index):
    return f"19000000-0000-0000-0000-{index:012d}"


def seed(client):
    client.request("entries.create", id=identifier(1), kind="inbox", body=OLD_ENTRY)
    client.request("people.create", id=identifier(2), name=PERSON, role="Синтетическая роль")
    client.request("projects.create", id=identifier(3), title=PROJECT, jiraKey="TRACE-193")
    client.request("entries.create", id=identifier(4), kind="feedback", private=True,
                   body=f"Синтетическая экспедиция %_ {PRIVATE_MARKER}", participants=[identifier(2)])
    client.request("people.create", id=identifier(5), name="Синтетическая экспедиция архивный контакт")
    client.request("projects.create", id=identifier(6), title="Синтетическая экспедиция архивный проект")
    client.request("people.archive", id=identifier(5))
    client.request("projects.archive", id=identifier(6))
    client.request("entries.create", id=identifier(7), kind="action", body=DONE_BODY)
    client.request("entries.complete", id=identifier(7), expectedRevision=1)
    client.request("entries.create", id=identifier(8), kind="inbox", body="Синтетическая экспедиция % отдельно")
    client.request("entries.create", id=identifier(9), kind="inbox", body="Синтетическая экспедиция _ отдельно")
    collision = "Синтетический одинаковый UUID"
    client.request("entries.create", id=identifier(10), kind="inbox", body=collision)
    client.request("people.create", id=identifier(10), name=collision)
    client.request("projects.create", id=identifier(10), title=collision)
    for index in range(100, 205):
        body = f"Синтетическое заполнение списка {index}"
        if index <= 120:
            body += " постраничная-выдача"
        client.request("entries.create", id=identifier(index), kind="inbox", body=body)


def check_core(client):
    recent = client.request("entries.list", filters={"kind": "inbox"}, limit=100)
    require(recent["nextCursor"] and identifier(1) not in {item["id"] for item in recent["items"]},
            "Целевая запись должна находиться за пределами загруженной страницы")
    expected = {identifier(n): kind for n, kind in
                ((1, "entry"), (2, "person"), (3, "project"), (8, "entry"), (9, "entry"))}
    found = {}
    cursor = None
    returned_cursors = set()
    for _ in range(3):
        page = client.request("search.shared", query="  ЭКСПЕДИЦИЯ ", limit=2, cursor=cursor)
        items = page["items"]
        require(len(items) == (1 if len(found) == 4 else 2), "Неверный размер страницы поиска")
        for item in items:
            require(item["id"] not in found and PRIVATE_MARKER not in json.dumps(item, ensure_ascii=False),
                    "Дубликат или личный маркер в общем поиске")
            require(set(item) <= {"id", "type", "kind", "title", "subtitle", "completed"},
                    "Результат поиска содержит лишние поля")
            found[item["id"]] = item["type"]
        cursor = page.get("nextCursor")
        if cursor:
            require(cursor not in returned_cursors, "Циклический курсор поиска")
            returned_cursors.add(cursor)
    require(found == expected and list(found) == [identifier(i) for i in (2, 3, 1, 8, 9)]
            and cursor is None and len(returned_cursors) == 2,
            "Продолжение выдачи нарушило порядок, пропустило записи или включило архивные карточки")
    for query, expected_ids in (("%_", {1}), ("%", {1, 8}), ("_", {1, 9}),
                                ("СИНТЕТИЧЕСКАЯ РОЛЬ", {2}), ("trace-193", {3}),
                                (PRIVATE_MARKER, set()), ("архивный", set()), ("  ", set())):
        page = client.request("search.shared", query=query)
        require({item["id"] for item in page["items"]} == {identifier(i) for i in expected_ids}
                and not page.get("nextCursor"), f"Неверный поиск по синтетическому запросу {query!r}")
    done = client.request("search.shared", query=DONE_BODY)["items"]
    require(len(done) == 1 and done[0]["id"] == identifier(7)
            and done[0]["kind"] == "action" and done[0]["completed"] is True,
            "Завершённая запись не найдена")
    collision = client.request("search.shared", query="одинаковый UUID")["items"]
    require(len(collision) == 3 and {item["id"] for item in collision} == {identifier(10)}
            and [item["type"] for item in collision] == ["person", "project", "entry"],
            "Одинаковые UUID разных типов должны оставаться отдельными результатами")
    client.request("search.shared", query=PRIVATE_MARKER, cursor=next(iter(returned_cursors)), error="VALIDATION")
    for invalid in ({"cursor": "not-a-cursor"}, {"limit": 0}, {"limit": 51},
                    {"query": "я" * 161}, {"private": True}):
        client.request("search.shared", error="VALIDATION", **({"query": QUERY} | invalid))


def check_images(artifacts):
    names = ("shared-wide-light", "shared-wide-dark", "shared-compact-light",
             "shared-compact-dark", "shared-empty-compact-dark")
    images = {name: LAYOUT["describe"](artifacts / "shared-search" / f"{name}.png") for name in names}
    for layout in ("wide", "compact"):
        light, dark = (images[f"shared-{layout}-{theme}"] for theme in ("light", "dark"))
        require(light["width"] == dark["width"] and light["height"] == dark["height"]
                and light["sha256"] != dark["sha256"], f"Снимки тем {layout} не различаются")
    require(images["shared-wide-light"]["width"] > images["shared-compact-light"]["width"] * 1.4,
            "Снимки не показывают две ширины окна")
    require(images["shared-empty-compact-dark"]["sha256"] != images["shared-compact-dark"]["sha256"],
            "Снимок пустой выдачи совпадает со снимком результатов")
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
        cluster = Cluster("test", root / "Shared Search")
        stack.callback(SUPPORT["dispose_and_check"], cluster)
        cluster.start()
        SUPPORT["inspect_storage"](cluster)
        files = root / "Fixture files"
        files.mkdir()
        with core(binary, cluster) as client:
            seed(client)
            check_core(client)
        print("PASS: PostgreSQL shared search, privacy, archived cards, literal Cyrillic, pagination, validation",
              flush=True)
        checks = TRACE["launch_smoke"](app, cluster, files, "shared-search", host, artifacts)
        require(checks == dict(commands="local+escape", keyboard="shortcut+arrows+return",
                               handoff="return-stays-local+down-return-preserves-query",
                               mouse="offer+clear+refocus",
                               scope="shared-only", navigation="entry+person+project+draft-guard",
                               query="replacement+empty+more", layout="wide+compact+light+dark"),
                "Неполный UI сценарий")
        with core(binary, cluster) as client:
            entry = client.request("entries.get", id=identifier(1))
            require(entry["body"] == OLD_ENTRY and entry["revision"] == 1,
                    "Отменённый переход изменил сохранённую запись")

    (artifacts / "report.json").write_text(
        json.dumps(dict(checks=checks, images=check_images(artifacts), sdk=sdk),
                   indent=2, ensure_ascii=False) + "\n", encoding="utf-8",
    )
    print("PASS: signed shared search, native shortcuts, exact destinations, draft protection and screenshots")


if __name__ == "__main__":
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--artifacts", type=Path, default=QA)
    run(parser.parse_args().artifacts.resolve())
