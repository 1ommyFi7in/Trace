# 03. Нативная оболочка и сборка .app

## Реализация
1. Расширь macos/Package.swift библиотекой TraceKit, executable Trace и testTarget. Раздели App, Core/Transport, Core/Models, Features, Design. Используй SwiftUI, AppKit для системных панелей, Swift Concurrency. Сохрани имя продукта Trace и macOS 14+.
2. Сделай CoreClient actor, Process и три Pipe. Читай stdout и stderr независимо, собирай фреймы по LF независимо от границ read. Реализуй timeout, отмену, EOF и перезапуск без повтора операций записи. Модель окна обновляется только на MainActor.
3. NavigationSplitView, разделы из архитектуры, пустое состояние, ошибки с кнопкой повтора, настройки, Cmd+, и индикатор DEV. Добавляй доступные разделы по мере реализации. Не показывай фиктивные данные и неактивные кнопки.
4. Проверь scripts/build.sh, два bundle ID и поиск helper относительно Bundle.main. Закрывай дочерний процесс при выходе. Подготовь изолированный UI harness для тестов без подключения к пользовательскому профилю.

## Самопроверка
tests/acceptance/03.py проверяет plutil, codesign --verify --deep --strict, реальный запуск упакованного helper с временным HOME и контролируемый отказ без БД. Тесты Swift покрывают фрагментацию Unicode, объединённые ответы, timeout и crash. Открой тестовое окно и проверь светлый/тёмный режим, изменение размера и навигацию с клавиатуры.

## Приёмка
make verify TASK=03. Debug .app открывается из Finder без терминала. При недоступной базе UI остаётся отзывчивым и даёт повторить подключение. Запуск из пути с пробелами работает.

## Точка продолжения
- Строка билета 13, «Приёмка».
- `macos/Sources/Trace/TraceApp.swift:12`, `applicationShouldTerminate`. `tests/acceptance/03.py:79`, `open_window`.
- Проверено — 8 XCTest дважды, debug, release, подписи, приёмка UI и очередь из 11 билетов прошли.
- Дальше — выполнить `make verify TASK=03`, подтвердить PASS через `make status` и продолжить по очереди.
