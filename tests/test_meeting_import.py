"""Lexical meeting import tests using a synthetic directory."""
from io import BytesIO
import os
from pathlib import Path
import sys
import tempfile
import unittest
from zoneinfo import ZoneInfo

ROOT = Path(__file__).resolve().parents[1]
sys.path.insert(0, str(ROOT / "scripts"))
from meeting_import import build_plan, select_project, ImportError, read_source


def uid(n):
    return f"00000000-0000-0000-0000-{n:012d}"


def person(n, name, **extra):
    return dict(id=uid(n), name=name, **extra)


class MeetingImport(unittest.TestCase):
    project = dict(id=uid(1), title="Атлас", jiraKey="ATL")
    health = dict(workspace=uid(2), schema=3, database="synthetic")
    people = [person(3, "Алёна Соколова"), person(4, "Иван Орлов"), person(5, "Максим Волков")]

    def plan(self, source, *, people=None, aliases=(), private=False, create=False, attendees=(),
             owners=None, zone=None, health=None, project=None):
        return build_plan(source, "session-1", "test", health or self.health, project or self.project,
                          self.people if people is None else people, aliases, private, create, zone,
                          attendees, owners)

    def test_source_requires_regular_file_or_stream(self):
        data = b'\xef\xbb\xbf# Synthetic\r\n'
        with tempfile.TemporaryDirectory() as directory:
            path = Path(directory) / 'summary.md'
            path.write_bytes(data)
            self.assertEqual(read_source(path), '# Synthetic\n')
            self.assertEqual(read_source('-', stream=BytesIO(data)), '# Synthetic\n')
            link = path.with_suffix('.link')
            link.symlink_to(path)
            with self.assertRaises(ImportError):
                read_source(link)
            pipe = path.with_suffix('.fifo')
            os.mkfifo(pipe)
            with self.assertRaises(ImportError):
                read_source(pipe)

    def test_russian_and_english_markdown(self):
        source = ("# План\nУчастники: соколова алена, Иван Орлов\n\nМаксим Волков прислал макет.\n"
                  "## Action items\n- Алёна: подготовить тест (срок 2027-01-10T16:05:00+03:00)\n"
                  "- [ ] Отправить результат → Иван\n- Me — опубликовать синтетический отчёт\n"
                  "- [X] Саммари готово\n```md\n- Алёна: скрытый пункт\n```\n"
                  "    - Иван: скрытый отступ\n")
        plan = self.plan(source)
        self.assertEqual(plan["status"], "preview")
        self.assertEqual(plan["meeting"]["participants"], [uid(3), uid(4)])
        self.assertEqual([m["name"] for m in plan["mentions"] if m["line"] == 4], ["максим волков"])
        actions = plan["actions"]
        self.assertEqual([a["line"] for a in actions], [6, 7, 8])
        self.assertEqual([a.get("ownerId") for a in actions], [uid(3), uid(4), None])
        self.assertEqual(actions[0]["dueAt"], "2027-01-10T16:05:00+03:00")

    def test_present_heading_has_multiline_markdown_and_plain_discussion(self):
        plan = self.plan("## Участники\n\n- Иван\n- Алёна\nОбсуждение: Максим передал макет.\n"
                         "Договорились:\n1. проверить макет — Иван")
        self.assertEqual(plan["issues"], [])
        self.assertEqual(plan["meeting"]["participants"], [uid(3), uid(4)])
        self.assertIn(dict(line=5, name="максим", candidates=[uid(5)], attendanceHint=False), plan["mentions"])
        self.assertEqual(plan["actions"][0]["body"], "проверить макет")

    def test_ambiguous_name_and_explicit_alias(self):
        people = self.people + [person(6, "Иван Орлов")]
        text = "Participants: Иван Орлов\n\n- [ ] Иван: проверить сценарий"
        blocked = self.plan(text, people=people, create=True)
        self.assertIsNone(blocked["fingerprint"])
        self.assertEqual(blocked["attendees"][0]["candidates"], [uid(4), uid(6)])
        self.assertEqual(blocked["actions"][0]["status"], "ambiguous")
        self.assertEqual(blocked["createPeople"], [])
        aliases = [("Иван Орлов", uid(6)), ("Иван", uid(6))]
        result = self.plan(text, people=people, aliases=aliases)
        self.assertEqual(result["meeting"]["participants"], [uid(6)])
        self.assertEqual(result["actions"][0]["ownerId"], uid(6))

    def test_short_owner_accounts_for_people_created_in_same_batch(self):
        text = "Участники: Иван Петров, Иван Орлов\n\n- [ ] Иван: проверить сценарий"
        staged = self.plan(text, create=True)
        self.assertIsNone(staged["fingerprint"])
        self.assertEqual(staged["actions"][0]["status"], "ambiguous")
        new_person = staged["createPeople"][0]
        self.assertEqual(staged["actions"][0]["candidates"], sorted([uid(4), new_person["id"]]))
        plan = self.plan(text, create=True, owners={3: new_person["id"]})
        repeated = self.plan(text, create=True, owners={3: new_person["id"]},
                             people=[*self.people, new_person])
        self.assertEqual(plan["fingerprint"], repeated["fingerprint"])

    def test_free_text_suggestions_require_explicit_confirmation(self):
        text = "На встрече были Иван и Алёна.\n\n## Задачи\n- Иван подготовит макет."
        blocked = self.plan(text)
        self.assertEqual(blocked["meeting"]["participants"], [])
        self.assertTrue(blocked["mentions"][0]["attendanceHint"])
        self.assertEqual(blocked["actions"][0]["status"], "inferred")
        self.assertNotIn("ownerId", blocked["actions"][0])
        plan = self.plan(text, attendees=[uid(3), uid(4)], owners={4: uid(4)})
        self.assertEqual(plan["status"], "preview")
        self.assertEqual(plan["actions"][0]["ownerId"], uid(4))

    def test_unknown_and_multiowner_do_not_default_to_self(self):
        plan = self.plan("Участники: Иван\n\n- [ ] Алексей: тест\n- [ ] Иван и Алёна: тест\n"
                         "- [ ] Я: тест")
        self.assertEqual([x["status"] for x in plan["actions"]], ["missing", "unresolved", "self"])
        self.assertTrue(all("ownerId" not in action for action in plan["actions"]))
        self.assertEqual(plan["status"], "blocked")
        self.assertNotEqual(self.plan("Participants: Иван\n- [ ] Иван: тест", owners={1: uid(3)})["status"],
                            "preview")

    def test_no_creation_from_actions_or_mention_or_archived_match(self):
        text = "Участники: Иван\n\nОбсудили Виктора Петрова.\n- [ ] Мария Иванова: сделать тест"
        plan = self.plan(text, create=True)
        self.assertFalse(plan["createPeople"])
        self.assertEqual(plan["actions"][0]["status"], "missing")
        archived = person(6, "Мария Иванова", archivedAt="2027-01-01T00:00:00Z")
        plan = self.plan("Участники: Я, Мария Иванова\n- [ ] Я: тест", people=[archived], create=True)
        self.assertFalse(plan["createPeople"])
        self.assertEqual(plan["attendees"][1]["status"], "archived")

    def test_renamed_card_cannot_fill_an_old_creation_proposal(self):
        text = "Участники: Олег Петров\n- [ ] Я: синтетический тест"
        first = self.plan(text, create=True)
        old = first["createPeople"][0]
        self.assertEqual(first["pendingPeople"], [old])
        repeat = self.plan(text, create=True, people=[dict(old, name="Вадим Волков")])
        self.assertIsNone(repeat["fingerprint"])
        self.assertEqual(repeat["attendees"][0]["status"], "occupied")
        self.assertEqual(repeat["pendingPeople"], [])

    def test_name_orders_and_owner_on_either_side_of_arrow(self):
        people = [person(11, "Иван Иванович Орлов")]
        plan = self.plan("Participants: Орлов Иван Иванович\n- [ ] Иван → проверить тест\n"
                         "- [ ] Записать результат → Орлов", people=people)
        self.assertEqual(plan["status"], "preview")
        self.assertEqual([a["ownerId"] for a in plan["actions"]], [uid(11), uid(11)])

    def test_deadlines_and_timezone(self):
        text = "Participants: Иван\nTODO: Иван — тест (due 2027-03-10)"
        zone = ZoneInfo("Europe/Moscow")
        self.assertEqual(self.plan(text, zone=zone)["actions"][0]["dueAt"], "2027-03-10T00:00:00+03:00")
        self.assertEqual(self.plan(text)["status"], "blocked")
        for bad in ("2027-02-31", "2027-03-10junk", "2027-11-07T01:30"):
            with self.subTest(bad=bad):
                ambiguous = self.plan(text.replace("2027-03-10", bad), zone=ZoneInfo("America/New_York"))
                self.assertEqual(ambiguous["status"], "blocked")

    def test_project_and_fingerprint_boundaries(self):
        text = "Участники: Иван\n- [ ] Иван — тест"
        plan = self.plan(text)
        self.assertEqual(select_project([self.project], "atl"), self.project)
        self.assertEqual(select_project([self.project], uid(1)), self.project)
        with self.assertRaises(ImportError):
            select_project([self.project, dict(self.project, id=uid(6))], "атлас")
        for other in [self.plan(text, private=True), self.plan(text + "\n"),
                      self.plan(text, project=dict(self.project, id=uid(6))),
                      self.plan(text, health=dict(self.health, database="replacement")),
                      self.plan(text, health=dict(self.health, workspace=uid(9)))]:
            self.assertNotEqual(plan["fingerprint"], other["fingerprint"])


if __name__ == "__main__":
    unittest.main()
