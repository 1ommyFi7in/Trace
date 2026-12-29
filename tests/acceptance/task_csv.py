"""Verify the signed CSV RPC on the disposable database supplied by acceptance 26."""
import csv
import io
from pathlib import Path
import uuid


def require(condition, message):
    if not condition:
        raise AssertionError(message)


def export(client, path):
    result = client.request('tasks.exportCSV', path=str(path))
    data = path.read_bytes()
    require(data.endswith(b'\r\n') and not data.startswith(b'\xef\xbb\xbf'), 'Неверный формат CSV')
    rows = list(csv.reader(io.StringIO(data.decode('utf-8'), newline=''), strict=True))
    require(rows[0] == ['Название', 'Проект', 'Статус', 'Срок'] and all(len(row) == 4 for row in rows),
            'Неверные столбцы CSV')
    require(result == {'path': str(path), 'count': len(rows) - 1}, 'Неверный результат экспорта задач')
    return rows[1:]


def verify(client, files):
    folder = Path(files) / 'Task CSV'
    folder.mkdir()
    previous = export(client, folder / 'before.csv')
    project, task, completed = (str(uuid.uuid4()) for _ in range(3))
    title = 'Сверить "этап", план'
    project_name = '=Сводка, отдел'
    private = 'TRACE-CSV-PRIVATE'
    client.request('projects.create', id=project, title=project_name)
    client.request('entries.create', id=task, kind='action', body=title + '\nTRACE-CSV-NOTES',
                   projectId=project, dueAt='2027-01-02T00:15:00.123456+03:00')
    client.request('entries.create', id=completed, kind='action', body='@' + 'Я' * 170)
    client.request('entries.complete', id=completed, expectedRevision=1)
    client.request('entries.create', id=str(uuid.uuid4()), kind='action', body=private, private=True)
    client.request('entries.create', id=str(uuid.uuid4()), kind='meeting', body='TRACE-CSV-MEETING')
    attachment = folder / 'attachment.txt'
    attachment.write_text('TRACE-CSV-ATTACHMENT', encoding='utf-8')
    client.request('attachments.add', id=str(uuid.uuid4()), entryId=task, path=str(attachment))
    path = folder / 'trace-tasks.csv'
    rows = export(client, path)
    expected = [
        ["'@" + 'Я' * 158, '', 'завершена', ''],
        [title, "'" + project_name, 'открыта', '2027-01-01T21:15:00.123456Z'],
    ]
    require(len(rows[0][0]) == 160, 'Лимит названия в CSV включает защитный апостроф')
    require(rows == expected + previous, 'CSV содержит лишние данные или потерял задачи')
    original = path.read_bytes()
    require(private.encode() not in original and task.encode() not in original, 'В CSV попали личные данные или UUID')
    client.request('tasks.exportCSV', path=str(path), error='CONFLICT')
    require(path.read_bytes() == original, 'Перезаписан существующий CSV')
    for invalid in ('relative.csv', str(folder / '..' / 'escape.csv'), str(folder / 'invalid.txt')):
        client.request('tasks.exportCSV', path=invalid, error='VALIDATION')
    client.request('tasks.exportCSV', path=str(folder / 'extra.csv'), private=True, error='VALIDATION')
    link = folder / 'link.csv'
    link.symlink_to(attachment)
    client.request('tasks.exportCSV', path=str(link), error='CONFLICT')
    require(link.is_symlink() and attachment.read_text(encoding='utf-8') == 'TRACE-CSV-ATTACHMENT',
            'Экспорт перезаписал файл по ссылке')
    require(not list(folder.glob('.trace-attachment-*')), 'Остался временный файл экспорта')
