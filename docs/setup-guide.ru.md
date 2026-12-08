# Player Pulse — Руководство по установке On-Premise

[English version](setup-guide.md)

Это руководство проведёт вас через установку Player Pulse на собственном
сервере — от чистой Linux-машины до полностью работающей, доступной извне
CRM-системы — и через её последующие обновления.

Другие страницы:

- [Размеры серверов](sizing.ru.md): какими должны быть серверы
- [Чек-лист пилота](pilot-checklist.ru.md): пилотная установка за час
- [Резервные копии и восстановление](backups.ru.md): что копировать, как восстанавливаться, переход на внешний Postgres
- [Мониторинг](monitoring.ru.md): метрики, логи, Grafana и оповещения
- [Распространение](distribution.ru.md): зеркала реестра, офлайн-установка, проверка релиза

---

## 1. Обзор

Player Pulse работает как набор Docker-контейнеров на вашем сервере. Бэкенд —
это один образ, который работает в нескольких ролях:

| Сервис       | Что делает                                                                                                       |
| ------------ | ---------------------------------------------------------------------------------------------------------------- |
| `api`        | Основной бэкенд CRM, его используют CRM и панель супер-админа                                                    |
| `connector`  | Connector API, в который ваша игровая платформа передаёт данные игроков                                          |
| `webhooks`   | Принимает вебхуки провайдеров (доставка email, SMS, звонки, чаты) для всех интеграций                            |
| `worker`     | Фоновые задачи: исходящие email, SMS и события, начисление бонусов, кампании, периодические задачи               |
| `import`     | Импорт игроков и лидов из файлов CSV / Excel                                                                     |
| `whatsapp`   | Чаты WhatsApp с игроками и лидами                                                                                |
| `migrate`    | Миграции базы данных. Работает не постоянно: `install.sh` и `update.sh` запускают его отдельным шагом            |
| `tools`      | Проверки и разовые команды (`player-pulse doctor`, `verify`, `restore`, `sample-data`). Как и `migrate`, работает только при вызове (профиль `tools`) |
| `frontend`   | Веб-интерфейс CRM для вашей команды                                                                              |
| `superadmin` | Панель супер-админа: тенанты, проекты, пользователи                                                              |
| `postgres`   | Встроенная база данных (профиль `bundled-db`): для пилотов и ознакомления; в продакшене — внешний Postgres       |
| `backup`, `backup_upload` | Только встроенная база данных: ночной дамп в ваш бакет S3 (`BACKUP_NIGHTLY`, `BACKUP_TIME_UTC`; см. [Резервные копии и восстановление](backups.ru.md#ночное-резервное-копирование)) |
| `valkey`     | Встроенный кэш (профиль `bundled-redis`): лимиты запросов и кэши, подходит для продакшена                        |
| мониторинг   | Необязательно (профиль `monitoring`, по умолчанию включён): метрики, логи, Grafana и оповещения; см. [Мониторинг](monitoring.ru.md) |

**Интеграциям не нужны контейнеры.** Email, телефония, SMS, чат и WhatsApp
работают внутри сервисов выше. Каждую интеграцию вы настраиваете для проекта
внутри CRM (настройки проекта), после входа. На сервере ничего активировать
не нужно.

**Три имени хоста, по одному на аудиторию:**

| Имя хоста    | Ключ `.env`           | Кто использует                                       | Доступность                   |
| ------------ | --------------------- | ---------------------------------------------------- | ----------------------------- |
| CRM          | `BASE_DOMAIN`         | ваши сотрудники                                      | можно только через VPN        |
| интеграции   | `INTEGRATIONS_DOMAIN` | ваша игровая платформа (Connector API), вебхуки провайдеров | публично или по списку разрешённых адресов |
| админка      | `SUPER_ADMIN_DOMAIN`  | панель супер-админа и Grafana                        | только внутренний             |

Загруженные файлы (логотипы, картинки писем, файлы и отчёты импорта, записи
звонков) хранятся в **вашем собственном S3-совместимом бакете**. См.
«Подготовка файлового хранилища» в разделе 2.

Всё поставляется в виде публичных, заранее собранных Docker-образов: для их
загрузки не нужны никакие учётные данные. Единственное, что ограничивает
доступ, — ваш **лицензионный ключ**, который вы получаете при подписании
контракта. Скрипты никогда ничего не собирают и не выгружают с вашего сервера.

Все сервисы слушают только `BIND_ADDRESS` (по умолчанию `127.0.0.1`), поэтому
достучаться до них может только ваш реверс-прокси (раздел 6). Из интернета
серверу нужно принимать только SSH, HTTP и HTTPS (раздел 7).

---

## 2. Матрица поддержки и требования

### Матрица поддержки

| Область         | Поддерживается                                                                                                                                                             |
| --------------- | -------------------------------------------------------------------------------------------------------------------------------------------------------------------------- |
| Операционная система | Linux x86_64. Проверено на Ubuntu 22.04 и 24.04, Debian 12, Rocky Linux 9 и AlmaLinux 9. Другие дистрибутивы Linux с Docker должны работать                          |
| CPU             | x86_64 (amd64). arm64 — по запросу                                                                                                                                           |
| Контейнеры      | Docker Engine 24 или новее с Docker Compose 2.20 или новее. Podman не поддерживается                                                                                        |
| База данных     | Postgres 17 или новее. Продакшен: внешний Postgres (управляемый Postgres облачного провайдера или ваш собственный под управлением вашего DBA). Встроенный Postgres: только пилоты и ознакомление |
| Кэш             | Встроенный Valkey (по умолчанию, подходит для продакшена) или ваш собственный Redis 7.2+ / Valkey                                                                           |
| Файловое хранилище | Любое S3-совместимое хранилище. Проверено на DigitalOcean Spaces и RustFS; AWS S3 и другие S3-совместимые сервисы должны работать, но не проверялись. Хранилище в бандл не входит |
| Браузеры        | Актуальные Chrome, Edge, Firefox и Safari                                                                                                                                    |
| Инструменты на сервере | `curl`, `openssl`, `tar` и `sha256sum`. Python больше не нужен                                                                                                        |

Какими должны быть серверы: [Размеры серверов](sizing.ru.md). Для пилота на
одной VM: [Чек-лист пилота](pilot-checklist.ru.md).

**Подключения к базе данных: только напрямую или в режиме session.**
Подключайте приложение к Postgres напрямую или через пулер в режиме
**session**. Пулеры в режиме transaction (PgBouncer с
`pool_mode=transaction`, пул «transaction» у провайдера) не поддерживаются:
приложение кэширует подготовленные запросы и задаёт таймауты своих ролей
(`DB_STATEMENT_TIMEOUT`, `DB_LOCK_TIMEOUT`,
`DB_IDLE_IN_TRANSACTION_TIMEOUT`) как параметры при открытии подключения. Ни
то, ни другое не работает через пулер в режиме transaction.

### Что понадобится

- Linux-сервер, соответствующий матрице выше, с доступом root или sudo
- `docker compose version` показывает 2.20 или новее
- Три имени хоста, направленных на IP вашего сервера (или на ваш
  реверс-прокси), по одному на аудиторию (раздел 1), например:
  - `crm.yourcompany.com` для CRM
  - `int.yourcompany.com` для интеграций
  - `admin.yourcompany.com` для панели супер-админа и Grafana
- Ваш **лицензионный ключ** (присылается отдельно, при подписании контракта)
- Способ отправлять email: аккаунт Mailgun или учётные данные SMTP любого
  провайдера (ваш почтовый сервер, Amazon SES, SendGrid, Postmark, ...)
- **S3-совместимый бакет** и ключ доступа к нему (ниже)
- **Внешний Postgres 17 или новее** для продакшена (ниже)
- **Зашифрованный диск** на сервере (шифрование данных на диске; шифрование
  дисков вашего облачного провайдера подходит)

Для скачивания релиза и загрузки образов **не нужны** аккаунт GitHub, токен
или какие-либо другие учётные данные.

Для установки не нужны учётные данные интеграций (Mailgun для общения с
игроками, телефония, SMS, чат, WhatsApp). Они вводятся позже, для каждого
проекта, в настройках проекта внутри CRM.

### Подготовка файлового хранилища

Сделайте это до запуска установщика: он спрашивает эти значения.

1. **Создайте бакет** у своего провайдера. Оставьте его **приватным**: без
   публичного доступа, без публичного листинга, без CDN. Player Pulse сам
   отдаёт загруженные картинки по адресу
   `https://<your CRM domain>/api/v1/public/files/...`, поэтому бакет никогда
   не должен быть доступен из интернета.
2. **Создайте ключ доступа, ограниченный этим одним бакетом**, с правами на
   чтение, запись, удаление и листинг. Не используйте ключ на весь аккаунт или
   ключ администратора: если ключ утечёт, он должен открывать только этот
   бакет.
3. **Запишите пять значений:**

   | Значение   | Пример                                                                      |
   | ---------- | --------------------------------------------------------------------------- |
   | Endpoint   | `https://fra1.digitaloceanspaces.com`, `https://s3.eu-central-1.amazonaws.com` |
   | Регион     | `fra1` (Spaces), `eu-central-1` (AWS)                                       |
   | Бакет      | `player-pulse-files`                                                        |
   | Access key | из шага 2                                                                   |
   | Secret key | из шага 2                                                                   |

   Endpoint — это только адрес API провайдера, **без** имени бакета.

#### Собственное хранилище

Если файлы должны оставаться на ваших серверах, запустите S3-совместимый
сервер сами. Мы предлагаем [RustFS](https://rustfs.com/), с которым мы
проверяем работу:

- выделите ему собственный диск или собственный сервер, с резервными копиями
  этого диска;
- зафиксируйте точную версию и обновляйте её осознанно, как базу данных;
- его обслуживаете вы: Player Pulse не включает его в бандл, не запускает и
  не обновляет.

Затем создайте бакет и ключ доступа, как описано выше, и укажите его адрес как
endpoint.

### База данных

Player Pulse нужен **Postgres 17 или новее**. Для продакшена используйте
**внешний Postgres**: управляемый Postgres облачного провайдера
(DigitalOcean, AWS RDS, Google Cloud SQL, Azure Database for PostgreSQL
Flexible Server, ...) или ваш собственный под управлением вашего DBA. Он
отвечает за резервные копии, восстановление на момент времени и высокую
доступность.

В бандле есть и контейнер Postgres (профиль `bundled-db`). Он предназначен
**для пилотов и ознакомления**: одна копия данных на одном диске, без
восстановления на момент времени и без высокой доступности. Чтобы позже
перевести установку со встроенной базой на внешний Postgres, см.
[Переход со встроенной базы данных на внешний Postgres](backups.ru.md#переход-со-встроенной-базы-данных-на-внешний-postgres).

#### Подготовка управляемой базы данных

Сделайте это до запуска установщика: он спрашивает эти значения.

1. **Создайте базу данных** (например, `player_pulse`) под
   пользователем-администратором провайдера (см. таблицу ниже). Этот
   пользователь должен быть владельцем базы данных. Например, в `psql`,
   подключённом под пользователем-администратором:
   `CREATE DATABASE player_pulse;`
2. **Разрешите IP этого сервера** в файрволе провайдера («trusted sources»,
   «authorized networks» или похожее).
3. **Скачайте сертификат CA провайдера** на этот сервер (см. таблицу).
   Приложение подключается по TLS и проверяет по нему сертификат сервера
   (`DB_SSLMODE=verify-full`).
4. **Включите автоматические резервные копии и восстановление на момент
   времени**, если они не включены по умолчанию.

| Провайдер               | Пользователь-администратор (`DB_ADMIN_USER`) | Порт по умолчанию | Сертификат CA                                         |
| ----------------------- | ---------------------------------------- | -----------: | ------------------------------------------------------------- |
| DigitalOcean            | `doadmin`                                |        25060 | «Download CA certificate» в параметрах подключения кластера  |
| AWS RDS                 | master user, которого вы задали для инстанса |      5432 | глобальный бандл AWS, `global-bundle.pem`                     |
| Google Cloud SQL        | `postgres`                               |         5432 | server CA инстанса, `server-ca.pem`                           |
| Azure (Flexible Server) | server admin, которого вы задали для сервера |      5432 | цепочка до публичных CA: используйте `system` вместо файла    |

Установщик копирует файл CA в `certs/db-ca.crt` (CA для Redis — в
`certs/redis-ca.crt`) и записывает `DB_CA_CERT=certs/db-ca.crt` в `.env`.
`certs/` монтируется в контейнеры только на чтение по тому же
относительному пути, поэтому одно и то же значение работает и на сервере, и
внутри контейнеров. Если сертификат провайдера выстраивает цепочку до
публичного CA, используйте `system` вместо файла.

Пароль пользователя-администратора спрашивается один раз, пока установщик
создаёт роли базы данных (или читается из переменной окружения
`PGPASSWORD`), и никогда не сохраняется. Само приложение никогда не
подключается под пользователем-администратором, только под своими ролями
(см. «Доступ к базе данных» в разделе 7). Настройка ролей проверяет, что на
сервере Postgres 17 или новее и что доступны расширения `pg_trgm` и
`btree_gist`, и останавливается с понятным сообщением, если это не так.

Пользователь-администратор также должен уметь выдавать встроенную роль
`pg_monitor` роли `pp_monitor` — роли только для чтения профиля мониторинга.
Если он не может, настройка ролей останавливается с сообщением
`... can't grant pg_monitor to pp_monitor` («не удаётся выдать pg_monitor
роли pp_monitor») и ничего не меняет. Спросите у провайдера, как выдать
`pg_monitor`, или выдайте её пользователю-администратору `WITH ADMIN OPTION`
под суперпользователем, затем запустите шаг снова.

Настройки базы данных в `.env` (`install.sh` записывает их за вас):

| Ключ                     | Внешняя база данных                                 | Встроенная база данных    |
| ------------------------ | --------------------------------------------------- | ------------------------- |
| `DB_HOST`, `DB_PORT`     | от вашего провайдера                                | пусто                     |
| `DB_NAME`                | созданная вами база данных                          | `player_pulse`            |
| `DB_SSLMODE`             | `verify-full`                                       | пусто                     |
| `DB_CA_CERT`             | `certs/<file>` или `system` для публичного CA       | пусто                     |
| `DB_ADMIN_USER`          | пользователь-администратор провайдера, создавший базу данных | пусто            |
| `DB_USER`, `DB_PASSWORD` | пусто                                               | суперпользователь контейнера |

Пустой `DB_HOST` означает встроенный контейнер: тогда `COMPOSE_PROFILES`
включает `bundled-db`.

#### Valkey (или ваш собственный Redis)

Valkey хранит только лимиты запросов и кэши и сохраняет их на диск
(append-only file). Ничего в нём не требует резервного копирования.
Встроенный контейнер Valkey (профиль `bundled-redis`) используется по
умолчанию и **подходит для продакшена**.

Собственный Redis 7.2+ или Valkey — по желанию (`--redis=managed`).
Разрешите IP этого сервера в его файрволе, затем укажите установщику хост,
порт, имя пользователя (только если провайдер его использует), пароль и
настройку TLS. В `.env` это `REDIS_HOST`, `REDIS_PORT`, `REDIS_USERNAME`,
`REDIS_PASSWORD`, `REDIS_TLS` (`true` для управляемого) и `REDIS_CA_CERT`
(`certs/<file>` или пусто, если сертификат провайдера выстраивает цепочку до
публичного CA). Пустой `REDIS_HOST` означает встроенный контейнер: тогда
`COMPOSE_PROFILES` включает `bundled-redis`.

#### Бюджет подключений

Каждый сервис приложения держит собственный пул подключений к базе данных.
Значения по умолчанию:

| Сервис      |    До |
| ----------- | ----: |
| `api`       |    10 |
| `connector` |     5 |
| `webhooks`  |     4 |
| `worker`    |    20 |
| `import`    |     6 |
| `whatsapp`  |    10, плюс до 10 для хранилища сессий (`WHATSAPP_DB_MAX_CONNS`) |

`migrate` и `tools` ненадолго подключаются во время установки, обновления
или проверки, `backup_upload` — раз в сутки, а `postgres_exporter` профиля
мониторинга держит несколько подключений под `pp_monitor`.

Держите общее число **ниже лимита подключений вашей базы данных**, с запасом
для собственных административных сессий. У управляемых тарифов лимиты часто
небольшие: проверьте свой. `DB_MAX_CONNS` в `.env` переопределяет размер пула
**всех** сервисов сразу; задавайте его только чтобы уменьшить общее число,
затем выполните `docker compose -f docker-compose.on-premise.yml up -d`.
Версия 1.7 записывала в `.env` строку `DB_MAX_CONNS=10`; обновление до 1.8.0
удаляет её, и действуют значения по умолчанию из таблицы выше (любое другое
заданное вами значение остаётся). Встроенная база данных допускает `PG_MAX_CONNECTIONS` подключений (по
умолчанию 150).

#### Фоновые задачи

`worker` выполняет фоновые задачи CRM из очередей в базе данных: отправки,
звонки, начисление бонусов, кампании и периодические задачи. `whatsapp`
выполняет очереди WhatsApp. Значения по умолчанию подходят для размеров S и
M; меняйте их, только когда дашборд **App: Jobs and queues** показывает
ожидающие задачи, а у базы данных есть запас
([Мониторинг](monitoring.ru.md#фоновые-задачи)). Ключи перечислены,
закомментированными со значениями по умолчанию, в `.env.example`; в `.env`
их нет, пока вы их не добавите:

| Ключ                             | По умолчанию | Что задаёт                                                      |
| -------------------------------- | -----------: | --------------------------------------------------------------- |
| `RIVER_INTERACTIVE_WORKERS`      |           20 | сколько задач, запущенных пользователями, одновременно: отправки, звонки |
| `RIVER_GRANT_WORKERS`            |           20 | сколько начислений бонусов одновременно                         |
| `RIVER_BULK_WORKERS`             |           10 | сколько задач кампаний и пакетов одновременно                   |
| `RIVER_MAINTENANCE_WORKERS`      |           12 | сколько задач обслуживания одновременно                         |
| `RIVER_SWEEP_WORKERS`            |            4 | сколько периодических задач одновременно                        |
| `RIVER_WHATSAPP_CONTROL_WORKERS` |            5 | сколько задач сессий WhatsApp одновременно (`whatsapp`)         |
| `RIVER_WHATSAPP_MESSAGE_WORKERS` |           32 | сколько сообщений WhatsApp одновременно (`whatsapp`)            |
| `RIVER_COMPLETED_RETENTION`      |         336h | сколько хранятся завершённые задачи (14 дней)                   |
| `RIVER_FAILED_RETENTION`         |        2160h | сколько хранятся неудачные или отменённые задачи (90 дней)      |
| `RIVER_POLL_ONLY`                |        false | оставьте `false` (ниже)                                         |

Чтобы изменить ключ, добавьте `KEY=value` в `.env` и выполните
`docker compose -f docker-compose.on-premise.yml up -d`.

Больше одновременных задач требует больше подключений к базе данных, а у
`worker` и `whatsapp` уже есть свои пулы (таблица выше). `DB_MAX_CONNS` —
не способ дать больше одному сервису: он задаёт пул **каждого** сервиса
приложения сразу, поэтому 6 × его значение плюс `WHATSAPP_DB_MAX_CONNS`
должны оставаться ниже лимита базы данных. На встроенной базе данных сначала
поднимите `PG_MAX_CONNECTIONS`.

Оставьте `RIVER_POLL_ONLY` равным `false`. При поддерживаемом подключении
(прямое или в режиме сессии, см. «Подключения к базе данных» в матрице
поддержки выше) база данных сразу сообщает `worker` и `whatsapp` о новой
задаче. С `true` они находят новые задачи опросом, примерно на секунду
позже.

**Лимиты отправки провайдеров задаются не в `.env`.** У каждой интеграции
свой лимит в секунду, который задаётся в CRM в настройках интеграции
(настройки проекта). Установите его таким, какой допускает ваш провайдер.

---

## 3. Получение файлов

Устанавливайте из архива релиза нужной версии, опубликованного на
[странице релизов](https://github.com/Moai-Team-LLC/player-pulse-on-premise/releases).
Сам репозиторий нужен, чтобы читать скрипты; `git clone` больше не способ
установки.

Задайте устанавливаемую версию, затем скачайте архив и файл с его
контрольной суммой:

```bash
VERSION=1.8.0
curl -fLO "https://github.com/Moai-Team-LLC/player-pulse-on-premise/releases/download/v${VERSION}/player-pulse-${VERSION}.tar.gz"
curl -fLO "https://github.com/Moai-Team-LLC/player-pulse-on-premise/releases/download/v${VERSION}/SHA256SUMS"
```

Проверьте архив по контрольной сумме:

```bash
sha256sum -c --ignore-missing SHA256SUMS
```

Команда должна вывести `player-pulse-<version>.tar.gz: OK`. Что-то другое
означает, что файл скачался повреждённым: скачайте его заново.

По желанию проверьте через `cosign`, что файлы собраны нашим workflow
релиза: см. [Проверка релиза](distribution.ru.md#проверка-релиза).

Распакуйте его в **каталог установки**, например `/opt/player-pulse`. Там
живут `.env` и всё, что создают скрипты, а обновления выполняются на месте,
поэтому выберите окончательное место сразу и не меняйте его: имя папки — это
ещё и имя проекта Docker Compose.

```bash
sudo mkdir -p /opt/player-pulse && sudo chown "$USER" /opt/player-pulse
tar -xzf "player-pulse-${VERSION}.tar.gz" --strip-components=1 -C /opt/player-pulse
cd /opt/player-pulse
```

**На сервере нет интернета?** Используйте вместо этого офлайн-бандл: см.
«Офлайн-установка» в разделе 4.

---

## 4. Запуск установщика

### Сначала проверьте готовность (необязательно)

`install.sh` запускает эту проверку автоматически первым шагом, но её можно
запустить и отдельно, в любое время, даже за несколько дней до установки:

```bash
./preflight.sh --domain=crm.yourcompany.com --integrations-domain=int.yourcompany.com --super-admin-domain=admin.yourcompany.com
```

Она проверяет:

- операционную систему по матрице поддержки, архитектуру CPU, Docker Engine и
  плагин Compose, а также инструменты (`openssl`, `curl`, `tar`,
  `sha256sum`);
- что реестр образов доступен (пропускается с `--offline`);
- свободное место там, где Docker хранит данные (рекомендуется 40 GB), и
  память (рекомендуется 8 GB);
- DNS для переданных имён хостов и включён ли файрвол хоста;
- что WhatsApp (`web.whatsapp.com` на порту 443) доступен;
- конфликты портов и не открывает ли `BIND_ADDRESS` порты приложения наружу;
- оставшиеся контейнеры от предыдущей попытки;
- с `--db-host=` / `--redis-host=` или когда `.env` уже существует — что
  внешние база данных и Redis доступны, и их настройки TLS;
- когда `.env` уже существует — что ваш endpoint S3 и ваш сервер Mailgun или
  SMTP доступны.

Она выводит все найденные проблемы за один проход, а не останавливается на
первой. Она только читает: ничто из того, что она делает, не меняет вашу
систему. Если вы уже знаете свои нестандартные порты, передайте их так же, как
передали бы `install.sh`:

```bash
./preflight.sh --api-port=8080 --grafana-port=3012
```

Код выхода 0, если ничего не блокирует, и 1, если сначала нужно исправить
что-то критическое (предупреждения никогда не блокируют).

### Запуск установщика

Запустите установщик из распакованной папки и ответьте на вопросы:

```bash
./install.sh
```

Установщик спросит (вопросы выводятся на английском, как в первом столбце):

| Вопрос                                                                   | Что ввести                                                                                                     |
| ------------------------------------------------------------------------ | -------------------------------------------------------------------------------------------------------------- |
| Domain for the main CRM                                                  | например, `crm.yourcompany.com`                                                                                |
| Domain for integrations                                                  | например, `int.yourcompany.com`: Connector API и вебхуки провайдеров                                           |
| Domain for the super admin panel                                         | например, `admin.yourcompany.com`: здесь же работает Grafana                                                   |
| License key                                                              | Выдаётся при подписании контракта (ввод скрыт). Читается при первом запуске, затем хранится в базе данных: позже продлевайте его в панели супер-админа (раздел 9, «Лицензия») |
| Mail provider                                                            | `mailgun` или `smtp`                                                                                           |
| _(if mailgun)_ Mailgun domain, API key, region                           | Из панели Mailgun: регион — `us` или `eu`                                                                      |
| _(if smtp)_ SMTP host, port, username, password                          | От вашего почтового провайдера                                                                                 |
| Sender email address                                                     | Адрес «от кого» в письмах сброса пароля и приглашениях                                                         |
| Email for the initial super admin account                                | Это будет ваш первый логин                                                                                     |
| S3 endpoint, region, bucket, access/secret key                           | Пять значений из «Подготовки файлового хранилища» в разделе 2                                                  |
| Database                                                                 | `managed` (по умолчанию) для вашего внешнего Postgres или `bundled` для пилотов и ознакомления                 |
| _(if managed)_ host, port, name, admin user                              | От вашего провайдера: см. «Подготовку управляемой базы данных» в разделе 2                                     |
| _(if managed)_ CA certificate                                            | Путь к скачанному файлу CA или `system`, если сертификат выстраивает цепочку до публичного CA                  |
| _(if managed)_ admin user's password                                     | Спрашивается один раз, пока создаются роли базы данных (ввод скрыт), никогда не сохраняется                    |
| Redis                                                                    | `bundled` (по умолчанию: встроенный Valkey, подходит для продакшена) или `managed` для вашего Redis / Valkey   |
| _(if managed Redis)_ host, port, username, password, TLS, CA certificate | От вашего провайдера; файл CA необязателен (пусто для публичного CA)                                           |
| Turn on monitoring? `[Y/n]`                                              | Enter — да: метрики, логи, Grafana и оповещения на этом сервере (около 1,5 GB памяти). См. [Мониторинг](monitoring.ru.md) |
| _(monitoring)_ Email for alerts                                          | Куда отправлять оповещения; Enter берёт email супер-админа                                                     |
| _(monitoring)_ Watchdog URL                                              | Необязательно: см. «Watchdog» в [Мониторинге](monitoring.ru.md). Enter — пропустить                             |
| _(monitoring, mailgun)_ Mailgun SMTP login                               | Grafana отправляет письма с оповещениями только по SMTP: SMTP-логин вашего домена Mailgun, затем его хост, порт и пароль. Enter — пропустить: оповещения по email останутся выключены |
| Host ports                                                               | Нажмите Enter, чтобы принять показанные значения по умолчанию, или введите другой порт при конфликте (см. «Порты» ниже) |

При `MAIL_PROVIDER=smtp` почта для оповещений использует настройки SMTP
установки, и больше ничего не спрашивается.

Секретные значения (лицензионный ключ, API-ключи, пароли, secret key S3) не
отображаются на экране при вводе.

### Порты

Каждый сервис слушает порт хоста на `BIND_ADDRESS` (по умолчанию
`127.0.0.1`): доступен с самого сервера (вашему реверс-прокси), никогда
напрямую из интернета. Во время вопросов нажмите Enter, чтобы принять значение
по умолчанию, или переопределите любой порт (в ответе на вопрос или
соответствующим флагом), если он конфликтует с чем-то, что уже работает на
сервере.

| Сервис      | По умолчанию | Флаг           |
| ----------- | ------: | ------------------- |
| API         |    8000 | `--api-port=`       |
| Connector   |    8001 | `--connector-port=` |
| Webhooks    |    8002 | `--webhooks-port=`  |
| Frontend    |    3000 | `--frontend-port=`  |
| Super admin |    3001 | `--superadmin-port=` |
| Grafana     |    3002 | `--grafana-port=`   |

Порты 8003, 8004 и 8005 тоже заняты: сервис `webhooks` отвечает и на них,
поэтому реверс-прокси, настроенный для 1.7, продолжает работать (раздел 6).
Все порты должны быть уникальными; `install.sh` проверяет это и отказывается
продолжать, если два порта совпадают.

### Что делает установщик

1. Запускает `./preflight.sh` с переданными значениями и останавливается, ничего
   не меняя, если что-то критическое не в порядке
2. Генерирует все внутренние секреты (пароли ролей базы данных, ключи
   подписи, ключи шифрования, пароль администратора Grafana)
3. Записывает `.env`, доступный для чтения только вашему пользователю, и
   копирует файлы сертификатов CA в `certs/`
4. Загружает Docker-образы (или загружает их из офлайн-бандла)
5. Создаёт роли базы данных (см. «Доступ к базе данных» в разделе 7). Для
   внешней базы данных именно здесь он спрашивает пароль
   пользователя-администратора
6. Выполняет проверки (`player-pulse doctor`) настроек, базы данных, Valkey,
   хранилища и ключей до любой миграции. Проблема останавливает установку
   здесь. Предупреждения на новой базе данных ожидаемы (схемы ещё нет, ключи
   ещё не сохранены), и установка продолжается
7. Выполняет миграции базы данных отдельным шагом и создаёт супер-админа
8. Задаёт за вас `TRUSTED_PROXIES` (раздел 6), затем запускает все сервисы и
   ждёт, пока каждый сервис не сообщит, что он здоров (до 5 минут)
9. Проверяет, что каждый сервис отвечает на этой версии (`player-pulse
   verify`), и ещё раз запускает doctor по всем областям: сводка говорит,
   прошёл ли он
10. Переносит начальный пароль супер-админа из `.env` в файл
    `initial-admin-password`, доступный для чтения только вам (раздел 5)
11. Просит **скопировать `.env` с этого сервера** и ввести `copied`, когда
    это сделано (раздел 5)
12. Записывает версию бандла в `.bundle_version` и выводит ваш логин, порты,
    ночное резервное копирование (встроенная база данных) и следующие шаги

Если он упал на полпути, **не запускайте его заново с нуля**: ваши секреты
уже сгенерированы и сохранены. Вместо этого выполните `./install.sh --resume`:
он продолжит с того места, где остановился, ничего не генерируя заново.

Проверки выводят по строке на проверку с кодом, например `PP-DB-003`: что
значит каждый код и что делать, описано в [Кодах проверок](checks.ru.md).
Когда проверка даёт предупреждение там, где установщик может спросить
(установка на мёртвый сервер, ниже), он показывает отчёт и спрашивает
«Continue? [Y/n]» (продолжить?): предупреждения не мешают CRM работать, но
сначала прочитайте их. С `--non-interactive` установка продолжается.

### Флаги

У каждого вопроса есть флаг. Передайте значения флагами, и скрипт не будет их
спрашивать. Полный список (его же показывает `./install.sh --help`):

```
Usage: ./install.sh [flags]

Runs interactively by default, prompting for anything not passed as a flag.
Pass all required flags plus --non-interactive --env-copied to run without questions.

  --domain=...                   Domain for the main CRM (staff; may be VPN-only)
  --super-admin-domain=...       Domain for the super admin panel and Grafana (internal only)
  --integrations-domain=...      Domain for integrations: the Connector API and provider
                                 webhooks (public, or allow-listed)
  --license=...                  License key (provided at contract signing)

  --mail-provider=mailgun|smtp   Which mail provider to use

  --mailgun-domain=...           Mailgun domain
  --mailgun-api-key=...          Mailgun API key
  --mailgun-region=us|eu         Mailgun account region — check your Mailgun dashboard

  --smtp-host=...                SMTP server host
  --smtp-port=...                SMTP server port (defaults to 587 if left blank interactively)
  --smtp-username=...            SMTP username
  --smtp-password=...            SMTP password

  --mail-sender=...              Sender email, e.g. "Your Company <noreply@yourcompany.com>"
  --cors-origins=...             Optional, derived from the CRM and super admin domains if omitted
  --super-admin-email=...        Email for the initial super admin account

  --s3-endpoint=...              S3 API endpoint without the bucket, e.g. https://fra1.digitaloceanspaces.com
  --s3-region=...                S3 region, e.g. fra1 (Spaces), eu-central-1 (AWS), auto (R2)
  --s3-bucket=...                S3 bucket name (create it first, keep it private)
  --s3-access-key=...            S3 access key for that bucket
  --s3-secret-key=...            S3 secret key for that bucket

  --database=managed|bundled     Your managed Postgres 17+ (default), or the bundled
                                 container for pilots and evaluation
  --db-host=...                  Managed: database host
  --db-port=...                  Managed: database port
  --db-name=...                  Database name (defaults to player_pulse). Managed: create
                                 it first as the admin user below
  --db-admin-user=...            Managed: the provider's admin user that created the database
                                 (doadmin, postgres, ...). Its password is asked once, or read
                                 from PGPASSWORD, and never stored
  --db-ca-cert=...               Managed: path to the provider's CA certificate file, or
                                 "system" when its certificate chains to a public CA

  --redis=bundled|managed        The bundled Valkey (default), or your own Redis / Valkey
  --redis-host=...               Your own: Redis / Valkey host
  --redis-port=...               Your own: Redis / Valkey port
  --redis-username=...           Your own: username, if your provider uses one
  --redis-password=...           Your own: password
  --redis-tls=true|false         Your own: connect over TLS (defaults to true)
  --redis-ca-cert=...            Your own, with TLS: path to the provider's CA certificate
                                 file; leave out when its certificate chains to a public CA

  --monitoring=yes|no            Metrics, logs, Grafana and alerts (defaults to yes)
  --alert-email=...              Where alerts are emailed (defaults to the super admin email)
  --watchdog-url=...             Optional: an external URL Grafana pings while alerting works
  --alert-smtp-host=...          MAIL_PROVIDER=mailgun with monitoring: the Mailgun SMTP host
                                 (defaults to smtp.mailgun.org)
  --alert-smtp-port=...          ... its port (defaults to 587)
  --alert-smtp-user=...          ... the Mailgun SMTP login of your domain
  --alert-smtp-password=...      ... its password
  --alert-smtp=skip              No alert email: alerts show only in Grafana

  --api-port=...                 Host port for the API (defaults to 8000)
  --connector-port=...           Host port for the connector (defaults to 8001)
  --webhooks-port=...            Host port for the webhooks service (defaults to 8002)
  --frontend-port=...            Host port for the CRM frontend (defaults to 3000)
  --superadmin-port=...          Host port for the super admin panel (defaults to 3001)
  --grafana-port=...             Host port for Grafana (defaults to 3002)
  --registry=...                 Optional: your own registry mirror that holds the same
                                 repositories and tags (defaults to ghcr.io/moai-team-llc)

  --offline=<file>               Install from the offline bundle (player-pulse-<version>-offline.tar):
                                 its images are loaded instead of pulled
  --existing-env=<path>          Dead server: set up this new server from the saved .env of the
                                 old one. No prompts, and no secret is generated or changed.
                                 External Postgres: the data stays there. Bundled database:
                                 add --restore-dump
  --restore-dump=<file>          Dead server on the bundled database, with --existing-env (or
                                 --resume of such an install): the latest dump you kept (a
                                 backups/pre-update-*.dump or a nightly dump), restored by
                                 ./restore.sh. A failed restore is retried with
                                 ./restore.sh --dump <file>, not --resume
  --secrets-file=<path>          Read the secret values from this file (mode 0600, KEY=value lines)
                                 instead of their flags, which every user on the server can see
                                 in the process list. Keys: LICENSE_KEY, MAILGUN_API_KEY,
                                 SMTP_PASSWORD, S3_SECRET_KEY, REDIS_PASSWORD, ALERT_SMTP_PASSWORD
  --env-copied                   Confirms that .env is copied off this server (for runs
                                 without questions)
  --non-interactive              Never ask; a missing value stops the install
  --resume                       Reuse an existing .env instead of generating a new one
                                 (use this to retry after a failed first-time install)

  --help, -h                     Show this message and exit
```

`--registry` — для вашего собственного зеркала реестра: см.
[Распространение](distribution.ru.md#образы-и-зеркала-реестра).

В `--mail-sender` можно указать отображаемое имя (`"Your Company <noreply@yourcompany.com>"`).
Письма-оповещения Grafana принимают только чистый адрес, поэтому установщик
записывает то, что внутри `<...>`, в `ALERT_SMTP_FROM` в `.env`, и Grafana
использует его.

Пример полностью неинтерактивного запуска. Секреты лежат в файле, который
читаете только вы, а не в командной строке (значение флага видно в `ps` всем
пользователям сервера, пока работает установщик, и остаётся в истории
оболочки и в логах CI):

```bash
(umask 077; cat > ./install-secrets) <<'EOF'
LICENSE_KEY=<your-license>
SMTP_PASSWORD=...
S3_SECRET_KEY=...
EOF
./install.sh --non-interactive --env-copied --secrets-file=./install-secrets \
  --domain=crm.yourcompany.com --integrations-domain=int.yourcompany.com \
  --super-admin-domain=admin.yourcompany.com \
  --mail-provider=smtp --smtp-host=... --smtp-port=587 \
  --smtp-username=... --mail-sender="Your Company <noreply@yourcompany.com>" \
  --super-admin-email=you@yourcompany.com \
  --s3-endpoint=https://fra1.digitaloceanspaces.com --s3-region=fra1 --s3-bucket=player-pulse-files \
  --s3-access-key=... \
  --database=managed --db-host=... --db-port=25060 --db-name=player_pulse \
  --db-admin-user=doadmin --db-ca-cert=./ca-certificate.crt --redis=bundled \
  --monitoring=yes --alert-email=ops@yourcompany.com
```

При запуске без вопросов (`--non-interactive` или без терминала) вопросы
принимают значение по умолчанию или остаются пустыми, а отсутствие
обязательного значения останавливает установку до каких-либо изменений.
`--env-copied` там обязателен, потому что установщик не может попросить вас
подтвердить копию `.env`: скопируйте `.env` с сервера сразу после установки
(раздел 5).

Пароль администратора внешней базы данных всё равно нужен, пока создаются
роли. Для запуска совсем без вопросов сначала положите его в `PGPASSWORD`,
так, чтобы он не отображался на экране и не попал в историю:

```bash
read -rs PGPASSWORD && export PGPASSWORD
```

Секретные флаги (`--license`, `--smtp-password`, `--mailgun-api-key`,
`--s3-secret-key`, `--redis-password`, `--alert-smtp-password`) работают, но
их значения видны в `ps` всем локальным пользователям, пока работает
установщик, и попадают в историю оболочки. Используйте `--secrets-file`: он
берёт те же значения из файла (режим 0600, по одной строке `KEY=value`), или
не передавайте их в интерактивном запуске и вводите в ответ на вопросы.
Удалите файл с секретами, когда установка закончится.

### Офлайн-установка

«Офлайн» значит, что сервер не может достучаться до GitHub, ghcr.io или
Docker Hub. Ваши собственные провайдеры (база данных, S3, почта, игровая
платформа, WhatsApp) по-прежнему должны быть доступны.

На машине с интернетом скачайте со страницы релиза офлайн-бандл нужной
версии и файл с его контрольной суммой, проверьте его и скопируйте оба файла
на сервер:

```bash
VERSION=1.8.0
curl -fLO "https://github.com/Moai-Team-LLC/player-pulse-on-premise/releases/download/v${VERSION}/player-pulse-${VERSION}-offline.tar"
curl -fLO "https://github.com/Moai-Team-LLC/player-pulse-on-premise/releases/download/v${VERSION}/SHA256SUMS-offline"
sha256sum -c SHA256SUMS-offline
```

Офлайн-бандл содержит архив релиза, все образы всех профилей (`images.tar`) и
`SHA256SUMS` для обоих. На сервере достаньте из него архив, распакуйте его и
установите с `--offline`:

```bash
VERSION=1.8.0
cd /root
tar -xf "player-pulse-${VERSION}-offline.tar" "player-pulse-${VERSION}.tar.gz"
sudo mkdir -p /opt/player-pulse && sudo chown "$USER" /opt/player-pulse
tar -xzf "player-pulse-${VERSION}.tar.gz" --strip-components=1 -C /opt/player-pulse
cd /opt/player-pulse
./install.sh --offline="/root/player-pulse-${VERSION}-offline.tar"
```

(`/root` обозначает место, куда вы скопировали офлайн-бандл.)

Установщик проверяет все контрольные суммы в бандле и то, что это бандл его
собственной версии, затем загружает образы из бандла вместо скачивания. Он
также записывает `RELEASE_CHECK=off` в `.env`. Чтобы повторить неудачную
офлайн-установку, выполните `./install.sh --resume` (будут использованы уже
загруженные образы) или `./install.sh --resume --offline=<file>`, чтобы
загрузить их снова.

Подробнее об офлайн-установке и обновлениях:
[Распространение](distribution.ru.md#офлайн-установка-и-обновления).

### Мёртвый сервер: новый сервер для существующей установки

Когда сервер потерян, поднимите новый сервер с `.env`, который вы сохранили
(раздел 5). Вопросов нет, и ни один секрет не генерируется и не меняется.
Два случая:

- **Внешний Postgres** (`DB_HOST` задан в сохранённом `.env`): база данных и
  файлы в S3 — существующие; шаги ниже.
- **Встроенная база данных:** её данные были на потерянном диске. Новый
  сервер поднимается из сохранённого `.env` и последнего дампа (ночного дампа
  из вашего бакета или сохранённого дампа перед обновлением), который
  восстанавливает `./restore.sh`.
  Добавьте `--restore-dump=<dump>` к команде в шаге 3. Полные шаги:
  [Мёртвый сервер (встроенная база данных)](backups.ru.md#мёртвый-сервер-встроенная-база-данных).

1. Подготовьте новый сервер, как в разделах 2 и 3, с **той же версией**, что
   работала на старом сервере. Чтобы перейти на более новую версию, сначала
   установите эту же версию, затем запустите `./update.sh <version>`:
   обновление делает точку восстановления или спрашивает про ваше
   восстановление на момент времени, а этот установщик — нет. (Он отказывается
   ставить сборку, чьи миграции базы данных требуют остановки приложения, на
   базе, где их ещё не было.) Разрешите IP нового сервера в файрволе базы
   данных и провайдера Redis.
2. Скопируйте сохранённый `.env` на новый сервер (например, в
   `/root/saved.env`, доступный для чтения только вам), а файлы сертификатов
   CA, которые в нём указаны, — в `certs/` распакованной папки:

   ```bash
   mkdir -p certs && cp /root/saved-certs/db-ca.crt certs/ && chmod 644 certs/db-ca.crt
   ```

3. Запустите установщик с сохранённым файлом:

   ```bash
   ./install.sh --existing-env=/root/saved.env
   ```

   Для сервера без интернета добавьте `--offline=<file>`.

Сначала установщик проверяет сохранённый файл: он должен быть с сервера, на
котором работала версия 1.8.0 или новее, а сохранённому файлу без `DB_HOST`
(встроенная база данных) нужен `--restore-dump`. На внешней базе данных он
читает её состояние (`player-pulse migrate status`) и ничего не меняет, если
в базе данных нет схемы, миграция остановилась на полпути или база данных
новее этого бандла. Он запускает doctor, прежде чем что-либо запустить; при
предупреждениях показывает их и спрашивает, продолжать ли. Он задаёт
`TRUSTED_PROXIES` и `DOCKER_ROOT_DIR` по значениям этого сервера, если там
были значения старого, и выводит, что изменил. Затем направьте DNS (или ваш
реверс-прокси) на новый сервер и настройте реверс-прокси, как в разделе 6.

Серверу, который можно вернуть из снимка его диска, ничего из этого не
нужно: см. [Резервные копии и восстановление](backups.ru.md).

### Когда установщик закончил

В конце он выводит следующие шаги:

1. реверс-прокси и сертификаты (раздел 6);
2. файрвол (раздел 7);
3. создание вашего тенанта в панели супер-админа. Для установки с одним
   тенантом укажите в качестве домена тенанта имя хоста CRM (`BASE_DOMAIN`),
   и больше никакой работы с DNS или прокси для него не нужно (раздел 9).

---

## 5. Важные шаги после установки

Установщик выводит их в конце. Не пропускайте их.

### Храните копию `.env` вне сервера

В `.env` все секреты вашей установки, включая `PII_MASTER_KEY`, которым
шифруются все персональные данные игроков, и ключ, которым шифруются учётные
данные интеграций, хранящиеся для каждого проекта. **Если `.env` потерян, эти
данные восстановить невозможно — ни вам, ни нам.** В резервных копиях базы
данных его нет.

Поэтому в конце установщик останавливается и просит скопировать `.env` с
этого сервера (в менеджер паролей, хранилище секретов, любое надёжное и
закрытое место) и ввести `copied`, когда это сделано. Храните копию отдельно
от резервных копий базы данных. Именно она нужна, чтобы поднять новый сервер,
если этот будет потерян (раздел 4, «Мёртвый сервер»).

### Смените начальный пароль супер-админа

Установщик выводит email супер-админа, но не пароль. Пароль лежит в файле
`initial-admin-password` в каталоге установки, доступном для чтения только
вам:

```bash
sudo cat initial-admin-password
```

Войдите с ним (раздел 8), сразу смените пароль, затем удалите файл:

```bash
rm initial-admin-password
```

Пока вы этого не сделали, `update.sh` после каждого обновления напоминает о
файле.

Установщик уже очистил `BOOTSTRAP_SUPER_ADMIN_PASSWORD=` в `.env`. Оставьте
эту строку пустой: если удалить её полностью, `update.sh` сочтёт её новой
настройкой и запишет туда новое случайное значение.

### Резервные копии

Для внешней базы данных убедитесь, что в консоли провайдера включены
автоматические резервные копии и восстановление на момент времени. На
встроенной базе данных ночное резервное копирование каждую ночь загружает
дамп в ваш бакет S3 (включено по умолчанию): проверьте его лог на следующий
день после установки, как показывает сводка установщика. Что такое полная
резервная копия и как восстанавливаться:
[Резервные копии и восстановление](backups.ru.md).

---

## 6. Настройка реверс-прокси

Реверс-прокси — **ваш**: Player Pulse его за вас не запускает. Без него ваши
имена хостов не доходят до контейнеров, и у вас нет HTTPS. Бандл содержит
конфиг nginx для трёх имён хостов, проверенный в нашем CI, и примеры для
Caddy и Traefik.

### nginx

`./proxy/render-nginx.sh` записывает конфиг из `.env` (имена хостов, порты,
`BIND_ADDRESS`, включён ли мониторинг) в `proxy/player-pulse.nginx.conf`:

```bash
./proxy/render-nginx.sh
```

Скрипт выводит следующие шаги. Выполните их на хосте с nginx, один сразу за
другим:

```bash
sudo cp proxy/player-pulse.nginx.conf /etc/nginx/conf.d/player-pulse.conf
sudo nginx -t && sudo systemctl reload nginx
sudo certbot --nginx --redirect --keep-until-expiring -d crm.yourcompany.com -d int.yourcompany.com -d admin.yourcompany.com
```

[certbot](https://certbot.eff.org/) получает сертификат для всех трёх имён
хостов, а `--redirect` перенаправляет все запросы по обычному HTTP на HTTPS.
Используйте ровно ту строку `certbot`, которую вывел скрипт: в ней ваши имена
хостов.

Что маршрутизирует конфиг:

| Имя хоста    | Путь          | Куда идёт                                                 |
| ------------ | ------------- | --------------------------------------------------------- |
| CRM          | `/`           | фронтенд CRM                                              |
| CRM          | `/api/v1`     | API (включая `/api/v1/ws`, websocket реального времени)   |
| CRM          | `/webhooks/`  | сервис webhooks: старые URL вебхуков, см. ниже            |
| интеграции   | `/webhooks/`  | сервис webhooks                                           |
| интеграции   | `/`           | Connector API                                             |
| админка      | `/`           | панель супер-админа                                       |
| админка      | `/api/v1`     | API                                                       |
| админка      | `/grafana/`   | Grafana (только при включённом мониторинге)               |

Пока Connector API или сервис webhooks не работает (например, во время
обновления, которое останавливает CRM), имя хоста интеграций отвечает `503`
с `Retry-After: 120`, поэтому ваша игровая платформа и провайдеры повторяют
запросы.

**Повторный запуск скрипта.** Запускайте его снова после изменения имён
хостов или портов в `.env` или после включения или выключения мониторинга,
затем повторяйте три шага выше. Две вещи, которые нужно знать:

- Копирование нового файла поверх старого убирает строки HTTPS, добавленные
  certbot; шаг `certbot` возвращает их. Выполняйте три шага вместе.
- Параметры вроде `--tenant-domain` не запоминаются: хост, который вы не
  передали снова, пропадает из конфига. Скрипт выводит командную строку,
  которую стоит сохранить для следующего запуска.

**Имя хоста админки — только внутреннее.** На нём работают панель
супер-админа и Grafana. Разрешите в его блоке `server` только диапазоны
адресов вашего офиса или VPN (в сгенерированном файле эти строки есть,
закомментированные):

```nginx
    allow 10.0.0.0/8;
    deny all;
```

**Это ограничивает панель админки, но не API супер-админа.** Список
разрешённых адресов защищает только имя хоста админки. Имя хоста CRM
(`BASE_DOMAIN`) проксирует весь `/api/v1`, и в этой версии супер-админ всё
ещё может войти и пользоваться API через него, если ни у одного арендатора нет
этого домена (установка с несколькими арендаторами или свежая установка, пока
домен первого арендатора не стал `BASE_DOMAIN`). С нового места входа по-прежнему
нужен код подтверждения из письма, но сетевое ограничение не действует. Если
имя хоста CRM доступно оттуда, откуда имя хоста админки недоступно, считайте
пароль супер-админа и почтовый ящик с кодом подтверждения доступными для этих
адресов и задайте надёжный уникальный пароль. В одном из следующих релизов вход
и токены супер-админа будут отклоняться на любом имени хоста, кроме
`SUPER_ADMIN_DOMAIN`.

Когда HTTPS заработает, можно также раскомментировать строку
`Strict-Transport-Security` в каждом блоке `server`.

**Собственный конфиг nginx.** Начните со сгенерированного файла. Если вы
пишете `location` вручную, дайте ему все пять строк `proxy_set_header` из
поставляемого конфига. nginx не наследует их в `location`, где задана хотя бы
одна своя, а отсутствие `Host` ломает маршрутизацию по тенантам так, что это
выглядит как случайная ошибка 404. Отсутствие `X-Forwarded-Host $host`
пропускает заголовок, присланный клиентом, а это может провести запрос мимо
списка разрешённых адресов имени хоста админки.

```nginx
        proxy_set_header Host $host;
        proxy_set_header X-Real-IP $remote_addr;
        proxy_set_header X-Forwarded-For $proxy_add_x_forwarded_for;
        proxy_set_header X-Forwarded-Proto $scheme;
        proxy_set_header X-Forwarded-Host $host;
```

Используйте в `proxy_pass` адрес `127.0.0.1`, а не `localhost`: `localhost`
может сначала разрешиться в IPv6-адрес `::1`, где ничего не слушает.

**Websocket через ваш собственный прокси.** Сервер отправляет ping каждые 25
секунд. Прокси перед `/api/v1/ws` нужны таймауты чтения и отправки не меньше
75 секунд (nginx: `proxy_read_timeout 75s; proxy_send_timeout 75s;`) и
заголовки `Upgrade` / `Connection`, как в поставляемом конфиге. Со значением
по умолчанию 60 секунд подключение реального времени обрывается каждую
минуту.

### Caddy и Traefik

`proxy/Caddyfile.example` и `proxy/traefik.example.yml` маршрутизируют те же
пути. Это примеры: замените имена хостов и порты своими из `.env`. Мы
проверяем только конфиг nginx.

Пример для Caddy, как и nginx, отвечает повторяемой ошибкой `503` с
`Retry-After: 120` на `/webhooks/` и на хосте интеграций, и на хосте CRM.
Пример для Traefik отвечает `502` (см. комментарий в начале файла): если
вашей платформе нужен `503`, используйте nginx или Caddy.

### Старые URL вебхуков

До 1.8.0 вебхуки провайдеров приходили на `/webhooks/<type>` на имени хоста
CRM, каждый на порт своего адаптера. С 1.8.0 их обслуживает имя хоста
интеграций, и URL вебхуков, которые CRM показывает в настройках интеграций,
используют его.

Старые URL продолжают работать **до первого релиза после 2027-12-31**:

- сгенерированный конфиг nginx также маршрутизирует `/webhooks/` на имени
  хоста CRM;
- сервис `webhooks` также отвечает на старых портах 8003, 8004 и 8005, а
  обновление с 1.7 задаёт `WEBHOOKS_PORT` равным старому порту Mailgun,
  поэтому конфиг nginx от 1.7 после обновления продолжает работать без
  изменений.

До этого срока переведите провайдеров на имя хоста интеграций:

1. Задайте `INTEGRATIONS_DOMAIN` в `.env` (обновление с 1.7 оставляет его
   пустым) и направьте его DNS на сервер. Если у вас было имя хоста для
   Connector API, можно использовать его: Connector API сохраняет свой адрес.
2. Снова запустите сервисы, чтобы CRM показала новые URL вебхуков:

   ```bash
   docker compose -f docker-compose.on-premise.yml up -d
   ```

3. Сгенерируйте и установите конфиг nginx: в первый раз на установке,
   обновлённой с 1.7, следуйте разделу
   [Первый сгенерированный конфиг на установке, обновлённой с 1.7](#первый-сгенерированный-конфиг-на-установке-обновлённой-с-17)
   ниже.
4. В панели каждого провайдера замените URL вебхука на тот, который теперь
   показывает CRM: тот же путь, на имени хоста интеграций. Если имя хоста
   интеграций новое, также сообщите вашей игровой платформе новый адрес
   Connector API.

### Первый сгенерированный конфиг на установке, обновлённой с 1.7

На 1.7 вы писали конфиг nginx сами. Когда вы в первый раз заменяете его
сгенерированным:

1. Задайте `INTEGRATIONS_DOMAIN` в `.env` и направьте его DNS на сервер, как
   в шаге 1 раздела [Старые URL вебхуков](#старые-url-вебхуков). Обновление
   с 1.7 оставляет его пустым, а `render-nginx.sh` отказывается работать, пока
   он пуст. Затем снова запустите сервисы
   (`docker compose -f docker-compose.on-premise.yml up -d`).
2. Сгенерируйте конфиг со **всеми доменами тенантов, которые обслуживал ваш
   старый конфиг**. До 1.8.0 каждый тенант живёт на собственном домене
   (раздел 9). Передайте `--tenant-domain=` для тенанта, который сохраняет
   свой домен, или `--redirect-from=` для того, который вы переносите на имя
   хоста CRM (раздел 9, «Перенос установки с одним тенантом на основной
   домен»). Домен, который вы не передали, не обслуживается, и сотрудники
   этого тенанта не смогут войти.

   ```bash
   ./proxy/render-nginx.sh --tenant-domain=royal.yourcompany.com
   ```

3. Уберите старый файл сайта из nginx, сохранив копию. Иначе nginx видит
   имена хостов CRM, админки и Connector дважды: он предупреждает о
   "conflicting server name" (конфликт имён серверов), обслуживает только
   первый блок, а certbot может отредактировать не тот. nginx продолжает
   обслуживать старый конфиг до перезагрузки на следующем шаге.

   ```bash
   sudo mv /etc/nginx/conf.d/<your old file>.conf /root/player-pulse-1.7.nginx.conf.bak
   ```

   (Если это ссылка в `sites-enabled/`, удалите вместо этого ссылку.)
4. Выполните три шага раздела [nginx](#nginx) выше, включая `certbot`: в
   строке, которую вывел скрипт, указаны все имена хостов, в том числе домены
   тенантов.

### `TRUSTED_PROXIES`

`TRUSTED_PROXIES` сообщает приложению, с какого адреса подключается ваш
реверс-прокси, чтобы проверки входа, лимиты запросов и журналы аудита видели
настоящие IP ваших пользователей, а не IP прокси.

**`install.sh` задаёт его за вас** — адресом шлюза сети Docker (что-то вроде
`172.18.0.1/32`). Реверс-прокси на том же сервере доходит до контейнеров
через этот шлюз, поэтому это правильное значение: делать ничего не нужно.

`127.0.0.1` здесь **не** работает, хотя nginx подключается к
`127.0.0.1:<port>`: внутри контейнеров эти подключения приходят с адреса
шлюза, а не с `127.0.0.1`.

Чтобы проверить значение или задать его вручную:

```bash
docker inspect -f '{{range .NetworkSettings.Networks}}{{.Gateway}}{{end}}' \
  "$(docker compose -f docker-compose.on-premise.yml ps -q frontend)"
```

Впишите этот адрес в `.env` как `TRUSTED_PROXIES=<the-gateway-ip>/32`, затем:

```bash
docker compose -f docker-compose.on-premise.yml up -d --force-recreate
```

### Реверс-прокси на другой машине

Если ваш реверс-прокси или балансировщик нагрузки работает на другой машине:

1. Задайте `BIND_ADDRESS` в `.env` равным приватному IP **этого** сервера
   (например, `10.0.0.5`), никогда не `0.0.0.0`.
2. Задайте `TRUSTED_PROXIES` равным IP машины с реверс-прокси, например
   `10.0.0.2/32`.
3. Убедитесь, что до портов приложения на этом адресе может достучаться
   только реверс-прокси — через приватную сеть или правило облачного
   файрвола. Docker открывает опубликованные порты в обход правил
   `ufw`/`firewalld` на самом сервере (раздел 7), поэтому один только файрвол
   хоста их **не** защищает.
4. Выполните `docker compose -f docker-compose.on-premise.yml up -d --force-recreate`.
5. Снова запустите `./proxy/render-nginx.sh`: тогда он направляет трафик на
   `BIND_ADDRESS` вместо `127.0.0.1`. Скопируйте файл на машину с прокси.

---

## 7. Файрвол и защита сервера

Из интернета серверу нужно принимать только **SSH (22), HTTP (80) и HTTPS
(443)**. Порты приложения и так слушают только `BIND_ADDRESS` (по умолчанию
`127.0.0.1`), поэтому снаружи они недоступны даже без файрвола — это касается
и старых портов вебхуков 8003–8005, и порта Grafana (`GRAFANA_PORT`, по
умолчанию 3002), до которой вы доходите через имя хоста админки. Файрвол
также закрывает всё остальное, что окажется запущено на сервере.

С `ufw` (Ubuntu/Debian):

```bash
sudo ufw default deny incoming
sudo ufw default allow outgoing
sudo ufw allow OpenSSH
sudo ufw allow 80/tcp
sudo ufw allow 443/tcp
sudo ufw enable
sudo ufw status verbose
```

Разрешите SSH **до** запуска `ufw enable`, иначе вы закроете доступ самому
себе. Если ваш облачный провайдер предлагает файрвол (security groups в AWS,
DigitalOcean Cloud Firewall, Hetzner Firewall, ...), задайте те же три правила
и там.

**Docker и `ufw`:** порты, которые публикует Docker, полностью обходят
правила `ufw`. Поэтому каждый сервис привязан к `BIND_ADDRESS` из `.env`:
`127.0.0.1`, когда реверс-прокси на этом сервере, или приватный IP этого
сервера, когда прокси на другой машине (раздел 6). Никогда не задавайте
`0.0.0.0`: это публикует порты на всех интерфейсах, и `update.sh`
предупреждает об этом. Если вы когда-нибудь добавляете свою запись `ports:`
(например, в override-файле), всегда начинайте её с `127.0.0.1:`.

Чтобы проверить с **другой** машины, что открыты только нужные порты
(замените IP на IP вашего сервера):

```bash
nc -zv -w3 <server-ip> 22 80 443        # should connect
nc -zv -w3 <server-ip> 3000-3002 8000-8005 5432 6379   # should all fail
```

"Connection refused" и "timed out" оба означают, что порт закрыт. На macOS
добавьте `-G 3`, иначе ожидание каждого закрытого порта может занять больше
минуты.

Также рекомендуется:

- **Только SSH-ключи.** Когда ваш ключ заработает, задайте
  `PasswordAuthentication no` в `/etc/ssh/sshd_config` и выполните
  `sudo systemctl reload ssh`.
- **Автоматические обновления безопасности.** На Ubuntu/Debian:
  `sudo apt install unattended-upgrades && sudo dpkg-reconfigure -plow unattended-upgrades`.
- **Держите `.env` закрытым.** `install.sh` создаёт его доступным для чтения
  только вашему пользователю: не ослабляйте это и не копируйте его туда, где
  его могут прочитать все.

Сервисы приложения работают от пользователя без прав root, на файловой
системе только для чтения и без Linux capabilities. У каждого контейнера есть
лимит памяти ([Размеры серверов](sizing.ru.md)), а его логи ротируются по
50 MB × 5 файлов.

Все сервисы, кроме этих семи, работают на файловой системе только для
чтения: `frontend` и `superadmin` (nginx пишет кэш и pid-файл), `postgres`,
`valkey`, `victoriametrics`, `victorialogs` и `grafana` (они пишут свои
данные). Проверка в CI (`.github/workflows/lint.yml`) падает, если у любого
другого сервиса пропадает `read_only` или лимит памяти.

### Доступ к базе данных

Приложение никогда не подключается к Postgres как суперпользователь базы
данных или как пользователь-администратор вашего провайдера. `install.sh`
создаёт отдельные роли через `postgres/roles.sql`, а `update.sh` поддерживает
их в актуальном состоянии:

| Роль                                    | Что может                                                                          | Кто использует                                                                                  |
| --------------------------------------- | ---------------------------------------------------------------------------------- | ----------------------------------------------------------------------------------------------- |
| `DB_ADMIN_USER` (внешняя база данных)   | пользователь-администратор вашего провайдера: создаёт и обновляет роли ниже        | `postgres/apply-roles.sh`, когда его запускают `install.sh` / `update.sh`; пароль никогда не сохраняется |
| `DB_USER` (встроенная база данных, суперпользователь) | всё, но только изнутри контейнера `postgres`, никогда по сети        | вы, для административной работы                                                                 |
| `pp_owner`                              | владеет таблицами приложения                                                       | шаг `migrate`                                                                                   |
| `pp_app`                                | читает и пишет данные; не может удалять или менять таблицы                         | сервисы приложения                                                                              |
| `pp_whatsapp`                           | только своя схема `whatsapp`                                                       | сервис `whatsapp`                                                                               |
| `pp_monitor`                            | читает статистику сервера (встроенная роль `pg_monitor`); доступа к данным нет     | `postgres_exporter` (профиль мониторинга)                                                       |

Поэтому SQL-инъекцию в приложении нельзя использовать, чтобы прочитать хэши
паролей базы данных, выполнить команды на сервере или удалить таблицы.
`roles.sql` останавливается с ошибкой, если у какой-либо роли `pp_*` есть
`SUPERUSER`, `CREATEROLE`, `CREATEDB`, `REPLICATION` или `BYPASSRLS`. Пароли
ролей передаются в базу данных только в виде SCRAM-верификаторов, вычисленных
собственным образом приложения, и никогда открытым текстом.

Каждый контейнер также получает только те настройки из `.env`, которые он
читает, а не весь файл: только `postgres` получает пароль суперпользователя,
только `migrate` — пароль `pp_owner`, и только `whatsapp` — пароль
`pp_whatsapp`. Встроенные база данных и Valkey находятся в сети без маршрута
в интернет.

Для внешней базы данных открывайте SQL-консоль инструментами провайдера или
через `psql` под пользователем-администратором с адреса, разрешённого её
файрволом. Для встроенной базы данных открывайте её под суперпользователем:

```bash
docker compose -f docker-compose.on-premise.yml exec postgres psql -U player_pulse -d player_pulse
```

(`DB_USER` и `DB_NAME` из `.env`, по умолчанию `player_pulse`.) Встроенная
база данных не публикует порт, поэтому графический клиент базы данных на
вашем компьютере не может до неё достучаться, даже через SSH-туннель.
Используйте консоль выше.

Чтобы сменить пароль одной из ролей, измените его в `.env`, затем выполните
`./postgres/apply-roles.sh docker-compose.on-premise.yml` (для внешней базы
данных он спросит пароль пользователя-администратора) и
`docker compose -f docker-compose.on-premise.yml up -d`.

---

## 8. Первый вход

Откройте имя хоста админки (например, `https://admin.yourcompany.com`) и
войдите с email, который вывел установщик, и паролем из
`initial-admin-password` (раздел 5).

**Первый вход из любого нового места запрашивает дополнительный код
подтверждения**, который приходит на ваш email: это ожидаемое поведение
безопасности, а не ошибка. Введите 6-значный код, когда его попросят.

---

## 9. Создание тенантов и пользователей

Каждый «тенант» в Player Pulse — это одна компания со своими изолированными
данными игроков; внутри него каждый бренд — это проект. Оператор с
несколькими брендами получает один тенант с проектом на каждый бренд, так что
одна VIP-команда работает со всеми брендами. Агентство получает собственный
тенант плюс по тенанту на каждое казино.

### После новой установки

В новой установке тенанта нет. Создайте его в панели супер-админа
(`https://<SUPER_ADMIN_DOMAIN>`):

1. Создайте тенант: его название, проекты и настройки, в пределах вашей
   лицензии («Лицензия» ниже).
2. **Установка с одним тенантом:** укажите в качестве домена тенанта имя хоста
   вашей CRM (`BASE_DOMAIN`, например `crm.yourcompany.com`). Это всё:
   сгенерированный конфиг nginx уже обслуживает его, поэтому ни DNS-запись
   тенанта, ни сертификат, ни блок в прокси не нужны.
3. Пригласите первого пользователя-администратора (Admin) тенанта по email.
   Этот человек принимает приглашение (ссылка приходит ему на почту), задаёт
   пароль и входит на домене тенанта. Дальше он сам управляет своей командой,
   брендингом и всем остальным.

### Другие тенанты

Каждому следующему тенанту нужен собственный поддомен (например,
`royal.yourcompany.com`), направленный на ваш сервер, и сертификат.
Сгенерируйте конфиг nginx со всеми доменами тенантов (сохраните полную
командную строку для следующего запуска), затем установите его, как в
разделе 6:

```bash
./proxy/render-nginx.sh --tenant-domain=royal.yourcompany.com --tenant-domain=lucky.yourcompany.com
```

### Перенос установки с одним тенантом на основной домен

У установок, созданных до 1.8.0, тенант живёт на собственном домене.
`update.sh` никогда это не меняет: тенант сохраняет свой домен, пока вы не
решите его перенести. Чтобы перенести его на имя хоста CRM:

1. В панели супер-админа откройте тенант и укажите в качестве его
   собственного домена `BASE_DOMAIN`.
2. Сразу же сгенерируйте конфиг nginx с перенаправлением со старого домена
   тенанта (и с `--tenant-domain=` для каждого другого тенанта, который
   сохраняет свой домен) и установите его всеми тремя шагами:

   ```bash
   ./proxy/render-nginx.sh --redirect-from=royal.yourcompany.com
   sudo cp proxy/player-pulse.nginx.conf /etc/nginx/conf.d/player-pulse.conf
   sudo nginx -t && sudo systemctl reload nginx
   ```

   Если nginx всё ещё работает на конфиге, который вы писали для 1.7, это его
   первый сгенерированный конфиг: выполните вместо этого
   [Первый сгенерированный конфиг на установке, обновлённой с 1.7](#первый-сгенерированный-конфиг-на-установке-обновлённой-с-17)
   с `--redirect-from=` из примера выше.
3. Каждый раз запускайте строку `certbot`, которую вывел скрипт: копирование
   на шаге 2 убирает строки HTTPS, добавленные certbot, а эта строка
   возвращает их для всех имён хостов и добавляет старый домен тенанта. Пока
   она не выполнена, все имена хостов работают по обычному HTTP.
4. Сообщите сотрудникам новый адрес. Им нужно ещё раз войти там: вход
   привязан к имени хоста.

Старый адрес перестаёт открывать тенант уже на шаге 1, потому что приложение
находит тенант только по его домену. Поэтому шаги 1 и 2 выполняются вместе.
Перенаправление отвечает на старый хост кодом `301` на
`https://<BASE_DOMAIN>` с тем же путём, поэтому закладки продолжают работать.
Сохраняйте DNS-запись и сертификат старого хоста, пока перенаправление
полезно.

Вы (владелец установки) делаете это только один раз для каждого тенанта.
Повседневное управление тенант выполняет сам, через своего Admin.

### Лицензия

Лицензионный ключ, который вы дали установщику (`LICENSE_KEY`), читается
только при первом запуске, а затем хранится в базе данных. С этого момента
лицензия живёт в панели супер-админа, страница **Licence**: её состояние,
дата окончания, разрешённые тенанты и используемые, и откуда взят ключ.
Последующая правка `LICENSE_KEY` в `.env` ничего не меняет.

**Чтобы продлить или заменить её**, вставьте новый ключ на этой странице и
нажмите **Apply licence**. Он применяется в течение минуты, без
перезапуска.

**Что происходит по мере окончания срока:**

- **За 30 дней:** баннер в панели супер-админа и у Admin тенантов говорит,
  когда она истекает.
- **Истекла:** 14 дней льготного периода. Всё работает; баннер для всех
  говорит, когда льготный период закончится.
- **После льготного периода** (ограниченный режим): исходящие действия
  приостанавливаются. Отправка писем, SMS, сообщений чата и WhatsApp, звонки,
  начисление бонусов и кампании дозвона отклоняются; CRM отвечает на них
  ошибкой `license_restricted`. Просмотр, заметки, статусы, назначения и
  импорт продолжают работать. Ничего не удаляется, и CRM продолжает работать.
  Вставьте новый ключ, и всё возобновится в течение минуты.

То же самое, если действительного ключа нет вообще (отсутствует или не наш):
исходящие действия приостановлены, пока вы его не введёте. При включённом
мониторинге об этом сообщают оповещения `LicenceExpiresSoon`, `LicenceGrace`
и `LicenceRestricted` ([Мониторинг](monitoring.ru.md#лицензия)), а doctor
показывает состояние как [PP-LIC-001](checks.ru.md#pp-lic-001).

---

## 10. Обновление

Сначала устанавливайте каждую новую версию на тестовую установку (staging),
затем на продакшен в своё окно изменений. Чтобы узнавать о новых версиях:
на [GitHub](https://github.com/Moai-Team-LLC/player-pulse-on-premise)
выберите **Watch → Custom → Releases**. Перед обновлением читайте
**Upgrade notes** релиза.

Чтобы узнать, есть ли более новая версия (только чтение):

```bash
./update.sh --check
```

Чтобы обновиться:

```bash
./update.sh <version>
```

Например, `./update.sh 1.8.0`. Первая строка, которую он выводит, — версия
бандла самого скрипта (её же показывает `./update.sh --help`). Установленная
версия записана в `.bundle_version`.

### Что делает обновление

1. Проверяет Docker, `.env` и запрошенную версию; пока ничего не меняется.
2. Скачивает со страницы релиза архив этой версии и `SHA256SUMS`, проверяет
   контрольную сумму и распаковывает архив в `.update/<version>/`.
3. Если архив приносит более новый `update.sh`, передаёт управление ему, чтобы
   выполнились собственные шаги обновления каждого релиза. Получать новый
   `update.sh` самостоятельно не нужно.
4. Читает `release.env` релиза: версии, с которых он обновляет.
5. Проверяет свободное место на диске.
6. Добавляет новые настройки релиза в `.env` (копия сохраняется как
   `.env.pre-<version>`).
7. Загружает новые образы, пока старая версия продолжает работать.
8. Выполняет проверки новой версии (`player-pulse doctor`) на ваших
   настройках и базе данных и читает из нового образа, какие миграции
   ожидают: план, без остановки или с остановкой (ниже). Проблема
   останавливает обновление здесь, старая версия не затронута.
9. Обновляет роли базы данных.
10. Создаёт **точку восстановления** (ниже).
11. Выполняет миграции базы данных отдельным шагом.
12. Переключается на новые файлы и запускает новую версию.
13. Ждёт, пока каждый сервис не сообщит, что он здоров (до 5 минут), затем
    проверяет, что каждый сервис отвечает на новой версии
    (`player-pulse verify`).
14. Записывает обновление, выполняет одноразовые шаги релиза и удаляет
    образы, которые не использует ни новая, ни предыдущая версия.

Если что-то падает до шага 10 включительно, работающая версия не затронута.
Каждое сообщение говорит, что произошло, изменилось ли что-нибудь, и какую
команду выполнить дальше. Повторный запуск того же `./update.sh <version>`
продолжает прерванное обновление.

**Запускайте его внутри `tmux` или `screen`.** Миграция может идти много
минут, а оборвавшаяся сессия SSH иначе завершила бы запуск посреди
обновления. Скрипт игнорирует разрыв связи, пока идёт сама миграция, но не на
остальных шагах. Всё, что печатает запуск, дополнительно пишется в
`.update/update-<время UTC>.log` (хранятся 10 последних), и каждое сообщение
об ошибке называет этот файл. Одновременно работает только один `update.sh`:
второй отклоняется, пока первый держит `.update/lock` или пока ещё работает
контейнер миграции.

### Обновления без остановки и с остановкой

- **Без остановки (большинство обновлений):** миграции выполняются, пока CRM
  продолжает работать; единственный перерыв — переключение на новую версию.
- **С остановкой:** у версии могут быть миграции, которым нужна
  остановленная CRM, например миграция, которая преобразует большую таблицу.
  Новый образ объявляет их сам (`player-pulse migrate status` их
  перечисляет), и `update.sh` читает их оттуда. Когда ваше обновление
  проходит через такую миграцию, скрипт сообщает об этом вместе с оценкой
  времени, которую даёт образ, и спрашивает, прежде чем продолжить. Миграции
  до первой миграции с остановкой выполняются первыми, пока старая версия
  продолжает работать; затем он останавливает CRM на остальные и запускает
  новую версию. Сотрудники в это время работать не могут; ваша игровая
  платформа и провайдеры получают `503` с `Retry-After` через поставляемый
  конфиг прокси и повторяют запросы.

**Запланируйте окно для обновления с остановкой** и сначала прочитайте
Upgrade notes релиза: там сказано, останавливает ли он CRM и на сколько.

Обновление до 1.8.0 — с остановкой. С 1.7.x его часть с остановкой
охватывает миграции с 49 по 52 (преобразование таблицы транзакций, таблицы
новой очереди задач и перенос событий, ещё ожидающих в старой очереди, в
новую). Его откат сначала опускается до миграции 48, снова с остановленной
CRM.

**Предупреждения проверок.** Проверки новой версии выполняются на шаге 8.
Если есть только предупреждения, интерактивный запуск показывает отчёт и
спрашивает «Continue the update to <version>? [Y/n]» (продолжить обновление
до <version>?); `--yes` и запуски без терминала продолжают. Предупреждения
говорят, что требует вашего внимания, а не что обновление не удастся:
найдите коды в [Кодах проверок](checks.ru.md). Проблема останавливает
обновление, прежде чем что-либо изменится.

### Точка восстановления

Непосредственно перед миграциями `update.sh` убеждается, что есть путь назад:

- **Встроенная база данных:** он записывает дамп в `backups/`
  (`pre-update-<from>-to-<to>-<time>.dump`, доступный для чтения только вам).
  Хранятся два самых новых. Если вы сделали собственный снимок диска сервера
  (очень большая база данных), введите `own snapshot` в ответ на вопрос или
  передайте `--own-snapshot`, и дамп будет пропущен.
- **Внешняя база данных:** он просит подтвердить, что восстановление на
  момент времени включено или что вы только что сделали снимок. Затем он
  выводит и сохраняет точное время UTC непосредственно перед миграциями: цель
  для восстановления на момент времени.

Как восстановиться в обоих случаях:
[Резервные копии и восстановление](backups.ru.md).

### Параметры

- `--yes` отвечает «да» на вопросы: подтверждение точки восстановления,
  вопрос об обновлении с остановкой и вопрос `--rollback`.
- `--non-interactive` никогда не спрашивает. Где нужен ответ, он
  останавливается, ничего не меняя, и выводит, какой флаг передать или что
  добавить. Когда релиз меняет роли внешней базы данных, ему нужен заданный
  `PGPASSWORD` (пароль `DB_ADMIN_USER`), иначе он останавливается так же.
- `--own-snapshot`: вы сделали собственный снимок диска сервера; дампа нет.
- `--env-copied`: подтверждает копию `.env` (спрашивается один раз, на
  установках до 1.8.0).
- `--offline <file>`: обновление из офлайн-бандла (ниже).

`update.sh` нужны Docker Engine 24 и Docker Compose 2.20 или новее, и он
говорит об этом, прежде чем что-либо менять.

**Новая конфигурация обрабатывается автоматически.** Если релиз добавляет
что-то новое в `.env`, `update.sh` заполняет это: новым секретом или
значением по умолчанию, смотря что подходит. Если новой настройке нужно
значение, которое можете дать только вы, он выводит, какие ключи добавить в
`.env`, и завершается, ничего не перезапуская. Добавьте их и снова запустите
ту же команду `./update.sh <version>`.

### Если новая версия не в порядке

Новая версия считается здоровой, когда каждый сервис сообщает, что он
здоров, а `player-pulse verify` находит каждый сервис работающим на новой
версии с базой данных этой версии (коды `PP-VER-*` в
[Кодах проверок](checks.ru.md)).

- **После обновления без остановки** `update.sh` сам откатывается на
  предыдущую версию: база данных остаётся как есть, на ней работает
  предыдущая версия, и ничего не теряется.
- **После обновления с остановкой** он сам не откатывается. Он выводит два
  пути назад, и вы выбираете один:
  - `./update.sh --rollback`, который откатывает изменения базы данных их
    шагами down и запускает предыдущую версию (CRM снова останавливается
    примерно на столько же, сколько длилось обновление);
  - точка восстановления (см.
    [Резервные копии и восстановление](backups.ru.md)).

### Откат

```bash
./update.sh --rollback
```

делает **один шаг назад**: на версию, которая работала до вашего последнего
обновления. Сначала он спрашивает (`--yes` пропускает вопрос).

- **После обновления без остановки** база данных остаётся как есть, и на ней
  работает предыдущая версия. Ничего, введённое после обновления, не
  теряется.
- **После обновления с остановкой** сначала откатываются объявленные
  миграции: CRM снова останавливается примерно на столько же, сколько заняло
  обновление, и данные в функциях, появившихся в этом релизе, теряются.

Откат сохраняет настройки базы данных вашего текущего `.env` (`DB_HOST`,
`DB_PORT`, `DB_NAME`, `DB_SSLMODE`, `DB_CA_CERT`), поэтому база данных,
восстановленная в новый экземпляр, остаётся в работе. Прежде чем спросить, он
говорит, с какой базой данных запустится предыдущая версия.

Второй `--rollback` подряд не выполняется: обновитесь снова, затем
откатывайтесь.

**После отката на 1.7.x не запускайте простой `docker compose -f docker-compose.on-premise.yml up -d`.**
Compose-файл 1.7 запускает сервис `migrations` раньше сервисов приложения, а
на более новой базе данных этот сервис завершается ошибкой ("no migration
found for version N"), и ничего не стартует. То же верно, если обновление
не удалось и 1.7.x продолжает работать на базе, где уже есть часть новых
миграций. `update.sh` выводит команду, которая работает; ею же пользуется
сам откат:

```bash
docker compose -f docker-compose.on-premise.yml up -d --no-deps --wait --remove-orphans <services>
```

(`<services>` — все сервисы compose-файла 1.7, кроме `migrations`; сообщение
называет их.) Пользуйтесь ею после каждого изменения `.env`, пока не
обновитесь снова.

### Прыжки через версии

Каждый релиз указывает самую старую версию, с которой он обновляет напрямую
(`UPGRADE_FROM_MIN` в его `release.env`), — это примерно 12 месяцев релизов.
Для 1.8.0 это 1.7.0. На более старой установке `update.sh` называет версию,
до которой нужно обновиться сначала, и ничего не меняет.

### Офлайн-обновления

Скачайте офлайн-бандл версии, как в «Офлайн-установке» (раздел 4),
скопируйте его на сервер, затем:

```bash
./update.sh 1.9.0 --offline /root/player-pulse-1.9.0-offline.tar
```

Обновление проверяет контрольные суммы бандла и загружает образы из него
вместо скачивания.

**С 1.7.x**, чей `update.sh` не знает `--offline`: сначала достаньте
`update.sh` из архива 1.8.0 в каталог установки, затем запустите его:

```bash
tar -xf player-pulse-1.8.0-offline.tar player-pulse-1.8.0.tar.gz
tar -xzf player-pulse-1.8.0.tar.gz --strip-components=1 -C /opt/player-pulse player-pulse-1.8.0/update.sh
cd /opt/player-pulse
./update.sh 1.8.0 --offline /root/player-pulse-1.8.0-offline.tar
```

(`/opt/player-pulse` обозначает ваш каталог установки.)

### Образы

После успешного обновления `update.sh` удаляет образы нашего реестра, которые
не использует ни новая, ни предыдущая версия. Образы предыдущей версии
остаются, поэтому `--rollback` работает без скачивания. Другие образы на
сервере никогда не затрагиваются.

### История обновлений

- В `.update_log` по одной строке на каждое обновление и откат: время (UTC),
  с какой и на какую версию, без остановки или с остановкой, результат,
  версия базы данных до и после, сколько длились миграции и точка
  восстановления.
- `.version_history` перечисляет версии по порядку; `.bundle_version` хранит
  установленную.
- `.update/previous/` хранит файлы предыдущей версии для `--rollback`.

Каждое успешное обновление выводит ссылку на release notes этой версии.

### Обновление с 1.7.x до 1.8.0

Обновление с 1.7.x идёт, как описано выше. Кроме того, оно:

- один раз просит подтвердить, что `.env` скопирован с сервера (раздел 5;
  `--env-copied` при запуске без вопросов);
- останавливает CRM, пока миграция преобразует таблицу транзакций
  (обновление с остановкой): время на миллион транзакций — в Upgrade notes
  1.8.0;
- убирает имена интеграций (`mailgun`, `voiso`, `sms-retail`,
  `intercom`, `whatsapp`) из `COMPOSE_PROFILES`: все интеграции теперь
  работают в собственных сервисах приложения;
- задаёт `WEBHOOKS_PORT` равным старому порту Mailgun, поэтому конфиг вашего
  реверс-прокси продолжает работать (раздел 6, «Старые URL вебхуков»). Чтобы
  позже перейти на сгенерированный конфиг nginx, см.
  [Первый сгенерированный конфиг на установке, обновлённой с 1.7](#первый-сгенерированный-конфиг-на-установке-обновлённой-с-17);
- заменяет встроенный Redis на Valkey, который стартует пустым; старые
  данные Redis (только кэши) удаляются после успешного запуска;
- для внешней базы данных спрашивает пароль `DB_ADMIN_USER`, потому что роли
  меняются (новая роль `pp_monitor`; см. «Подготовку управляемой базы данных»
  в разделе 2);
- переносит лицензию в базу данных: 1.8.0 читает `LICENSE_KEY` при первом
  запуске, а дальше вы продлеваете её в панели супер-админа (раздел 9,
  «Лицензия»);
- запускает ночное резервное копирование встроенной базы данных (03:00 UTC, в
  ваш бакет S3;
  [Резервные копии и восстановление](backups.ru.md#ночное-резервное-копирование))
  или, на внешней базе данных, записывает `BACKUP_NIGHTLY=false` в `.env`.

**Флаги при первом запуске.** `update.sh`, установленный на сервере с 1.7.x,
знает только `--yes` и `--non-interactive`. На `--env-copied`, `--own-snapshot`
или `--offline` он останавливается с "Unknown option" *до* передачи управления
скрипту 1.8.0 и ничего не меняет. Поэтому:

- интерактивный первый запуск идёт без дополнительных флагов:
  `./update.sh 1.8.0`. Скрипт 1.8.0 затем спросит про копию `.env` и точку
  восстановления (вместо `--own-snapshot` ответьте там `own snapshot`);
- для запуска без вопросов или чтобы использовать `--env-copied`,
  `--own-snapshot` или `--offline`, сначала положите на место `update.sh` из
  1.8.0, затем запускайте его с флагами (так для `--offline` делает раздел
  «Офлайн-обновления» выше):

  ```bash
  cd /opt/player-pulse
  curl -fsSLO https://github.com/Moai-Team-LLC/player-pulse-on-premise/releases/download/v1.8.0/player-pulse-1.8.0.tar.gz
  tar -xzf player-pulse-1.8.0.tar.gz --strip-components=1 player-pulse-1.8.0/update.sh
  ./update.sh 1.8.0 --yes --non-interactive --env-copied
  ```

  (`/opt/player-pulse` — ваш каталог установки.) Первый запуск, который
  остановился с просьбой про `--env-copied`, выводит команду `cp`, которая
  кладёт скрипт на место.

После обновления установленным становится `update.sh` версии 1.8.0, и работают
все флаги.

После этого обновления всем нужно войти ещё раз: сессии переехали в базу
данных. На обновлённой установке мониторинг остаётся выключенным, пока вы его
не включите: см. [Мониторинг](monitoring.ru.md).

---

## 11. Устранение неполадок

**`install.sh` сразу останавливается с "Preflight found critical issues"**
Это не ошибка: `install.sh` запускает `./preflight.sh`, прежде чем что-либо
трогать, и останавливается, если что-то гарантированно приведёт к сбою
(Docker не запущен, неподходящая архитектура CPU, конфликт портов и т. п.).
Запустите `./preflight.sh` отдельно, чтобы увидеть полный список, исправьте
проблемы, затем снова запустите `./install.sh` с теми же флагами.

**Установка или обновление сообщает, что сервис не здоров**
`install.sh` и `update.sh` ждут каждый сервис до 5 минут, затем называют те,
что не здоровы, и выводят команду `logs` для каждого. Выполните их. Чтобы
увидеть состояние всего:

```bash
docker compose -f docker-compose.on-premise.yml ps -a
```

Столбец статуса показывает `(healthy)`, `(unhealthy)` или
`(health: starting)` для каждого сервиса. Частые причины: проблема с
подключением к базе данных, неверная настройка или конфликт порта с чем-то,
что уже работает на сервере. Doctor называет настройку или проверку, которая
не проходит: см. [Коды проверок](checks.ru.md).

**Контейнер перезапускается, и `docker inspect` говорит, что он убит из-за памяти**
Проверьте (замените `api` на нужный сервис):

```bash
docker inspect -f '{{.State.OOMKilled}}' "$(docker compose -f docker-compose.on-premise.yml ps -q api)"
```

`true` означает, что он исчерпал свой лимит памяти. Он перезапускается сам.
Если это повторяется, увеличьте лимит этого сервиса в `.env`, например
`API_MEM_LIMIT=1g` (ключи и значения по умолчанию — в
[Размерах серверов](sizing.ru.md)), затем выполните
`docker compose -f docker-compose.on-premise.yml up -d api`. Никогда не
задавайте `GOMEMLIMIT`: приложение выводит его из лимита.

**Обновления CRM в реальном времени обрываются примерно каждую минуту**
Прокси перед `/api/v1/ws` закрывает простаивающий websocket. Задайте таймауты
чтения и отправки на `/api/v1/ws` в 75 секунд или больше (раздел 6,
«Websocket через ваш собственный прокси»). Поставляемый конфиг nginx уже это
делает.

**Обновление остановилось на миграциях базы данных**
Прочитайте последние строки, которые оно вывело:

- "The old version is still serving; nothing was switched" (старая версия
  продолжает работать, ничего не переключено): обновление без остановки. CRM
  работает как раньше. Запустите ту же команду снова или отправьте вывод в
  поддержку.
- "The database is between two versions; ... stay stopped" (база данных
  между двумя версиями, сервисы остаются остановленными): обновление с
  остановкой. CRM остаётся остановленной. Выполните шаги восстановления,
  которые оно вывело (они же есть в
  [Резервных копиях и восстановлении](backups.ru.md)), затем выполните
  `./update.sh --rollback`; или сначала отправьте вывод в поддержку.

**После обновления до 1.8.0 всех разлогинило**
Это ожидаемо, один раз: сессии переехали из Redis в базу данных, а
встроенный Valkey стартовал пустым. Все входят заново.

**`update.sh` останавливается с "Downloading or checking release v... failed"**
Эта версия не выпущена, или сервер не может достучаться до GitHub. Ничего не
изменено. Проверьте версию на
[странице релизов](https://github.com/Moai-Team-LLC/player-pulse-on-premise/releases)
и что сервер достаёт до `github.com` и хостов загрузки GitHub
(`*.githubusercontent.com`) на порту 443. Без интернета используйте
офлайн-бандл (раздел 10, «Офлайн-обновления»).

**Не удаётся загрузить логотип, картинку письма или файл импорта**
Почти всегда дело в настройках S3. Сверьте значения `S3_*` в `.env` с
«Подготовкой файлового хранилища» в разделе 2: endpoint без имени бакета,
правильный регион и ключ доступа, который может читать, писать, удалять и
листать этот бакет. Точная ошибка — в выводе:

```bash
docker compose -f docker-compose.on-premise.yml logs api import
```

После исправления `.env` выполните `docker compose -f docker-compose.on-premise.yml up -d --force-recreate`.

**Определённый домен отвечает 404 или ведёт не на ту страницу**
Почти всегда это ошибка настройки реверс-прокси: проверьте, что в каждом
блоке `location` есть свои пять строк `proxy_set_header` (раздел 6), или
используйте сгенерированный конфиг.

**Проверки входа и журналы аудита показывают `172.x.x.x` вместо IP ваших пользователей**
`TRUSTED_PROXIES` пуст или неверен: см. «`TRUSTED_PROXIES`» в разделе 6.

**Вебхуки провайдера не приходят**
Проверьте, что у провайдера указан URL вебхука, который CRM показывает в
настройках интеграций проекта, что имя хоста интеграций разрешается в DNS и
у него есть сертификат и что ваш прокси направляет `/webhooks/` на нём на
порт webhooks (раздел 6). Если для имени хоста интеграций задан список
разрешённых адресов, разрешите адреса этого провайдера.

**`update.sh` останавливается с "Bundle X needs new config only you can provide"**
Это не ошибка: обновление добавило настройку, которую можете задать только
вы. Добавьте перечисленные ключи в `.env` с настоящими значениями, затем
снова запустите ту же команду `./update.sh <version>`. Работающая версия не
затронута.

**Preflight сообщает "Database ... is not reachable" (или "Redis / Valkey ... is not reachable")**
Сверьте `DB_HOST` / `DB_PORT` (или `REDIS_HOST` / `REDIS_PORT`) в `.env` с
параметрами подключения у провайдера и проверьте, что файрвол провайдера
(«trusted sources») разрешает IP этого сервера.

**`update.sh` останавливается с "Bundle X changes the database roles, which needs the password of DB_ADMIN_USER"**
Релиз изменил `postgres/roles.sql`, а у запуска не было терминала, чтобы
спросить пароль пользователя-администратора. Запустите ту же команду в
терминале или сначала положите пароль в `PGPASSWORD` (как — показано в
разделе 4). Ничего не изменено.

**`install.sh` или `update.sh` останавливается с "Setting up / Updating database roles failed"**
Ошибка над этой строкой объясняет причину. `Missing in .env: ...` значит, что
не хватает пароля роли: добавьте его как `KEY=<value>` со значением из
`openssl rand -hex 32`, затем запустите снова. `canceling statement due to lock
timeout` значит, что что-то держало блокировку таблицы несколько секунд;
ничего не изменено, просто запустите снова. Во время обновления работающая
версия не затронута. Для внешней базы данных проверьте также:

- `Postgres 17 or newer is required`: обновите сервер базы данных.
- `the extensions pg_trgm and btree_gist must be available`: ваш провайдер не
  предоставляет одно из них на этом сервере.
- `database ... must be owned by ...`: база данных создана не
  `DB_ADMIN_USER`. Создайте её под этим пользователем или смените её
  владельца на него.
- `... can't grant pg_monitor to pp_monitor`: пользователь-администратор не
  может выдать роль мониторинга. Спросите у провайдера, как выдать
  `pg_monitor`, или выдайте её пользователю-администратору
  `WITH ADMIN OPTION` под суперпользователем, затем запустите снова. Ничего
  не изменено.
- `password authentication failed` или ошибка сертификата: неверны пароль
  администратора, `DB_ADMIN_USER` или `DB_CA_CERT` (см. «База данных» в
  разделе 2).
- `CA certificate not readable`: файла из `DB_CA_CERT` нет или он недоступен
  для чтения: `chmod 644 certs/db-ca.crt`.
- `run this as a superuser or as a role with CREATEROLE`: `DB_ADMIN_USER` —
  не пользователь-администратор провайдера.
- `role ... exists but ... has no ADMIN option on it`: роли приложения
  созданы другим пользователем-администратором. Укажите этого пользователя в
  `DB_ADMIN_USER`.
- `... must each be at least 16 characters`: пароль роли в `.env` слишком
  короткий. Замените его значением из `openssl rand -hex 32`.
- `No terminal to ask for the ... password`: запустите скрипт в терминале
  или передайте пароль администратора в `PGPASSWORD`.

**Сервисы пишут в лог `too many clients already`**
Сервисы вместе открывают больше подключений к базе данных, чем она
допускает. См. «Бюджет подключений» в разделе 2.

**Сервисы пишут в лог `password authentication failed for user "pp_app"` (или `pp_owner`, `pp_monitor`)**
Пароль в `.env` и пароль в базе данных различаются, обычно после ручного
редактирования `.env`. Выполните
`./postgres/apply-roles.sh docker-compose.on-premise.yml` (он приводит базу
данных в соответствие с `.env`), затем
`docker compose -f docker-compose.on-premise.yml up -d`.

**Баннер лицензии, или отправки и звонки отклоняются с `license_restricted`**
У лицензии фиксированный срок. За 30 дней до окончания об этом говорит
баннер; после окончания всё продолжает работать 14-дневный льготный период.
После него CRM переходит в ограниченный режим: она продолжает работать,
просмотр, заметки, статусы и импорт работают, но отправка, звонки,
начисление бонусов и кампании приостановлены и отвечают
`license_restricted`. Попросите у нас продление, затем вставьте новый ключ в
панели супер-админа, страница **Licence** (раздел 9, «Лицензия»). Он
применяется в течение минуты, без перезапуска. Правка `LICENSE_KEY` в `.env`
не помогает: он читается только при первом запуске.

**Doctor, `install.sh` или `update.sh` выводит код проверки, например `PP-DB-003`**
У каждого кода есть свой раздел с тем, что делать, в
[Кодах проверок](checks.ru.md).

---

## 12. Поддержка

Обращайтесь к нам напрямую за помощью с установкой, чтобы сообщить о
проблеме или запросить новую лицензию или версию. Контакты поддержки вы
получили при подписании контракта.

Когда обращаетесь, пришлите:

- установленную версию (`cat .bundle_version`);
- код ошибки, показанный на экране, если CRM его показала. При включённом
  мониторинге дашборд Logs находит строки логов по этому коду (см.
  [Мониторинг](monitoring.ru.md)); вставьте выбранные строки, предварительно
  прочитав их;
- что вы запускали, что ожидали и текст ошибки;
- для проблемы с обновлением — последние строки `.update_log` и вывод
  скрипта.

Ваши данные остаются на вашем сервере, поэтому не присылайте:

- дампы или резервные копии базы данных
- `.env` или `initial-admin-password`
- логи или скриншоты, на которых видны персональные данные игроков (имена,
  email, номера телефонов)

Скрипты никогда ничего не собирают и не выгружают с вашего сервера.
