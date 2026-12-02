# Sunroom — база данных и серверная часть бронирования

Этап 1: схема, атомарное создание заявки, RLS, Edge Function.
Сайт (`site/`) на этом этапе не менялся, Telegram-бот не подключён.

## Что внутри

```
supabase/
  config.toml
  migrations/
    20261202090000_create_bookings.sql        таблица, статусы, индексы, RLS
    20261202090100_create_booking_function.sql атомарная функция create_booking
    20261202120000_fix_working_hours.sql       фикс обхода часов + CHECK на таблице
    20261202130000_add_expired_status.sql      новый статус expired
    20261202131000_booking_expiry.sql          срок 15 минут, истечение, confirm
    20261202132000_schedule_expiry.sql         pg_cron-задача очистки (если доступен)
    20261202140000_use_clock_timestamp.sql     фактическое время вместо now()
  functions/
    _shared/cors.ts                            CORS и JSON-ответы
    create-booking/index.ts                    POST /functions/v1/create-booking
  tests/
    booking_regression.sql                     регрессия валидации и часов (psql)
    booking_expiry_regression.sql              регрессия истечения (psql)
    booking_clock_timestamp_regression.sql     регрессия фактического времени (psql)
    booking_clock_timestamp_concurrency.sh     гонка confirm vs блокировка
```

### Таблица `public.bookings`

| Поле | Тип | Примечание |
|---|---|---|
| `id` | `uuid` | `gen_random_uuid()` |
| `client_name` | `text` | 2–60 символов |
| `phone` | `text` | нормализованный: `+79235037005` |
| `service` | `text` | `sunbed_60` или `sunbed_120` |
| `booking_date` | `date` | локальная дата студии |
| `booking_time` | `time` | локальное время, шаг 30 минут |
| `duration_minutes` | `smallint` | 60 или 120, соответствует услуге |
| `status` | `booking_status` | см. ниже |
| `created_at` | `timestamptz` | `now()`, задаётся базой |
| `expires_at` | `timestamptz` | `created_at + 15 минут`, задаётся базой |

Статусы: `pending`, `confirmed`, `rejected`, `cancelled`, `completed`, `expired`.

`expired` — заявка не подтверждена за 15 минут. Она остаётся в таблице для
истории, не занимает слот и не считается активным дублем.

### Функция `public.create_booking(...)`

- проверяет имя, телефон, услугу и соответствие длительности;
- проверяет формат даты/времени, прошлое, горизонт 90 дней, часы 10:00–20:00;
- берёт `pg_advisory_xact_lock` на дату — проверка занятости и вставка атомарны;
- считает максимальное число одновременных визитов и сравнивает с числом кабин;
- отбивает повторную заявку (`duplicate`) и спам с одного номера (`rate_limited`);
- возвращает `booking_result`: `id`, `status`, `booking_date`, `booking_time`,
  `duration_minutes` — без имени и телефона.

Настройки студии — константы в начале функции: `c_open`, `c_close`, `c_cabins`,
`c_slot_minutes`, `c_horizon_days`, `c_cooldown`, `c_max_requests`.
Меняются новой миграцией (`create or replace function`).

### Автоматическое истечение (15 минут)

- `created_at` и `expires_at` — `timestamptz`. Триггер
  `bookings_enforce_expiry_trg` при вставке берёт `clock_timestamp()` и ставит
  `created_at` (фактический момент вставки) и
  `expires_at = created_at + interval '15 minutes'`. Время браузера и время
  начала транзакции не используются.
- `CHECK bookings_expiry_check` и триггер не позволяют продлить срок или
  переписать время создания после вставки (`expiry_is_immutable`).
- Перед проверкой занятости `create_booking` под `pg_advisory_xact_lock`
  переводит просроченные `pending` этой даты в `expired`. После ожидания
  блокировки время фиксируется заново через `clock_timestamp()`. Слот сразу
  свободен, запись сохраняется.
- `public.expire_pending_bookings()` — фоновая очистка: переводит все
  просроченные `pending` в `expired` по фактическому времени, возвращает число
  изменённых строк. Безопасна для повторных и конкурентных запусков
  (`for update skip locked`).
- `public.confirm_booking(uuid)` — подтверждение для будущего админ-API:
  - сначала блокирует строку `for update` (при необходимости ждёт);
  - только после ожидания фиксирует `clock_timestamp()`;
  - `confirmed`, если статус `pending` и срок не вышел;
  - `booking_expired`, если срок вышел (заявка становится `expired`);
  - `booking_not_pending` / `booking_not_found` для остальных случаев.
- Переход `expired → pending/confirmed` запрещён триггером
  `bookings_status_transition_trg` (`invalid_status_transition`).
- Частичный уникальный индекс `bookings_active_unique_idx` по-прежнему
  учитывает только `pending` и `confirmed`, поэтому `expired` не блокирует
  повторную запись.

### Безопасность

- RLS включён; у `anon` и `authenticated` отозваны все права на таблицу.
- `execute` на `create_booking`, `expire_pending_bookings`, `confirm_booking`
  отозван у `public`, `anon`, `authenticated` и выдан только `service_role`.
- Клиент вызывает только Edge Function; `service_role` живёт в её окружении.
- Функции не возвращают имя и телефон.
- Клиент не может менять статус, продлевать срок или отменять истечение.
- Уникальный частичный индекс `(phone, booking_date, booking_time)`
  для активных статусов — страховка от гонки и повторной отправки.

## Развёртывание

```bash
# 1. CLI и вход
npm i -g supabase
supabase login

# 2. Связка с проектом (ref — из URL проекта)
supabase link --project-ref <project-ref>

# 3. Миграции
supabase db push

# 4. Секреты функции (service_role платформа подставляет сама)
#    Список источников — реальные адреса сайта через запятую, без пробелов.
supabase secrets set ALLOWED_ORIGINS="<адрес-сайта>"

# 5. Деплой функции
supabase functions deploy create-booking --no-verify-jwt
```

`--no-verify-jwt` уже прописан в `config.toml`, но флаг надёжнее при ручном деплое.

### CORS: запрещено по умолчанию

`ALLOWED_ORIGINS` — обязательная переменная. Если она не задана, браузерные
запросы получают `403 forbidden_origin` и не содержат
`Access-Control-Allow-Origin`. Автоматического «разрешить все» больше нет.

- Пока адрес тестового сайта неизвестен, переменную не заполняем выдуманным
  доменом. После появления адреса (например, `http://localhost:8099` локально
  или реальный домен на хостинге) указываем его точно, со схемой:
  `ALLOWED_ORIGINS="http://localhost:8099"`.
- Несколько источников — через запятую: `https://a.example,https://b.example`.
- Запросы без заголовка `Origin` (curl, сервер-сервер) CORS не подпадают и
  обрабатываются валидацией функции.

Локально:

```bash
supabase start
supabase db reset
cp supabase/.env.example supabase/.env
supabase functions serve create-booking --env-file supabase/.env --no-verify-jwt
```

### Фоновая очистка

Основной механизм уже работает внутри `create_booking`. Дополнительно
`expire_pending_bookings()` можно вызывать раз в минуту.

В Supabase:

1. Dashboard → Database → Extensions → включить `pg_cron`.
2. Применить миграцию `20261202132000_schedule_expiry.sql` (`supabase db push`)
   или выполнить её SQL вручную. Она сама создаёт задачу
   `sunroom-expire-pending` с расписанием `* * * * *`.
3. Проверить:

```sql
select jobid, jobname, schedule, command, active
  from cron.job
 where jobname = 'sunroom-expire-pending';
```

Если `pg_cron` недоступен (например, Yandex Managed PostgreSQL), миграция
ничего не делает. Тогда очистку запускает внешний планировщик тем же SQL:

```sql
select public.expire_pending_bookings();
```

Публичный HTTP-endpoint для очистки не нужен и не создаётся.

## Проверка

### 1. Успешная заявка

```bash
curl -i -X POST "https://<ref>.supabase.co/functions/v1/create-booking" \
  -H "Authorization: Bearer <ANON_KEY>" \
  -H "Content-Type: application/json" \
  -H "Origin: <адрес-сайта>" \
  -d '{"client_name":"Анна","phone":"+7 923 503-70-05","service":"sunbed_60","booking_date":"2026-12-10","booking_time":"12:00"}'
```

Ожидается `201` и `{"ok":true,"booking":{...}}` без имени и телефона.

### 2. Конфликты и ошибки

| Запрос | Ответ |
|---|---|
| тот же слот, другой номер | `409 slot_taken` |
| тот же номер, тот же слот | `409 duplicate` |
| `booking_time: "12:15"` | `400 invalid_time` |
| `service: "massage"` | `400 invalid_service` |
| `service: "toString"` / `"__proto__"` | `400 invalid_service` |
| `duration_minutes: 120` при `sunbed_60` | `400 invalid_duration` |
| дата в прошлом | `422 past_date` |
| `19:00` + 120 минут | `422 outside_hours` |
| `23:00` + 60 минут (переход через полночь) | `422 outside_hours` |
| `22:00` + 120 минут (переход через полночь) | `422 outside_hours` |
| `19:00` + 60 минут (конец ровно в 20:00) | `201` |
| 4-я заявка с номера за 10 минут | `429 rate_limited` |

### 3. Проверка в SQL Editor

```sql
-- RLS: anon не должен видеть строки
set role anon;
select * from public.bookings;          -- permission denied

-- Прямой вызов функции запрещён
select public.create_booking('X','+79230000000','sunbed_60',current_date+1,'12:00',60);

-- Активные заявки
reset role;
select id, booking_date, booking_time, duration_minutes, status, expires_at
  from public.bookings
 where status in ('pending','confirmed')
 order by booking_date, booking_time;

-- Подтверждение (серверная функция, только service_role)
select public.confirm_booking('<uuid>');   -- confirmed | booking_expired

-- Фоновая очистка (безопасна для повторного вызова)
select public.expire_pending_bookings();
```

### 4. Конкурентность

Два одновременных запроса на один слот дают ровно один `201` и один `409`.
Проверено локально: 8 параллельных вызовов → 1 успех, 7 `slot_taken`.

### 5. Регрессионные проверки

```bash
psql "$DATABASE_URL" -v ON_ERROR_STOP=1 -f supabase/tests/booking_regression.sql
psql "$DATABASE_URL" -v ON_ERROR_STOP=1 -f supabase/tests/booking_expiry_regression.sql
psql "$DATABASE_URL" -v ON_ERROR_STOP=1 -f supabase/tests/booking_clock_timestamp_regression.sql

# Гонка с ожиданием блокировки между сессиями:
DATABASE_URL="$DATABASE_URL" bash supabase/tests/booking_clock_timestamp_concurrency.sh
```

SQL-скрипты выполняются в транзакции и откатывают данные. Скрипт
конкурентности создаёт фиктивную заявку и удаляет её в конце.

`booking_regression.sql` проверяет:

- `23:00 + 60` и `22:00 + 120` → `outside_hours` (переход через полночь);
- `19:00 + 60` и `18:00 + 120` → успех (конец ровно в 20:00);
- `19:30 + 60` → `outside_hours`;
- обычная бронь внутри графика;
- дубли и занятость;
- CHECK на таблице для прямых вставок мимо функции.

`booking_expiry_regression.sql` проверяет:

- новая заявка `pending` со сроком ровно 15 минут;
- до истечения слот занят, после — свободен, старая заявка `expired`;
- повторная запись тем же номером после истечения;
- подтверждение до истечения → `confirmed`;
- подтверждение после истечения → `booking_expired` + `expired`;
- подтверждённая, отклонённая и отменённая заявки не истекают;
- `expired → pending` запрещён, срок нельзя продлить;
- повторная очистка возвращает `0` и не меняет записи;
- частичный уникальный индекс не включает `expired`.

`booking_clock_timestamp_regression.sql` проверяет:

- `created_at` и `expires_at` имеют тип `timestamp with time zone`;
- `created_at` — фактический момент вставки, а не начало транзакции;
- `expires_at` ровно на 15 минут позже `created_at`;
- очистка использует фактическое время, а не начало транзакции;
- подтверждение после фактического истечения отклоняется.

`booking_clock_timestamp_concurrency.sh` проверяет:

- транзакция началась до истечения, но `confirm_booking` дождался блокировки
  уже после истечения — возвращается `booking_expired`, статус `expired`.

Сценарии с 15-минутным ожиданием не используются: тест «состаривает» заявку
через временное отключение защитного триггера, сохраняя согласованность
`created_at`/`expires_at`. В production срок остаётся 15 минут.

### 6. Рабочие часы: вторая линия защиты

`20261202120000_fix_working_hours.sql` добавляет на `bookings` ограничение
`bookings_working_hours_check`, которое сравнивает полные `timestamp`
(`booking_date + booking_time`) и учитывает `duration_minutes`. Оно закрывает
обход часов даже для вставок мимо `create_booking`.

Ограничение добавлено как `NOT VALID`, чтобы не ломать миграцию при наличии
старых строк. Для новых строк оно действует сразу. После очистки старых данных:

```sql
alter table public.bookings validate constraint bookings_working_hours_check;
```

При изменении `c_open` / `c_close` в функции ограничение нужно обновить
отдельной миграцией.

## Ограничения этапа

- Нет Telegram-бота и уведомлений — следующий этап.
- Нет эндпоинта свободных слотов: клиент пока не подключён к API.
- Нет админки: подтверждение доступно через `public.confirm_booking(uuid)`
  (для будущего админ-API), статусы — через `service_role` / SQL.
- Лимит по IP не реализован; защита от спама — по номеру телефона.
- `pg_cron` в Supabase нужно включить вручную; без него очистку запускает
  внешний планировщик (`select public.expire_pending_bookings();`).
- Время истечения считается по `now()` транзакции PostgreSQL; часы клиента
  не используются.
