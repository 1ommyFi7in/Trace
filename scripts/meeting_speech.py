"""Small, deterministic speech grammar for the import wizard. No network or learned model."""
import re

# Keep grammatical person explicit. «Я проверит» and «Иван проверю» must never assign a task.
_FORMS = """
подготовлю подготовит подготовить
сделаю сделает сделать
отправлю отправит отправить
пришлю пришлёт прислать
обновлю обновит обновить
проверю проверит проверить
уточню уточнит уточнить
напишу напишет написать
согласую согласует согласовать
исправлю исправит исправить
соберу соберёт собрать
добавлю добавит добавить
покажу покажет показать
выложу выложит выложить
заведу заведёт завести
обсужу обсудит обсудить
разверну развернёт развернуть
протестирую протестирует протестировать
вышлю вышлет выслать
перешлю перешлёт переслать
разберу разберёт разобрать
разберусь разберётся разобраться
проведу проведёт провести
создам создаст создать
организую организует организовать
назначу назначит назначить
запланирую запланирует запланировать
перенесу перенесёт перенести
встречусь встретится встретиться
свяжусь свяжется связаться
созвонюсь созвонится созвониться
позвоню позвонит позвонить
спрошу спросит спросить
сообщу сообщит сообщить
предупрежу предупредит предупредить
напомню напомнит напомнить
отвечу ответит ответить
передам передаст передать
предоставлю предоставит предоставить
поделюсь поделится поделиться
опубликую опубликует опубликовать
опишу опишет описать
зафиксирую зафиксирует зафиксировать
оформлю оформит оформить
дополню дополнит дополнить
нарисую нарисует нарисовать
посмотрю посмотрит посмотреть
изучу изучит изучить
сверю сверит сверить
проанализирую проанализирует проанализировать
оценю оценит оценить
посчитаю посчитает посчитать
рассчитаю рассчитает рассчитать
запрошу запросит запросить
получу получит получить
подтвержу подтвердит подтвердить
утвержу утвердит утвердить
подпишу подпишет подписать
закажу закажет заказать
поставлю поставит поставить
подключу подключит подключить
настрою настроит настроить
реализую реализует реализовать
доработаю доработает доработать
починю починит починить
поправлю поправит поправить
прогоню прогонит прогнать
перепроверю перепроверит перепроверить
запущу запустит запустить
включу включит включить
отключу отключит отключить
уберу уберёт убрать
удалю удалит удалить
заменю заменит заменить
внесу внесёт внести
выпущу выпустит выпустить
выкачу выкатит выкатить
задеплою задеплоит задеплоить
загружу загрузит загрузить
открою откроет открыть
закрою закроет закрыть
завершу завершит завершить
закончу закончит закончить
решу решит решить
займусь займётся заняться
заберу заберёт забрать
скину скинет скинуть
кину кинет кинуть
разошлю разошлёт разослать
отдам отдаст отдать
доведу доведёт довести
донесу донесёт донести
воспроизведу воспроизведёт воспроизвести
распишу распишет расписать
допишу допишет дописать
обработаю обработает обработать
оплачу оплатит оплатить
автоматизирую автоматизирует автоматизировать
подниму поднимет поднять
переделаю переделает переделать
раскатаю раскатает раскатать
выгружу выгрузит выгрузить
синхронизируюсь синхронизируется синхронизироваться
помечу пометит пометить
подведу подведёт подвести
расскажу расскажет рассказать
заложу заложит заложить
выполню выполнит выполнить
составлю составит составить
спланирую спланирует спланировать
запишу запишет записать
заполню заполнит заполнить
договорюсь договорится договориться
обговорю обговорит обговорить
закоммичу закоммитит закоммитить
смержу смержит смержить
отревьюю отревьюит отревьюить
"""
FORMS = {word.replace("ё", "е"): (i, verb.title())
         for first, third, verb in (row.split() for row in _FORMS.splitlines() if row)
         for i, word in enumerate((first, third), 1)}
ENGLISH = set("""
add agree analyze analyse arrange ask assign audit book bring build call check clean close collect
compare complete confirm contact coordinate create deliver deploy design discuss document draft email
enable escalate evaluate file finalize finish fix follow gather get implement investigate invite launch
make merge migrate move open organize organise patch plan post prepare present provide publish push
reach record release remove reply report request research resolve review run schedule send set share
sign submit support sync test transfer update upload validate verify write
""".split())

DECISION = re.compile(
    r"^(?:(?:мы\s+)?(?:решили|согласовали|утвердили|зафиксировали решение|приняли\s+решение|договорились)|"
    r"(?:we\s+)?(?:decided|agreed|approved|resolved))\b[,:]?\s+(?:(?:что|that|to)\s+)?(.+)$", re.I)
WEAK_DECISION = re.compile(
    r"^(?:вопрос|проблему|задачу|бы|ли|пока|ничего|это|вс[её]|позже|обсудить позже|да|ок|хорошо|ладно|кажется|tbd|pending|maybe|nothing)\b", re.I)
TOPIC = re.compile(r"^(?:обсудили|рассмотрели|тема|фича|topic|feature|discussed)\b[,:]?\s+(.+)$", re.I)
MARKER = re.compile(r"^(?:todo|to-do|action(?: item)?|next step|задача|поручение|следующий шаг)\s*:\s*", re.I)
OWNER = re.compile(r"^(?:ответственн(?:ый|ая)|исполнитель|owner|assignee)\s*:\s*", re.I)
COMMIT = re.compile(r"^(?:я\s+)?(?:обязуюсь|берусь|обещаю|беру на себя|возьму на себя)\s+(.+)$", re.I)
RESPONSIBILITY = re.compile(
    r"^(?:я\s+)?(?:беру|возьму) на себя ((?:проверку|разработку|подготовку|настройку|"
    r"согласование|организацию|запуск|тестирование|сбор|рассылку|обновление|анализ|оформление|"
    r"исправление|ревью|обработку|внедрение|поддержку|миграцию|разбор)\s+.+)$", re.I)
FIRST_EN = re.compile(r"^i(?:\s+will|['’]ll|\s+commit to|\s+am going to)\s+(.+)$", re.I)
NAMED_EN = re.compile(r"^(\S+(?:\s+\S+){0,3}?)\s+will\s+(.+)$", re.I)
# Leading dates can occur either side of «я». Parse the date itself in meeting_deadlines.
LEADING = re.compile(
    r"^(?P<first>я\s+)?(?P<when>(?:(?:до|к|в|во|by|on)\s+)?"
    r"(?:сегодня|завтра|послезавтра|today|tomorrow|понедельник[ау]?|вторник[ау]?|сред[уеы]|"
    r"четверг[ау]?|пятниц[уеы]|суббот[уеы]|воскресень[еяю]|(?:mon|tues|wednes|thurs|fri|satur|sun)day)"
    r"(?:\s+(?:(?:в|к|at)\s+)?\d{1,2}:\d\d)?)\s*,?\s+(.+)$", re.I)
UNCERTAIN = re.compile(
    r"\b(?:если|ли|или|либо|бы|вроде|вероятно|возможно|наверное|может|вдруг|постараюсь|"
    r"попробую|кажется|видимо|предположим|надеюсь|похоже|скорее всего|по возможности|"
    r"при условии|при наличии|в случае|по идее|по словам|как только|когда|пока|планируем|планирую|полагаю|могу|могут|при желании|при возможности|скорей всего|"
    r"примерно|в теории|под вопросом|в планах|предварительно|ориентировочно|в идеале|предлагаю|предложили|сказал[аи]?|"
    r"maybe|might|may|could|would|should|probably|possibly|if|unless|when|depending|or|"
    r"tentatively|try|hopefully|whether|assuming|provided|said|suggested)\b", re.I)
NEGATIVE = re.compile(
    r"\b(?:не(?!\s+(?:позже|позднее)\b)|нет|нельзя|никогда|отмен\w*|передумал\w*|"
    r"отбой|отложено|снято|готово|выполнен\w*|сделано|закрыто|больше не|"
    r"not|no(?! later than)|never|won['’]t|don['’]t|can['’]t|cancel\w*|done|completed|dropped)\b", re.I)
RETRACTION = re.compile(
    r"^(?:стоп[,.]?\s+)?(?:отмена|отбой|отменяем|снимаем|передумал[аи]?|ошибся|ошиблась|"
    r"не надо|не нужно|не делаем|не актуально|неактуально|ignore that|cancel that|never mind|scratch that)[.!]*$", re.I)
MIXED = re.compile(r"[;!?]\s*\S|[.]\s+\S|,\s*а\s+|\s+(?:но|зато|but|however|instead)\s+|"
                   r"\b(?:и|and)\s+(?:я|он|она|мы|I|we|you|he|she|they)\b|(?:^|\s)[«“\"„>]|~~", re.I)


def caution(text):
    if any(sign in text for sign in ("?", "？", "…", "...")) or UNCERTAIN.search(text):
        return "Вопрос, условие или предположение. Уточните договорённость."
    if NEGATIVE.search(text):
        return "Возможное отрицание, отмена или уже выполненная работа."
    if (MIXED.search(text)
            or re.search(r"(?:,| и | and )\s*[А-ЯЁA-Z][а-яёa-z]+(?:\s+[А-ЯЁA-Z][а-яёa-z]+)?\s+\w+(?:ет|ит|ут|ат|ют|ят)(?:ся)?\b", text)
            or re.search(r"\b(?:и|and)\s+[\w.-]+(?:\s+[\w.-]+)?\s+will\b", text, re.I) or len(re.findall(r"\bwill\b|['’]ll\b", text, re.I)) > 1
            or sum(verb_form(w) is not None for w in re.findall(r"\w+", text)) > 1):
        return "Разделите цитаты и разные договорённости по строкам."
    return None


def verb_form(word):
    return FORMS.get(word.casefold().replace("ё", "е"))


def is_first_person(text):
    first = text.partition(" ")[0].casefold()
    return bool(first in {"я", "i"} or COMMIT.match(text) or FIRST_EN.match(text)
                or (verb_form(first) or (0,))[0] == 1)


def action_signal(text):
    """Distinguish possible actions from ordinary first-person commentary."""
    return (COMMIT.match(text) or FIRST_EN.match(text) or NAMED_EN.match(text)
            or any(verb_form(w) for w in re.findall(r"\w+", text)[:7]))


def move_leading_date(text):
    match = LEADING.match(text)
    if not match:
        return text
    when = match["when"]
    if not re.match(r"^(?:сегодня|завтра|послезавтра|today|tomorrow|до|к|в|во|by|on)\b", when, re.I):
        when = "до " + when
    return (match["first"] or "") + match[3].rstrip(".!;") + " " + when


def move_date(text):
    """Also handle «я отправлю завтра отчёт» without guessing an arbitrary mid-sentence date."""
    moved = move_leading_date(text)
    if moved != text:
        return moved
    words = text.split(maxsplit=2)
    if len(words) == 3 and words[0].casefold() == "я" and verb_form(words[1]):
        return " ".join((words[0], words[1], move_leading_date(words[2])))
    if len(words) > 1 and verb_form(words[0]):
        return words[0] + " " + move_leading_date(" ".join(words[1:]))
    return text


def imperative(body):
    word, _, obj = body.partition(" ")
    return bool(obj.strip() and (word.casefold() in ENGLISH or
                                  re.fullmatch(r"[а-яё-]{2,}(?:ть|ти|чь)(?:ся)?", word, re.I)))


def promise(text, speaker, known):
    """Return a speaker-bound promise, or a third-person task only with a real directory match."""
    body = text.strip().rstrip(".;!")
    match = RESPONSIBILITY.match(body)
    if match:
        return speaker or "Я", "Взять на себя " + match[1]
    match = COMMIT.match(body) or FIRST_EN.match(body)
    if match:
        return (speaker or "Я", match[1]) if imperative(match[1]) else None
    named = NAMED_EN.match(body)
    if named and known(named[1]) and imperative(named[2]):
        return named[1], named[2]
    words = body.split()
    for pos, word in enumerate(words[:5]):
        form = verb_form(word)
        if not form or pos + 1 == len(words):
            continue
        subject = " ".join(words[:pos])
        if form[0] == 1 and subject.casefold() in {"", "я"}:
            owner = speaker or "Я"
        elif form[0] == 2 and subject and known(subject):
            owner = subject
        else:
            return None
        return owner, form[1] + " " + " ".join(words[pos + 1:])
    return None
