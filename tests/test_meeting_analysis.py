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


    def parse_lines(self, *lines, **fields):
        source = "\n".join(["Проект: Атлас", "Участники: Алёна Соколова", *lines])
        return self.analyze(source=source, **({"meetingDate": "2031-02-17"} | fields))

    def test_speaker_formats_and_real_dates(self):
        for phrase, who, task, due in [
            ("[00:45] Алёна: Разверну стенд до пятницы.", PERSON, "Развернуть стенд", "02-21T00:00"),
            ("(01:02:03) Алёна — завтра в 9:05 отправлю протокол", PERSON, "Отправить протокол", "02-18T09:05"),
            ("**Алёна Соколова:** Я проверю сборку завтра в 09:15", PERSON, "Проверить сборку", "02-18T09:15"),
            ("Алёна:\nЯ отправлю завтра отчёт", PERSON, "Отправить отчёт", "02-18T00:00"),
            ("Иван Орлов 00:31\nЯ обновлю текст сегодня.", OTHER, "Обновить текст", "02-17T00:00"),
            ("Алёна: Берусь согласовать отчёт к следующей среде.", PERSON, "согласовать отчёт", "02-26T00:00"),
            ("Алёна: Возьму на себя проверку платежей через неделю.", PERSON, "Взять на себя проверку платежей", "02-24T00:00"),
            ("Алёна: Я свяжусь с Иваном через два дня.", PERSON, "Связаться с Иваном", "02-19T00:00"),
            ("Иван Орлов протестирует ATL-42 до 12 марта 2031.", OTHER, "Протестировать ATL-42", "03-12T00:00"),
            ("Иван Орлов will prepare the brief next Monday.", OTHER, "prepare the brief", "02-24T00:00"),
            ("Алёна: I’ll send the draft tomorrow at 3 pm.", PERSON, "send the draft", "02-18T15:00"),
            ("Алёна: I will send the draft by May 21.", PERSON, "send the draft", "05-21T00:00"),
            ("Action item: Иван — проверить отчёт до 15.03", OTHER, "проверить отчёт", "03-15T00:00"),
            ("Ответственная: @Алёна — проверить план в среду", PERSON, "проверить план", "02-19T00:00"),
            ("- [ ] Проверить расчёты → Иван (срок: 2031-03-04)", OTHER, "Проверить расчёты", "03-04T00:00"),
            ("## Следующие шаги\n- Иван: Сверить данные послезавтра", OTHER, "Сверить данные", "02-19T00:00"),
        ]:
            with self.subTest(phrase=phrase):
                plan = self.parse_lines(phrase)
                self.assertEqual((plan["status"], plan["reviewHints"]), ("preview", []))
                action, = plan["actions"]
                self.assertEqual((action["ownerId"], action["body"], action["dueAt"]),
                                 (who, task, f"2031-{due}:00+00:00"))
        self.assertFalse(self.writes)

    def test_review_only_does_not_create_records(self):
        for phrase in [
            "Алёна: Я проверю отчёт, если успею.", "Алёна: Подготовлю отчёт? Не сейчас.",
            "Иван: Проверю лог, наверное.", "Иван: Я не проверю лог.", "Иван: Возможно, проверю тесты.",
            "Иван: Проверю лог при условии доступа.", "Иван: проверю лог, но пока не обещаю.",
            "Иван: Я соберу метрики или подготовлю отчёт.", "Иван: Я уточню даты? Затем напишу ответ.",
            "Иван: Я отправлю отчёт до понедельника или среды.", "Иван: Я сверю цифры до 31 февраля.",
            "Иван: Я уточню сроки на днях.", "Алёна: Я отправлю отчёт → Иван",
            "Алёна: Я проверю лог и Иван обновит каталог.", "Алёна: проверю сборку, Иван исправит ошибку",
            "Алёна: Проверю лог. Иван обновит каталог.", "Алёна: I'll send the draft if approved.",
            "Алёна: I will not send the draft.", "Алёна: I will send a draft and Ivan will review it.",
            "Алёна: Проверит журнал.", "Иван проверю журнал.", "Завтра отправит отчёт.",
            "Алёна: Проверю отчёт.\nИван: отмена", "Решили сохранить журнал.\nОтбой.",
            "Решили ли мы согласовать проект?", "Решили: может, вернёмся завтра?",
            "Решили: не менять настройки.", "Решили проблему с оплатой.", "We agreed to roll back if needed.",
            "TODO: Иван: проверить лог?", "- [ ] Иван: не отправлять отчёт",
            "Ответственный: Иван — возможно, согласовать ответ", "Иван: Проверю логи до конца недели.",
        ]:
            with self.subTest(phrase=phrase):
                plan = self.parse_lines(phrase)
                self.assertEqual(plan["status"], "preview")
                hint, = plan["reviewHints"]
                self.assertEqual((hint["line"], hint["text"]), (3, phrase.splitlines()[0]))
                self.assertTrue(hint["reason"])
                self.assertIn(phrase, plan["meeting"]["body"])
                params = meeting.meeting_params(plan)
                self.assertEqual(params["actions"], [])
                self.assertFalse(params.get("decisions") or params.get("updates"))
        self.assertFalse(self.writes)

    def test_non_actions_and_completed_items_are_silent(self):
        plan = self.parse_lines("Алёна: Я думаю, что тесты полезны.", "Иван вчера отправил отчёт.",
                                "- [x] Иван: отправить отчёт", "Я видел её вчера.",
                                "Пример в коде: `Иван обновит отчёт`",
                                "~~~", "Иван: Я обновлю отчёт.", "~~~")
        for key in ("actions", "decisions", "reviewHints"):
            self.assertEqual(plan[key], [])
        self.assertEqual(plan["meeting"]["participants"], [PERSON])

    def test_unmarked_speech_ends_the_previous_section(self):
        plan = self.analyze(source="Проект: Атлас\nУчастники:\nАлёна Соколова\n"
                                   "Иван Орлов: Я разошлю протокол.\n## Решения\n- Ускорить загрузку.\n"
                                   "Алёна: Приятно было пообщаться.\nНейтральное замечание.")
        self.assertEqual(plan["status"], "preview")
        self.assertEqual(plan["meeting"]["participants"], sorted([PERSON, OTHER]))
        self.assertEqual([x["ownerId"] for x in plan["actions"]], [OTHER])
        self.assertEqual([x["body"] for x in plan["decisions"]], ["Ускорить загрузку"])

    def test_commitments_require_matching_person_and_not_a_recipient(self):
        import meeting_speech as speech
        for word, (person, task) in speech.FORMS.items():
            with self.subTest(verb=word):
                first = person == 1
                valid = "Алёна: Я " if first else "Иван "
                invalid = "Иван " if first else "Алёна: Я "
                plan = self.parse_lines(valid + word + " документ.", invalid + word + " документ.")
                action, = plan["actions"]
                self.assertEqual((action["body"], action["ownerId"]), (task + " документ", PERSON if first else OTHER))
                self.assertEqual([item["line"] for item in plan["reviewHints"]], [4])
        self.assertEqual(self.parse_lines("Завтра отправлю протокол.")["actions"][0]["status"], "self")
        plan = self.parse_lines("Алёна: Я отправлю отчёт.", "Проверю сборку завтра.")
        self.assertEqual([a["ownerId"] for a in plan["actions"]], [PERSON])
        self.assertEqual([a["line"] for a in plan["reviewHints"]], [4])

    def test_project_in_negated_or_speculative_speech_requires_explicit_selection(self):
        for phrase in ("Мы не обсуждали Атлас.", "Атлас?", "Возможно, это ATL-92.", "Участники: Атлас"):
            plan = self.analyze(source="Участники: Алёна Соколова\n" + phrase)
            self.assertIsNone(plan["project"])
            self.assertIsNone(plan["fingerprint"])
        self.assertEqual(self.parse_lines("Иван: Атлас?")["project"]["id"], PROJECT)
        self.assertEqual(self.analyze(source="Участники: Алёна Соколова\nОбсудили Атлас.")["project"]["id"], PROJECT)

    def test_numbered_speaker_is_not_the_importer(self):
        for label in ["Спикер 1:", "Speaker 2 00:31", "Участник 3:"]:
            plan = self.parse_lines(label, "Я проверю отчёт.")
            self.assertEqual(plan["actions"], [])
            self.assertEqual([x["line"] for x in plan["reviewHints"]], [4])
        resolved = self.parse_lines("Спикер 1: Я проверю лог.", aliases={"Спикер 1": OTHER})
        self.assertEqual([x.get("ownerId") for x in resolved["actions"]], [OTHER])

    def test_decisions_and_explicit_date_bound_to_preview(self):
        source = ("Алена: Согласовали выпуск в апреле.", "Приняли решение сохранить архив.",
                  "We agreed to keep the reports.", "Иван: Я уточню сроки завтра.")
        plan = self.parse_lines(*source)
        self.assertEqual([i["body"] for i in plan["decisions"]],
                         ["выпуск в апреле", "сохранить архив", "keep the reports"])
        with self.assertRaises(meeting.ImportError):
            self.parse_lines(*source, meetingDate="2031-03-03", fingerprint=plan["fingerprint"])
        for bad in ["2031-02-29", "20310217", "2029-01-01T04:05", "", 0, None]:
            with self.assertRaises(meeting.ImportError):
                self.parse_lines(*source, meetingDate=bad)
        self.assertFalse(self.writes)

    def test_same_words_different_objects_do_not_offer_overwrite(self):
        tick = "`"
        for actual, other in [
            ("макет для ATL-42", "макет для ATL-43"), ("расчёт налога 10%", "расчёт налога 20%"),
            ("вариант красного баннера", "вариант синего баннера"),
            ("[стенд](https://example.invalid/dev)", "[стенд](https://example.invalid/prod)"),
            ("адрес https://example.invalid/DEV", "адрес https://example.invalid/dev"),
            (f"параметр {tick}alpha{tick}", f"параметр {tick}beta{tick}"),
            ("экспорт из А в Б", "экспорт из Б в А"),
        ]:
            with self.subTest(actual=actual):
                self.records = [record(body="Проверить " + other), record(uid(7), body="Обновить " + actual)]
                plan = self.parse_lines("Алёна: Проверю " + actual + " завтра")
                self.assertEqual(len(plan["actions"]), 1)
                self.assertEqual(plan["matches"], [])
                self.assertEqual(plan["status"], "preview")
                self.records.append(record(uid(8), body="Проверить " + actual))
                matched = self.parse_lines("Алёна: Проверю " + actual + " завтра")
                self.assertEqual([i["id"] for i in matched["matches"]], [uid(8)])


if __name__ == "__main__":
    unittest.main()
