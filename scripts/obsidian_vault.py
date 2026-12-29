"""Convert local Obsidian files to a Trace import plan without database access."""

import hashlib
import json
import os
import posixpath
import re
import stat
import unicodedata
import uuid
from collections import Counter, defaultdict
from contextlib import contextmanager
from dataclasses import dataclass
from datetime import datetime, timezone as utc_timezone
from pathlib import Path
from urllib.parse import unquote, urlsplit
from zoneinfo import ZoneInfo, ZoneInfoNotFoundError


BODY_LIMIT = 16 * 1024
FILE_LIMIT = 10 * 1024 * 1024
NAMESPACE = uuid.UUID("cc9376ec-62b1-41fd-8199-3e8ab74f602d")
SKIP = {"templates", "_templates", "шаблоны", "_шаблоны", "scripts", "_scripts",
        "plugins", "node_modules", "secrets", "_secrets"}
MEDIA = {
    ".pdf": ("application/pdf", (b"%PDF-",)),
    ".png": ("image/png", (b"\x89PNG\r\n\x1a\n",)),
    ".jpg": ("image/jpeg", (b"\xff\xd8\xff",)),
    ".jpeg": ("image/jpeg", (b"\xff\xd8\xff",)),
    ".gif": ("image/gif", (b"GIF87a", b"GIF89a")),
    ".webp": ("image/webp", (b"RIFF",)),
}
WIKI = re.compile(r"!?\[\[([^\]\r\n]+)\]\]")
MARKDOWN = re.compile(r"!?\[[^\]\r\n]*\]\(\s*(?:<([^>\r\n]+)>|((?:[^\s()]+|\([^()\r\n]*\))+))[^\r\n]*?\)")
CHECKBOX = re.compile(r"^ {0,3}[-*+]\s+\[([ xX])\]\s+(\S.*?)\s*$")
FENCE = re.compile(r"^ {0,3}(`{3,}|~{3,})(.*)$")
HEADING = re.compile(r"^ {0,3}(#{1,6})\s+(.*?)\s*#*\s*$")
MEETING_DAY = re.compile(r"^(\d{4}-\d{2}-\d{2})(?:[ _–—-]|$)")
TASK_HEADING = {"action items", "договорились", "задачи", "действия"}
PERSON_DIR = {"люди", "01 люди", "people"}
PROJECT_DIR = {"проекты", "02 проекты", "projects"}
MEETING_DIR = {"встречи", "meetings"}
FIELDS = {
    "person": ("человек", "people", "person", "участники", "participants", "link"),
    "project": ("проект", "project", "связано"),
    "owner": ("owner", "ответственный"),
    "meeting": ("встреча", "meeting", "parent"),
    "created": ("created_at", "created", "дата", "date"),
    "updated": ("updated_at", "updated"),
    "due": ("due_at", "due", "срок"),
    "follow_up": ("follow_up_at", "follow_up"),
    "done": ("done_at", "done_date"),
}
KINDS = {"inbox", "meeting", "action", "waiting", "decision", "feedback", "risk", "goal"}


class VaultError(ValueError):
    """Validation error with a message safe to print in a summary."""


def nfc(value):
    return unicodedata.normalize("NFC", value)


def folded(value):
    return nfc(value).casefold()


def excludes(name):
    key = folded(name)
    return (key.startswith(".") or key in SKIP or key.startswith("secret") or
            key in {"credentials", "credentials.md", "passwords", "passwords.md"})


def root_path(root):
    root = Path(os.path.abspath(os.fspath(root)))
    if root.is_symlink() or not root.is_dir():
        raise VaultError("invalid source directory")
    return root


def inventory(root, report):
    files = {}
    vaults = {""}
    for directory, directories, filenames in os.walk(root, followlinks=False):
        relative = Path(directory).relative_to(root).as_posix()
        relative = "" if relative == "." else relative
        if ".obsidian" in directories and not (Path(directory) / ".obsidian").is_symlink():
            vaults.add(nfc(relative))
        for name in sorted(directories):
            if excludes(name) or (Path(directory) / name).is_symlink():
                directories.remove(name)
                report["ignored_directories"] += 1
        for name in sorted(filenames):
            path = Path(directory) / name
            if excludes(name) or path.is_symlink() or not path.is_file():
                report["ignored_files"] += 1
                continue
            suffix = path.suffix.lower()
            if suffix == ".md":
                report["markdown_files"] += 1
            elif suffix in MEDIA or suffix in {".canvas", ".base"}:
                report["attachment_candidates"] += 1
            else:
                report["unsupported_files"] += 1
                continue
            key = nfc(path.relative_to(root).as_posix())
            if key in files:
                raise VaultError("source contains colliding Unicode paths")
            files[key] = path.relative_to(root)
    return files, sorted(vaults, key=lambda path: (-len(path), path))


@contextmanager
def regular_file(root, relative):
    """Open through directory descriptors, refusing symlinks even after scanning."""
    descriptor = os.open(root, os.O_RDONLY | os.O_DIRECTORY | os.O_NOFOLLOW)
    try:
        for folder in relative.parts[:-1]:
            child = os.open(folder, os.O_RDONLY | os.O_DIRECTORY | os.O_NOFOLLOW,
                            dir_fd=descriptor)
            os.close(descriptor)
            descriptor = child
        file_descriptor = os.open(relative.name, os.O_RDONLY | os.O_NOFOLLOW | os.O_NONBLOCK,
                                  dir_fd=descriptor)
        with os.fdopen(file_descriptor, "rb") as stream:
            if not stat.S_ISREG(os.fstat(stream.fileno()).st_mode):
                raise OSError("source is not a regular file")
            yield stream
    finally:
        os.close(descriptor)


def scan(root):
    """Return aggregate source inventory with no names, paths, or content."""
    summary = Counter()
    inventory(root_path(root), summary)
    return dict(sorted(summary.items()))


def scalar(value):
    value = value.strip()
    if len(value) >= 2 and value[0] == value[-1] and value[0] in {"'", '"'}:
        return value[1:-1].replace("''", "'") if value[0] == "'" else value[1:-1]
    return value


def values(value):
    value = scalar(value)
    # Inline YAML sequences can contain quoted links or commas inside wikilinks.
    if value.startswith("[") and value.endswith("]") and not value.startswith("[["):
        parts = re.findall(r"""\[\[[^\]]+\]\]|"[^"]*"|'[^']*'|[^,]+""", value[1:-1])
        return [scalar(part) for part in parts if scalar(part)]
    return [value] if value else []


def front_matter(text):
    """Read flat metadata and lists. Keep original YAML in private note bodies."""
    lines = text.splitlines(keepends=True)
    if not lines or lines[0].rstrip() != "---":
        return {}, text
    fields = defaultdict(list)
    field = None
    for index, line in enumerate(lines[1:], 1):
        if line.rstrip() in {"---", "..."}:
            return fields, "".join(lines[index + 1:])
        item = re.match(r"^\s*-\s+(.*)$", line)
        if item and field:
            fields[field].extend(values(item[1]))
            continue
        pair = re.match(r"^([^\s:#][^:]*):(?:\s+|$)(.*)$", line)
        if pair:
            field = folded(scalar(pair[1].strip()))
            fields[field].extend(values(pair[2]))
        elif line.strip():
            field = None
    return {}, text


def prose_lines(text):
    marker = ""
    for line in text.splitlines():
        fence = FENCE.fullmatch(line)
        if marker:
            if fence and fence[1][0] == marker[0] and len(fence[1]) >= len(marker) and not fence[2].strip():
                marker = ""
            continue
        if fence:
            marker = fence[1]
            continue
        if not line.startswith(("    ", "\t")):
            yield line


def field_values(fields, keys):
    return [value for key in keys for value in fields.get(key, [])]


def first_value(fields, keys):
    return next(iter(field_values(fields, keys)), "")


def stable_id(source_id, kind, key):
    return str(uuid.uuid5(NAMESPACE, "\x1f".join((source_id, kind, key))))


@dataclass
class Page:
    path: str
    title: str
    identity: str
    raw: str
    prose: str
    fields: dict
    kind: str
    catalog: str
    vault: str
    private: bool

    @property
    def directory(self):
        return posixpath.dirname(self.path)


def page_kind(path, fields):
    parents = {folded(part) for part in Path(path).parts[:-1]}
    explicit = folded(first_value(fields, ("kind", "type", "тип")))
    if explicit in {"человек", "person"}:
        return "inbox", "people"
    if explicit in {"проект", "project"}:
        return "inbox", "projects"
    if explicit in KINDS:
        return explicit, ""
    if explicit in {"встреча", "встречи"} or parents & MEETING_DIR:
        return "meeting", ""
    if (parents & PERSON_DIR and MEETING_DAY.match(Path(path).stem) and
            re.search(r"(?<!\d)1[-–:‑]1(?!\d)", Path(path).stem)):
        return "meeting", ""
    folder = folded(Path(path).parent.name)
    stem = folded(Path(path).stem)
    if folder in PERSON_DIR - {"01 люди"} or (parents & PERSON_DIR and folder == stem):
        return "inbox", "people"
    if folder in PROJECT_DIR - {"02 проекты"} or (parents & PROJECT_DIR and folder == stem):
        return "inbox", "projects"
    return "inbox", ""


def canonical_path(path):
    return nfc(posixpath.normpath(path.replace("\\", "/")))


def selections(paths):
    result = set()
    for path in paths:
        key = canonical_path(path)
        if key in {"", ".", ".."} or key.startswith(("/", "../")) or "\x00" in key:
            raise VaultError("invalid source-relative selection")
        result.add(key)
    return result


def selected(path, rules):
    return any(path == rule or path.startswith(rule + "/") for rule in rules)


def as_time(value, zone, report):
    if not value:
        return None
    if not re.fullmatch(r"\d{4}-\d{2}-\d{2}(?:[Tt ]\d{2}:\d{2}(?::\d{2}(?:\.\d{1,6})?)?(?:[Zz]|[+-]\d{2}:\d{2})?)?", value):
        report["invalid_date"] += 1
        return None
    try:
        parsed = datetime.fromisoformat(value[:-1] + "+00:00" if value.endswith(("Z", "z")) else value)
        if parsed.tzinfo is None:
            if len(value) == 10:
                parsed = parsed.replace(tzinfo=zone or utc_timezone.utc)
            elif zone is None or parsed.replace(tzinfo=zone, fold=0).utcoffset() != parsed.replace(tzinfo=zone, fold=1).utcoffset():
                report["ambiguous_local_time"] += 1
                return None
            else:
                parsed = parsed.replace(tzinfo=zone)
        return parsed.astimezone(utc_timezone.utc).isoformat()
    except (ValueError, OverflowError):
        report["invalid_date"] += 1
        return None


def split_body(body):
    """Keep every character, splitting at line breaks when practical."""
    encoded = body.encode("utf-8")
    offset = 0
    while offset < len(encoded):
        end = min(offset + BODY_LIMIT - 3, len(encoded))
        if end < len(encoded):
            while encoded[end] & 0xC0 == 0x80:
                end -= 1
            newline = encoded.rfind(b"\n", offset, end)
            if newline > (offset + end) // 2:
                end = newline + 1
        yield encoded[offset:end].decode("utf-8")
        offset = end


class Links:
    def __init__(self, files):
        self.files = files
        self.names = defaultdict(list)
        for path in sorted(files):
            self.names[folded(posixpath.basename(path))].append(path)

    def lookup(self, page, target, *, wiki=True, stems=True):
        target = scalar(target).strip()
        if not target:
            return page.path, ""
        try:
            target = unquote(target)
            parsed = urlsplit(target)
        except ValueError:
            return None, "unsafe_link"
        if parsed.scheme or parsed.netloc:
            return None, "external_link"
        if target.startswith(("/", "\\")) or "\\" in target or "\x00" in target:
            return None, "unsafe_link"
        variants = [target]
        if stems and not target.lower().endswith(".md"):
            variants = [target + ".md", target]
        roots = (page.directory, page.vault, "") if wiki and not target.startswith(("./", "../")) else (page.directory,)
        for prefix in roots:
            for variant in variants:
                key = canonical_path(posixpath.join(prefix, variant))
                if key == ".." or key.startswith("../"):
                    return None, "unsafe_link"
                if key in self.files and (not page.vault or key.startswith(page.vault + "/")
                                          or (wiki and not prefix and "/" in variant)):
                    return key, ""
        if wiki and "/" not in target:
            choices = [key for variant in variants for key in self.names[folded(variant)]
                       if not page.vault or key.startswith(page.vault + "/")]
            if len(choices) == 1:
                return choices[0], ""
            if choices:
                return None, "ambiguous_link"
        return None, "unresolved_link"


def raw_links(text):
    for line in prose_lines(text):
        # Exclude inline code from analysis. Keep all code in imported Markdown.
        line = re.sub(r"(`+).*?\1", "", line)
        for match in WIKI.finditer(line):
            yield match[1].split("|", 1)[0].split("#", 1)[0], True
        for match in MARKDOWN.finditer(line):
            target = match[1] or match[2]
            yield target.split("#", 1)[0].split("?", 1)[0], False


def references(value):
    matches = [match[1].split("|", 1)[0].split("#", 1)[0] for match in WIKI.finditer(value)]
    return matches or [value]


def explicit_maps(mapping):
    result = {}
    for path, identity in (mapping or {}).items():
        key, = selections((path,))
        try:
            result[key] = str(uuid.UUID(identity))
        except (ValueError, TypeError, AttributeError) as error:
            raise VaultError("invalid catalog UUID") from error
    return result


def include_public(page, rules, report):
    if not selected(page.path, rules):
        return False
    # If metadata may be present but was not stripped, keep the entire page private.
    if page.prose == page.raw and re.match(r"^---(?:\s|$)", page.raw.lstrip()):
        report["shared_pages_kept_private"] += 1
        return False
    # Metadata is private. Avoid exposing links, embeds, code, or HTML accidentally.
    prose = re.sub(r"^ {0,3}[-*+]\s+\[[ xX]\]\s+", "", page.prose, flags=re.M)
    if (page.catalog or page.kind in {"feedback", "goal", "waiting"} or
            re.search(r"\[|<|`|~{3,}|(?:https?|file|obsidian):|(?:^|\s)/(?:[^\s/]+/)+", prose, re.I)):
        report["shared_pages_kept_private"] += 1
        return False
    return True


def page_body(page):
    text = page.raw if page.private else page.prose
    first = next((line for line in page.prose.splitlines() if line.strip()), "")
    heading = HEADING.fullmatch(first)
    if heading and len(heading[1]) == 1:
        return text
    return f"# {page.title}\n\n{text}" if text else f"# {page.title}"


def add_entry(plan, identity, body, fields, source_id):
    if len(body.encode("utf-8")) > BODY_LIMIT:
        plan["report"]["split_pages"] += 1
    parts = (body,) if len(body.encode("utf-8")) <= BODY_LIMIT else split_body(body)
    for index, part in enumerate(parts):
        if index == 0:
            plan["entries"].append(dict(fields, id=identity, body=part))
        else:
            part_id = stable_id(source_id, "part", f"{identity}:{index}")
            if not part.strip():
                part = "\u200b" + part
            plan["entries"].append(dict(fields, id=part_id, body=part, kind="inbox",
                                        owner_id=None, parent_id=identity, due_at=None,
                                        follow_up_at=None, done_at=None))


def task_rows(page, source_id, fields, zone, report, action_sections_only):
    level = 0
    seen = {}
    result = []
    for line in prose_lines(page.prose):
        heading = HEADING.fullmatch(line)
        if heading:
            title = folded(heading[2].strip(" ✅"))
            if title in TASK_HEADING:
                level = len(heading[1])
            elif len(heading[1]) <= level:
                level = 0
        item = CHECKBOX.fullmatch(line)
        if not item:
            continue
        report["checkboxes"] += 1
        if not level and (page.kind == "meeting" or (action_sections_only and page.kind != "action")):
            report["filtered_checkboxes"] += 1
            continue
        status, body = item.groups()
        action_text = re.sub(r"(?:^|\s)(?:#[^\s]+|\^[\w-]+)(?=\s|$)", "", body)
        action_text = re.sub(r"[📅✅]\s*\d{4}-\d{2}-\d{2}", "", action_text)
        if not action_text.strip():
            report["empty_checkboxes"] += 1
            continue
        done = re.search(r"✅\s*(\d{4}-\d{2}-\d{2})(?!\d)", body)
        due = re.search(r"📅\s*(\d{4}-\d{2}-\d{2})(?!\d)", body)
        done_at = as_time(done[1], zone, report) if done else None
        if status.lower() == "x" and not done_at:
            report["checked_without_completion_date"] += 1
            continue
        block = re.search(r"\s+\^([\w-]+)$", body)
        token = block[1] if block else nfc(body)
        if token in seen:
            if seen[token] != (status, body):
                raise VaultError("source contains a conflicting task identifier")
            report["duplicate_tasks"] += 1
            continue
        seen[token] = (status, body)
        identity = stable_id(source_id, "task", f"{page.identity}\x1f{token}")
        task = dict(fields, kind="action", body=body, parent_id=page.identity,
                    done_at=done_at, follow_up_at=None,
                    due_at=as_time(due[1], zone, report) if due else None)
        add_entry({"entries": result, "report": report}, identity, body, task, source_id)
    return result


def catalog_bindings(plan, pages, source_id, create_catalogs, maps, report):
    bindings = {"people": {}, "projects": {}}
    for table, mapping in maps.items():
        if any(path not in pages for path in mapping):
            raise VaultError("catalog mapping refers to an unavailable page")
        bindings[table].update(mapping)
    for page in pages.values():
        table = page.catalog
        if not table or page.path in bindings[table]:
            continue
        if create_catalogs:
            identity = stable_id(source_id, table, page.path)
            bindings[table][page.path] = identity
            if table == "people":
                plan[table].append(dict(id=identity, name=page.title, role="", archived_at=None, team=""))
            else:
                plan[table].append(dict(id=identity, title=page.title, lead_id=None,
                                        jira_key=None, state="active", target_date=None,
                                        archived_at=None))
        else:
            report["catalog_cards_private_only"] += 1
    return bindings


def linked_catalogs(page, links, pages, bindings, table, field_names, report):
    result = set()
    catalog_paths = bindings[table]
    values_to_link = field_values(page.fields, field_names)
    if table == "people" and field_names == FIELDS["person"]:
        for value in page.fields.get("tags", []):
            prefix = re.match(r"^#?1[-–]1_", value)
            if prefix:
                values_to_link.append(value[prefix.end():].replace("_", " "))
    for value in values_to_link:
        for reference in references(value):
            key, reason = links.lookup(page, reference)
            if key in catalog_paths:
                result.add(catalog_paths[key])
                continue
            if key in pages:
                # A resolved note may be unrelated to this catalog.
                if pages[key].catalog == table:
                    report["catalog_reference_without_binding"] += 1
                continue
            if "/" not in reference and reason == "unresolved_link":
                label = folded(reference)
                candidates = {catalog_paths[other.path] for other in pages.values()
                              if folded(other.title) == label and other.path in catalog_paths
                              and other.vault == page.vault}
                if len(candidates) == 1:
                    result.update(candidates)
                    continue
                if candidates:
                    reason = "ambiguous_link"
            if reason != "external_link":
                report[reason] += 1
    if not result and field_names in (FIELDS["person"], FIELDS["project"]):
        directories = PERSON_DIR if table == "people" else PROJECT_DIR
        location = page.directory
        while location and location != page.vault:
            base = posixpath.basename(location)
            if folded(base) in directories:
                break
            local_card = location + "/" + base + ".md"
            sibling_card = location + ".md"
            inherited = {catalog_paths[key] for key in (local_card, sibling_card)
                         if key in catalog_paths}
            if inherited:
                if len(inherited) == 1:
                    result.update(inherited)
                else:
                    report["ambiguous_catalog_context"] += 1
                break
            location = posixpath.dirname(location)
    return sorted(result)


def attachment(plan, root, files, entry_id, location, source_id, report, digest):
    name = posixpath.basename(location)
    extension = Path(name).suffix.lower()
    if extension in {".canvas", ".base"}:
        content_type = "application/octet-stream"
        signatures = ()
    elif extension in MEDIA:
        content_type, signatures = MEDIA[extension]
    else:
        report["unsupported_attachment"] += 1
        return
    if len(name.encode("utf-8")) > 255 or name in {".", ".."} or not name.strip() or any(
            unicodedata.category(character) == "Cc" or character in "\\/" for character in name):
        report["invalid_attachment_name"] += 1
        return
    try:
        with regular_file(root, files[location]) as stream:
            content = stream.read(FILE_LIMIT + 1)
    except OSError:
        report["unreadable_attachment"] += 1
        return
    if not content or len(content) > FILE_LIMIT:
        report["invalid_attachment_size"] += 1
        return
    if (signatures and not content.startswith(signatures)) or (
            extension == ".webp" and content[8:12] != b"WEBP"):
        report["invalid_attachment_type"] += 1
        return
    if extension in {".base", ".canvas"}:
        try:
            decoded = content.decode("utf-8-sig")
            if "\x00" in decoded or (extension == ".canvas" and not isinstance(json.loads(decoded), dict)):
                raise ValueError("invalid structured attachment")
        except (ValueError, RecursionError):
            report["invalid_attachment_type"] += 1
            return False
    digest.update(hashlib.sha256(content).digest())
    identity = stable_id(source_id, "attachment", f"{entry_id}\x1f{location}")
    plan["attachments"].append(dict(id=identity, entry_id=entry_id, filename=name,
                                    content_type=content_type, content=content))
    return True


def check_cycles(parents):
    visited = set()
    for entry in parents:
        chain = set()
        while entry in parents and entry not in visited:
            if entry in chain:
                raise VaultError("source contains a parent cycle")
            chain.add(entry)
            entry = parents[entry]
        visited.update(chain)


def build_plan(root, source_id, *, include_tasks=False, include_attachments=False,
               create_catalogs=False, timezone=None, people_map=None, projects_map=None,
               shared=(), action_sections_only=False, include_orphans=False):
    """Return row dictionaries for the current schema and a separate aggregate report."""
    root = root_path(root)
    if include_orphans and not include_attachments:
        raise VaultError("orphan attachments require attachment import")
    if not source_id or any(ord(character) < 32 for character in source_id):
        raise VaultError("invalid source identifier")
    source_id = nfc(source_id)
    try:
        zone = ZoneInfo(timezone) if timezone else None
    except (ZoneInfoNotFoundError, ValueError) as error:
        raise VaultError("invalid source time zone") from error
    rules = selections(shared)
    maps = {"people": explicit_maps(people_map), "projects": explicit_maps(projects_map)}
    report = Counter()
    files, vaults = inventory(root, report)
    links = Links(files)
    digest = hashlib.sha256()
    pages = {}
    for path, relative in sorted(files.items()):
        if relative.suffix.lower() != ".md":
            continue
        try:
            with regular_file(root, relative) as stream:
                binary = stream.read()
        except OSError:
            report["unreadable_markdown"] += 1
            continue
        digest.update(hashlib.sha256(path.encode("utf-8") + b"\0" + binary).digest())
        try:
            text = binary.decode("utf-8-sig").replace("\r\n", "\n").replace("\r", "\n")
        except UnicodeDecodeError:
            report["invalid_utf8"] += 1
            continue
        if "\x00" in text:
            report["invalid_nul"] += 1
            continue
        if not text.strip():
            report["empty_pages"] += 1
            continue
        fields, prose = front_matter(text)
        kind, catalog = page_kind(path, fields)
        title = Path(path).stem
        vault = next(name for name in vaults if not name or path.startswith(name + "/"))
        identity = stable_id(source_id, "page", path)
        page = Page(path, title, identity, text, prose, fields, kind, catalog, vault, True)
        page.private = not include_public(page, rules, report)
        pages[path] = page
    plan = {table: [] for table in ("entries", "people", "projects", "participants", "attachments")}
    plan["report"] = report
    matched = defaultdict(list)
    for page in pages.values():
        key = folded(page.title)
        matched["title", key].append(page.path)
        if page.catalog:
            matched[page.catalog, key].append(page.path)
    for category, count_key in (("title", "duplicate_page_titles"),
                                ("people", "duplicate_people_names"),
                                ("projects", "duplicate_project_titles")):
        report[count_key] = sum(len(keys) - 1 for (table, _), keys in matched.items()
                                if table == category)
    bindings = catalog_bindings(plan, pages, source_id, create_catalogs, maps, report)
    parents = {}
    meeting_ids = {page.identity for page in pages.values() if page.kind == "meeting"}
    associated_attachments = set()
    for page in pages.values():
        report["private_pages" if page.private else "shared_pages"] += 1
        people = linked_catalogs(page, links, pages, bindings, "people", FIELDS["person"], report)
        projects = linked_catalogs(page, links, pages, bindings, "projects", FIELDS["project"], report)
        if page.path in bindings["projects"]:
            projects = [bindings["projects"][page.path]]
        if page.path in bindings["people"]:
            people = sorted(set(people) | {bindings["people"][page.path]})
        if len(projects) > 1:
            report["ambiguous_project"] += 1
        project = projects[0] if len(projects) == 1 else None
        # A public description does not imply authorization to reveal private metadata.
        if not page.private:
            people, project = [], None
        parent_candidates = set()
        for value in field_values(page.fields, FIELDS["meeting"]):
            for reference in references(value):
                location, reason = links.lookup(page, reference)
                candidate = pages.get(location)
                if candidate and candidate.identity != page.identity and candidate.private == page.private:
                    parent_candidates.add(candidate.identity)
                else:
                    report[reason or "excluded_parent_link"] += 1
        parent = next(iter(parent_candidates)) if len(parent_candidates) == 1 and page.private else None
        if len(parent_candidates) > 1:
            report["ambiguous_parent"] += 1
        if parent:
            parents[page.identity] = parent
            report["linked_parent_pages"] += 1
            if parent in meeting_ids:
                report["linked_meeting_pages"] += 1
        date_fields = page.fields if page.private else {}
        source_date = first_value(date_fields, FIELDS["created"])
        if not source_date and page.kind == "meeting":
            day = MEETING_DAY.match(page.title)
            source_date = day[1] if day else ""
        created = as_time(source_date, zone, report)
        updated = as_time(first_value(date_fields, FIELDS["updated"]), zone, report) or created
        kind = page.kind
        owners = (linked_catalogs(page, links, pages, bindings, "people", FIELDS["owner"], report)
                  if page.private else [])
        owner = owners[0] if len(owners) == 1 else None
        if kind == "waiting" and owner is None:
            kind = "inbox"
            report["waiting_without_explicit_owner"] += 1
        fields = dict(kind=kind, project_id=project, owner_id=owner, parent_id=parent,
                      private=page.private, created_at=created, updated_at=updated,
                      due_at=as_time(first_value(date_fields, FIELDS["due"]), zone, report),
                      follow_up_at=as_time(first_value(date_fields, FIELDS["follow_up"]), zone, report),
                      done_at=as_time(first_value(date_fields, FIELDS["done"]), zone, report))
        add_entry(plan, page.identity, page_body(page), fields, source_id)
        if kind == "meeting" and people:
            report["meetings_with_participants"] += 1
        plan["participants"].extend(dict(entry_id=page.identity, person_id=person) for person in people)
        if include_tasks:
            plan["entries"].extend(task_rows(page, source_id, fields, zone, report,
                                             action_sections_only))
        attachments = set()
        for target, wiki in raw_links(page.prose):
            location, reason = links.lookup(page, target, wiki=wiki)
            if reason and reason != "external_link":
                report[reason] += 1
            if location in files and location not in pages and not location.lower().endswith(".md"):
                attachments.add(location)
        if include_attachments:
            for location in sorted(attachments):
                attachment(plan, root, files, page.identity, location, source_id, report, digest)
                associated_attachments.add(location)
    check_cycles(parents)
    if include_attachments:
        unreferenced = [path for path in sorted(files)
                        if not path.lower().endswith(".md") and path not in associated_attachments]
        report["unreferenced_attachments"] = len(unreferenced)
        if include_orphans:
            for location in unreferenced:
                identity = stable_id(source_id, "orphan", location)
                if attachment(plan, root, files, identity, location, source_id, report, digest):
                    plan["entries"].append(dict(id=identity, body=posixpath.basename(location),
                                                kind="inbox", private=True, project_id=None,
                                                owner_id=None, parent_id=None, due_at=None,
                                                follow_up_at=None, done_at=None, created_at=None,
                                                updated_at=None))
                    report["imported_orphan_attachments"] += 1
    for table in ("entries", "people", "projects", "participants", "attachments"):
        report[table] = len(plan[table])
    for row in plan["entries"]:
        report["entries_" + row["kind"]] += 1
    plan["report"] = dict(sorted(report.items()))
    plan["source_digest"] = digest.hexdigest()
    return plan
