#!/usr/bin/env python3
"""Verify the role default and preserved professions in the signed Orbit growth editor."""
from pathlib import Path
import runpy

from signed_workspace import TRACE, require


GROWTH = runpy.run_path(str(Path(__file__).with_name("37.py")))
uid = GROWTH["uid"]
native = GROWTH["native"]


def run():
    with GROWTH["growth_workspace"](38, __doc__) as (app, cluster, files, artifacts):
        with native(app, cluster) as rpc:
            first, second = GROWTH["exercise"](rpc)
            person = rpc.request("people.update", id=uid(1), patch=dict(role="Инженер", team="Макет"))
            require(person["role"] == "Инженер" and person["team"] == "Макет", "Не задана роль сотрудника")

        result = TRACE["launch_smoke"](app, cluster, files, "growth", GROWTH["NO_DOCKER"], artifacts)
        created = result["created"]
        require(result["opened"] == uid(4) and result["saved"] == "3", "Не проверены обе формы заявки")
        for name in ("created", "loading"):
            require((artifacts / "growth" / f"growth-{name}.png").is_file(), "Нет снимка " + name)

        with native(app, cluster) as rpc:
            items = {item["id"]: item for item in rpc.request("growth.list", private=True)["items"]}
            require(set(items) == {uid(4), uid(5), created} and items[uid(5)] == second,
                    "Изменился состав заявок или соседняя заявка")
            require(all("projectId" not in item for item in items.values()), "Сохранилась связь с проектом")
            new = items[created]
            require(new["personId"] == uid(1) and new["professionFrom"] == person["role"]
                    and new["professionTo"] == "" and new["gradeFrom"] == "Грейд 1" and new["gradeTo"] == "Грейд 2",
                    "Роль не подставлена в текущую профессию или изменены остальные поля перехода")
            edited = items[uid(4)]
            require(edited["revision"] == first["revision"] + 1 and edited["professionFrom"] == first["professionFrom"]
                    and edited["professionTo"] == first["professionTo"], "Профессии изменились после открытия заявки")
            matches = rpc.request("search.shared", query="тип:заявка инженер", includeGrowth=True, preview=True)
            require(matches["items"] == [GROWTH["locked"](created)], "Поиск по профессии пропустил или раскрыл заявку")
    print("PASS: роль в новой заявке, сохранение профессий при правке, отсутствие проекта и закрытый поиск")


if __name__ == "__main__":
    run()
