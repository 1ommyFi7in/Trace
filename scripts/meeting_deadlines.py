"""Conservative, local parsing of a single trailing deadline in an action."""

from __future__ import annotations

from datetime import date, time, timedelta
import re


_MONTHS = {
    name: index
    for index, row in enumerate((
        "января january jan", "февраля february feb", "марта march mar", "апреля april apr",
        "мая may", "июня june jun", "июля july jul", "августа august aug",
        "сентября september sep sept", "октября october oct", "ноября november nov", "декабря december dec",
    ), 1)
    for name in row.split()
}
_DAYS = {
    name: index
    for index, row in enumerate((
        "понедельник понедельника понедельнику monday mon",
        "вторник вторника вторнику tuesday tue tues",
        "среда среду среды среде wednesday wed",
        "четверг четверга четвергу thursday thu thurs",
        "пятница пятницу пятницы пятнице friday fri",
        "суббота субботу субботы субботе saturday sat",
        "воскресенье воскресенья воскресенью sunday sun",
    ))
    for name in row.split()
}
_RELATIVE = {"сегодня": 0, "today": 0, "завтра": 1, "tomorrow": 1,
             "послезавтра": 2, "the day after tomorrow": 2, "day after tomorrow": 2}
_DAY = "|".join(_DAYS)
_MONTH = "|".join(_MONTHS)
_OFFSET = r"(?:через|in)\s+(?:\d{1,5}|один|одну|одна|два|две|три|a|one|two|three)\s+(?:день|дня|дней|неделю|недели|недель|days?|weeks?)"
_WEEK = r"(?:на\s+(?:следующей|этой)\s+неделе|(?:next|this)\s+week)"
_WHICH = r"(?:следующ(?:ую|ий|его|ему|ей|ее)|эт(?:у|от|ой|ого|ому|о)|next|this)"
_PREP = r"(?:до|к|ко|by|on|в|во|until)"
_HINT = (rf"(?![a-z][a-z0-9_]*-\d+\b)(?:{_DAY}|{_MONTH}|{_WHICH}|{_WEEK}|{'|'.join(_RELATIVE)}|"
         r"конц\w*|начал\w*|утр\w*|вечер\w*|обед\w*|выходн\w*|завтрашн\w*|"
         r"end|the\s+end|eod|eow|noon|tonight|lunch)\b|\d{4}-\d|\d{1,2}[./:]\d|"
         rf"\d{{1,2}}(?:-го|st|nd|rd|th)?\s+(?:{_MONTH})\b")
_LABEL = r"(?:срок(?:\s+(?:сдачи|исполнения|выполнения))?|дедлайн|due(?:\s+date)?|deadline|не\s+(?:позднее|позже)|no\s+later\s+than)"
# Start with the first deadline signal, then require the *entire* remainder to
# parse. Picking just the last match would silently accept alternatives/ranges.
_SIGNAL = re.compile(
    rf"(?<!\S)(?P<paren>\(\s*)?(?:"
    rf"(?P<label>{_LABEL})\b(?:\s*[:—-]\s*|\s+(?={_PREP}\b|{_HINT}|через\b|in\b|уточн\w*|tbd\b)|(?=$))|"
    rf"(?P<prep>{_PREP}|на(?=\s+(?:сегодня|завтра|послезавтра|{_DAY})\b))\s+(?={_HINT})|"
    rf"(?P<relative>{'|'.join(_RELATIVE)}|{_WEEK}|{_WHICH}\s+(?:{_DAY})|"
    r"через\s+(?:день|неделю|(?:\d+|одну|один|два|две|три|пару|несколько)\s+(?:рабоч\w*\s+)?(?:день|дня|дней|недел\w*|месяц\w*|час\w*))|"
    r"in\s+(?:\d+|a|one|two|three|a\s+few)\s+(?:business\s+)?(?:days?|weeks?|months?|hours?)|"
    r"(?:к|до)\s+релиз[ау]|в\s+(?:тот\s+же\s+день|следующем\s+(?:месяце|спринте))|"
    r"на\s+(?:днях|выходных)|в\s+ближайшие\s+дни|в\s+течение\s+(?:\d+|дня|недели|месяца)|"
    r"как\s+можно\s+скорее|скоро|позже|потом|asap|soon|later|next\s+month|eod|eow|tonight|"
    r"at\s+\d\d?(?::\d\d)?\s*(?:am|pm)?)\b(?!-\d))", re.I)
_UNCERTAIN = re.compile(
    r"\b(?:не|или|либо|примерно|около|возможно|ориентировочно|предварительно|после|не\s+раньше|"
    r"если\s+получится|по\s+возможности|or|maybe|around|approximately|roughly|after|about)\s*$|"
    rf"\b(?:с|со|from)\s+(?:\d[\d.-]*(?:\s+(?:{_MONTH})(?:\s+\d{{4}})?)?|{_DAY})$", re.I)
_TIME = re.compile(
    r"(?:t|\s+(?:(?:в|к|до|at|by)\s+)?)"
    r"(?P<hour>\d{1,2})(?::(?P<minute>\d\d)(?P<seconds>:\d\d(?:\.\d{1,6})?)?|(?=\s*[ap]m))"
    r"\s*(?P<ampm>[ap]m)?\s*(?P<zone>z|[+-]\d\d:?\d\d)?$")
_VERSION = re.compile(r"(?:\d+\.\d+\.\d|\d\.\d{1,2}(?:\.\d{1,3})?)(?=[\s,;)]|[.!]?$)")
_PROBLEM = "Укажите один точный срок в конце поручения, например «до 2031-02-20 в 09:00»."


def _calendar_date(year: str | None, month: int, day: str, today: date) -> date:
    result = date(int(year) if year else today.year, month, int(day))
    if not year and result < today:
        raise ValueError
    return result


def _parse_day(value: str, today: date) -> date:
    if value in _RELATIVE:
        return today + timedelta(days=_RELATIVE[value])
    if re.fullmatch(r"\d{4}-\d\d-\d\d", value):
        return date.fromisoformat(value)
    numeric = re.fullmatch(r"(\d\d)\.(\d\d)(?:\.(\d{4}))?", value)
    if numeric:
        return _calendar_date(numeric[3], int(numeric[2]), numeric[1], today)
    named = re.fullmatch(rf"(\d{{1,2}})(?:-го|st|nd|rd|th)? ({_MONTH})\.?(?:,? (\d{{4}})(?: (?:г|года))?)?", value)
    if named:
        return _calendar_date(named[3], _MONTHS[named[2]], named[1], today)
    english = re.fullmatch(rf"({_MONTH})\.? (\d{{1,2}})(?:st|nd|rd|th)?(?:,? (\d{{4}}))?", value)
    if english:
        return _calendar_date(english[3], _MONTHS[english[1]], english[2], today)
    if value in {"через день", "через неделю"}:
        return today + timedelta(days=1 if value.endswith("день") else 7)
    if re.fullmatch(_OFFSET, value):
        _, count, unit = value.split()
        words = {"один": 1, "одну": 1, "одна": 1, "a": 1, "one": 1,
                 "два": 2, "две": 2, "two": 2, "три": 3, "three": 3}
        amount = int(count) if count.isdigit() else words[count]
        if amount < 1:
            raise ValueError
        return today + timedelta(days=amount * (7 if unit.startswith(("недел", "week")) else 1))
    weekday = re.fullmatch(rf"(?:({_WEEK}) (?:{_PREP} )?)?(?:({_WHICH}) )?({_DAY})(?: ({_WEEK}))?", value)
    if weekday:
        modifiers = [word for word in (weekday[1], weekday[2], weekday[4]) if word]
        if len(modifiers) > 1:
            raise ValueError
        delta = _DAYS[weekday[3]] - today.weekday()
        if not modifiers:
            delta %= 7
        elif "следующ" in modifiers[0] or "next" in modifiers[0]:
            delta += 7
        elif delta < 0:
            raise ValueError
        return today + timedelta(days=delta)
    raise ValueError


def _clock(match: re.Match) -> str:
    hour, minute = int(match["hour"]), int(match["minute"] or 0)
    if match["ampm"]:
        if not 1 <= hour <= 12:
            raise ValueError
        hour = hour % 12 + (12 if match["ampm"] == "pm" else 0)
    seconds = match["seconds"] or ""
    time(hour, minute, int(seconds[1:3] or 0))
    zone = (match["zone"] or "").upper()
    if zone and zone != "Z":
        time(int(zone[1:3]), int(zone[-2:]))
        zone = zone[:3] + ":" + zone[-2:]
    return f"T{hour:02d}:{minute:02d}{seconds}{zone}"


def extract_deadline(text: str, today: date) -> tuple[str, str | None, str | None]:
    """Leave the original text intact if absent or ambiguous. The caller resolves the local zone."""
    for match in _SIGNAL.finditer(text):
        body = text[:match.start()].rstrip(" ,;—")
        if match["prep"]:
            if _VERSION.match(text, match.end()):
                continue
            if re.search(r"\b(?:верси\w*|versions?)$", body, re.I) and re.match(r"\d+\.\d+", text[match.end():]):
                continue
        break
    else:
        return text, None, None
    offset = match.start("relative") if match["relative"] else match.end()
    value = " ".join(text[offset:].casefold().replace("ё", "е").split()).rstrip(".!;")
    if match["paren"]:
        if not value.endswith(")"):
            return text, None, _PROBLEM
        value = value[:-1].rstrip(" .")
    if match["label"]:
        value = re.sub(rf"^{_PREP} ", "", value)
    if not body or _UNCERTAIN.search(body):
        return text, None, _PROBLEM
    try:
        stamp = _TIME.search(value)
        clock = _clock(stamp) if stamp else ""
        day = _parse_day(value[:stamp.start()].rstrip(" ,") if stamp else value, today)
        return body, day.isoformat() + clock, None
    except (ValueError, OverflowError):
        return text, None, _PROBLEM
