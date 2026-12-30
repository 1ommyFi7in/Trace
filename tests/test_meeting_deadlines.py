"""Synthetic checks of explicit deadlines at the end of one import action."""

from datetime import date
from pathlib import Path
import sys
import unittest

sys.path.insert(0, str(Path(__file__).resolve().parents[1] / "scripts"))
from meeting_deadlines import extract_deadline


class DeadlineTests(unittest.TestCase):
    today = date(2031, 2, 17)  # Monday

    def check_dates(self, examples, *, today=None):
        for phrase, target in examples.items():
            with self.subTest(phrase=phrase):
                text = "Сверить макет " + phrase
                self.assertEqual(extract_deadline(text, today or self.today), ("Сверить макет", target, None))

    def test_existing_iso_forms_and_explicit_offsets(self):
        self.check_dates({
            "до 2031-02-20.": "2031-02-20",
            "(срок 2031-02-20T09:10:03.123456+03:00)": "2031-02-20T09:10:03.123456+03:00",
            "(due: 2031-02-20T07:09Z).": "2031-02-20T07:09Z",
            "deadline: 2031-02-20T07:09:10-05:30": "2031-02-20T07:09:10-05:30",
            "до 2031-01-03T11:00+0200": "2031-01-03T11:00+02:00",
            "дедлайн 2031-02-20 9:05": "2031-02-20T09:05",
            "срок сдачи: до 2031-02-20 в 15:00": "2031-02-20T15:00",
        })

    def test_dates_and_short_years_do_not_roll_forward(self):
        self.check_dates({
            "к 20.02": "2031-02-20", "срок: 17.02": "2031-02-17",
            "до 20.02.2030": "2030-02-20", "до 20 февраля": "2031-02-20",
            "не позднее 20 февраля 2031 года в 9:00": "2031-02-20T09:00",
            "до 29 февраля 2032": "2032-02-29", "до 20-го февраля": "2031-02-20",
            "к 1 марта 2031 г.": "2031-03-01", "до 31 декабря": "2031-12-31",
        })

    def test_relative_days_and_week_boundaries(self):
        self.check_dates({
            "сегодня": "2031-02-17", "завтра в 08:15.": "2031-02-18T08:15",
            "до послезавтра": "2031-02-19", "через 3 дня в 17:00": "2031-02-20T17:00",
            "через две недели": "2031-03-03", "через неделю": "2031-02-24",
            "в понедельник": "2031-02-17", "до вторника": "2031-02-18",
            "к среде": "2031-02-19", "в четверг": "2031-02-20",
            "к пятнице": "2031-02-21", "до пятницы": "2031-02-21",
            "к пятнице, в 9:00": "2031-02-21T09:00", "на завтра": "2031-02-18",
            "в пятницу": "2031-02-21", "до субботы": "2031-02-22",
            "к воскресенью": "2031-02-23", "до следующего понедельника": "2031-02-24",
            "на следующей неделе в пятницу в 17:30": "2031-02-28T17:30",
            "в пятницу на следующей неделе": "2031-02-28",
        })
        self.check_dates({"к понедельнику": "2031-02-24"}, today=date(2031, 2, 22))
        self.check_dates({"послезавтра": "2032-01-01"}, today=date(2031, 12, 30))
        self.check_dates({"через 1 день": "2032-02-29"}, today=date(2032, 2, 28))

    def test_english(self):
        self.check_dates({
            "today at 12am": "2031-02-17T00:00", "tomorrow at 12:30 PM": "2031-02-18T12:30",
            "by the day after tomorrow": "2031-02-19", "in 2 days": "2031-02-19",
            "in one week": "2031-02-24", "due by Friday at 5 pm": "2031-02-21T17:00",
            "next week on Friday": "2031-02-28", "by next Friday": "2031-02-28",
            "by 28th February 2031": "2031-02-28", "by Feb 28, 2031": "2031-02-28",
            "deadline: March 1st, 2031 at 9:00": "2031-03-01T09:00",
        })

    def test_unmarked_dates_versions_issue_keys_and_counts_are_not_deadlines(self):
        for text in (
            "Обсудить дату 2031-02-20", "Уточнить дату 20.02", "Обсудить запуск 20 февраля",
            "Проверить сборку 3.0.0", "Поднять версию до 20.02", "Обновить до 3.2.1",
            "Проверить ATL-230", "Добавить комментарий к MAY-23", "Внести правки в 3 файла",
            "Передать в релиз", "Проверить через два сервера",
            "Переслать через API", "Обсудить срок поставки", "Discuss February 20",
            "Проверить архив 2031-02-20T09:00Z", "Проверить https://example.test/2031-02-20",
        ):
            with self.subTest(text=text):
                self.assertEqual(extract_deadline(text, self.today), (text, None, None))

    def test_version_does_not_hide_a_separate_deadline(self):
        for body in ("Обновить версию", "Обновить до 3.2.1", "Проверить MAY-12"):
            self.assertEqual(extract_deadline(body + " к пятнице", self.today), (body, "2031-02-21", None))

    def test_ambiguous_malformed_or_vague_deadline_keeps_original_for_review(self):
        for phrase in (
            "до 31.02.2031", "до 16.02", "к 1 января", "до 29 февраля", "до 31.12.31",
            "к 2031-02-29", "до 2031-02-20junk", "до 2031-02-20T25:00", "до 2031-02-20T01:00+05:75",
            "сегодня в 09:60", "через 0 дней", "через 2 рабочих дня", "через пару дней",
            "сегодня или завтра", "до четверга или до пятницы", "с 20 февраля до 21 февраля",
            "примерно к пятнице", "до обеда", "на следующей неделе", "до конца недели",
            "в следующем спринте", "до релиза", "к 18:00", "завтра утром", "в течение недели", "позже", "дедлайн: уточнить",
            "by next week", "at 4 pm", "by end of day", "tomorrow or next Friday",
            "next week on Tuesday or Wednesday", "by 03/04/2031", "maybe tomorrow",
        ):
            text = "Сверить макет " + phrase
            with self.subTest(text=text):
                body, stamp, issue = extract_deadline(text, self.today)
                self.assertEqual((body, stamp), (text, None))
                self.assertTrue(issue)


if __name__ == "__main__":
    unittest.main()
