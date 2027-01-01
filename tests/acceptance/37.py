#!/usr/bin/env python3
"""Orbit, private growth requests and locked search in an isolated native PostgreSQL."""
import argparse
from contextlib import contextmanager
import os
from pathlib import Path
import plistlib
import subprocess
import tempfile

from signed_workspace import Cluster, ROOT, SUPPORT, TRACE, require


NO_DOCKER = "unix:///no-docker.sock"


def uid(n):
    return f"37000000-0000-4000-8000-{n:012d}"


@contextmanager
def native(app, cluster):
    root = cluster.home.parent
    (cluster.home / ".trace-test").write_text(f"Trace test profile\n{cluster.port}\n")
    env = dict(HOME=str(root), CFFIXED_USER_HOME=str(root), TMPDIR=str(root.parent),
               PATH=TRACE["SYSTEM_PATH"], DOCKER_HOST=NO_DOCKER, TRACE_TEST_NATIVE="1",
               TRACE_TEST_HOME=str(cluster.home), TRACE_TEST_PORT=str(cluster.port),
               TRACE_TEST_PROJECT=cluster.project)
    with subprocess.Popen([app / "Contents/Helpers/trace-core"], env=env, stdin=subprocess.PIPE,
                          stdout=subprocess.PIPE) as process:
        rpc = SUPPORT["Core"](process)
        try:
            hello = rpc.request("hello")
            require(hello["profile"] == "test" and hello["protocol"] == 1, "Неверный профиль")
            health = rpc.request("health")
            require(health["connected"] and health["sync"]["state"] == "local", "Нет локальной PostgreSQL")
            yield rpc
        finally:
            process.stdin.close()
            try:
                require(process.wait(timeout=15) == 0, "Helper завершился с ошибкой")
            except subprocess.TimeoutExpired:
                process.kill()
                raise
    require(not (cluster.home / "Native/pg17/postmaster.pid").exists(), "PostgreSQL не остановлена")


def locked(request_id):
    return dict(type="growth", id=request_id, title="", subtitle="", completed=False)


def exercise(rpc):
    rpc.request("people.create", id=uid(1), name="Сотрудник Ласточка")
    first = dict(private=True, id=uid(4), personId=uid(1), status="draft",
                 gradeFrom="Уровень А1", gradeTo="Уровень А2",
                 professionFrom="Аналитик", professionTo="Архитектор",
                 link="https://example.invalid/first", notes="Набросок", materials="Эффект", expectedRevision=0)
    second = dict(first, id=uid(5), status="approved", link="", notes="Достижение",
                  materials="Улучшение", gradeFrom="Стажёр", gradeTo="Специалист", professionTo="")
    del second["professionFrom"]
    for field in ("gradeFrom", "gradeTo"):
        missing = dict(first)
        del missing[field]
        rpc.request("growth.save", error="VALIDATION", **missing)
    for patch in (dict(private=False), dict(projectId=None), dict(projectId=uid(99)), dict(personId=uid(99)),
                  dict(link="file:///test"), dict(link="https://name@example.invalid"), dict(status="new"),
                  dict(gradeFrom="  "), dict(gradeTo=""), dict(gradeFrom="я" * 65), dict(gradeTo="x" * 129),
                  dict(professionFrom="я" * 257), dict(professionTo="x" * 513),
                  dict(notes="я" * 8193), dict(materials="\x00"), dict(expectedRevision=-1)):
        rpc.request("growth.save", error="VALIDATION", **dict(first, **patch))
    rpc.request("growth.list", error="VALIDATION")
    rpc.request("growth.list", private=False, error="VALIDATION")
    rpc.request("growth.list", private=True, includeArchived=True, error="VALIDATION")
    require(rpc.request("growth.list", private=True)["items"] == [], "Запись после отказа")
    transition = ("gradeFrom", "gradeTo", "professionFrom", "professionTo")
    padded = dict(first, **{key: " " + first[key] + " " for key in transition})
    saved = rpc.request("growth.save", **padded)
    require(all(saved[key] == first[key] for key in transition), "Поля перехода записаны без обрезки пробелов")
    require(saved["revision"] == 1 and rpc.request("growth.save", **first) == saved, "Повтор создания")
    other = rpc.request("growth.save", **second)
    require(all("projectId" not in item for item in (saved, other)), "Заявка содержит ссылку на проект")
    require(other["professionFrom"] == other["professionTo"] == "", "Профессии должны быть необязательными")
    updated = dict(first, status="review", notes="Синяя комета", materials="Эффект зенит", expectedRevision=1)
    result = rpc.request("growth.save", **updated)
    require(result["revision"] == 2 and rpc.request("growth.save", **updated) == result, "Повтор правки")
    rpc.request("growth.save", error="CONFLICT", **dict(updated, notes="Устаревшая версия"))
    for key in transition:
        rpc.request("growth.save", error="CONFLICT", **dict(updated, **{key: "Новое значение"}))
    page = rpc.request("growth.list", private=True, limit=1)
    require(page["items"] == [result] and page["nextCursor"] == uid(4), "Первая страница заявок")
    require(rpc.request("growth.list", private=True, cursor=page["nextCursor"])["items"] == [other],
            "Вторая страница заявок")
    require(rpc.request("entries.list")["items"] == [], "Заявки попали в общие записи")
    require(rpc.request("entries.list", filters=dict(private=True))["items"] == [], "Заявки попали в личные записи")
    rpc.request("entries.create", id=uid(6), kind="inbox", body="Зенит", private=True)
    rpc.request("entries.create", id=uid(7), kind="inbox", body="Ласточка")
    print("PASS: создание, повтор, конфликт, проверка связей и приватность заявок", flush=True)

    def search(query, **options):
        return rpc.request("search.shared", query=query, includeGrowth=True, preview=True, **options)

    for query in ("ЗЕНИТ", "комета", 'тип:заявка "синяя комета"', "тип:заявка ласточка -достижение",
                  "уровень а1", "уровень а2", "аналитик", "архитектор",
                  "тип:заявка сотрудник -стажёр"):
        require(search(query)["items"] == [locked(uid(4))], "Поиск раскрыл данные или пропустил заявку")
    require(search("тип:заявка ласточка")["items"] == [locked(uid(4)), locked(uid(5))],
            "Поиск по имени сотрудника пропустил заявку")
    for query in ("тип:человек зенит", "тип:запись зенит", "тип:проект зенит", "тип:задача зенит",
                  "тип:заявка тип:проект зенит", "тип:заявка зенит -комета", "набросок"):
        require(search(query)["items"] == [], "Нарушена область поиска")
    for opts in ({}, dict(includeGrowth=False), dict(preview=True)):
        require(rpc.request("search.shared", query="зенит", **opts)["items"] == [], "Утечка в обычном поиске")
    for value in (None, 1, "true"):
        rpc.request("search.shared", query="зенит", includeGrowth=value, error="VALIDATION")
    full = search("ласточка")["items"]
    require([item["type"] for item in full] == ["entry", "person", "growth", "growth"]
            and full[-2:] == [locked(uid(4)), locked(uid(5))] and full[1]["preview"]["text"] == "Сотрудник Ласточка",
            "Неверные порядок, предпросмотр или состав")
    cursor = None
    for item in full:
        page = search("ласточка", cursor=cursor, limit=1)
        require(page["items"] == [item], "Постраничный поиск отличается от полной выдачи")
        cursor = page.get("nextCursor")
        if cursor:
            rpc.request("search.shared", query="ласточка", cursor=cursor, error="VALIDATION")
    require(cursor is None, "Лишняя страница")
    legacy = rpc.request("search.shared", query="ласточка", limit=1)
    rpc.request("search.shared", query="ласточка", cursor=legacy["nextCursor"], includeGrowth=True, error="VALIDATION")
    print("PASS: поиск без раскрытия полей, фильтры, курсор и совместимость", flush=True)
    return result, other


@contextmanager
def growth_workspace(number, description):
    parser = argparse.ArgumentParser(description=description)
    parser.add_argument("--built", action="store_true")
    parser.add_argument("--artifacts", type=Path, default=ROOT / f"build/qa/{number}/after")
    args = parser.parse_args()
    os.umask(0o077)
    app = TRACE["signed_smoke"](built=args.built)
    TRACE["check_app_icon"](app)
    info = plistlib.loads((app / "Contents/Info.plist").read_bytes())
    require(info["CFBundleDisplayName"] == "Orbit Smoke", "Неверное имя приложения")
    with tempfile.TemporaryDirectory(prefix="trace-core-test-") as name:
        root = Path(name).resolve()
        cluster = Cluster("test", root / "Workspace 37")
        files = root / "Fixture files"
        files.mkdir()
        yield app, cluster, files, args.artifacts.resolve()


def run():
    with growth_workspace(37, __doc__) as (app, cluster, files, artifacts):
        with native(app, cluster) as rpc:
            first, second = exercise(rpc)
            archive = rpc.request("backup.export", directory=str(files))["path"]
            fingerprint = rpc.request("backup.inspect", path=archive)["fingerprint"]
        result = TRACE["launch_smoke"](app, cluster, files, "growth", NO_DOCKER, artifacts)
        created = result.pop("created")
        require(result == dict(denied="locked", opened=uid(4), saved="3", windows="wide+narrow"),
                "Проверка интерфейса неполная")
        for name in ("wide", "narrow", "editor"):
            require((artifacts / "growth" / f"growth-{name}.png").is_file(), "Нет снимка " + name)
        with native(app, cluster) as rpc:
            items = {item["id"]: item for item in rpc.request("growth.list", private=True)["items"]}
            require(len(items) == 3 and items[uid(5)] == second, "Изменилась другая заявка")
            new = items[created]
            require(new["personId"] == uid(1) and "projectId" not in new and new["status"] == "draft"
                    and new["gradeFrom"] == "Грейд 1" and new["gradeTo"] == "Грейд 2"
                    and new["professionFrom"] == new["professionTo"] == ""
                    and new["revision"] == 1 and new["materials"] == "Сократили время сборки на 20%."
                    and new["link"] == new["notes"] == "", "Не сохранена новая заявка")
            edited = items[uid(4)]
            require(edited["revision"] == 3 and edited["materials"].startswith(first["materials"])
                    and "## Переход на следующий уровень" in edited["materials"]
                    and "Повторная проверка" in edited["materials"], "Не сохранены правка и шаблон")
            for key in ("id", "status", "personId", "link", "notes",
                        "gradeFrom", "gradeTo", "professionFrom", "professionTo"):
                require(edited[key] == first[key], "Потеря поля " + key)
            require(rpc.request("search.shared", query="повторная проверка", includeGrowth=True)["items"]
                    == [locked(uid(4))], "Поиск не нашёл правку")
            rpc.request("backup.restore", path=archive, fingerprint=fingerprint, confirmed=True)
            require(rpc.request("growth.list", private=True)["items"] == [first, second],
                    "Восстановление не вернуло исходные заявки")
            require(rpc.request("search.shared", query="повторная проверка", includeGrowth=True)["items"] == [],
                    "Поиск видит заявку из прежней базы")
    print("PASS: подписанное окно, отказ и разрешение доступа, правка, создание и восстановление")


if __name__ == "__main__":
    run()
