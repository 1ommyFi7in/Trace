"""Exercise the actual RPC report pipeline on the caller's disposable profile."""
from datetime import datetime, timedelta
from pathlib import Path
import tempfile
from uuid import uuid4
from zoneinfo import ZoneInfo


def require(condition, message):
    if not condition:
        raise AssertionError(message)


def verify(client):
    request = client.request
    person, other, project, meeting, task, note = (str(uuid4()) for _ in range(6))
    request('people.create', id=person, name='Проверка итогов')
    request('people.create', id=other, name='Другой участник')
    request('projects.create', id=project, title='Синтетический отчёт')
    request('meeting.createWithActions',
            meeting=dict(id=meeting, body='Встреча для отчёта', projectId=project, participants=[person]),
            actions=[dict(id=task, kind='action', body='Поручение для отчёта', ownerId=other)])
    request('entries.create', id=note, kind='meeting', body='Личный отчёт', private=True, projectId=project,
            participants=[person])
    zone = ZoneInfo('America/New_York')
    created = datetime.fromisoformat(request('entries.get', id=meeting)['createdAt'].replace('Z', '+00:00'))
    day = created.astimezone(zone).date()
    monday = day - timedelta(days=day.weekday())
    scope = dict(timeZone=zone.key, projectId=project, personId=person)
    week = dict(scope, week=monday.isoformat())
    month = dict(scope, year=day.year, month=day.month)
    quarter = dict(scope, year=day.year, quarter=(day.month - 1) // 3 + 1)

    for period in (week, month, quarter):
        first = request('quarter.list', **period, limit=1)
        require(len(first['items']) == 1 and first['nextCursor'], 'Нет первой страницы итогов')
        second = request('quarter.list', **period, cursor=first['nextCursor'], limit=1)
        rows = first['items'] + second['items']
        require({row['id'] for row in rows} == {meeting, task} and not second['nextCursor']
                and all(not row['private'] for row in rows), 'Ошибка периода или связей итогов')
        review = request('quarter.preview', **period, ids=[meeting, task])
        require('Встреча для отчёта' in review['markdown'] and 'Поручение для отчёта' in review['markdown']
                and 'Личный отчёт' not in review['markdown'], 'Состав предпросмотра изменился')
    require([row['id'] for row in request('quarter.list', **(week | {'personId': other}))['items']] == [task],
            'Фильтр по исполнителю включил чужие записи')
    require(not request('quarter.list', **(week | {'projectId': str(uuid4())}))['items'],
            'Фильтр по проекту не ограничил выборку')
    request('quarter.preview', **week, ids=[meeting, note], error='NOT_FOUND')
    request('quarter.preview', **(week | {'personId': other}), ids=[meeting], error='NOT_FOUND')
    request('quarter.preview', **(month | {'projectId': str(uuid4())}), ids=[meeting], error='NOT_FOUND')
    request('quarter.list', **week, year=day.year, month=day.month, error='VALIDATION')
    request('quarter.list', **(week | {'week': day.replace(day=1).isoformat()}), month=1, error='VALIDATION')

    private = request('quarter.list', **week, private=True)
    require([row['id'] for row in private['items']] == [note] and not private['nextCursor'],
            'Личный отчёт смешан с общим')
    personal = request('quarter.preview', **week, private=True, ids=[note])
    require('Личный отчёт' in personal['markdown'], 'В личном отчёте отсутствует выбранная запись')
    review = request('quarter.preview', **week, ids=[meeting, task])
    with tempfile.TemporaryDirectory(prefix='trace-report-test-') as directory:
        public = dict(directory=directory, filename='week.md', ids=[meeting, task],
                      fingerprint=review['fingerprint'])
        request('quarter.export', **week, **public)
        require((Path(directory) / 'week.md').read_text() == review['markdown'], 'Экспорт отличается от превью')
        request('quarter.export', **month, **(public | {'filename': 'changed-period.md'}), error='CONFLICT')
        request('quarter.export', **week, private=True, ids=[note], directory=directory,
                filename='unconfirmed.md', fingerprint=personal['fingerprint'], error='VALIDATION')
        request('entries.update', id=task, expectedRevision=1, patch={'body': 'Обновлённое поручение'})
        request('quarter.export', **week, **(public | {'filename': 'changed-content.md'}), error='CONFLICT')
        request('entries.update', id=meeting, expectedRevision=1, patch={'participants': [other]})
        request('quarter.export', **week, **(public | {'filename': 'changed-relation.md'}), error='NOT_FOUND')
        require({path.name for path in Path(directory).iterdir()} == {'week.md'},
                'Ошибочный экспорт оставил файл')
