#!/usr/bin/env python3
"""Converter regressions with synthetic files and no database."""

import sys
import tempfile
import unittest
from pathlib import Path

sys.path.insert(0, str(Path(__file__).resolve().parents[1] / "scripts"))
from obsidian_vault import BODY_LIMIT, VaultError, build_plan, scan


class VaultTest(unittest.TestCase):
    def setUp(self):
        self.directory = tempfile.TemporaryDirectory()
        self.addCleanup(self.directory.cleanup)
        self.root = Path(self.directory.name)

    def file(self, name, content):
        path = self.root / name
        path.parent.mkdir(parents=True, exist_ok=True)
        path.write_bytes(content.encode() if isinstance(content, str) else content)
        return path

    def test_layouts_links_and_tasks(self):
        self.file("NewWork/.obsidian/config", "excluded")
        self.file("Work/.obsidian/config", "excluded")
        self.file("NewWork/Люди/И\u0306ван.md", "---\ntype: Человек\n---\nКарточка")
        self.file("Work/01 Люди/Йван/Йван.md", "---\ntype: Человек\n---\nТёзка")
        self.file("Work/01 Люди/Йван/Заметка.md", "Материал")
        self.file("NewWork/Проекты/Пример.md", "---\ntype: Проект\n---\nСодержание")
        self.file("NewWork/Встречи/2025-01-02-Пример.md",
                  "---\nДата: 2025-01-02T01:15:00+03:00\ntags:\n  - 1-1_Йван\n"
                  "project: '[[Проекты/Пример]]'\n---\n# Встреча\n"
                  "```md\n## Action items\n- [ ] Пример в коде\n```\n"
                  "## Action items\n- [ ] Проверить 📅 2025-01-04 ^one\n"
                  "- [x] Закрыто ✅ 2025-01-03 ^two\n- [x] Дата неизвестна\n")
        self.file("NewWork/Материалы/Памятка.md",
                  "---\nВстреча: '[[Встречи/2025-01-02-Пример]]'\nНеизвестно: значение\n"
                  "---\n[[Проекты/Пример#Начало|подпись]]\n")
        self.file("Work/01 Люди/Йван/2025-01-05 1-1 — Йван.md",
                  "---\ndate: 2025-01-05\nчеловек: Йван\n---\n"
                  "## ✅ Договорились\n- [ ] Повтор ^legacy\n- [ ] Повтор ^legacy\n")
        default = build_plan(self.root, "fixture")
        self.assertTrue(all(row["private"] for row in default["entries"]))
        for table in ("people", "projects", "participants", "attachments"):
            self.assertEqual(default[table], [])
        self.assertEqual(len(default["entries"]), 7)
        options = dict(create_catalogs=True, include_tasks=True, timezone="Europe/Moscow")
        plan = build_plan(self.root, "fixture", **options)
        self.assertEqual(plan, build_plan(self.root, "fixture", **options))
        self.assertEqual(len(plan["people"]), 2)
        self.assertTrue(all(person["team"] == "" for person in plan["people"]))
        self.assertEqual(plan["report"]["duplicate_people_names"], 1)
        self.assertEqual(plan["report"]["meetings_with_participants"], 2)
        self.assertEqual(plan["people"][0]["name"], plan["people"][1]["name"])
        self.assertEqual(len(plan["projects"]), 1)
        meetings = [row for row in plan["entries"] if row["kind"] == "meeting"]
        self.assertEqual([row["created_at"] for row in meetings],
                         ["2025-01-01T22:15:00+00:00", "2025-01-04T21:00:00+00:00"])
        participants = {row["entry_id"]: row["person_id"] for row in plan["participants"]}
        self.assertNotEqual(participants[meetings[0]["id"]], participants[meetings[1]["id"]])
        self.assertEqual(meetings[0]["project_id"], plan["projects"][0]["id"])
        material = next(row for row in plan["entries"] if "Неизвестно" in row["body"])
        self.assertEqual(material["parent_id"], meetings[0]["id"])
        self.assertIn("[[Проекты/Пример#Начало|подпись]]", material["body"])
        tasks = [row for row in plan["entries"] if row["kind"] == "action"]
        self.assertEqual(len(tasks), 3)
        self.assertEqual(tasks[0]["parent_id"], meetings[0]["id"])
        self.assertEqual(tasks[0]["due_at"], "2025-01-03T21:00:00+00:00")
        self.assertEqual(tasks[1]["done_at"], "2025-01-02T21:00:00+00:00")
        self.assertEqual(plan["report"]["checked_without_completion_date"], 1)
        self.assertEqual(plan["report"]["duplicate_tasks"], 1)

    def test_shared_requires_explicit_selection_and_excludes_dependencies(self):
        self.file("Safe/Заметка.md", "---\ncustom: confidential\n---\n# Заголовок\nТекст")
        self.file("Safe/Связанное.md", "[[Не для общего доступа]]")
        self.file("Не для общего доступа.md", "private")
        self.file("Safe/.hidden.md", "hidden")
        self.file("Safe/_Scripts/Excluded.md", "code")
        plan = build_plan(self.root, "fixture", shared=("Safe",))
        row, = [row for row in plan["entries"] if not row["private"]]
        self.assertEqual(row["body"], "# Заголовок\nТекст")
        self.assertEqual(plan["report"]["shared_pages_kept_private"], 1)
        self.assertEqual(scan(self.root)["markdown_files"], 3)
        self.assertNotIn("Заметка", repr(plan["report"]))
        self.assertNotIn("confidential", repr(plan["report"]))

    def test_shared_refuses_unclosed_front_matter(self):
        self.file("Незакрытая.md", "---\nsecret: confidential\nТекст")
        plan = build_plan(self.root, "fixture", shared=("Незакрытая.md",))
        page, = plan["entries"]
        self.assertTrue(page["private"])
        self.assertEqual(plan["report"]["shared_pages_kept_private"], 1)

    def test_shared_dates_only_come_from_public_checkbox_text(self):
        self.file("Даты.md", "---\ncreated: 2025-01-01\nupdated: 2025-01-02\n"
                  "due: 2025-01-03\nfollow_up: 2025-01-04\ndone_at: 2025-01-05\n"
                  "---\n# План\n## Action items\n- [ ] В срок 📅 2025-01-06\n"
                  "- [x] Готово ✅ 2025-01-07\n")
        plan = build_plan(self.root, "fixture", shared=("Даты.md",), include_tasks=True)
        page, current, closed = plan["entries"]
        self.assertTrue(all(not row["private"] for row in plan["entries"]))
        for key in ("created_at", "updated_at", "due_at", "follow_up_at", "done_at"):
            self.assertIsNone(page[key])
        self.assertEqual(current["due_at"], "2025-01-06T00:00:00+00:00")
        self.assertEqual(closed["done_at"], "2025-01-07T00:00:00+00:00")
        self.assertTrue(all(row["created_at"] is None for row in (current, closed)))

    def test_action_sections_can_be_shared_and_filter_other_checkboxes(self):
        self.file("Shared.md", "# План\n- [ ] Чек-лист\n## Action items\n"
                  "- [ ] Реальное поручение\n- [ ] #метка ^tag-only\n")
        self.file("Work/01 Люди/2025-01-02 Материал.md", "- [ ] Шаблон\n")
        plan = build_plan(self.root, "fixture", shared=("Shared.md",), include_tasks=True,
                          action_sections_only=True)
        task, = [row for row in plan["entries"] if row["kind"] == "action"]
        parent, = [row for row in plan["entries"] if row["id"] == task["parent_id"]]
        self.assertFalse(parent["private"])
        self.assertFalse(task["private"])
        self.assertEqual(task["body"], "Реальное поручение")
        self.assertEqual(plan["report"]["filtered_checkboxes"], 2)
        self.assertEqual(plan["report"]["empty_checkboxes"], 1)
        self.assertNotIn("entries_meeting", plan["report"])

    def test_file_discovery_and_utf8_boundary(self):
        path = self.file("Большая.md", "# Большая\n" + "ё🙂" * BODY_LIMIT)
        self.file("Картинка.png", b"\x89PNG\r\n\x1a\nexample")
        self.file("Неверная.png", b"fake")
        self.file("Схема.canvas", "{}")
        self.file("Вложения.md", "![[Картинка.png]] ![[Картинка.png]] "
                  "![[Неверная.png]] [Схема](Схема.canvas) ![[Симлинк.png]]")
        (self.root / "Симлинк.png").symlink_to(self.root / "Картинка.png")
        self.file("Пустая.md", "   \n")
        self.file("Невалидная.md", b"\xff")
        plan = build_plan(self.root, "fixture", include_attachments=True)
        entries = [row for row in plan["entries"] if row["body"].startswith(("# Большая", "ё", "🙂"))]
        self.assertEqual("".join(row["body"] for row in entries), path.read_text())
        self.assertTrue(all(len(row["body"].encode()) <= BODY_LIMIT for row in entries))
        self.assertTrue(all(row["parent_id"] == entries[0]["id"] for row in entries[1:]))
        self.assertEqual(len(plan["attachments"]), 2)
        self.assertEqual(plan["report"]["invalid_attachment_type"], 1)
        self.assertEqual(plan["report"]["invalid_utf8"], 1)
        self.assertEqual(plan["report"]["empty_pages"], 1)

    def test_orphans_are_explicit_and_remain_private(self):
        self.file("Доска.canvas", '{"nodes": [], "edges": []}')
        self.file("Справочник.base", "views: []")
        self.file("Сломанная.canvas", "[1, 2]")
        self.file("Невалидная.base", b"\xff")
        self.file("Программа.js", "alert(42)")
        with self.assertRaisesRegex(VaultError, "require attachment import"):
            build_plan(self.root, "fixture", include_orphans=True)
        plan = build_plan(self.root, "fixture", include_attachments=True)
        self.assertEqual(plan["entries"], [])
        plan = build_plan(self.root, "fixture", include_attachments=True, include_orphans=True)
        self.assertEqual({row["body"] for row in plan["entries"]}, {"Доска.canvas", "Справочник.base"})
        self.assertTrue(all(row["private"] for row in plan["entries"]))
        self.assertEqual(plan["report"]["unreferenced_attachments"], 4)
        self.assertEqual(plan["report"]["imported_orphan_attachments"], 2)
        self.assertEqual(plan["report"]["invalid_attachment_type"], 2)
        self.assertEqual({row["id"] for row in plan["entries"]},
                         {row["entry_id"] for row in plan["attachments"]})

    def test_parent_cycle_and_duplicate_identifiers_fail_safely(self):
        self.file("А.md", "---\nparent: '[[Б]]'\n---\nА")
        second = self.file("Б.md", "---\nparent: '[[А]]'\n---\nБ")
        with self.assertRaisesRegex(VaultError, "parent cycle"):
            build_plan(self.root, "fixture")
        second.unlink()
        self.file("Задачи.md", "- [ ] Проверить ^duplicate\n- [ ] Сделать ^duplicate")
        with self.assertRaisesRegex(VaultError, "conflicting task identifier"):
            build_plan(self.root, "fixture", include_tasks=True)


if __name__ == "__main__":
    unittest.main()
