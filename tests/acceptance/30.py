#!/usr/bin/env python3
"""Check batched history, risk signals and a jump to a real source in the signed app."""
from signed_workspace import require, run


def uid(n):
    return f"30000000-0000-4000-8000-{n:012d}"


def seed(client, cluster):
    client.request("people.create", id=uid(1), name="Исполнитель стенда")
    client.request("projects.create", id=uid(2), title="Первая поставка", jiraKey="DLV")
    client.request("projects.create", id=uid(3), title="Атлас", jiraKey="ATL")

    def add(n, kind, body, **kwargs):
        client.request("entries.create", id=uid(n), kind=kind, projectId=uid(2), body=body, **kwargs)

    add(4, "risk", "Блокер: стенд недоступен")
    add(5, "decision", "Сохранить выбор фильтров")
    add(6, "action", "Запуск зависит от ATL", ownerId=uid(1), dueAt="2019-01-01T10:00:00Z")
    for revision, day in enumerate([3, 2, 4], 1):
        client.request("entries.update", id=uid(6), expectedRevision=revision,
                       patch=dict(dueAt=f"2019-01-0{day}T10:00:00Z"))
    for n in range(7, 11):
        add(n, "action", f"Проверка {n}", ownerId=uid(1))
    add(11, "action", "Только личное", private=True, ownerId=uid(1))
    add(12, "risk", "Личный риск", private=True)
    add(13, "action", "Повторная приёмка")
    client.request("entries.complete", id=uid(13), expectedRevision=1, result="Первый итог")
    cluster.sql(f"UPDATE public.entries SET created_at=now()-interval '10 days', "
                f"updated_at=now()-interval '9 days' WHERE id='{uid(7)}';", cluster.state()["database"])


def check_batch(client):
    def stats(*indices):
        rows = client.request("entries.commitmentStats", ids=[uid(i) for i in indices])["items"]
        return {r["id"]: r for r in rows}

    records = stats(6, 11, 12, 4, 13, 25)
    require(set(records) == {uid(6), uid(13)} and records[uid(6)]["postponements"] == 2 and
            records[uid(6)]["revision"] == 4 and records[uid(13)]["result"] == "Первый итог",
            "Сводка раскрыла данные или засчитала сдвиг на более раннюю дату")
    client.request("entries.reopen", id=uid(13), expectedRevision=2)
    require("result" not in stats(13)[uid(13)], "Открытое поручение содержит прошлый результат")
    client.request("entries.complete", id=uid(13), expectedRevision=3)
    require("result" not in stats(13)[uid(13)], "При повторном завершении показан старый результат")
    for ids in ([], ["broken"], [uid(6)] * 2, [uid(i) for i in range(65)]):
        client.request("entries.commitmentStats", ids=ids, error="VALIDATION")
    client.request("entries.commitmentStats", ids=[uid(11)], private=True, error="VALIDATION")


def exercise(client, launch, files, app, cluster):
    with client() as rpc:
        seed(rpc, cluster)
        check_batch(rpc)
    checks = launch("project-health")
    require(checks == {"health": "projects+risks+source"}, "Ожидался переход к исходной записи")
    with client() as rpc:
        require(rpc.request("entries.get", id=uid(4))["revision"] == 1, "Просмотр изменил исходную запись")
    print("PASS: public history batch, postponements, repeated completion, project signals and source")


if __name__ == "__main__":
    run(30, exercise, __doc__)
