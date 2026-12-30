"""Wizard parser and preview invariants. The signed PostgreSQL integration runs in acceptance/29.py."""
from datetime import datetime, timedelta, timezone
from pathlib import Path
import sys
import unittest

sys.path.insert(0, str(Path(__file__).resolve().parents[1] / "scripts"))
import app_import as wizard
import meeting_import as meeting


def uid(n):
    return f"29000000-0000-4000-8000-{n:012d}"


PERSON, OTHER, PROJECT, OPEN, OLD = map(uid, range(1, 6))
SOURCE = ("Проект: Атлас\nТема: Фильтры\nАлёна Соколова: Я подготовлю макет до 2031-02-20.\n"
          "Решили: Сохранить фильтры.")
HEALTH = dict(schema=3, workspace=uid(20), profile="test", database="trace_0123456789abcdef")


def record(index=OPEN, **fields):
    return dict(id=index, kind="action", ownerId=PERSON, projectId=PROJECT, private=False,
                createdAt="2020-01-01T10:00:00Z", body="Подготовить макет", revision=7, doneAt=None,
                dueAt="2031-02-18T00:00:00Z") | fields


class TranscriptTests(unittest.TestCase):
    def setUp(self):
        self.people = [dict(id=PERSON, name="Алёна Соколова"), dict(id=OTHER, name="Иван Орлов")]
        self.projects = [dict(id=PROJECT, title="Атлас", jiraKey="ATL")]
        self.records, self.checks, self.writes = [], [], []

    def pages(self, method, **kwargs):
        if method == "people.list":
            return self.people
        if method == "projects.list":
            return self.projects
        self.assertEqual(method, "entries.list")
        filters = kwargs["filters"]
        self.assertIn("private", filters)
        self.assertIn("projectId", filters)
        if filters["kind"] != "meeting":
            self.assertEqual(filters["status"], "open")
        # Include mismatched scope deliberately to test the second check before display.
        return self.records

    def request(self, method, **params):
        if method == "meeting.importConflict":
            self.checks.append(params["ids"])
            return False
        self.assertEqual(method, "meeting.createWithActions")
        self.writes.append(params)
        return {}

    def analyze(self, **fields):
        data = dict(kind="summary", source=SOURCE, sourceId="sample", workspace=HEALTH["workspace"],
                    database=HEALTH["database"], private=False, createMissing=False,
                    timeZone="UTC", project="") | fields
        wizard.check_request(data)
        return wizard.summary(self, data, HEALTH)["plan"]

    def test_speaker_and_decision_link_to_the_actual_source_lines(self):
        plan = self.analyze()
        self.assertEqual(plan["status"], "preview")
        self.assertEqual(plan["project"]["id"], PROJECT)
        self.assertEqual(plan["meeting"]["participants"], [PERSON])
        self.assertEqual(plan["topics"], ["Фильтры"])
        self.assertEqual(plan["decisions"][0]["body"], "Сохранить фильтры")
        action, = plan["actions"]
        self.assertEqual((action["line"], action["ownerId"], action["body"]), (3, PERSON, "Подготовить макет"))
        self.assertEqual(action["dueAt"], "2031-02-20T00:00:00+00:00")
        self.assertIn(plan["decisions"][0]["id"], self.checks[-1])
        self.assertFalse(self.writes)

    def test_project_and_ambiguous_speaker_require_confirmation(self):
        self.projects.append(dict(id=uid(10), title="Атлас", jiraKey="ATL2"))
        self.people.append(dict(id=uid(11), name="Анна Соколова"))
        source = SOURCE.replace("Алёна Соколова", "Соколова")
        plan = self.analyze(source=source)
        self.assertIsNone(plan["project"])
        self.assertEqual(plan["status"], "blocked")
        self.assertEqual(set(plan["attendees"][0]["candidates"]), {PERSON, uid(11)})
        resolved = self.analyze(source=source, project=PROJECT, aliases={"Соколова": PERSON})
        self.assertEqual(resolved["status"], "preview")
        self.assertEqual(resolved["actions"][0]["ownerId"], PERSON)
        self.assertFalse(self.writes)

    def test_new_speaker_can_promise_without_pronoun(self):
        source = "Проект: Атлас\nМарина Волкова: проверю отчёт завтра."
        self.assertEqual(self.analyze(source=source)["status"], "blocked")
        plan = self.analyze(source=source, createMissing=True)
        self.assertEqual(plan["status"], "preview")
        new, = plan["pendingPeople"]
        action, = plan["actions"]
        self.assertEqual(plan["meeting"]["participants"], [new["id"]])
        self.assertEqual((action["body"], action["ownerId"]), ("Проверить отчёт", new["id"]))
        self.assertTrue(action["dueAt"])
        self.assertFalse(self.writes)

    def test_jira_surnames_relative_dates_and_visible_speech_only(self):
        source = ("# ATL-11\nФича: Фильтры\n[00:45] Соколова: Я проверю сборку завтра в 9:15.\n"
                  "Иван Орлов отправит письмо сегодня.\nОбсудили отчёт Иван Орлов.\n"
                  "Нужна ли помощь?\n```\nИван Орлов: Я проверю скрипты.\n```\n"
                  "Упоминание: Иван Орлов")
        today = datetime.now(timezone.utc).date()
        plan = self.analyze(source=source)
        self.assertEqual(plan["meeting"]["participants"], [PERSON])
        self.assertIn("ATL-11", plan["topics"])
        self.assertIn("Фильтры", plan["topics"])
        one, two = plan["actions"]
        self.assertEqual(one["ownerId"], PERSON)
        self.assertEqual(two["ownerId"], OTHER)
        day = datetime.fromisoformat(two["dueAt"]).date()
        self.assertIn(day, (today, datetime.now(timezone.utc).date()))
        self.assertEqual(one["dueAt"], f"{day + timedelta(days=1)}T09:15:00+00:00")

    def test_choice_is_bound_to_matching_revision_scope_and_owner(self):
        self.records = [record(), record(), record(uid(6), ownerId=OTHER), record(uid(7), private=True),
                        record(uid(8), doneAt="2020-02-01T00:00:00Z"), record(uid(9), projectId=uid(10)),
                        record(OLD, kind="meeting", dueAt=None), record(uid(12), kind="meeting", private=True),
                        record(uid(13), kind="meeting", dueAt="2999-01-01T00:00:00Z")]
        blocked = self.analyze()
        self.assertEqual(blocked["status"], "blocked")
        self.assertIsNone(blocked["fingerprint"])
        self.assertEqual([x["id"] for x in blocked["matches"]], [OPEN])
        self.assertEqual([x["id"] for x in blocked["previous"]], [OLD])
        update = {"3": "update:" + OPEN}
        approval = self.analyze(choices=update)["fingerprint"]
        skip = self.analyze(choices={"3": "skip"})
        create = self.analyze(choices={"3": "create"})
        self.assertEqual(len({approval, skip["fingerprint"], create["fingerprint"]}), 3)
        self.assertEqual(meeting.meeting_params(skip)["actions"], [])
        self.assertEqual(len(meeting.meeting_params(create)["actions"]), 1)
        with self.assertRaises(meeting.ImportError):
            self.analyze(choices={"3": "create"}, fingerprint=approval)
        self.records[0]["revision"] = self.records[1]["revision"] = 8
        with self.assertRaises(meeting.ImportError):
            self.analyze(choices=update, fingerprint=approval)
        self.assertFalse(self.writes)
        fresh = self.analyze(choices=update)
        self.assertEqual(fresh["status"], "preview")
        self.assertEqual(len(fresh["matches"]), 1)
        self.assertNotIn(OPEN, self.checks[-1])
        self.analyze(choices=update, fingerprint=fresh["fingerprint"])
        params, = self.writes
        self.assertEqual(params["actions"], [])
        self.assertEqual(params["updates"], [dict(id=OPEN, expectedRevision=8, dueAt="2031-02-20T00:00:00+00:00")])
        self.assertEqual(params["decisions"], fresh["decisions"])

    def test_private_waiting_equal_instant_and_stale_target(self):
        self.records = [record(private=True, kind="waiting", dueAt="2031-02-20T03:00:00+03:00")]
        plan = self.analyze(private=True)
        self.assertFalse(plan["matches"][0]["canUpdate"])
        for target in (OPEN, OTHER):
            self.assertEqual(self.analyze(private=True, choices={"3": "update:" + target})["status"], "blocked")
        self.assertEqual(self.analyze()["status"], "preview")
        self.assertFalse(self.writes)

    def test_repeated_phrases_and_invalid_choices(self):
        plan = self.analyze(source=SOURCE + "\n" + SOURCE)
        self.assertEqual([len(plan[key]) for key in ("actions", "decisions", "topics", "attendees")], [1] * 4)
        for choices in ({"3": "overwrite"}, {"0": "create"}, {"3": "update:bad"}):
            with self.assertRaises(meeting.ImportError):
                self.analyze(choices=choices)
        self.assertFalse(self.writes)


if __name__ == "__main__":
    unittest.main()
