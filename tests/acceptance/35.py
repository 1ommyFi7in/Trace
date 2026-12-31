#!/usr/bin/env python3
"""Signed Trace, navigation, person tabs, stable toolbar and glass action geometry."""
from signed_workspace import require, run


def exercise(client, launch, files, app, cluster):
    person = "35000000-0000-4000-8000-000000000001"
    with client() as rpc:
        rpc.request("people.create", id=person, name="Участник проверки")
        rpc.request("entries.create", id="35000000-0000-4000-8000-000000000002",
                    kind="action", body="Записать решение", ownerId=person)
        rpc.request("entries.create", id="35000000-0000-4000-8000-000000000003",
                    kind="waiting", body="Получить ответ", ownerId=person)
    result = launch("glass-navigation")
    require(result["navigation"] == "people+waiting+related+back" and int(result["checks"]) >= 105,
            "Не проверены переходы и геометрия обеих тем")
    with client() as rpc:
        items = rpc.request("entries.list", filters=dict(personId=person))["items"]
        require(len(items) == 2 and all(row["revision"] == 1 for row in items),
                "Просмотр вкладок изменил записи")
    print("PASS: signed navigation, dark and compact light, action alignment, tabs and back")


if __name__ == "__main__":
    run(35, exercise, __doc__)
