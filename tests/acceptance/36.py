#!/usr/bin/env python3
"""Signed Trace with its own PostgreSQL, offline imports and a reconnect to disposable Docker."""
import json
from pathlib import Path
import subprocess
import sys
import tempfile
import time

from signed_workspace import TRACE, core, require, run


def uid(n):
    return f"36000000-0000-4000-8000-{n:012d}"


def wait_for(rpc, state, *, conflicts=0):
    deadline = time.monotonic() + 22
    while time.monotonic() < deadline:
        health = rpc.request("health")
        require(health["connected"], "Встроенная база недоступна")
        sync = health["sync"]
        if sync["state"] == state and sync["conflicts"] == conflicts:
            return health
        time.sleep(0.25)
    raise AssertionError(f"Ожидался статус {state}, получен {sync['state']}, конфликтов {sync['conflicts']}")


def imports(app, cluster, files, health):
    script = app / "Contents/Resources/ImportKit/scripts/app_import.py"
    env = dict(HOME=str(files), CFFIXED_USER_HOME=str(files), TMPDIR=str(Path(tempfile.gettempdir()).resolve()),
               PATH=TRACE["SYSTEM_PATH"], DOCKER_HOST="unix:///no-docker.sock", TRACE_TEST_NATIVE="1",
               TRACE_TEST_HOME=str(cluster.home), TRACE_TEST_PORT=str(cluster.port), TRACE_TEST_PROJECT=cluster.project)

    def invoke(kind, **kwargs):
        data = dict(kind=kind, workspace=health["workspace"], database=health["database"], **kwargs)
        reply = subprocess.run([sys.executable, "-I", "-B", script, "--test"], env=env, cwd=files, timeout=60,
                               input=json.dumps(data).encode(), capture_output=True, check=True)
        return json.loads(reply.stdout)

    require(invoke("projects")["projects"][0]["id"] == uid(2), "Импорт видит другую базу")
    vault = files / "Vault"
    vault.mkdir()
    (vault / "Тест.md").write_text("# Тест\nПроверка локального импорта.")
    options = dict(vault=str(vault), sourceId="native-vault", tasks=False, attachments=False, catalogs=False)
    preview = invoke("obsidian", **options)
    require(preview["status"] == "preview", "Нет плана импорта без Docker")
    require(invoke("obsidian", **options, fingerprint=preview["fingerprint"])["status"] == "applied",
            "Импорт Obsidian не записал данные без Docker")
    options = dict(source="Участники: Участник проверки\nТема: Обсуждение\nРешили: Сохранить план.", sourceId="native-summary",
                   project=uid(2), private=False, timeZone="UTC", createMissing=False)
    preview = invoke("summary", **options)
    require(preview["status"] == "preview", "Нет плана саммари")
    require(invoke("summary", **options, fingerprint=preview["fingerprint"])["status"] == "applied",
            "Саммари не записано без Docker")


def exercise(client, launch, files, app, cluster):
    helper = app / "Contents/Helpers/trace-core"

    def native():
        return core(helper, cluster, TRACE_TEST_NATIVE="1")

    with client() as rpc:
        rpc.request("entries.create", id=uid(9), kind="inbox", body="Старая запись Docker")
    cluster.compose("stop", "db")
    with native() as rpc:
        first = wait_for(rpc, "local")
        rpc.request("people.create", id=uid(1), name="Участник проверки")
        rpc.request("projects.create", id=uid(2), title="Аэростат", leadId=uid(1))
        rpc.request("meeting.createWithActions",
                    meeting=dict(id=uid(3), participants=[uid(1)], projectId=uid(2), body="Первая встреча"),
                    actions=[dict(id=uid(4), body="Проверить сборку", ownerId=uid(1))])
        rpc.request("entries.create", id=uid(5), kind="inbox", body="Личное", private=True)
        rpc.request("entries.create", id=uid(6), kind="inbox", body="Общий текст")
        payload = files / "Вложение.txt"
        payload.write_text("Байты файла")
        rpc.request("attachments.add", entryId=uid(3), id=uid(7), path=str(payload))
        require(rpc.request("search.shared", query="АЭРОСТАТ")["items"], "Поиск недоступен")
        exported = rpc.request("backup.export", directory=str(files))["path"]
        fingerprint = rpc.request("backup.inspect", path=exported)["fingerprint"]
    home = cluster.home / "Native"
    require(not (home / "pg17/postmaster.pid").exists() and home.stat().st_mode & 0o777 == 0o700,
            "Неверные права или не остановлен PostgreSQL")
    print("PASS: cold start, catalog, meeting, search, attachment and backup without Docker", flush=True)
    # Reproduce an interruption between writing the verified pair and publishing
    # the first pointer. Resume only this exact database, preserving its rows.
    (home / "initializing.json").write_bytes((home / "pair.json").read_bytes())
    (home / "active.json").rename(home / "test-interrupted-pointer")
    imports(app, cluster, files, first)
    require(not (home / "initializing.json").exists(), "Первый запуск не завершился после прерывания")
    print("PASS: native Obsidian and meeting imports", flush=True)
    result = launch("control-accent")
    require(result == {"accent": "green", "checks": "6"}, "Проверка зелёного акцента неполная")
    print("PASS: signed UI without Docker, green toolbar and appearance picker in both themes", flush=True)
    with native() as rpc:
        require(wait_for(rpc, "local")["workspace"] == first["workspace"], "Изменился профиль")
        require(rpc.request("entries.get", id=uid(5), private=True)["body"] == "Личное", "Потеря личной записи")
        subprocess.run([app / "Contents/Resources/Postgres/bin/pg_ctl", "-D", home / "pg17",
                        "-m", "fast", "-w", "stop"], check=True, stdout=subprocess.DEVNULL, timeout=15)
        require(wait_for(rpc, "local")["workspace"] == first["workspace"], "После сбоя PG подменил профиль")
        cluster.start()
        linked = wait_for(rpc, "synced")
        require(linked["sync"]["peerDatabase"] == cluster.state()["database"], "Утерян исходный профиль")
        require(rpc.request("entries.get", id=uid(9))["body"] == "Старая запись Docker", "Нет обратного обмена")
    with client() as remote:
        require(remote.request("entries.get", id=uid(5), private=True)["body"] == "Личное", "Не перенесена личная запись")
        require(remote.request("projects.get", id=uid(2))["leadId"] == uid(1), "Потеря связи проекта")
        target = files / "Restored"
        target.mkdir()
        remote.request("attachments.save", id=uid(7), entryId=uid(3), directory=str(target))
        require((target / payload.name).read_bytes() == payload.read_bytes(), "Повреждено вложение")
        remote.request("entries.update", id=uid(4), expectedRevision=1, patch={"dueAt": "2031-02-20T14:00:00Z"})
        remote.request("entries.update", id=uid(6), expectedRevision=1, patch={"body": "В Docker"})
    cluster.compose("stop", "db")
    with native() as rpc:
        wait_for(rpc, "local")
        rpc.request("entries.update", id=uid(4), expectedRevision=1, patch={"body": "Проверить поставку"})
        rpc.request("entries.update", id=uid(6), expectedRevision=1, patch={"body": "На Mac"})
        cluster.start()
        wait_for(rpc, "synced", conflicts=1)
        require(rpc.request("entries.get", id=uid(6))["body"] == "На Mac", "Затёрт конфликт на Mac")
        item = rpc.request("entries.get", id=uid(4))
        require(item["revision"] == 3 and item["body"] == "Проверить поставку" and item["dueAt"],
                "Не объединены независимые изменения")
    with native() as rpc, client() as remote:
        wait_for(rpc, "synced", conflicts=1)
        require(remote.request("entries.get", id=uid(4)) == item, "Повтор изменил общую запись")
        require(remote.request("entries.get", id=uid(6))["body"] == "В Docker", "Затёрт конфликт в Docker")
        rpc.request("backup.restore", path=exported, fingerprint=fingerprint, confirmed=True)
        wait_for(rpc, "detached")
        require(rpc.request("entries.get", id=uid(6))["body"] == "Общий текст", "Не восстановлена копия")
        require(remote.request("entries.get", id=uid(6))["body"] == "В Docker", "Копия изменила чужой профиль")
    print("PASS: reconnect, both directions, privacy, field merge, conflict, replay, isolated restore")


if __name__ == "__main__":
    run(36, exercise, __doc__)
