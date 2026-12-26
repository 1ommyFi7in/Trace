#!/usr/bin/env python3
"""Exercise the meeting import CLI with a real test helper and temporary PostgreSQL."""
import contextlib
import json
import os
from pathlib import Path
import runpy
import subprocess
import sys
import tempfile

ROOT = Path(__file__).resolve().parents[2]
SUPPORT = runpy.run_path(str(ROOT / "tests/acceptance/04.py"))
Cluster, core, require = SUPPORT["Cluster"], SUPPORT["core"], SUPPORT["require"]
ANNA = "10000000-0000-0000-0000-000000000001"
OTHER_ANNA = "10000000-0000-0000-0000-000000000002"
IVAN = "10000000-0000-0000-0000-000000000003"
MAXIMUM = "10000000-0000-0000-0000-000000000004"
PROJECT = "10000000-0000-0000-0000-000000000005"
ALT_PROJECT = "10000000-0000-0000-0000-000000000006"
PRIVATE_MARKER = "TRACE-14-PRIVATE-SYNTHETIC"
COMMON = (
    "# Синтетический проект 14\n"
    "Участники: Анна Соколова, Иван\n\n"
    "Обсудили материалы, которые прислал Максим Волков.\n"
    "## Поручения\n"
    "- Анна: проверить сценарий (срок 2027-02-10T15:00:00+03:00)\n"
    "- Собрать результат → Иван\n"
    "- Я: отправить синтетический отчёт\n"
    "- [x] Иван: выполнено\n"
)
FINGERPRINT = "0" * 64


def invoke(binary, cluster, source, *, expected=0, source_id="trace-test-14-common", private=False,
           project="T14", extra=(), input_file=None):
    env = dict(os.environ, TRACE_TEST_HOME=str(cluster.home), TRACE_TEST_PORT=str(cluster.port),
               TRACE_TEST_PROJECT=cluster.project, GOTELEMETRY="off")
    wrapper = ("import sys; from pathlib import Path; import meeting_import; "
               "sys.exit(meeting_import.main(sys.argv[2:], test_binary=Path(sys.argv[1])))")
    result = subprocess.run(
        [sys.executable, "-c", wrapper, str(binary), "--profile", "test", "--project", project,
         "--source-id", source_id, "--input", str(input_file) if input_file else "-",
         "--private" if private else "--shared", "--json", *extra],
        input=source.encode("utf-8"), stdout=subprocess.PIPE, stderr=subprocess.PIPE, env=env,
        cwd=ROOT / "scripts", timeout=20,
    )
    require(result.returncode == expected, f"Импорт вернул код {result.returncode}, ожидался {expected}")
    require(not result.stderr, "Импорт вывел диагностику в stderr в JSON-режиме")
    require(cluster.password.read_bytes().strip() not in result.stdout, "Секрет в ответе импорта")
    if not private:
        require(PRIVATE_MARKER.encode() not in result.stdout, "Общий импорт показал личное содержимое")
    plan = json.loads(result.stdout)
    require(plan["version"] == 1, "Некорректная версия ответа")
    return plan


def seed(binary, cluster):
    with core(binary, cluster) as client:
        for person_id, name in [
            (ANNA, "Анна Соколова"), (OTHER_ANNA, "Анна Соколова"),
            (IVAN, "Иван Орлов"), (MAXIMUM, "Максим Волков"),
        ]:
            client.request("people.create", id=person_id, name=name)
        client.request("projects.create", id=PROJECT, title="Синтетический проект 14", jiraKey="T14")
        client.request("projects.create", id=ALT_PROJECT, title="Синтетический проект второй", jiraKey="T14B")
    # Put the real test subjects after two full pages without calling imports on a working directory.
    database = cluster.state()["database"]
    for table, field in (("people", "name"), ("projects", "title")):
        cluster.sql(f"INSERT INTO public.{table}(id,{field}) "
                    "SELECT ('00000000-0000-0000-0000-' || lpad(n::text,12,'0'))::uuid, "
                    "'Синтетическая строка ' || n FROM generate_series(1,201) AS n", database)


def count(cluster, table):
    return int(cluster.sql(f"SELECT count(*) FROM public.{table}", cluster.state()["database"]))


def shared_flow(binary, cluster, root):
    blocked = invoke(binary, cluster, COMMON, expected=2)
    require(blocked["status"] == "blocked" and blocked["fingerprint"] is None, "Тёзка не остановил импорт")
    require(blocked["attendees"][0]["candidates"] == [ANNA, OTHER_ANNA], "Пропущены кандидаты с поздней страницы")
    aliases = ["--alias", f"Анна Соколова={ANNA}", "--alias", f"Анна={ANNA}"]
    file = root / "synthetic-summary.md"
    file.write_text(COMMON, encoding="utf-8")
    plan = invoke(binary, cluster, "", extra=aliases, input_file=file)
    require(plan["status"] == "preview" and plan["project"]["id"] == PROJECT, "Предпросмотр выбрал не тот проект")
    require(plan["meeting"]["participants"] == [ANNA, IVAN] and any(
        MAXIMUM in mention["candidates"] for mention in plan["mentions"]), "Смешаны участие и упоминание")
    require([action["line"] for action in plan["actions"]] == [6, 7, 8], "Неверные строки поручений")
    for fingerprint, project, text in [
        (FINGERPRINT, "T14", COMMON),
        (plan["fingerprint"], "T14B", COMMON),
        (plan["fingerprint"], "T14", COMMON + "Изменение."),
    ]:
        failed = invoke(binary, cluster, text, expected=2, project=project,
                        extra=[*aliases, "--apply", fingerprint])
        require(failed["status"] == "error", "Устаревшее подтверждение принято")
    require(count(cluster, "entries") == 0, "Предпросмотр или отказ создал запись")
    applied = invoke(binary, cluster, COMMON, extra=[*aliases, "--apply", plan["fingerprint"]])
    repeated = invoke(binary, cluster, COMMON, extra=[*aliases, "--apply", plan["fingerprint"]])
    require(applied["status"] == "applied" and repeated["result"] == applied["result"], "Повтор раздвоил встречу")
    require(count(cluster, "entries") == 4, "Ожидались встреча и три действия")
    meeting_id = applied["result"]["meetingId"]
    with core(binary, cluster) as client:
        meeting = client.request("entries.get", id=meeting_id)
        require(meeting["projectId"] == PROJECT and meeting["participants"] == [ANNA, IVAN],
                "Встреча не связана с проектом и обоими людьми")
        for action_id, owner in zip(applied["result"]["actionIds"], [ANNA, IVAN, None]):
            action = client.request("entries.get", id=action_id)
            require(action["ownerId"] == owner and action["projectId"] == PROJECT and action["parentId"] == meeting_id,
                    "Действие потеряло владельца, проект или встречу")
            if owner == ANNA:
                require(action["dueAt"] == "2027-02-10T12:00:00Z", "Срок потерял смещение")
        client.request("entries.update", id=meeting_id, expectedRevision=1,
                       patch={"body": "Синтетическая ручная правка"})
    invoke(binary, cluster, COMMON, extra=[*aliases, "--apply", plan["fingerprint"]])
    edited_source = COMMON.replace("проверить сценарий", "изменить сценарий")
    edited = invoke(binary, cluster, edited_source, extra=aliases)
    conflict = invoke(binary, cluster, edited_source, extra=[*aliases, "--apply", edited["fingerprint"]], expected=2)
    require(conflict["status"] == "error" and "CONFLICT" in conflict["message"], "Импорт заменил ранее сохранённую встречу")
    with core(binary, cluster) as client:
        require(client.request("entries.get", id=meeting_id)["body"] == "Синтетическая ручная правка",
                "Повтор перезаписал ручную правку")


def create_and_private(binary, cluster):
    source = "Участники: Мария Иванова, Олег Петров\n## Поручения\n- Мария: синтетическое действие"
    people_before = count(cluster, "people")
    entries_before = count(cluster, "entries")
    key = "trace-test-14-new"
    invoke(binary, cluster, source, source_id=key, expected=2)
    invoke(binary, cluster, source, source_id=key, private=True, extra=["--create-missing"], expected=2)
    plan = invoke(binary, cluster, source, source_id=key, extra=["--create-missing"])
    require(len(plan["createPeople"]) == 2 and count(cluster, "people") == people_before,
            "Пакет не подготовлен или записан без подтверждения")
    invoke(binary, cluster, source, source_id=key, extra=["--create-missing", "--apply", FINGERPRINT], expected=2)
    require(count(cluster, "people") == people_before, "Неверный отпечаток создал карточки")
    applied = invoke(binary, cluster, source, source_id=key, extra=["--create-missing", "--apply", plan["fingerprint"]])
    repeat = invoke(binary, cluster, source, source_id=key, extra=["--create-missing", "--apply", plan["fingerprint"]])
    require(repeat["result"] == applied["result"] and count(cluster, "people") == people_before + 2
            and count(cluster, "entries") == entries_before + 2, "Ошибка сохранения или повтора пакетного импорта")
    new_source = source.replace("Олег Петров", "Алексей Волков")
    revised = invoke(binary, cluster, new_source, source_id=key, extra=["--create-missing"])
    invoke(binary, cluster, new_source, source_id=key, expected=2,
           extra=["--create-missing", "--apply", revised["fingerprint"]])
    require(count(cluster, "people") == people_before + 2, "Прежний ключ встречи позволил создать лишнюю карточку")

    private_id = "trace-test-14-private"
    private_source = f"Участники: Иван\n- [ ] Я: {PRIVATE_MARKER}"
    personal = invoke(binary, cluster, private_source, source_id=private_id, private=True)
    invoke(binary, cluster, "Участники: Иван", source_id=private_id,
           extra=["--apply", personal["fingerprint"]], expected=2)
    invoke(binary, cluster, private_source, source_id=private_id, private=True,
           extra=["--apply", personal["fingerprint"]])
    with core(binary, cluster, forbidden_stderr=(PRIVATE_MARKER.encode(),)) as client:
        for item in [personal["meeting"], *personal["actions"]]:
            client.request("entries.get", id=item["id"], error="NOT_FOUND")
            private = client.request("entries.get", id=item["id"], private=True)
            require(private["private"] and PRIVATE_MARKER in private["body"], "Нарушена видимость личного импорта")
        shared = client.request("entries.list", filters={"projectId": PROJECT})
        require(PRIVATE_MARKER not in json.dumps(shared), "Личное поручение попало в общий проект")
        for item in [personal["meeting"], *personal["actions"]]:
            args = dict(ids=[item["id"]], private=False, allowReplay=True)
            require(client.request("meeting.importConflict", **args) is True,
                    "Пропущен конфликт скрытого ключа")
            args.update(private=True)
            require(client.request("meeting.importConflict", **args) is False,
                    "Повтор в той же области видимости отклонён")
            args.update(allowReplay=False)
            require(client.request("meeting.importConflict", **args) is True,
                    "Существующая запись пропущена при строгой проверке")
        for ids in ([], ["invalid"], [personal["meeting"]["id"]] * 2):
            client.request("meeting.importConflict", ids=ids, private=False, allowReplay=False, error="VALIDATION")

    # The same source key is global even if the other visibility hides the entry.
    other = "Участники: Марина Новикова"
    for key, private in [(private_id, False), ("trace-test-14-common", True)]:
        options = [] if private else ["--create-missing"]
        source = "Участники: Иван" if private else other
        blocked = invoke(binary, cluster, source, source_id=key, private=private, extra=options, expected=2)
        require(blocked["status"] == "blocked" and blocked["fingerprint"] is None,
                "Ключ встречи занят в другой области видимости")
    require(count(cluster, "people") == people_before + 2, "Конфликт создал лишнюю карточку")


def run():
    os.umask(0o077)
    endpoint = subprocess.check_output(
        ["docker", "context", "inspect", "--format", '{{(index .Endpoints "docker").Host}}'],
        text=True, timeout=8,
    ).strip()
    require(endpoint.startswith("unix:///") and
            (not os.getenv("DOCKER_HOST") or os.environ["DOCKER_HOST"].startswith("unix:///")),
            "Нужен локальный Unix-контекст Docker")
    with tempfile.TemporaryDirectory(prefix="trace-core-test-") as temp, contextlib.ExitStack() as stack:
        root = Path(temp)
        binary = root / "trace-core"
        subprocess.run(["go", "build", "-mod=readonly", "-tags", "tracetest", "-ldflags",
                        "-X main.profile=test", "-o", binary, "./cmd/trace-core"],
                       cwd=ROOT / "backend", env=dict(os.environ, GOTELEMETRY="off"), check=True, timeout=180)
        cluster = Cluster("test", root / "db")
        stack.callback(SUPPORT["dispose_and_check"], cluster)
        cluster.start()
        SUPPORT["inspect_storage"](cluster)
        seed(binary, cluster)
        shared_flow(binary, cluster, root)
        create_and_private(binary, cluster)
    print("PASS: meeting preview, directory pagination, aliases, project and people links, "
          "confirmed writes, repeats, changed source, batch creation and private scope")


if __name__ == "__main__":
    run()
