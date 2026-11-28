# Player Pulse — Руководство по установке On-Premise

Это руководство проведёт вас через установку Player Pulse на собственном
сервере — от чистой Linux-машины до полностью работающей, доступной извне
CRM-системы.

---

## 1. Обзор

Player Pulse работает как набор Docker-контейнеров на вашем сервере:

| Сервис              | Что делает                                                                                                                                       |
| ------------------- | ------------------------------------------------------------------------------------------------------------------------------------------------ |
| `api`               | Основной бэкенд CRM                                                                                                                              |
| `connector`         | API для передачи данных игроков из вашей игровой платформы/интеграций                                                                            |
| `frontend`          | Веб-интерфейс CRM для вашей команды                                                                                                              |
| `superadmin`        | Панель администратора для управления тенантами и пользователями                                                                                  |
| `outbox_worker`     | Фоновый воркер для асинхронной отправки email/событий                                                                                            |
| `import_worker`     | Фоновый воркер, выполняющий импорт игроков и лидов из файлов CSV / Excel                                                                         |
| `postgres`, `redis` | Встроенные база данных и кэш — база только для ознакомления; для реальных данных используйте управляемый Postgres, см. «База данных» в разделе 2 |
| адаптеры            | Опциональные интеграции (email, телефония, SMS, чат...) — каждая запускается, только если вы её активировали; актуальный список — в разделе 4    |

Загруженные файлы (логотипы, картинки писем, файлы и отчёты импорта, записи
звонков) хранятся в **вашем собственном S3-совместимом бакете** — AWS S3,
DigitalOcean Spaces, Cloudflare R2, Backblaze B2, Wasabi или у любого другого
провайдера с S3 API. См. «Подготовка файлового хранилища» в разделе 2.

Все образы Docker публичные и собраны заранее — для их загрузки не нужны
никакие учётные данные. Единственное, что ограничивает доступ — это ваш
**лицензионный ключ**, который вы получаете при подписании контракта.

Все сервисы слушают только `BIND_ADDRESS` (по умолчанию `127.0.0.1`), поэтому достучаться до них может
только ваш реверс-прокси (раздел 6). Из интернета серверу нужно принимать
только SSH, HTTP и HTTPS (раздел 7).

---

## 2. Требования

- Linux-сервер (рекомендуется Ubuntu/Debian) с доступом root или sudo
- Установленные **Docker** и **Docker Compose 2.20 или новее** (`docker compose version`)
- Установленные `openssl`, `curl` и `python3` (используются установочным скриптом)
- Три домена (или поддомена), указывающих на IP вашего сервера:
  - Один для основной CRM (например, `crm.yourcompany.com`)
  - Один для панели супер-администратора (например, `admin.yourcompany.com`)
  - Один для API коннектора, если вы будете интегрировать внешние системы (например, `connector.yourcompany.com`)
- Ваш **лицензионный ключ** (высылается отдельно, при подписании контракта)
- Способ отправки email — либо аккаунт Mailgun, либо SMTP-данные от любого
  провайдера (собственный почтовый сервер, Amazon SES, SendGrid, Postmark и т.д.)
- **S3-совместимый бакет** и ключ доступа к нему — см. ниже
- **Управляемый Postgres 17 или новее** (рекомендуется) — см. «База данных»
  ниже
- **Зашифрованный диск** на сервере (encryption at rest; шифрование диска у
  вашего облачного провайдера подходит)

Вам **не** нужен никакой аккаунт GitHub, токен или какие-либо учётные данные
для загрузки Docker-образов или клонирования этого репозитория — всё
публично.

Вам **не** нужны учётные данные ни для одного опционального адаптера
(Mailgun для коммуникации с игроками, Voiso, SMS-RETAIL, Intercom для чата и т.д.), чтобы
установить систему. Активация адаптера просто запускает его контейнер —
настоящие учётные данные аккаунта этой интеграции вводятся позже, отдельно
для каждого проекта, в настройках проекта внутри CRM, после входа — см.
раздел 4.

### Подготовка файлового хранилища

Сделайте это до запуска установщика — он спросит эти значения.

1. **Создайте бакет** у вашего провайдера. Оставьте его **приватным**: без
   публичного доступа, без публичного листинга, без CDN. Player Pulse сам
   отдаёт загруженные изображения по адресу
   `https://<домен вашей CRM>/api/v1/public/files/...`, поэтому бакет никогда
   не должен быть доступен из интернета.
2. **Создайте ключ доступа, ограниченный только этим бакетом**, с правами на
   чтение, запись, удаление и листинг. Не используйте ключ на весь аккаунт или
   админский ключ — если ключ когда-нибудь утечёт, он должен открывать только
   этот бакет.
3. **Запишите пять значений:**

   | Значение   | Пример                                                                                                                          |
   | ---------- | ------------------------------------------------------------------------------------------------------------------------------- |
   | Endpoint   | `https://fra1.digitaloceanspaces.com`, `https://s3.eu-central-1.amazonaws.com`, `https://<account-id>.r2.cloudflarestorage.com` |
   | Регион     | `fra1` (Spaces), `eu-central-1` (AWS), `auto` (R2)                                                                              |
   | Бакет      | `player-pulse-files`                                                                                                            |
   | Access key | из шага 2                                                                                                                       |
   | Secret key | из шага 2                                                                                                                       |

   Endpoint — это только адрес API провайдера, **без** имени бакета в нём.

### База данных

Player Pulse нужен **Postgres 17 или новее**. Мы рекомендуем **управляемый
Postgres** у облачного провайдера — DigitalOcean, AWS RDS, Google Cloud SQL,
Azure Database for PostgreSQL (Flexible Server) или любого другого. Резервные
копии, восстановление на момент времени (point-in-time recovery) и высокую
доступность обеспечивает провайдер.

В комплекте есть и контейнер Postgres (профиль `bundled-db`). Он
предназначен **только для ознакомления**: у него нет резервных копий и
высокой доступности. Не храните в нём реальные данные игроков. Чтобы позже
перенести установку со встроенной базы на управляемую, см.
[Переход на управляемую базу данных](upgrading-to-1.7.ru.md#9-переход-на-управляемую-базу-данных).

#### Подготовка управляемой базы данных

Сделайте это до запуска установщика — он спросит эти значения.

1. **Создайте базу данных** (например, `player_pulse`) от имени
   администратора провайдера — см. таблицу ниже. Этот пользователь должен
   быть владельцем базы. Например, в `psql`, подключившись как администратор:
   `CREATE DATABASE player_pulse;`
2. **Разрешите IP этого сервера** в файрволе провайдера («trusted sources»,
   «authorized networks» или аналог).
3. **Скачайте CA-сертификат провайдера** на этот сервер (см. таблицу).
   Приложение подключается по TLS и проверяет сертификат сервера по нему
   (`DB_SSLMODE=verify-full`).
4. **Включите автоматические резервные копии и восстановление на момент
   времени**, если они не включены по умолчанию.

| Провайдер               | Администратор (`DB_ADMIN_USER`)              | Порт по умолчанию | CA-сертификат                                               |
| ----------------------- | -------------------------------------------- | ----------------: | ----------------------------------------------------------- |
| DigitalOcean            | `doadmin`                                    |             25060 | «Download CA certificate» в параметрах подключения кластера |
| AWS RDS                 | master user, заданный при создании инстанса  |              5432 | глобальный бандл AWS, `global-bundle.pem`                   |
| Google Cloud SQL        | `postgres`                                   |              5432 | серверный CA инстанса, `server-ca.pem`                      |
| Azure (Flexible Server) | администратор, заданный при создании сервера |              5432 | цепочка к публичным CA — укажите `system` вместо файла      |

Установщик копирует CA-файл в `certs/db-ca.crt` (CA для Redis — в
`certs/redis-ca.crt`) и записывает в `.env` `DB_CA_CERT=certs/db-ca.crt`. Папка `certs/` подключена в контейнеры только для
чтения по тому же относительному пути, поэтому одно и то же значение работает
и на сервере, и внутри контейнеров. Если цепочка сертификата провайдера ведёт
к публичному CA, укажите `system` вместо файла.

Пароль администратора запрашивается один раз, когда установщик настраивает
роли базы данных (или берётся из переменной окружения `PGPASSWORD`), и
нигде не сохраняется. Само приложение никогда не подключается как
администратор, только под своими ролями — см. «Доступ к базе данных» в
разделе 7. При настройке ролей проверяется, что сервер работает на Postgres
17 или новее и что доступны расширения `pg_trgm` и `btree_gist`; если нет,
настройка останавливается с понятным сообщением.

Настройки базы данных в `.env` (`install.sh` записывает их сам):

| Ключ                     | Управляемая база                              | Встроенная база              |
| ------------------------ | --------------------------------------------- | ---------------------------- |
| `DB_HOST`, `DB_PORT`     | от вашего провайдера                          | пусто                        |
| `DB_NAME`                | созданная вами база                           | `player_pulse`               |
| `DB_SSLMODE`             | `verify-full`                                 | пусто                        |
| `DB_CA_CERT`             | `certs/<файл>` или `system` для публичного CA | пусто                        |
| `DB_ADMIN_USER`          | администратор провайдера, создавший базу      | пусто                        |
| `DB_USER`, `DB_PASSWORD` | пусто                                         | суперпользователь контейнера |

Пустой `DB_HOST` означает встроенный контейнер: тогда `COMPOSE_PROFILES`
содержит `bundled-db`.

#### Redis

Redis хранит только сессии, ограничения частоты запросов и кэши и
сохраняет их на диск (append-only file). Встроенный контейнер Redis (профиль
`bundled-redis`) используется по умолчанию и **подходит для рабочей
установки**.

Управляемый Redis или Valkey — по желанию (`--redis=managed`). Разрешите IP
этого сервера в его файрволе, затем укажите установщику хост, порт, имя
пользователя (только если провайдер его использует), пароль и настройку TLS.
В `.env` это `REDIS_HOST`, `REDIS_PORT`, `REDIS_USERNAME`, `REDIS_PASSWORD`,
`REDIS_TLS` (`true` для управляемого) и `REDIS_CA_CERT` (`certs/<файл>` или
пусто, если цепочка сертификата провайдера ведёт к публичному CA). Пустой
`REDIS_HOST` означает встроенный контейнер: тогда `COMPOSE_PROFILES`
содержит `bundled-redis`.

#### Бюджет подключений

Каждый Go-сервис держит собственный пул подключений к базе данных:

- до `DB_MAX_CONNS` (по умолчанию 10; `import_worker` всегда использует 6),
  из них `DB_MIN_CONNS` (по умолчанию 2) остаются открытыми даже без нагрузки
- `adapter_whatsapp` добавляет второй пул для хранилища сессий, до
  `WHATSAPP_DB_MAX_CONNS` (по умолчанию 10)
- `migrations` ненадолго подключается при каждом запуске стека

Сложите эти числа для запущенных у вас сервисов
(`docker compose -f docker-compose.on-premise.yml ps` выводит их список) и
держите сумму **ниже лимита подключений вашей базы**, с запасом для ваших
собственных административных сессий. У управляемых тарифов лимиты часто
небольшие — проверьте свой. Если сумма слишком велика, уменьшите
`DB_MAX_CONNS` в `.env` и выполните
`docker compose -f docker-compose.on-premise.yml up -d`. Встроенная база
допускает `PG_MAX_CONNECTIONS` подключений (по умолчанию 150).

Подключайте приложение к базе напрямую или через пулер в режиме **session**.
Не ставьте перед ней пулер в режиме **transaction** (например, PgBouncer в
режиме transaction): приложение использует возможности сессии, которые через
него не работают.

---

## 3. Получение файлов

```bash
git clone https://github.com/Moai-Team-LLC/player-pulse-on-premise.git
cd player-pulse-on-premise
chmod +x install.sh update.sh preflight.sh
```

---

## 4. Запуск установщика

### Проверка готовности заранее (опционально)

`install.sh` запускает эту проверку автоматически, первым шагом — но вы
можете запустить её и отдельно, в любой момент, даже за несколько дней до
установки:

```bash
./preflight.sh
```

Скрипт проверяет Docker, необходимые утилиты, архитектуру процессора,
доступность реестра образов, свободное место там, где Docker хранит данные,
память, DNS (если передать `--domain=`/`--super-admin-domain=`), включён ли
файрвол на сервере, имена адаптеров (а с `whatsapp` — что `web.whatsapp.com`
доступен на порту 443), доступность/конфликты портов, не открывает ли
`BIND_ADDRESS` порты приложения наружу, и остались ли контейнеры от прошлой
попытки. С `--db-host=`/`--redis-host=` или когда `.env` уже есть, он также
проверяет, что управляемые база данных и Redis доступны. Когда `.env` есть,
он проверяет, что `DB_SSLMODE` равен `verify-full`, `DB_CA_CERT` — файл в
`certs/` или `system`, `DB_ADMIN_USER` задан, у управляемого Redis
`REDIS_TLS=true` и читаемый `REDIS_CA_CERT`, и что доступны ваш S3 endpoint и
сервер Mailgun или SMTP. Все найденные проблемы выводятся сразу, а не по одной. Он
ничего не меняет в системе — только читает.
Если вы уже знаете, какие адаптеры и нестандартные порты будете
использовать, передайте их так же, как передали бы в `install.sh`, чтобы
проверка учитывала нужные порты:

```bash
./preflight.sh --adapters=mailgun,voiso --api-port=8080
```

Код завершения 0 — блокирующих проблем нет, 1 — есть что-то критическое,
что нужно исправить сначала (предупреждения никогда не блокируют).

### Запуск установщика

Запустите установщик и ответьте на вопросы:

```bash
./install.sh
```

Вас спросят:

| Вопрос                                                                          | Что вводить                                                                                                                 |
| ------------------------------------------------------------------------------- | --------------------------------------------------------------------------------------------------------------------------- |
| Домен для основной CRM                                                          | например, `crm.yourcompany.com`                                                                                             |
| Домен для панели супер-администратора                                           | например, `admin.yourcompany.com`                                                                                           |
| Лицензионный ключ                                                               | Предоставляется при подписании контракта (ввод скрыт)                                                                       |
| Провайдер почты                                                                 | `mailgun` или `smtp`                                                                                                        |
| _(если mailgun)_ домен Mailgun, API-ключ, регион                                | Из вашей панели Mailgun — регион `us` или `eu`, уточните какой используется в вашем аккаунте                                |
| _(если smtp)_ хост, порт, логин, пароль SMTP                                    | От вашего почтового провайдера                                                                                              |
| Email отправителя                                                               | Адрес «от кого», который будет использоваться в письмах сброса пароля/приглашений                                           |
| Email для первого аккаунта супер-администратора                                 | Это будет ваш первый логин                                                                                                  |
| S3 endpoint, регион, бакет, access/secret key                                   | Пять значений из «Подготовка файлового хранилища» в разделе 2                                                               |
| База данных                                                                     | `managed` (по умолчанию) — ваш управляемый Postgres, или `bundled` — только для ознакомления; см. «База данных» в разделе 2 |
| _(если managed)_ хост, порт, имя базы, администратор                            | От вашего провайдера — см. «Подготовка управляемой базы данных» в разделе 2                                                 |
| _(если managed)_ CA-сертификат                                                  | Путь к скачанному CA-файлу или `system`, если цепочка сертификата ведёт к публичному CA                                     |
| _(если managed)_ пароль администратора                                          | Запрашивается один раз при настройке ролей базы (ввод скрыт), нигде не сохраняется                                          |
| Redis                                                                           | `bundled` (по умолчанию, подходит для рабочей установки) или `managed` — см. «Redis» в разделе 2                            |
| _(если managed Redis)_ хост, порт, имя пользователя, пароль, TLS, CA-сертификат | От вашего провайдера; CA-файл необязателен (пусто — публичный CA)                                                           |
| Адаптеры для активации сейчас (опционально)                                     | Через запятую, например `mailgun,voiso`. Оставьте пустым, чтобы начать без них — см. «Адаптеры» ниже                        |
| Порты сервисов (опционально)                                                    | Нажмите Enter, чтобы принять значения по умолчанию, или введите другой порт при конфликте — см. «Порты» ниже                |

Секретные значения (лицензионный ключ, API-ключи, пароли, S3 secret key) не
отображаются на экране при вводе.

### Адаптеры

Адаптеры — опциональные интеграции: каждый из них отдельный контейнер,
который запускается, только если вы его активировали. Сейчас доступны:

| Адаптер      | Для чего                                  |
| ------------ | ----------------------------------------- |
| `mailgun`    | Отправка email игрокам                    |
| `voiso`      | Телефония (click-to-call, журнал звонков) |
| `sms-retail` | SMS-рассылки                              |
| `intercom`   | Онлайн-чат                                |
| `whatsapp`   | Чаты WhatsApp с игроками и лидами         |

**`whatsapp`** не имеет порта и вебхука, поэтому в реверс-прокси для него
ничего не нужно. Он сам подключается к WhatsApp. Менеджеры привязывают свои
номера WhatsApp внутри CRM, сканируя QR-код. Выберите его при установке или
включите позже, добавив `whatsapp` в `COMPOSE_PROFILES`, как показано ниже.

Необязательно решать всё заранее — активация адаптера в любой момент это
однострочное изменение в `.env`, без переустановки:

```
COMPOSE_PROFILES=mailgun,voiso
```

Затем:

```bash
docker compose -f docker-compose.on-premise.yml up -d
```

Запустится контейнер только что активированного адаптера — всё остальное не
затрагивается. После запуска настройте реальные учётные данные этой
интеграции внутри CRM — Настройки проекта → Учётные данные адаптеров.

### Порты

Каждый сервис слушает отдельный порт хоста на `BIND_ADDRESS` (по умолчанию `127.0.0.1`) — он доступен с
самого сервера (вашему реверс-прокси), но никогда напрямую из интернета.
Значения по умолчанию ниже. Нажмите Enter во время интерактивных вопросов,
чтобы принять значение по умолчанию, либо переопределите любой из портов
(через вопрос или соответствующий флаг), если он конфликтует с чем-то уже
запущенным на вашем сервере.

| Сервис              | По умолчанию | Флаг                         |
| ------------------- | -----------: | ---------------------------- |
| API                 |         8000 | `--api-port=`                |
| Коннектор           |         8001 | `--connector-port=`          |
| Frontend            |         3000 | `--frontend-port=`           |
| Супер-администратор |         3001 | `--superadmin-port=`         |
| Адаптер Mailgun     |         8002 | `--adapter-mailgun-port=`    |
| Адаптер Voiso       |         8003 | `--adapter-voiso-port=`      |
| Адаптер SMS-RETAIL  |         8004 | `--adapter-sms-retail-port=` |
| Адаптер Intercom    |         8005 | `--adapter-intercom-port=`   |

Все порты должны быть уникальными — даже для адаптера, который вы ещё не
активировали, так как его порт всё равно зарезервирован в `.env` на момент,
когда вы его активируете. `install.sh` проверяет это и откажется
продолжать, если два порта совпадают.

Далее скрипт:

1. Автоматически генерирует все внутренние секреты (пароли ролей БД, ключи подписи, ключи шифрования)
2. Записывает `.env`, доступный для чтения только вашему пользователю, и
   копирует файлы CA-сертификатов в `certs/`
3. Загружает Docker-образы
4. Настраивает роли базы данных (см. «Доступ к базе данных» в разделе 7) —
   для управляемой базы именно здесь он спрашивает пароль администратора
5. Сам заполняет `TRUSTED_PROXIES` (см. раздел 6), затем запускает все сервисы
6. Дожидается, пока каждый сервис сообщит о готовности (healthy, до 5 минут)
7. Переносит начальный пароль супер-администратора из `.env` в файл
   `initial-admin-password`, доступный для чтения только вам (см. раздел 5)
8. Записывает версию бандла в `.bundle_version`
9. Выводит ваш email для входа и дальнейшие шаги

Если установка прервётся на середине, **не запускайте скрипт заново с нуля**
— секреты уже сгенерированы и сохранены. Вместо этого запустите
`./install.sh --resume` — он продолжит с того места, где остановился, не
перегенерируя ничего.

Автоматизированная установка (без интерактивных вопросов) также
поддерживается — передайте нужные значения флагами, и скрипт не будет их
запрашивать. Полный список (доступен в любой момент командой
`./install.sh --help`):

```
Usage: ./install.sh [flags]

Runs interactively by default, prompting for anything not passed as a flag.
Pass all required flags to run fully non-interactively.

  --domain=...                   Domain for the main CRM
  --super-admin-domain=...       Domain for the super admin panel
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
  --cors-origins=...             Optional, derived from the two domains above if omitted
  --super-admin-email=...        Email for the initial super admin account

  --s3-endpoint=...              S3 API endpoint without the bucket, e.g. https://fra1.digitaloceanspaces.com
  --s3-region=...                S3 region, e.g. fra1 (Spaces), eu-central-1 (AWS), auto (R2)
  --s3-bucket=...                S3 bucket name (create it first, keep it private)
  --s3-access-key=...            S3 access key for that bucket
  --s3-secret-key=...            S3 secret key for that bucket

  --database=managed|bundled     Your managed Postgres 17+ (default), or the bundled
                                 container for evaluation (no backups, no high availability)
  --db-host=...                  Managed: database host
  --db-port=...                  Managed: database port
  --db-name=...                  Database name (defaults to player_pulse). Managed: create
                                 it first as the admin user below
  --db-admin-user=...            Managed: the provider's admin user that created the database
                                 (doadmin, postgres, ...). Its password is asked once, or read
                                 from PGPASSWORD, and never stored
  --db-ca-cert=...               Managed: path to the provider's CA certificate file, or
                                 "system" when its certificate chains to a public CA

  --redis=bundled|managed        The bundled Redis container (default), or your managed
                                 Redis or Valkey
  --redis-host=...               Managed: Redis host
  --redis-port=...               Managed: Redis port
  --redis-username=...           Managed: Redis username, if your provider uses one
  --redis-password=...           Managed: Redis password
  --redis-tls=true|false         Managed: connect over TLS (defaults to true)
  --redis-ca-cert=...            Managed, with TLS: path to the provider's CA certificate
                                 file; leave out when its certificate chains to a public CA

  --adapters=...                 Optional, comma-separated. Leave empty to run with none —
                                 you can add adapters later by editing COMPOSE_PROFILES in
                                 .env and running docker compose up -d.

  --api-port=...                 Host port for the API (defaults to 8000 if left blank interactively)
  --connector-port=...           Host port for the connector (defaults to 8001)
  --frontend-port=...            Host port for the CRM frontend (defaults to 3000)
  --superadmin-port=...          Host port for the super admin panel (defaults to 3001)
  --adapter-mailgun-port=...     Host port for the mailgun adapter (defaults to 8002)
  --adapter-voiso-port=...       Host port for the voiso adapter (defaults to 8003)
  --adapter-sms-retail-port=...  Host port for the sms-retail adapter (defaults to 8004)
  --adapter-intercom-port=...    Host port for the intercom adapter (defaults to 8005)

  --resume                       Reuse an existing .env instead of generating a new one
                                 (use this to retry after a failed first-time install)

  --help, -h                     Show this message and exit
```

`install.sh` запускает `./preflight.sh` перед всем остальным, передавая ему
все флаги, которые вы указали — см. «Проверка готовности заранее» выше.

Пример полностью неинтерактивной установки:

```bash
./install.sh --domain=crm.yourcompany.com --super-admin-domain=admin.yourcompany.com \
  --license=<ваша-лицензия> --mail-provider=smtp --smtp-host=... --smtp-port=587 \
  --smtp-username=... --smtp-password=... --mail-sender="Your Company <noreply@yourcompany.com>" \
  --super-admin-email=you@yourcompany.com \
  --s3-endpoint=https://fra1.digitaloceanspaces.com --s3-region=fra1 --s3-bucket=player-pulse-files \
  --s3-access-key=... --s3-secret-key=... \
  --database=managed --db-host=... --db-port=25060 --db-name=player_pulse \
  --db-admin-user=doadmin --db-ca-cert=./ca-certificate.crt --redis=bundled \
  --adapters=mailgun,voiso --api-port=8000 --connector-port=8001 --frontend-port=3000 \
  --superadmin-port=3001 --adapter-mailgun-port=8002 --adapter-voiso-port=8003
```

Порты и Redis без флага спрашиваются в терминале, со значениями по умолчанию,
как выше.

Пароль администратора управляемой базы всё равно запрашивается при настройке
ролей. Чтобы установка прошла совсем без вопросов, заранее положите его в
`PGPASSWORD` — так он не появится ни на экране, ни в истории команд:

```bash
read -rs PGPASSWORD && export PGPASSWORD
```

Значения, переданные флагами, попадают в историю команд shell. Если на
вашем сервере это важно, не передавайте секретные флаги, а введите эти
значения в ответ на вопросы.

---

## 5. Критически важные шаги после установки

Установщик выводит их в конце — не пропускайте их.

### Немедленно сохраните ключ шифрования PII

`PII_MASTER_KEY` в `.env` шифрует все персональные данные игроков. **Если он
будет утерян, эти данные невозможно будет восстановить — ни вам, ни нам.**
Установщик его не выводит. Сохраните `.env` (см. ниже) прямо сейчас — и ключ
будет у вас.

### Сохраните файл `.env`

Он содержит все секреты вашей установки, включая `PII_MASTER_KEY`. Сохраните
копию в надёжном месте вне самого сервера (менеджер паролей, хранилище
секретов — куда угодно, лишь бы надёжно).

### Включите резервное копирование базы

Для управляемой базы убедитесь, что в консоли провайдера включены
автоматические резервные копии и восстановление на момент времени — см.
«Резервные копии» в разделе 7. У встроенной базы резервных копий нет; она
только для ознакомления.

### Смените начальный пароль супер-администратора

Установщик выводит email супер-администратора, но не пароль. Пароль лежит в
файле `initial-admin-password` в этой папке, доступном для чтения только вам:

```bash
sudo cat initial-admin-password
```

Войдите с ним (раздел 8), сразу же смените пароль, затем удалите файл:

```bash
rm initial-admin-password
```

Пока файл есть, `update.sh` напоминает о нём после каждого обновления.

Установщик уже очистил `BOOTSTRAP_SUPER_ADMIN_PASSWORD=` в `.env`. В
установке бандла до 1.7.0 очистите значение сами после смены пароля, а саму
строку оставьте: если удалить её целиком, `update.sh` посчитает её новой
настройкой и запишет туда новое случайное значение.

---

## 6. Настройка реверс-прокси

Это **ваша зона ответственности** — Player Pulse не включает и не управляет
реверс-прокси за вас. Без него ваши домены не смогут достучаться до
запущенных контейнеров, и у вас не будет HTTPS.

Ниже — рабочая конфигурация `nginx`. Самая важная деталь: **у каждого блока
`location` должны быть свои собственные строки `proxy_set_header`** — nginx
не наследует их между соседними `location`-блоками, и отсутствие этих строк
— самая частая причина неработающей установки (она ломает маршрутизацию по
доменам/тенантам таким образом, что выглядит как случайная ошибка 404).

Используйте в `proxy_pass` адрес `127.0.0.1`, а не `localhost` — `localhost`
может сначала разрешиться в IPv6-адрес `::1`, где ничего не слушает.

**Приложение и API работают на одном сайте.** CRM и панель
супер-администратора обращаются к API по адресу `/api/v1` на своём же
домене, прямо из браузера. Поэтому каждому домену, на котором открывается
CRM или панель супер-администратора, нужны оба блока ниже: `/` на порт
frontend и `/api/v1` на порт API. Не выносите API на отдельный домен. То же
касается домена каждого тенанта (раздел 9): дайте ему те же два блока, что и
у CRM, например добавив его в `server_name` блока CRM.

```nginx
server {
    listen 80;
    server_name crm.yourcompany.com;

    location / {
        proxy_pass http://127.0.0.1:3000;
        proxy_set_header Host $host;
        proxy_set_header X-Real-IP $remote_addr;
        proxy_set_header X-Forwarded-For $proxy_add_x_forwarded_for;
        proxy_set_header X-Forwarded-Proto $scheme;
    }

    location /api/v1 {
        client_max_body_size 75M;
        proxy_pass http://127.0.0.1:8000;
        proxy_http_version 1.1;
        proxy_set_header Upgrade $http_upgrade;
        proxy_set_header Connection "upgrade";
        proxy_set_header Host $host;
        proxy_set_header X-Real-IP $remote_addr;
        proxy_set_header X-Forwarded-For $proxy_add_x_forwarded_for;
        proxy_set_header X-Forwarded-Proto $scheme;
    }

    # Нужно только для активированных вами адаптеров (раздел 4) — каждый
    # маршрутизируется на порт своего контейнера. Не страшно оставить блок
    # для неактивированного адаптера — трафик на него просто никогда не
    # придёт, так как вы не давали этот URL вебхука вендору.
    location /webhooks/mailgun {
        proxy_pass http://127.0.0.1:8002;
        proxy_set_header Host $host;
        proxy_set_header X-Real-IP $remote_addr;
        proxy_set_header X-Forwarded-For $proxy_add_x_forwarded_for;
        proxy_set_header X-Forwarded-Proto $scheme;
    }

    location /webhooks/voiso {
        proxy_pass http://127.0.0.1:8003;
        proxy_set_header Host $host;
        proxy_set_header X-Real-IP $remote_addr;
        proxy_set_header X-Forwarded-For $proxy_add_x_forwarded_for;
        proxy_set_header X-Forwarded-Proto $scheme;
    }

    location /webhooks/sms-retail {
        proxy_pass http://127.0.0.1:8004;
        proxy_set_header Host $host;
        proxy_set_header X-Real-IP $remote_addr;
        proxy_set_header X-Forwarded-For $proxy_add_x_forwarded_for;
        proxy_set_header X-Forwarded-Proto $scheme;
    }

    location /webhooks/intercom {
        proxy_pass http://127.0.0.1:8005;
        proxy_set_header Host $host;
        proxy_set_header X-Real-IP $remote_addr;
        proxy_set_header X-Forwarded-For $proxy_add_x_forwarded_for;
        proxy_set_header X-Forwarded-Proto $scheme;
    }
}

server {
    listen 80;
    server_name admin.yourcompany.com;

    location / {
        proxy_pass http://127.0.0.1:3001;
        proxy_set_header Host $host;
        proxy_set_header X-Real-IP $remote_addr;
        proxy_set_header X-Forwarded-For $proxy_add_x_forwarded_for;
        proxy_set_header X-Forwarded-Proto $scheme;
    }

    location /api/v1 {
        client_max_body_size 75M;
        proxy_pass http://127.0.0.1:8000;
        proxy_http_version 1.1;
        proxy_set_header Upgrade $http_upgrade;
        proxy_set_header Connection "upgrade";
        proxy_set_header Host $host;
        proxy_set_header X-Real-IP $remote_addr;
        proxy_set_header X-Forwarded-For $proxy_add_x_forwarded_for;
        proxy_set_header X-Forwarded-Proto $scheme;
    }
}

server {
    listen 80;
    server_name connector.yourcompany.com;

    location / {
        client_max_body_size 75M;
        proxy_pass http://127.0.0.1:8001;
        proxy_set_header Host $host;
        proxy_set_header X-Real-IP $remote_addr;
        proxy_set_header X-Forwarded-For $proxy_add_x_forwarded_for;
        proxy_set_header X-Forwarded-Proto $scheme;
    }
}
```

Скорректируйте порты `proxy_pass`, если вы меняли `API_PORT`/`FRONTEND_PORT`/
`SUPERADMIN_PORT`/`CONNECTOR_PORT` относительно значений по умолчанию в
`.env`.

**Для HTTPS** проще всего использовать [certbot](https://certbot.eff.org/) с
плагином nginx. `--redirect` перенаправляет все запросы по обычному HTTP на
HTTPS:

```bash
sudo certbot --nginx --redirect -d crm.yourcompany.com -d admin.yourcompany.com -d connector.yourcompany.com
```

Когда HTTPS заработает для всех доменов, две опциональные строки в каждом
блоке `server`, которому certbot добавил `listen 443 ssl`, сделают настройку
немного строже:

```nginx
    add_header Strict-Transport-Security "max-age=31536000" always;  # браузеры перестают пробовать обычный HTTP
    server_tokens off;                                               # не показывать версию nginx
```

Затем `sudo nginx -t && sudo systemctl reload nginx`.

### `TRUSTED_PROXIES`

`TRUSTED_PROXIES` сообщает приложению, с какого адреса подключается ваш
реверс-прокси, чтобы проверки при входе, ограничения частоты запросов и
журналы аудита видели реальные IP-адреса пользователей, а не адрес прокси.

**`install.sh` заполняет его сам** — gateway-адресом Docker-сети (что-то
вроде `172.18.0.1/32`). Реверс-прокси на этом же сервере подключается к
контейнерам через этот gateway, поэтому это правильное значение — делать
ничего не нужно.

`127.0.0.1` здесь **не работает**, хотя nginx и подключается к
`127.0.0.1:<порт>`: внутри контейнеров эти подключения приходят с
gateway-адреса, а не с `127.0.0.1`.

Чтобы проверить значение или задать его вручную на более старой установке:

```bash
docker inspect -f '{{range .NetworkSettings.Networks}}{{.Gateway}}{{end}}' \
  "$(docker compose -f docker-compose.on-premise.yml ps -q frontend)"
```

Впишите этот адрес в `.env` как `TRUSTED_PROXIES=<gateway-адрес>/32`, затем:

```bash
docker compose -f docker-compose.on-premise.yml up -d --force-recreate
```

Чтобы убедиться, что всё работает, войдите через ваш домен и посмотрите
последние строки лога API — там должен быть ваш собственный публичный IP, а
не `172.x.x.x`:

```bash
docker compose -f docker-compose.on-premise.yml logs --tail 5 api
```

### Реверс-прокси на другой машине

Если ваш реверс-прокси или балансировщик работает на другой машине:

1. Задайте в `.env` `BIND_ADDRESS` — приватный IP **этого** сервера
   (например, `10.0.0.5`), никогда не `0.0.0.0`.
2. Задайте `TRUSTED_PROXIES` — IP машины с реверс-прокси, например
   `10.0.0.2/32`.
3. Убедитесь, что до портов приложения на этом адресе может достучаться
   только реверс-прокси — через приватную сеть или правило облачного
   файрвола. Docker открывает опубликованные порты в обход правил
   `ufw`/`firewalld` на самом сервере (раздел 7), поэтому один только
   файрвол на сервере их **не** защищает.
4. Выполните `docker compose -f docker-compose.on-premise.yml up -d --force-recreate`.

---

## 7. Файрвол и защита сервера

Из интернета сервер должен принимать только **SSH (22), HTTP (80) и HTTPS
(443)**. Порты приложения уже слушают только `BIND_ADDRESS` (по умолчанию `127.0.0.1`), поэтому они
недоступны снаружи даже без файрвола — но файрвол закрывает и всё остальное,
что может оказаться запущенным на сервере.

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

Разрешите SSH **до** `ufw enable`, иначе вы потеряете доступ к серверу. Если
ваш облачный провайдер предлагает файрвол (AWS security groups,
DigitalOcean Cloud Firewall, Hetzner Firewall, ...), задайте там те же три
правила.

**Docker и `ufw`:** порты, которые публикует Docker, полностью обходят правила
`ufw`. Именно поэтому каждый сервис привязан к `BIND_ADDRESS` из `.env`:
`127.0.0.1`, если реверс-прокси на этом сервере, или приватный IP этого
сервера, если прокси на другой машине (раздел 6). Никогда не задавайте
`0.0.0.0`: так порты публикуются на всех интерфейсах, и `update.sh`
предупреждает об этом. Если вы когда-нибудь добавите свою запись `ports:`
(например, в override-файле), всегда начинайте её с `127.0.0.1:`.

Чтобы проверить с **другой** машины, что открыты только нужные порты
(подставьте IP вашего сервера):

```bash
nc -zv -w3 <server-ip> 22 80 443        # должны подключиться
nc -zv -w3 <server-ip> 3000 3001 8000-8005 5432 6379   # ни один не должен подключиться
```

«Connection refused» и «timed out» — оба означают, что порт закрыт. На macOS
добавьте `-G 3` — иначе каждый закрытый порт может ждать таймаута больше
минуты.

Также рекомендуется:

- **Вход по SSH только по ключам.** Когда ваш ключ заработает, задайте
  `PasswordAuthentication no` в `/etc/ssh/sshd_config` и выполните
  `sudo systemctl reload ssh`.
- **Автоматические обновления безопасности.** На Ubuntu/Debian:
  `sudo apt install unattended-upgrades && sudo dpkg-reconfigure -plow unattended-upgrades`.
- **Держите `.env` закрытым.** `install.sh` создаёт его доступным для чтения
  только вашему пользователю — не ослабляйте эти права и не копируйте файл
  туда, где его могут прочитать другие.

### Доступ к базе данных

Приложение никогда не подключается к Postgres как суперпользователь базы или
как администратор вашего провайдера. `install.sh` создаёт отдельные роли с
помощью `postgres/roles.sql`, а `update.sh` поддерживает их в актуальном
состоянии:

| Роль                                           | Может                                                            | Кто использует                                                                                         |
| ---------------------------------------------- | ---------------------------------------------------------------- | ------------------------------------------------------------------------------------------------------ |
| `DB_ADMIN_USER` (управляемая база)             | администратор вашего провайдера — создаёт и обновляет роли ниже  | `postgres/apply-roles.sh`, когда его запускают `install.sh` / `update.sh`; пароль нигде не сохраняется |
| `DB_USER` (встроенная база, суперпользователь) | всё — но только изнутри контейнера `postgres`, никогда по сети   | вы, для администрирования                                                                              |
| `pp_owner`                                     | владеет таблицами приложения                                     | миграции базы данных                                                                                   |
| `pp_app`                                       | читать и записывать данные — не может удалять или менять таблицы | все сервисы приложения                                                                                 |
| `pp_whatsapp`                                  | только своя схема `whatsapp`                                     | адаптер WhatsApp                                                                                       |

Поэтому SQL-инъекцию в приложении нельзя использовать, чтобы прочитать хеши
паролей базы, выполнить команды на сервере или удалить таблицы. `roles.sql`
останавливается с ошибкой, если у любой роли `pp_*` есть `SUPERUSER`,
`CREATEROLE`, `CREATEDB`, `REPLICATION` или `BYPASSRLS`. Пароли ролей
передаются в базу только как SCRAM-верификаторы (хешируются с помощью
`python3`), никогда открытым текстом.

Кроме того, каждый контейнер получает из `.env` только те настройки, которые
он читает, а не весь файл: пароль суперпользователя есть только у `postgres`,
пароль `pp_owner` — только у миграций, пароль `pp_whatsapp` — только у
адаптера WhatsApp. Встроенные база данных и Redis находятся в сети без выхода
в интернет.

К управляемой базе SQL-консоль открывается инструментами провайдера или
через `psql` от имени администратора с адреса, разрешённого в её файрволе.
К встроенной базе — от имени суперпользователя:

```bash
docker compose -f docker-compose.on-premise.yml exec postgres psql -U player_pulse -d player_pulse
```

(`DB_USER` и `DB_NAME` из `.env`, по умолчанию `player_pulse`.) Встроенная
база не публикует порт, поэтому GUI для базы на вашем компьютере до неё не
достанет, даже через SSH-туннель. Используйте консоль выше.

Чтобы сменить пароль одной из ролей, измените его в `.env`, затем выполните
`./postgres/apply-roles.sh docker-compose.on-premise.yml` (для управляемой
базы он спросит пароль администратора) и
`docker compose -f docker-compose.on-premise.yml up -d`.

### Резервные копии

Резервное копирование базы — задача вашего провайдера базы данных. В
консоли провайдера включите **автоматические резервные копии** и
**восстановление на момент времени** (если они не включены по умолчанию) и
проверьте, сколько хранятся копии. Восстанавливайте средствами провайдера —
шаги вокруг восстановления описаны в разделе 10.

**У встроенной базы резервных копий нет.** Она только для ознакомления.
Единственный путь назад — снапшот диска сервера, который `update.sh` просит
сделать перед каждым обновлением (раздел 10).

Резервные копии базы не содержат `.env` — храните собственную копию
(раздел 5). Загруженные файлы лежат в вашем S3-бакете, вне базы.

---

## 8. Первый вход

Перейдите на домен супер-администратора (например,
`https://admin.yourcompany.com`) и войдите с email, который вывел
установщик, и паролем из `initial-admin-password` (раздел 5).

**Первый вход с нового устройства/IP запрашивает код подтверждения**,
отправленный на вашу почту — это ожидаемое поведение системы безопасности, а
не ошибка. Введите 6-значный код, когда система его запросит.

---

## 9. Создание тенантов и пользователей

Каждый «тенант» в Player Pulse представляет отдельный бренд/операцию со
своими изолированными данными игроков. В панели супер-администратора:

1. Создайте тенант — укажите название и домен (подойдёт и поддомен вашего
   собственного домена, например `royal.yourcompany.com`, если он также
   указывает на ваш сервер и для него настроен соответствующий блок nginx).
2. Пригласите первого администратора тенанта по email.
3. Этот человек принимает приглашение (ссылка приходит на почту),
   устанавливает пароль и входит в систему на домене своего тенанта — далее
   он самостоятельно управляет своей командой, брендингом и всем остальным.

Вам (владельцу установки) нужно сделать это только один раз на каждый
тенант — дальше повседневным управлением администратор этого тенанта
занимается сам.

---

## 10. Обновление

**Установка сделана бандлом до 1.7.0 (1.0–1.6)?** Первое обновление до 1.7.0
или новее — это разовый переход со своей страницей:
[Переход на 1.7](upgrading-to-1.7.ru.md). Один раз следуйте ей вместо этого
раздела.

Когда выходит новая версия, обновляйтесь командой:

```bash
./update.sh <версия>
```

Например:

```bash
./update.sh 1.7.0
```

Первая строка вывода — версия бандла самого скрипта (`./update.sh --help`
тоже её показывает). Установленная версия бандла записана в файле
`.bundle_version`.

Скачивать новый `update.sh` самостоятельно не нужно. Если запрошенная версия
новее скрипта, он скачивает `update.sh` этой версии, проверяет, что это
нужный скрипт, заменяет им себя и продолжает, так что выполняются шаги
обновления именно этого релиза. Если скачать не удалось, он останавливается,
ничего не изменив.

Скрипт:

1. Спрашивает про `BIND_ADDRESS`, если его нет в `.env` (только у установок
   до 1.7.0): ваш реверс-прокси на этом сервере? Да — `127.0.0.1`;
   нет — скрипт спрашивает приватный IP этого сервера (раздел 6)
2. **Просит подтвердить, что снапшот базы данных сделан** (см. «Сначала
   сделайте снапшот» ниже) — если ответить «нет», он останавливается, ничего
   не меняя
3. Скачивает compose-файл новой версии
4. Делает резервную копию текущего compose-файла и заменяет его
5. Добавляет новые настройки в `.env` (см. ниже), а для установки на
   встроенных контейнерах добавляет `bundled-db` / `bundled-redis` в
   `COMPOSE_PROFILES`, если их там нет
6. Загружает новые образы и обновляет роли базы данных (см. «Доступ к базе
   данных» в разделе 7), пока старая версия продолжает работать. Для
   управляемой базы — только если релиз изменил `postgres/roles.sql`, и
   тогда он спрашивает пароль `DB_ADMIN_USER` (или берёт его из
   `PGPASSWORD`)
7. Перезапускает всё и ждёт, пока каждый сервис сообщит о готовности
   (healthy, до 5 минут); миграции базы данных для новой версии выполняются
   автоматически при запуске
8. Записывает новую версию в `.bundle_version` и выводит дальнейшие шаги,
   если они есть

Опции:

- `--yes` подтверждает снапшот базы — для запуска из скриптов. Также
  отвечает «да» на разовый вопрос о переходе с бандлов до 1.7.0 и на вопрос
  `--rollback`.
- `--non-interactive` никогда не задаёт вопросов. Там, где нужен ответ
  (снапшот без `--yes`, нет `BIND_ADDRESS`, разовый переход с бандлов до
  1.7.0), скрипт
  останавливается, ничего не меняя, и выводит, что добавить или какой флаг
  передать. Если релиз меняет роли управляемой базы, нужен заданный
  `PGPASSWORD`, иначе скрипт так же останавливается.

`update.sh` нужен Docker Compose 2.20 или новее — скрипт проверяет это до
любых изменений.

**Сначала сделайте снапшот.** Миграции базы данных новой версии нельзя
отменить через `--rollback`, поэтому прямо перед обновлением сделайте
снапшот базы:

- **Управляемая база:** резервная копия или снапшот в консоли провайдера.
- **Встроенная база:** снапшот диска сервера (у облачного провайдера или в
  гипервизоре) — того диска, на котором лежит каталог данных Docker.

Ваши загруженные файлы хранятся в вашем S3-бакете, обновления их не
затрагивают.

**Новые настройки добавляются автоматически.** Если релиз добавляет что-то
новое в `.env` (например, порт нового адаптера), `update.sh` заполнит это
за вас — сгенерирует новый секрет или подставит подходящее значение по
умолчанию, смотря что применимо. Отслеживать, что изменилось между
версиями, самостоятельно не нужно.

Скрипт останавливается и спрашивает только тогда, когда новой настройке
действительно нужно значение, которое можете предоставить только вы
(например, данные аккаунта новой интеграции). В этом случае он выводит
точный список значений, которые нужно добавить в `.env`, и завершается, не
перезапуская контейнеры — добавьте их и запустите ту же команду
`./update.sh <версия>` ещё раз.

**Проверка обновлений**: `./update.sh --check` — только чтение, выводит
вашу текущую установленную версию и сообщает, доступна ли более новая, ничего
не меняя.

**Откат**: `./update.sh --rollback` возвращает к последней версии, которая
была запущена перед вашим последним успешным обновлением. Это отслеживается
в небольшом файле `.version_history` рядом с `.env` — вам не нужно
запоминать номера версий самостоятельно. Если запустить его два раза
подряд, откат продолжит идти дальше назад по истории обновлений, а не будет
скакать между теми же двумя версиями. Если откатываться не к чему (свежая
установка, которую ещё ни разу не обновляли, либо этот файл отсутствует),
скрипт прямо об этом сообщает и не трогает запущенные контейнеры — вы
всегда можете обновиться или откатиться на конкретную версию вручную:
`./update.sh <версия>`.

`update.sh` устанавливает только 1.7.0 и новее, поэтому откат на более старый
бандл он не выполняет. Путь назад — снапшот, сделанный перед переходом, плюс
сохранённый compose-файл (`docker-compose.on-premise.yml.pre-1.7`): см. «Если
что-то пошло не так» на странице
[Переход на 1.7](upgrading-to-1.7.ru.md#8-если-что-то-пошло-не-так).

Откат возвращает приложение, но не отменяет изменения в базе данных,
сделанные новой версией. Большинство релизов меняют базу, и тогда старая
версия на ней не запускается: её сервис `migrations` останавливается с
ошибкой `no migration found for version ...`, и больше ничего не стартует.
Поэтому `--rollback` предупреждает и сначала спрашивает (`--yes` пропускает
вопрос). Если отменяемое обновление меняло базу, сначала восстановите
снапшот, сделанный перед ним, как описано ниже, а если сомневаетесь, сначала
свяжитесь с нами.

**Управляемая база:**

1. Остановите приложение:
   `docker compose -f docker-compose.on-premise.yml stop`
2. Восстановите снапшот в консоли провайдера. Если провайдер восстанавливает
   его как новый сервер базы данных со своим адресом, впишите его в `.env`
   (`DB_HOST`, `DB_PORT`, а также `DB_CA_CERT`, если у него другой
   CA-сертификат) и разрешите IP этого сервера в его файрволе.
3. Вернитесь на версию, с которой сделан снапшот: `./update.sh --rollback`,
   на вопрос ответьте y.

**Встроенная база:** восстановите снапшот диска сервера. Он возвращает
сервер в состояние до обновления, включая предыдущую версию; проверьте
командой `docker compose -f docker-compose.on-premise.yml ps -a`. Если
снапшот охватывал только диск с данными Docker, выполните также
`./update.sh --rollback`.

Чтобы восстановить снапшот управляемой базы без смены версии, выполните
шаги 1–2, затем вместо шага 3 —
`docker compose -f docker-compose.on-premise.yml up -d`. Всё, что было
записано после создания снапшота, теряется.

После каждого успешного обновления или отката скрипт также выводит ссылку
на release notes этой версии, чтобы вы могли посмотреть, что изменилось.

---

## 11. Устранение неполадок

**`install.sh` сразу останавливается с «Preflight found critical issues»**
Это не баг — `install.sh` автоматически запускает `./preflight.sh` перед
тем, как что-либо трогать, и останавливается, если что-то гарантированно
приведёт к сбою (Docker не запущен, неподходящая архитектура процессора,
конфликт портов и т.д.). Запустите `./preflight.sh` отдельно, чтобы увидеть
полный список проблем, исправьте их и запустите `./install.sh` заново.

**Установка или обновление сообщает, что сервис не healthy**
`install.sh` и `update.sh` ждут каждый сервис до 5 минут, затем называют
те, что не стали healthy, и выводят для каждого команду `logs`. Выполните
их. Состояние всех сервисов:

```bash
docker compose -f docker-compose.on-premise.yml ps -a
```

В колонке статуса для каждого сервиса с healthcheck видно `(healthy)`,
`(unhealthy)` или `(health: starting)`. `migrations` запускается один раз и
должен показывать `exited (0)`; любой другой код завершения означает, что
миграции не прошли, причина — в логах:

```bash
docker compose -f docker-compose.on-premise.yml logs migrations api
```

Частые причины: неверный лицензионный ключ, проблема подключения к базе
данных, или конфликт портов с чем-то ещё, уже запущенным на сервере.

**Обновление сообщает `Failed to download docker-compose.on-premise.yml`**
Такой версии нет среди релизов, или сервер не может достучаться до GitHub.
Ничего не было изменено. Проверьте версию на
[странице релизов](https://github.com/Moai-Team-LLC/player-pulse-on-premise/releases)
и что сервер достаёт `github.com` и `raw.githubusercontent.com` по 443.

**Не загружается логотип, картинка письма или файл импорта**
Почти всегда дело в настройках S3. Сверьте значения `S3_*` в `.env` с
«Подготовка файлового хранилища» в разделе 2: endpoint без имени бакета,
правильный регион и ключ доступа с правами на чтение, запись, удаление и
листинг этого бакета. Точная ошибка — в логах:

```bash
docker compose -f docker-compose.on-premise.yml logs api import_worker
```

После исправления `.env` выполните `docker compose -f docker-compose.on-premise.yml up -d --force-recreate`.

**Конкретный домен возвращает 404 или ведёт не туда**
Почти всегда это неправильная настройка реверс-прокси — проверьте, что у
каждого блока `location` есть свои собственные строки `proxy_set_header`
(см. раздел 6).

**В логах и проверках входа видны `172.x.x.x` вместо IP-адресов пользователей**
`TRUSTED_PROXIES` пустой или неверный — см. «`TRUSTED_PROXIES`» в разделе 6.

**`update.sh` останавливается с сообщением «Bundle X requires new config you need to provide manually»**
Это не ошибка — это обновление добавило настройку, значение для которой
можете предоставить только вы (см. раздел 10). Добавьте перечисленные ключи
в `.env` с реальными значениями, затем запустите ту же команду
`./update.sh <версия>` ещё раз. Ничего ещё не перезапускалось, откатывать
нечего.

**Preflight сообщает «Database ... is not reachable» (или «Redis ... is not reachable»)**
Сверьте `DB_HOST` / `DB_PORT` (или `REDIS_HOST` / `REDIS_PORT`) в `.env` с
параметрами подключения у провайдера и проверьте, что файрвол провайдера
(«trusted sources») разрешает IP этого сервера.

**`update.sh` останавливается с сообщением «Bundle X changes the database roles, which needs the password of DB_ADMIN_USER»**
Релиз изменил `postgres/roles.sql`, а у запуска не было терминала, чтобы
спросить пароль администратора. Запустите ту же команду в терминале или
сначала положите пароль в `PGPASSWORD` (как — показано в разделе 4).
Ничего не было изменено.

**`install.sh` или `update.sh` останавливается с сообщением «Setting up / Updating database roles failed»**
Причина указана в ошибке выше этой строки. `Missing in .env: ...` означает,
что не хватает пароля роли — добавьте его как `KEY=<значение>` со значением
из `openssl rand -hex 32` и запустите снова. `canceling statement due to lock
timeout` означает, что что-то несколько секунд держало блокировку таблицы;
ничего не изменилось, просто запустите снова. Во время обновления работающая
версия не затрагивается. Для управляемой базы проверьте также:

- `Postgres 17 or newer is required` — обновите сервер базы данных.
- `the extensions pg_trgm and btree_gist must be available` — провайдер не
  предоставляет одно из них на этом сервере.
- `database ... must be owned by ...` — база создана не от имени
  `DB_ADMIN_USER`. Создайте её от имени этого пользователя или смените
  владельца на него.
- `password authentication failed` или ошибка сертификата — неверны пароль
  администратора, `DB_ADMIN_USER` или `DB_CA_CERT` (см. «База данных» в
  разделе 2).
- `CA certificate not readable` — файла из `DB_CA_CERT` нет или он не
  читается: `chmod 644 certs/db-ca.crt`.
- `run this as a superuser or as a role with CREATEROLE` — `DB_ADMIN_USER`
  не является пользователем-администратором провайдера.
- `role ... exists but ... has no ADMIN option on it` — роли приложения
  созданы другим администратором. Укажите его в `DB_ADMIN_USER`.
- `... must each be at least 16 characters` — пароль роли в `.env` слишком
  короткий. Замените его значением из `openssl rand -hex 32`.
- `No terminal to ask for the ... password` — запустите скрипт в терминале
  или передайте пароль администратора в `PGPASSWORD`.

**`update.sh` останавливается с "postgres/ in this directory isn't a writable folder"**
Более старый `update.sh` запустил новую версию, и Docker создал пустую папку
`postgres/`, принадлежащую root. Удалите её (`sudo rm -r postgres`) и
повторите тот же `./update.sh <версия>`. Ничего не было изменено.

**Обновление сообщает `Failed to download update.sh for release v...`**
Как и с `docker-compose.on-premise.yml`: такой версии нет среди релизов, или
сервер не может достучаться до `raw.githubusercontent.com`. Ничего не было
изменено.

**Сервисы пишут в лог `too many clients already`**
Сервисы вместе открывают больше подключений к базе, чем она допускает. См.
«Бюджет подключений» в разделе 2.

**Сервисы пишут в лог `password authentication failed for user "pp_app"` (или `pp_owner`)**
Пароль в `.env` и пароль в базе различаются — обычно после ручного
редактирования `.env`. Выполните
`./postgres/apply-roles.sh docker-compose.on-premise.yml` (он приводит базу в
соответствие с `.env`), затем `docker compose -f docker-compose.on-premise.yml up -d`.

**`update.sh` останавливается, сообщая, что ваши файлы хранятся во встроенном контейнере MinIO**
Старые версии поставлялись с контейнером MinIO для хранения файлов; текущие
версии используют ваш собственный S3-бакет. Создайте бакет, как описано в
«Подготовка файлового хранилища» (раздел 2), скопируйте в него существующие
файлы (например, с помощью [rclone](https://rclone.org/) — свяжитесь с нами,
если нужна помощь), укажите его в значениях `S3_*` в `.env` и запустите
обновление ещё раз. Ничего не было изменено.

**Активированный адаптер ничего не получает от вендора (например, нет вебхуков о статусе доставки)**
Проверьте, что ваш реверс-прокси действительно маршрутизирует путь
`/webhooks/...` этого адаптера на порт его контейнера (раздел 6), и что вы
передали вендору правильный публичный URL для него.

**Строка в логах вида `[license] WARNING: license expired - N day(s) left in grace period, renew immediately`**
Это ожидаемое поведение, а не ошибка. Ваша лицензия имеет фиксированный
срок действия; после его истечения приложение продолжает работать ещё 14
дней (льготный период), чтобы у вас было время на продление, ежедневно
выводя это предупреждение в логи. Свяжитесь с нами для продления до
окончания льготного периода — после этого приложение откажется
запускаться (`license expired and grace period has ended`) до тех пор,
пока не будет установлен новый лицензионный ключ.

---

## 12. Поддержка

Свяжитесь с нами напрямую за помощью по установке, чтобы сообщить о
проблеме или запросить новую лицензию/версию. Контакты поддержки были
предоставлены при подписании контракта.

Обращаясь к нам, опишите проблему своими словами: что вы запускали, что
ожидали и текст ошибки. Вставляйте только те строки, которые выбрали сами,
прочитав их. Ваши данные остаются на вашем сервере, поэтому не передавайте
нам:

- дампы или резервные копии базы данных
- `.env` или `initial-admin-password`
- логи или скриншоты с персональными данными игроков (имена, email, номера
  телефонов)

Скрипты никогда ничего не собирают и не выгружают с вашего сервера.
