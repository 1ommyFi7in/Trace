# Как опубликовать Trace на GitHub

Репозиторий [1ommyFi7in/Trace](https://github.com/1ommyFi7in/Trace) закрытый. Для отправки нужен доступ на запись именно к нему. Авторство коммита и вход в GitHub в браузере сами по себе не дают локальному Git прав на push.

## Перед отправкой

Работай в корне исходников. Проверь адрес и текущую ветку.

```bash
git remote -v
git status --short --branch
git log -1 --oneline
git tag --list
git ls-remote origin HEAD
```

Если `origin` отсутствует, добавь его командой `git remote add origin https://github.com/1ommyFi7in/Trace.git`. При другом адресе сначала сверь владельца и назначение репозитория. Если закрытый репозиторий виден в браузере, а Git отвечает Repository not found, проверь аккаунт локального Git. При наличии GitHub CLI используй `gh auth login --hostname github.com --git-protocol https --web`, затем `gh auth setup-git` и снова `git ls-remote origin HEAD`. Не передавай токены через URL, сообщения или файлы репозитория.

Проверь содержимое релизного коммита. Следующая команда не должна выводить пути к данным.

```bash
git ls-tree -r --name-only HEAD | grep -Ei '^obsidian/|(^|/)(\.obsidian|\.agent|\.local|build|\.build)(/|$)|\.(dump|tracebackup|secret|pem|key|p12)$'
```

Не добавляй в коммиты настоящие заметки, данные сотрудников, локальные профили, дампы, секреты и содержимое временных каталогов. Публикуй только проверенные изменения исходников и синтетические примеры.

## Отправка готового коммита

Для штатного обновления выполни `git push -u origin main`. Если Git сообщает о расхождении истории, выполни `git fetch origin` и проверь `git log --oneline --left-right main...origin/main`. Не используй принудительную отправку.

Для готовой версии выбери существующий локальный тег из `git tag --list`. Проверь, что тег указывает на проверенный коммит. Для примера ниже используется предварительный выпуск 0.2.0-rc.2. Скопируй полное имя своего тега вместе с суффиксом.

```bash
tag=v0.2.0-rc.2
git show --no-patch --oneline "$tag"
git push --atomic -u origin main "refs/tags/$tag"
git ls-remote origin refs/heads/main "refs/tags/$tag" "refs/tags/$tag^{}"
```

У аннотированного тега хеш коммита показан в строке с `^{}`. Не передвигай опубликованные теги.

Если сразу отправляешь несколько готовых тегов в пустой репозиторий, перечисли их явно. Для стабильной и предварительной версии используй их полные имена.

```bash
git push --atomic -u origin main refs/tags/v0.1.0 refs/tags/v0.2.0-rc.2
git ls-remote origin refs/heads/main 'refs/tags/v*'
```

Если push недоступен, локальные теги и файлы остаются на этом Mac. Сверь имя владельца репозитория и активную учётную запись. При запрете записи в `main` опубликуй изменения в новой ветке и открой запрос на слияние. Если нет прав на сам репозиторий, сначала нужен доступ от его владельца. Не заменяй существующую историю и не помещай токены в команды.

## Релиз для Mac

Используй ZIP от того же проверенного коммита. Если комплект нужно восстановить, открой отдельную чистую копию исходников на нужном теге, выполни `make release` и повтори проверку подписи и контрольной суммы. Новая сборка может отличаться побайтно. Для проверки скачанного файла используй сумму из опубликованного выпуска. С 0.2.0 RC 2 релизное ядро содержит версию приложения без автоматической отметки состояния локальной ветки. Тег GitHub указывает на исходники поставки.

```bash
tag=v0.2.0-rc.2
version="${tag#v}"
archive="Trace-${version%%-*}-arm64.zip"
codesign --verify --deep --strict build/release/Trace.app
(cd build/release && shasum -a 256 "$archive" > "$archive.sha256" && shasum -a 256 -c "$archive.sha256")
```

Если файлы уже сохранены в `build/distributions/$tag`, проверь их командой `(cd "build/distributions/$tag" && shasum -a 256 -c "$archive.sha256")`. Прикладывай проверенную пару из одного каталога. Для предварительной версии отметь **Pre-release**. Стабильный выпуск остаётся **Latest**. Стабильную версию выпускай после полного прогона соответствующего билета.

На странице [нового выпуска](https://github.com/1ommyFi7in/Trace/releases/new) выбери уже отправленный тег. Приложи ZIP и соответствующий `.sha256`, укажи поддерживаемые системы, изменения и ограничения. Проверь на странице выпуска, что в разделе **Assets** появились оба файла. Сравни показанную рядом с ZIP сумму `sha256` с результатом локальной проверки. При ошибке загрузки вложений открой сохранённый выпуск через **Edit**, добавь только недостающие файлы и проверь метку перед сохранением. Автоматический архив исходников GitHub не содержит готового приложения.

### Публикация через GitHub CLI

После [настройки Git](https://cli.github.com/manual/gh_auth_setup-git) войди по HTTPS в учётную запись с правами на приватный репозиторий. Выбери существующий тег. Этот пример выполняй в корне проекта на Mac, где сохранены проверенные комплекты. Команда [gh release create](https://cli.github.com/manual/gh_release_create) загружает ZIP и SHA-256, проверяет наличие тега на GitHub и отмечает версию с суффиксом `-rc.*` как предварительную.

```bash
(
  set -eu
  repo=1ommyFi7in/Trace
  tag=v0.2.0-rc.2
  version="${tag#v}"
  directory="build/distributions/$tag"
  file="Trace-${version%%-*}-arm64.zip"
  git rev-parse --verify "refs/tags/$tag^{commit}"
  (cd "$directory" && shasum -a 256 -c "$file.sha256")
  git show "$tag:docs/RELEASE.md" | grep -F "$(cut -c1-64 "$directory/$file.sha256")"
  set --
  case "$tag" in
    *-rc.*) set -- --prerelease --latest=false ;;
  esac
  gh release create "$tag" "$directory/$file" "$directory/$file.sha256" \
    --repo "$repo" --verify-tag --title "Trace $version для Mac" \
    --notes "Apple Silicon, macOS 14+, Python 3.9+ и Docker Compose v2. Подпись ad hoc. Установка и изменения — https://github.com/$repo/tree/$tag" "$@"
  gh release view "$tag" --repo "$repo" --json tagName,isPrerelease,assets,url
)
```

Если релиз уже существует, открой его и сравни состав и контрольную сумму. Не перезаписывай файлы опубликованного выпуска.

Временный ключ развёртывания после отправки нужно отозвать в настройках репозитория и удалить его локальную пару. Для будущих отправок настрой собственный доступ через GitHub CLI или учётные данные Git.
