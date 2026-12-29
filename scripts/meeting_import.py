#!/usr/bin/env python3
"""Preview and explicitly apply a local Trace meeting import."""
import argparse
from contextlib import contextmanager
from datetime import date, datetime, time, timezone
import hashlib
from itertools import permutations
import json
import os
from pathlib import Path
import re
import selectors
import stat
import subprocess
import sys
import time as clock
import unicodedata
import uuid
from zoneinfo import ZoneInfo, ZoneInfoNotFoundError

MAX_BODY = 16 * 1024
MAX_FRAME = 1 << 20
NAMESPACE = uuid.UUID("4c67d4c0-f26b-4e2d-8e1e-5bbca5554189")
UUID = re.compile(r"[0-9a-f]{8}(?:-[0-9a-f]{4}){3}-[0-9a-f]{12}", re.I)
WORD = r"[^\W\d_]+(?:[-’'][^\W\d_]+)*"
FULL_NAME = re.compile(rf"{WORD}(?: {WORD}){{1,3}}")
PEOPLE = {"attendees", "participants", "present", "участники", "присутствовали", "присутствующие"}
ACTIONS = {"action items", "actions", "tasks", "todo", "to do", "поручения", "задачи",
           "договорились", "действия", "следующие шаги", "next steps"}
DISCUSSION = {"discussion", "notes", "summary", "обсуждение", "заметки", "резюме", "итоги"}
SELF = {"я", "i", "me", "myself"}
PLACEHOLDERS = {"все", "команда", "all", "everyone", "team", "tbd", "unknown"}
BULLET = re.compile(r"^(?:[-*+•]|\d+[.)])\s+")
CHECKBOX = re.compile(r"^\[([ xX✓])\](?:\s+|$)")
FENCE = re.compile(r"^ {0,3}(`{3,}|~{3,})(.*)$")
ATX = re.compile(r"^ {0,3}#{1,6}\s+(.+?)(?:\s+#+)?\s*$")
PLAIN_HEADING = re.compile(rf"^(?:{WORD}\s?){{1,4}}:$")
ATTENDANCE_HINT = re.compile(r"^(?:на встрече (?:были|присутствовали)|встреча с|"
                             r"meeting with|present were|joined by)\b", re.I)
DEADLINE = re.compile(r"\s+(?:\(\s*)?(?:due:?|deadline:?|срок:?|до)\s+(\d{4}-\d\d-\d\d"
                      r"(?:T\d\d:\d\d(?::\d\d(?:\.\d{1,6})?)?(?:Z|[+-]\d\d:\d\d)?)?)\s*\)?$",
                      re.I)
DUE_MARKER = re.compile(r"\b(?:due|deadline|срок):|\b(?:due|deadline|срок|до)\s+\d{4}-", re.I)
MULTI_OWNER = re.compile(r"[,;&/]|\s+(?:и|and)\s+", re.I)
ARROW = re.compile(r"\s*(?:→|←|->|<-)\s*")
DASH = re.compile(r"\s+[–—-]\s+")
RPC_CODES = set("BAD_REQUEST UNSUPPORTED_VERSION UNKNOWN_METHOD DB_UNAVAILABLE NOT_FOUND VALIDATION "
                "CONFLICT BUSY INCOMPATIBLE_SCHEMA DB_UPGRADE_REQUIRED BAD_ARCHIVE IO CANCELLED INTERNAL".split())


class ImportError(Exception):
    """The message is safe for CLI diagnostics."""


class RPCError(ImportError):
    def __init__(self, method, code):
        self.code = code
        super().__init__(f"Ошибка ядра {method}: {code}.")


def stable_id(*parts):
    return str(uuid.uuid5(NAMESPACE, json.dumps(parts, ensure_ascii=False, separators=(",", ":"))))


def canonical(value):
    return " ".join(unicodedata.normalize("NFC", value).casefold().replace("ё", "е").split())


def plain_name(value):
    return value.strip().strip("*_`").strip().removeprefix("@").strip()


def registry_key(card):
    return canonical(card["name"])


def select_project(projects, reference):
    key = canonical(reference)
    matches = [p for p in projects if (
        key == p["id"] if UUID.fullmatch(key) else
        key in {canonical(p["title"]), canonical(p.get("jiraKey") or "")}
    )]
    if len(matches) != 1:
        choices = ", ".join(p["id"] for p in matches)
        raise ImportError(f"Проект неоднозначен. Выберите UUID: {choices}." if choices
                          else "Активный проект не найден.")
    return matches[0]


def deadline_value(value, zone):
    if len(value) == 10:
        if zone is None:
            raise ValueError("Для даты без времени укажите --time-zone.")
        return datetime.combine(date.fromisoformat(value), time.min, zone).isoformat()
    at = datetime.fromisoformat(value.replace("Z", "+00:00"))
    if at.tzinfo is None:
        if zone is None:
            raise ValueError("Для срока без смещения укажите --time-zone.")
        first = at.replace(tzinfo=zone, fold=0)
        second = at.replace(tzinfo=zone, fold=1)
        if first.utcoffset() != second.utcoffset():
            raise ValueError("Местное время неоднозначно. Укажите явное смещение UTC.")
        at = first
    at.astimezone(timezone.utc)  # Validate that the UTC year is representable.
    return at.isoformat()


def visible_text(line):
    """Strip inline code, link targets and URLs from matching only."""
    line = re.sub(r"`+[^\n]*?`+", " ", line)
    line = re.sub(r"!?\[([^]\n]+)\]\([^)]*\)", r"\1", line)
    return re.sub(r"https?://\S+", " ", line)


def section_name(header):
    label = canonical(header.strip().strip("*_").strip())
    if label in PEOPLE:
        return "people"
    if label in ACTIONS:
        return "actions"
    return None


def sections(source):
    """Yield source line number, section and text."""
    section = None
    fence = None
    listed_people = False
    for number, original in enumerate(source.split("\n"), 1):
        marker = FENCE.match(original)
        if fence:
            if marker and marker[1][0] == fence[0] and len(marker[1]) >= len(fence) and not marker[2].strip():
                fence = None
            continue
        if marker:
            fence = marker[1]
            continue
        if original.startswith(("    ", "\t")):
            continue
        line = original.strip()
        if not line:
            if section == "people" and listed_people:
                section = None
            continue
        heading = ATX.match(original)
        if heading:
            label, sep, tail = heading[1].partition(":")
            section = section_name(label)
            listed_people = False
            if section and sep and tail.strip():
                yield number, section, tail.strip()
                section = None
            continue
        bullet = BULLET.match(line)
        if bullet:
            line = line[bullet.end():].strip()
        check = CHECKBOX.match(line)
        if check:
            if check[1] == " ":
                yield number, "actions", line[check.end():]
            continue
        label, separator, tail = line.partition(":")
        identified = section_name(label)
        if identified and not bullet:
            if separator and tail.strip():
                yield number, identified, tail.strip()
                section = None
            else:
                section = identified
                listed_people = False
            continue
        if not bullet and canonical(label) in DISCUSSION and separator:
            section = None
            if tail.strip():
                yield number, section, tail.strip()
            continue
        if not bullet and PLAIN_HEADING.fullmatch(line):
            section = None
            continue
        listed_people |= section == "people"
        yield number, section, line


class Directory:
    def __init__(self, people, aliases, workspace):
        self.people = {}
        self.workspace = workspace
        self.index = {}
        for person in people:
            self.add_person(person)
        self.aliases = {}
        for alias, id_value in aliases:
            key = canonical(plain_name(alias))
            if (not key or key in SELF or UUID.fullmatch(key) or key in self.aliases or
                    id_value not in self.people or self.people[id_value].get("archivedAt")):
                raise ImportError("Псевдоним должен быть уникальным и указывать на активный UUID человека.")
            self.aliases[key] = id_value
    def add_person(self, person):
        self.people[person["id"]] = person
        key = registry_key(person)
        words = key.split()
        keys = {key, person["id"]}
        if FULL_NAME.fullmatch(key) and len(words) <= 3:
            keys.update(words)
            keys.update(" ".join(order) for order in permutations(words))
        for value in keys:
            self.index.setdefault(value, set()).add(person["id"])

    def lookup(self, name, *, attendance=False, create=False):
        key = canonical(plain_name(name))
        if key in SELF:
            return "self", []
        if key in self.aliases:
            return "matched", [self.aliases[key]]
        ids = sorted({key} & self.people.keys() if UUID.fullmatch(key) else self.index.get(key, set()))
        if len(ids) > 1:
            return "ambiguous", ids
        if ids and self.people[ids[0]].get("archivedAt"):
            return "archived", ids
        if ids:
            if create and self.can_create(key, name):
                person_id = stable_id("person", self.workspace, key)
                if person_id == ids[0] and self.people[person_id]["name"] == plain_name(name):
                    return "will_create", ids
            return "matched", ids
        if attendance and self.can_create(key, name):
            person_id = stable_id("person", self.workspace, key)
            if person_id in self.people:
                return "occupied", [person_id]
            return ("will_create" if create else "missing"), [person_id]
        return "missing", []

    @staticmethod
    def can_create(key, name):
        value = plain_name(name)
        return (len(value.encode("utf-8")) <= 512 and FULL_NAME.fullmatch(key) and
                not set(key.split()) & (SELF | PLACEHOLDERS | {"и", "and", "или", "or", "от", "из", "from"}) and
                all(word[0].isupper() for word in value.split()))

    def mentions(self, source):
        word_map = {**self.index, **{key: {id_value} for key, id_value in self.aliases.items()}}
        text = canonical(visible_text(source))
        spans = []
        words = list(re.finditer(r"[\w'’-]+", text))
        max_words = max((len(key.split()) for key in word_map), default=0)
        for index, word in enumerate(words):
            if spans and word.start() < spans[-1][1]:
                continue
            for last in reversed(words[index:index + max_words]):
                key = text[word.start():last.end()]
                if key in word_map:
                    spans.append((word.start(), last.end(), key, sorted(word_map[key])))
                    break
        return spans


def participants_list(content, directory):
    for segment in re.split(r"[;|]", content):
        whole = segment.strip()
        # A registered "Last, First" spelling can be resolved as an alias.
        if directory.lookup(whole)[0] in {"matched", "ambiguous", "archived"}:
            yield whole
        else:
            yield from re.split(r"\s+(?:and|и)\s+|,", whole, flags=re.I)


def owner_syntax(text, directory):
    arrow = list(ARROW.finditer(text))
    if len(arrow) > 1:
        return "", text
    separators = arrow or [*DASH.finditer(text), *re.finditer(r":\s+", text)]
    options = []
    for mark in separators:
        left, right = text[:mark.start()].strip(), text[mark.end():].strip()
        for owner, body in ((left, right), (right, left)):
            status, _ = directory.lookup(owner)
            if status != "missing":
                options.append((owner, body))
    if len(options) == 1:
        return options[0]
    if len(options) > 1:
        return "", text
    if separators:
        mark = min(separators, key=lambda item: item.start())
        left, right = text[:mark.start()].strip(), text[mark.end():].strip()
        if arrow and ("→" in mark[0] or "->" in mark[0]):
            return right, left
        if re.fullmatch(WORD, left) or FULL_NAME.fullmatch(left):
            return left, right
        if re.fullmatch(WORD, right) or FULL_NAME.fullmatch(right):
            return right, left
    return "", text


def planned_action(line, content, directory, zone, meeting_id, override):
    text = re.sub(r"^(?:TODO|ЗАДАЧА)\s*:\s*", "", content, flags=re.I)
    due = None
    problems = []
    deadline = DEADLINE.search(text)
    if deadline:
        try:
            due = deadline_value(deadline[1], zone)
        except (ValueError, OverflowError) as exc:
            problems.append(str(exc))
        text = text[:deadline.start()]
    elif DUE_MARKER.search(text):
        problems.append("Срок должен быть в формате ISO 8601.")
    owner, body = owner_syntax(text, directory)
    owner = plain_name(owner)
    body = body.strip()
    resolved, ids = directory.lookup(owner)
    if override:
        owner = override
        resolved, ids = directory.lookup(owner)
    elif not owner or (resolved == "missing" and MULTI_OWNER.search(owner)):
        resolved, ids = "unresolved", []
        suggestions = directory.mentions(text)
        if len(suggestions) == 1 and suggestions[0][0] == 0:
            _, _, owner, ids = suggestions[0]
            resolved = "inferred"
    if resolved not in {"matched", "self", "will_create"}:
        problems.append("Укажите одного ответственного по имени, псевдониму, UUID или явно «Я».")
    if not body or len(body.encode("utf-8")) > MAX_BODY:
        problems.append("Текст действия пуст или превышает 16 КиБ.")
    action = dict(line=line, source=content, owner=owner, status=resolved, candidates=ids, problems=problems,
                  id=stable_id("action", meeting_id, line), body=body)
    if ids and resolved in {"matched", "will_create"}:
        action["ownerId"] = ids[0]
    if due:
        action["dueAt"] = due
    return action


def build_plan(source, source_id, profile, health, project, people, aliases, private, create, zone,
               explicit_attendees=(), owner_overrides=None):
    workspace = health["workspace"]
    meeting_id = stable_id("meeting", workspace, source_id)
    existing_ids = {person["id"] for person in people}
    directory = Directory(people, aliases, workspace)
    attendees, mentions, raw_actions, issues, terms = [], [], [], [], []
    proposed = {}
    participant_ids = set()
    lines = list(sections(source))
    for line, section, content in lines:
        if section == "people":
            for term in participants_list(content, directory):
                name = plain_name(term)
                if name:
                    terms.append((line, content, name))
                    status, ids = directory.lookup(name, attendance=True, create=create)
                    if status != "will_create":
                        continue
                    key = canonical(name)
                    proposal = dict(id=ids[0], name=name)
                    if key in proposed and proposed[key] != proposal:
                        issues.append(dict(line=line, message="Используйте одно написание нового имени."))
                    proposed[key] = proposal
    for person in proposed.values():
        if person["id"] not in directory.people:
            directory.add_person(person)
    terms.extend((None, "", value) for value in explicit_attendees)
    for line, content, name in terms:
        status, ids = directory.lookup(name, attendance=True, create=create)
        attendees.append(dict(line=line, source=content, name=name, status=status, candidates=ids))
        if status in {"matched", "will_create"}:
            participant_ids.add(ids[0])
        elif status != "self":
            issues.append(dict(line=line, message="Уточните участника или подтвердите пакетное создание."))
    for line, section, content in lines:
        if section == "people":
            continue
        if section == "actions" or re.match(r"^(?:TODO|ЗАДАЧА)\s*:", content, re.I):
            raw_actions.append((line, content))
        for _, _, key, ids in directory.mentions(content):
            mentions.append(dict(line=line, name=key, candidates=ids,
                                 attendanceHint=bool(ATTENDANCE_HINT.match(content))))
    owner_overrides = owner_overrides or {}
    for line in owner_overrides.keys() - {number for number, _ in raw_actions}:
        issues.append(dict(line=line, message="Замена владельца указывает на строку без поручения."))
    actions = [planned_action(line, content, directory, zone, meeting_id, owner_overrides.get(line))
               for line, content in raw_actions]
    for action in actions:
        issues.extend(dict(line=action["line"], message=message) for message in action["problems"])
    if not participant_ids:
        issues.append(dict(line=None, message="Укажите хотя бы одного участника из справочника."))
    meeting = dict(id=meeting_id, body=source.strip(), projectId=project["id"], private=private,
                   participants=sorted(participant_ids))
    action_rpc = [{key: action[key] for key in ("id", "body", "ownerId", "dueAt") if key in action}
                  for action in actions]
    if len(encode(dict(v=1, id="meeting.createWithActions", method="meeting.createWithActions",
                       params=dict(meeting=meeting, actions=action_rpc)))) > MAX_FRAME:
        issues.append(dict(line=None, message="План превышает предел сообщения ядра."))
    creates = sorted(proposed.values(), key=lambda person: person["id"])
    basis = dict(version=1, workspace=workspace, database=health.get("database"), schema=health["schema"],
                 profile=profile, sourceId=source_id, source=source, project=project,
                 meeting=meeting, actions=action_rpc, creates=creates,
                 existingPeople=[directory.people[key] for key in sorted(
                     participant_ids | {a["ownerId"] for a in action_rpc if "ownerId" in a}
                 ) if key not in {p["id"] for p in creates}])
    fingerprint = hashlib.sha256(encode(basis)).hexdigest() if not issues else None
    candidates = set(participant_ids)
    for item in attendees + mentions + actions:
        candidates.update(item["candidates"])
    return dict(version=1, status="blocked" if issues else "preview", fingerprint=fingerprint,
                profile=profile, workspace=workspace, project=project, sourceId=source_id,
                meeting=meeting, attendees=attendees, mentions=mentions, actions=actions, issues=issues,
                createPeople=creates, pendingPeople=[p for p in creates if p["id"] not in existing_ids],
                people=[directory.people[key] for key in sorted(candidates)
                                             if key in directory.people])


def encode(value):
    return json.dumps(value, ensure_ascii=False, sort_keys=True, separators=(",", ":")).encode("utf-8")


class Helper:
    def __init__(self, process):
        self.process = process
        self.buffer = bytearray()

    def request(self, method, **params):
        raw = encode(dict(v=1, id=method, method=method, params=params))
        if len(raw) > MAX_FRAME:
            raise ImportError("Запрос превышает предел сообщения ядра.")
        pending = memoryview(raw + b"\n")
        deadline = clock.monotonic() + 5
        with selectors.DefaultSelector() as selector:
            selector.register(self.process.stdin, selectors.EVENT_WRITE)
            while pending:
                if not selector.select(max(0, deadline - clock.monotonic())):
                    raise ImportError(f"Истекло время отправки запроса {method}.")
                try:
                    pending = pending[os.write(self.process.stdin.fileno(), pending):]
                except BlockingIOError:
                    continue
            selector.unregister(self.process.stdin)
            selector.register(self.process.stdout, selectors.EVENT_READ)
            while b"\n" not in self.buffer:
                if not selector.select(max(0, deadline - clock.monotonic())):
                    raise ImportError(f"Истекло время ответа ядра на {method}.")
                chunk = os.read(self.process.stdout.fileno(), 65536)
                if not chunk:
                    raise ImportError(f"Ядро прекратило работу при вызове {method}.")
                self.buffer.extend(chunk)
                if len(self.buffer) > MAX_FRAME + 1:
                    raise ImportError("Ответ ядра превышает предел сообщения.")
        line, _, rest = self.buffer.partition(b"\n")
        self.buffer = bytearray(rest)
        try:
            result = json.loads(line)
            if result["v"] != 1 or result["id"] != method or not isinstance(result["ok"], bool):
                raise ValueError
            if result["ok"]:
                return result["result"]
            code = result["error"]["code"]
            raise RPCError(method, code if isinstance(code, str) and code in RPC_CODES else "INTERNAL")
        except (KeyError, TypeError, ValueError):
            raise ImportError("Получен некорректный ответ ядра.") from None

    def pages(self, method, **params):
        cursor = None
        visited = set()
        while True:
            page = self.request(method, limit=100, cursor=cursor, **params)
            yield from page["items"]
            cursor = page.get("nextCursor")
            if cursor is None:
                return
            if cursor in visited:
                raise ImportError("Ядро повторило курсор справочника.")
            visited.add(cursor)


@contextmanager
def helper(binary, env=None):
    with subprocess.Popen([binary], stdin=subprocess.PIPE, stdout=subprocess.PIPE,
                          stderr=subprocess.DEVNULL, bufsize=0, env=env) as process:
        os.set_blocking(process.stdin.fileno(), False)
        try:
            yield Helper(process)
        finally:
            process.stdin.close()
            try:
                process.wait(timeout=2)
            except subprocess.TimeoutExpired:
                process.kill()
                process.wait()


def bundled_helper(profile):
    # Resolve relative to the tool, never relative to the invoking shell.
    root = Path(__file__).resolve().parents[1]
    if profile == "dev":
        apps = [root / "build/debug/Trace Dev.app"]
    else:
        apps = [root / "Trace.app", root / "build/release/Trace.app"]
    for app in apps:
        path = app / "Contents/Helpers/trace-core"
        if path.is_file() and os.access(path, os.X_OK):
            return path
    raise ImportError(f"Исполняемый helper профиля {profile} не найден рядом со скриптом.")


def checked_health(client, profile):
    hello = client.request("hello")
    if hello.get("profile") != profile or hello.get("protocol") != 1:
        raise ImportError("Профиль или версия протокола helper не совпадает с выбранными.")
    state = client.request("health")
    if state.get("profile") != profile or not state.get("connected"):
        raise ImportError("Выбранное локальное хранилище недоступно.")
    workspace = state.get("workspace")
    if (not isinstance(workspace, str) or not UUID.fullmatch(workspace) or
            state.get("schema") != 3):
        raise ImportError("Ядро вернуло несовместимую схему или неверное пространство.")
    return state


def import_conflict(client, plan, *, allow_replay=False):
    meeting = plan["meeting"]
    ids = [meeting["id"], *(action["id"] for action in plan["actions"])]
    conflict = client.request("meeting.importConflict", ids=ids, private=meeting["private"],
                              allowReplay=allow_replay)
    if type(conflict) is not bool:
        raise ImportError("Ядро вернуло неверный результат проверки ключей.")
    return conflict


def check_preview(client, plan, *, allow_replay=False):
    if import_conflict(client, plan, allow_replay=allow_replay):
        plan["status"] = "blocked"
        plan["fingerprint"] = None
        plan["issues"].append(dict(line=None, message="Ключ встречи или поручения уже занят."))


def apply_plan(client, plan):
    pending = plan["pendingPeople"]
    meeting = plan["meeting"]
    actions = [{key: action[key] for key in ("id", "body", "ownerId", "dueAt") if key in action}
               for action in plan["actions"]]
    if pending and import_conflict(client, plan):
        raise ImportError("Запись с ключом этого импорта уже существует. Новые люди не созданы.")
    try:
        for person in pending:
            try:
                client.request("people.create", **person)
            except RPCError as exc:
                if exc.code != "CONFLICT":
                    raise
                # A concurrent repeat can have created the same deterministic card.
                existing = client.request("people.get", id=person["id"])
                if existing["name"] != person["name"] or existing.get("archivedAt"):
                    raise ImportError("UUID новой карточки уже занят.")
        return client.request("meeting.createWithActions", meeting=meeting, actions=actions)
    except (ImportError, OSError) as exc:
        if pending:
            message = str(exc) if isinstance(exc, ImportError) else "Связь с ядром прервалась."
            raise ImportError(f"{message} Карточки из подтверждённого списка могли сохраниться. "
                              "Проверьте новый предпросмотр перед повтором.") from None
        raise


def parser(profiles=("dev", "prod")):
    cli = argparse.ArgumentParser(description=__doc__)
    cli.add_argument("--profile", choices=profiles, required=True)
    cli.add_argument("--project", required=True, help="название, Jira-ключ или UUID проекта")
    cli.add_argument("--source-id", required=True, help="стабильный ключ встречи в этом пространстве")
    cli.add_argument("--input", required=True, help="путь к UTF-8 или - для stdin")
    visibility = cli.add_mutually_exclusive_group(required=True)
    visibility.add_argument("--shared", action="store_true", help="общая встреча")
    visibility.add_argument("--private", action="store_true", help="личная встреча и действия")
    cli.add_argument("--alias", action="append", default=[], metavar="ИМЯ=UUID",
                     help="явное разрешение неоднозначности, можно повторять")
    cli.add_argument("--attendee", action="append", default=[], metavar="UUID",
                     help="явно подтвердить участие человека, можно повторять")
    cli.add_argument("--owner", action="append", default=[], metavar="СТРОКА=UUID|Я",
                     help="явно назначить исполнителя поручения на указанной строке")
    cli.add_argument("--create-missing", action="store_true", help="разрешить пакетное создание участников")
    cli.add_argument("--time-zone", metavar="IANA", help="зона для даты или времени без смещения")
    cli.add_argument("--json", action="store_true", help="выдать результат как JSON")
    cli.add_argument("--apply", metavar="ОТПЕЧАТОК", help="сохранить план с совпадающим отпечатком")
    return cli


def options(args):
    if args.private and args.create_missing:
        raise ImportError("Создание людей разрешено только при общей видимости.")
    if (not args.source_id.strip() or args.source_id != args.source_id.strip() or
            len(args.source_id.encode("utf-8")) > 512 or not args.project.strip()):
        raise ImportError("Укажите проект и непустой ключ источника до 512 байт без внешних пробелов.")
    if args.apply is not None and not re.fullmatch(r"[0-9a-f]{64}", args.apply):
        raise ImportError("Подтверждение должно содержать отпечаток предпросмотра.")
    aliases = []
    for value in args.alias:
        name, _, target = value.rpartition("=")
        if not name.strip() or not UUID.fullmatch(target):
            raise ImportError("Передайте псевдоним в формате ИМЯ=UUID.")
        aliases.append((name, target.lower()))
    if any(not UUID.fullmatch(value) for value in args.attendee):
        raise ImportError("Передайте UUID человека через --attendee.")
    overrides = {}
    for value in args.owner:
        line, _, target = value.partition("=")
        if not re.fullmatch(r"[1-9][0-9]{0,4}", line) or (
                not UUID.fullmatch(target) and canonical(target) not in SELF):
            raise ImportError("Передайте исполнителя в формате СТРОКА=UUID или СТРОКА=Я.")
        if int(line) in overrides:
            raise ImportError("Укажите исполнителя строки один раз.")
        overrides[int(line)] = target.lower()
    try:
        zone = ZoneInfo(args.time_zone) if args.time_zone else None
    except (ZoneInfoNotFoundError, ValueError):
        raise ImportError("Не найдена указанная зона IANA.") from None
    return aliases, zone, overrides


def read_source(path, *, stream=None):
    try:
        if stream is not None:
            data = stream.read(MAX_BODY + 4)
        elif path == "-":
            data = sys.stdin.buffer.read(MAX_BODY + 4)
        else:
            fd = os.open(path, os.O_RDONLY | os.O_NOFOLLOW | os.O_NONBLOCK)
            with os.fdopen(fd, "rb") as stream:
                if not stat.S_ISREG(os.fstat(stream.fileno()).st_mode):
                    raise ImportError("Для импорта нужен обычный файл.")
                data = stream.read(MAX_BODY + 4)
        source = data.decode("utf-8-sig").replace("\r\n", "\n").replace("\r", "\n")
    except (UnicodeError, OSError):
        raise ImportError("Не удалось прочитать UTF-8 из выбранного источника.") from None
    if len(data) > MAX_BODY + 3 or len(source.encode("utf-8")) > MAX_BODY or not source.strip() or "\0" in source:
        raise ImportError("Требуется непустой текст UTF-8 без NUL размером до 16 КиБ.")
    return source


def render(plan):
    names = {person["id"]: safe_text(person["name"]) for person in plan["people"]}

    def describe(ids):
        return ", ".join(f"{names[id_value]} ({id_value})" if id_value in names else id_value for id_value in ids)

    print(f"{plan['profile']} / {plan['workspace']}")
    print(f"Проект {safe_text(plan['project']['title'])} ({plan['project']['id']})")
    print(f"Встреча {plan['meeting']['id']}, " + ("личная" if plan["meeting"]["private"] else "общая"))
    for attendee in plan["attendees"]:
        origin = f"Строка {attendee['line']}" if attendee["line"] else "Выбор --attendee"
        print(f"{origin}, участник {safe_text(attendee['name'])}: "
              f"{attendee['status']} {describe(attendee['candidates'])}")
    for mention in plan["mentions"]:
        print(f"Строка {mention['line']}, упоминание {safe_text(mention['name'])}: "
              + describe(mention["candidates"]))
    for action in plan["actions"]:
        owner = (describe([action["ownerId"]]) if "ownerId" in action else
                 "Я" if action["status"] == "self" else "требуется уточнение")
        print(f"Строка {action['line']}, поручение {safe_text(action['body'])} → {owner} "
              f"{action.get('dueAt', '')}")
        if action["candidates"] and "ownerId" not in action:
            print("  Кандидаты: " + describe(action["candidates"]))
    if plan["pendingPeople"]:
        print("Пакет новых общих карточек people.create (отдельно от транзакции встречи):")
        for person in plan["pendingPeople"]:
            print(f"  {safe_text(person['name'])} ({person['id']})")
    for issue in plan["issues"]:
        line = issue["line"]
        print((f"Строка {line}: " if line else "") + issue["message"])
    if plan["status"] == "applied":
        print("Встреча и поручения сохранены.")
    elif plan["fingerprint"]:
        print(f"Для записи повторите команду с --apply {plan['fingerprint']}")


def safe_text(value):
    return "".join(char if char.isprintable() else repr(char)[1:-1] for char in value)


def main(argv=None, *, test_binary=None, test_env=None):
    args = parser(("test",) if test_binary else ("dev", "prod")).parse_args(argv)
    try:
        aliases, zone, overrides = options(args)
        source = read_source(args.input)
        binary = test_binary or bundled_helper(args.profile)
        with helper(binary, test_env) as client:
            health = checked_health(client, args.profile)
            project = select_project(client.pages("projects.list"), args.project)
            people = list(client.pages("people.list", includeArchived=True))
            plan = build_plan(source, args.source_id, args.profile, health, project, people, aliases,
                              args.private, args.create_missing, zone, [value.lower() for value in args.attendee],
                              overrides)
            check_preview(client, plan, allow_replay=True)
            if args.apply is not None:
                if args.apply != plan["fingerprint"]:
                    raise ImportError("Отпечаток не совпал или план требует уточнений. Повторите предпросмотр.")
                plan["result"] = apply_plan(client, plan)
                plan["status"] = "applied"
        if args.json:
            print(json.dumps(plan, ensure_ascii=False))
        else:
            render(plan)
        return 2 if plan["status"] == "blocked" else 0
    except ImportError as exc:
        if args.json:
            print(json.dumps(dict(version=1, status="error", message=str(exc)), ensure_ascii=False))
        else:
            print(str(exc), file=sys.stderr)
    except (OSError, KeyError, TypeError, ValueError, AttributeError):
        message = "Не удалось обменяться данными с локальным ядром. Проверьте его доступность."
        if args.json:
            print(json.dumps(dict(version=1, status="error", message=message), ensure_ascii=False))
        else:
            print(message, file=sys.stderr)
    return 2


if __name__ == "__main__":
    sys.exit(main())
