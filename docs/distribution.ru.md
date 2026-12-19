# Распространение

[English version](distribution.md)

Откуда берутся файлы релиза и образы, как загружать их через собственный
реестр, как устанавливать и обновлять без интернета и как проверить, что
релиз действительно наш.

## Файлы релиза

Каждая версия — это релиз на GitHub в
[Moai-Team-LLC/player-pulse-on-premise](https://github.com/Moai-Team-LLC/player-pulse-on-premise/releases)
с тегом `v<version>`. Устанавливайте и обновляйте из этих файлов, никогда не
из ветки репозитория.

| Файл                                                       | Что это                                                                 |
| ---------------------------------------------------------- | ----------------------------------------------------------------------- |
| `player-pulse-<version>.tar.gz`                            | бандл: скрипты, compose-файл, конфиги и документация                    |
| `SHA256SUMS`                                               | контрольная сумма архива                                                |
| `player-pulse-<version>-offline.tar`                       | офлайн-бандл: архив, все образы (`images.tar`) и их `SHA256SUMS`        |
| `SHA256SUMS-offline`                                       | контрольная сумма офлайн-бандла                                         |
| `<file>.sigstore.json`                                     | подпись cosign каждого файла выше                                       |
| `sbom-<image>-<version>.spdx.json`                         | перечень компонентов ПО (SPDX) каждого нашего образа                    |

`update.sh` проверяет контрольные суммы скачанного, прежде чем что-либо
использовать.

**Следите за релизами:** на GitHub выберите в репозитории
**Watch → Custom → Releases**, и GitHub будет присылать письмо о каждой новой
версии.

## Образы и зеркала реестра

Наши образы публично лежат на `ghcr.io/moai-team-llc`; учётные данные не
нужны:

- `player-pulse-backend-on-premise` (все сервисы приложения и `migrate`)
- `player-pulse-frontend-on-premise` (CRM)
- `player-pulse-super-admin-on-premise` (панель супер-админа)
- `third-party/<name>`: open-source образы, которые запускает бандл (ниже)

Тег каждого образа — это версия бандла, и одна версия всегда означает одни и
те же образы.

**Собственное зеркало реестра.** Чтобы загружать образы через Harbor,
Artifactory, Nexus, pull-through cache в ECR или похожее зеркало, отзеркальте
туда `ghcr.io/moai-team-llc/*` с теми же именами репозиториев и тегами и
укажите его адрес в `REGISTRY` в `.env`, например:

```
REGISTRY=registry.yourcompany.com/player-pulse
```

При установке передайте `--registry=registry.yourcompany.com/player-pulse`.
Пустое или незаданное значение означает `ghcr.io/moai-team-llc`. `update.sh`
загружает образы следующей версии оттуда же, поэтому отзеркальте новую версию
до обновления.

С **офлайн-бандлом** и зеркалом `REGISTRY` в `images.tar` образы по-прежнему
лежат под именами `ghcr.io/moai-team-llc/...`. После загрузки
`install.sh --offline` и `update.sh --offline` ещё раз помечают каждый образ
именем зеркала (`docker tag`), поэтому compose находит их и ничего не
загружает. К самому зеркалу обращений нет.

**Проверка образов.** Тег можно переставить после релиза, поэтому в архиве
лежит `images.lock`: по строке на образ, `<образ> <ID образа>`, записанные при
релизе из образов, с которыми он собран. После загрузки (или офлайн-загрузки)
и до запуска чего-либо `install.sh` и `update.sh` сверяют с ним каждый образ.
Если образ другой или строки для него нет, они останавливаются и называют его;
`update.sh` к этому моменту не тронул работающую версию. ID образа одинаков
после загрузки из реестра, офлайн-загрузки и копирования в зеркало, поэтому
зеркало проходит проверку, если в нём те же образы. `images.lock` защищён
контрольной суммой и подписью архива, как и любой файл в нём.

### Сторонние образы

Бандл запускает такие open-source образы: Postgres, Valkey, VictoriaMetrics,
VictoriaLogs, Grafana OSS, Fluent Bit, node_exporter и postgres_exporter.
Каждый — официальный образ исходного проекта, распространяемый без изменений:
он скопирован по digest в `ghcr.io/moai-team-llc/third-party/<name>:<tag>`,
проверен Trivy и подписан cosign. Их версии, лицензии и ссылки на исходный код
— в `THIRD_PARTY.md` в бандле; точные digest — в `third-party.lock`.

k6 зеркалируется так же и указан в обоих файлах, но в этот список он не входит:
его использует только `capacity-check.sh`, и в офлайн-бандле его нет.

## Офлайн-установка и обновления

«Офлайн» значит, что сервер не может достучаться до GitHub, ghcr.io или
Docker Hub. Ваши собственные провайдеры (база данных, S3, почта, телефония,
SMS, WhatsApp, игровая платформа) по-прежнему должны быть доступны: CRM с ними
работает.

У каждого релиза есть один офлайн-бандл, `player-pulse-<version>-offline.tar`:
архив релиза, `docker save` всех образов всех профилей (`images.tar`) и
`SHA256SUMS` для обоих. Скачайте его и `SHA256SUMS-offline` на машине с
интернетом, проверьте и скопируйте оба файла на сервер:

```bash
sha256sum -c SHA256SUMS-offline
```

- **Установка:** `./install.sh --offline=<file>` («Офлайн-установка» в
  разделе 4 [руководства по установке](setup-guide.ru.md#офлайн-установка)).
  Она также записывает `RELEASE_CHECK_URL=` (пустой) в `.env`.
- **Обновление:** `./update.sh <version> --offline <file>`
  («Офлайн-обновления» в разделе 10
  [руководства по установке](setup-guide.ru.md#офлайн-обновления)).

Обе команды проверяют все контрольные суммы в бандле и то, что это бандл
запрошенной версии, прежде чем что-либо менять. Они загружают образы из
бандла вместо скачивания из реестра.

`./update.sh --check` спрашивает у GitHub последний релиз, поэтому ему нужен
интернет: в офлайне следите за релизами с другой машины.

**Проверка релизов в CRM.** `RELEASE_CHECK_URL` в `.env` — адрес, где CRM
ищет новые релизы (по умолчанию `https://docs.playerpulse.tech/releases.json`).
`worker` отправляет туда один простой GET в сутки; запрос не несёт ничего о
вашей установке. Пустое значение (`RELEASE_CHECK_URL=`) выключает проверку:
так его записывает офлайн-установка, а обновление с `--offline` добавляет
его пустым (как и обновление установки, где было `RELEASE_CHECK=off`). Чтобы изменить его, отредактируйте
`.env` и выполните
`docker compose -f docker-compose.on-premise.yml up -d worker`.

## Проверка релиза

Контрольные суммы доказывают, что файл не повреждён. **Подпись** доказывает,
что он опубликован нашим workflow публикации из тех образов и файлов, которые
прошли наши тесты. Мы подписываем через [cosign](https://docs.sigstore.dev/)
без ключа (keyless): скачивать ключ не нужно, подпись называет GitHub
workflow, который её создал. Установите cosign на любую машину (не
обязательно на сервер).

У файлов релиза и трёх наших образов одна identity, наш workflow публикации:
`https://github.com/Moai-Team-LLC/player-pulse-installer/.github/workflows/publish.yml@refs/heads/dev`.
Релизы до 1.7.0 включительно подписаны workflow того времени и сохраняют
прежнюю identity; команды для их проверки спрашивайте у нас.

### Файлы релиза

Для каждого файла, рядом с которым лежит его `.sigstore.json`, например для
архива:

```bash
cosign verify-blob --bundle player-pulse-1.8.0.tar.gz.sigstore.json \
  --certificate-identity 'https://github.com/Moai-Team-LLC/player-pulse-installer/.github/workflows/publish.yml@refs/heads/dev' \
  --certificate-oidc-issuer https://token.actions.githubusercontent.com \
  player-pulse-1.8.0.tar.gz
```

Команда выводит `Verified OK`. Та же команда проверяет `SHA256SUMS`,
`player-pulse-<version>-offline.tar` и `SHA256SUMS-offline`, каждый со своим
`.sigstore.json`.

### Наши образы

Образ бэкенда:

```bash
cosign verify ghcr.io/moai-team-llc/player-pulse-backend-on-premise:<version> \
  --certificate-identity 'https://github.com/Moai-Team-LLC/player-pulse-installer/.github/workflows/publish.yml@refs/heads/dev' \
  --certificate-oidc-issuer https://token.actions.githubusercontent.com
```

Та же команда проверяет `player-pulse-frontend-on-premise` и
`player-pulse-super-admin-on-premise`.

### Зеркалированные сторонние образы

```bash
cosign verify ghcr.io/moai-team-llc/third-party/valkey:9.2.2-alpine \
  --certificate-identity 'https://github.com/Moai-Team-LLC/player-pulse-installer/.github/workflows/mirror-images.yml@refs/heads/dev' \
  --certificate-oidc-issuer https://token.actions.githubusercontent.com
```

Подставьте вместо образа любой `third-party/<name>:<tag>` из compose-файла.

### Перечень компонентов ПО

Каждый релиз содержит SPDX-файл на каждый наш образ,
`sbom-<image>-<version>.spdx.json`: все пакеты внутри образа, для вашей
собственной проверки уязвимостей или лицензий.

## Для разработчиков: окно обновления

`release.env` задаёт, какие установки обновляются на версию напрямую
(`UPGRADE_FROM_MIN`), и может назвать сервисы, которые останавливаются перед
миграцией с остановкой (`MIGRATE_STOP_ROLES`, переопределение; пустое значение
означает собственный список образа). Какие миграции требуют остановки
приложения и какие можно выполнить в одной транзакции, в `release.env` больше
не записано: это объявляет образ бэкенда в своём манифесте миграций, а
`update.sh` читает его командой `player-pulse migrate status`.

Установка на `UPGRADE_FROM_MIN` выполняет за одно обновление все миграции
промежуточных релизов, поэтому манифест бэкенда хранит каждую миграцию с
остановкой, пока обновление может её пересечь, — до тех пор, пока
`UPGRADE_FROM_MIN` не поднимут выше неё. Это правило живёт рядом с манифестом
бэкенда; `lint.yml` бандла больше не сравнивает манифесты между релизами.
