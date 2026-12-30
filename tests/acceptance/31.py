#!/usr/bin/env python3
"""Check facts, human edits and all three local report exports through the signed app."""
import stat
from xml.etree import ElementTree

from signed_workspace import require, run


def uid(n):
    return f"31000000-0000-4000-8000-{n:012d}"


def exercise(client, launch, files, app, cluster):
    with client() as rpc:
        rpc.request("people.create", id=uid(1), name="Координатор проекта")
        rpc.request("projects.create", id=uid(2), title="Стенд", jiraKey="STN")
        rpc.request("entries.create", id=uid(3), projectId=uid(2), kind="action",
                    ownerId=uid(1), body="Проверить фильтры")
        cluster.sql(f"UPDATE public.entries SET created_at=now()-interval '400 days' WHERE id='{uid(3)}';",
                    cluster.state()["database"])
        rpc.request("entries.complete", id=uid(3), expectedRevision=1, result="Макет согласован")
        rpc.request("entries.update", id=uid(3), expectedRevision=2, patch={"ownerId": None})
        snapshot = rpc.request("entries.commitmentStats", ids=[uid(3)])["items"][0]
        require(snapshot["completion"] == {"ownerId": uid(1)}, "Потерян исполнитель на момент завершения")
        for index, kind, body in [(4, "action", "Записать демо"), (5, "decision", "Сохранить цвета"),
                                  (6, "risk", "Проверка стенда"), (7, "action", "PRIVATE-31")]:
            rpc.request("entries.create", id=uid(index), projectId=uid(2), kind=kind, body=body,
                        private=index == 7, participants=[uid(1)])
    require(launch("manager-reports") == {"reports": "week+edited+markdown+pdf+confluence"},
            "Проверены не все локальные форматы")
    for suffix in ("md", "pdf", "xhtml"):
        file = files / ("Report." + suffix)
        require(file.is_file() and not file.is_symlink() and stat.S_IMODE(file.stat().st_mode) == 0o600,
                "Неверные права экспортированного отчёта")
        if suffix == "pdf":
            require(file.read_bytes().startswith(b"%PDF-"), "Неверный формат PDF")
            continue
        text = file.read_text(encoding="utf-8")
        if suffix == "xhtml":
            root = ElementTree.fromstring("<root>" + text + "</root>")
            require(root.find("h1") is not None, "Не найдены заголовки Confluence")
            text = " ".join(root.itertext())
        require(all(fragment in text for fragment in ("Макет согласован", "Дополнение к отчёту",
                                                       "Проверить фильтры", "Координатор проекта",
                                                       "Записать демо", "Сохранить цвета"))
                and "PRIVATE-31" not in text, "В отчёте потеряна правка или нарушена область видимости")
    with client() as rpc:
        require(rpc.request("entries.get", id=uid(3))["revision"] == 3, "Отчёт изменил исходную запись")
    print("PASS: real weekly report, earlier creation, manual edits, privacy and three exported formats")


if __name__ == "__main__":
    run(31, exercise, __doc__)
