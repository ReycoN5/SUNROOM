-- ============================================================================
-- Sunroom — бронирования: таблица, статусы, индексы, RLS
-- ============================================================================

create type public.booking_status as enum (
  'pending',    -- новая заявка
  'confirmed',  -- подтверждена
  'rejected',   -- отклонена
  'cancelled',  -- отменена
  'completed'   -- завершена
);

comment on type public.booking_status is 'Статус бронирования Sunroom';

create table public.bookings (
  id               uuid primary key default gen_random_uuid(),
  client_name      text not null,
  phone            text not null,
  service          text not null,
  booking_date     date not null,
  booking_time     time not null,
  duration_minutes smallint not null,
  status           public.booking_status not null default 'pending',
  created_at       timestamptz not null default now(),

  constraint bookings_client_name_check
    check (char_length(btrim(client_name)) between 2 and 60),

  -- телефон хранится в нормализованном виде: +79235037005
  constraint bookings_phone_check
    check (phone ~ '^\+[1-9][0-9]{9,14}$'),

  constraint bookings_service_check
    check (service in ('sunbed_60', 'sunbed_120')),

  constraint bookings_duration_check
    check (duration_minutes in (60, 120)),

  -- длительность всегда соответствует услуге
  constraint bookings_service_duration_check
    check (
      (service = 'sunbed_60'  and duration_minutes = 60) or
      (service = 'sunbed_120' and duration_minutes = 120)
    ),

  -- только ровные получасовые слоты
  constraint bookings_slot_check
    check (
      extract(second from booking_time) = 0 and
      extract(minute from booking_time)::integer % 30 = 0
    )
);

comment on table public.bookings is
  'Заявки на запись. Читается и изменяется только через service_role / Edge Functions.';

comment on column public.bookings.booking_date is
  'Локальная дата студии (Asia/Novokuznetsk), без часового пояса.';
comment on column public.bookings.booking_time is
  'Локальное время начала слота (Asia/Novokuznetsk).';

-- Поиск занятости по дню и проверка пересечений.
create index bookings_date_time_idx
  on public.bookings (booking_date, booking_time);

create index bookings_status_idx
  on public.bookings (status);

-- Антиспам: сколько заявок телефон отправил за последнее время.
create index bookings_phone_created_idx
  on public.bookings (phone, created_at desc);

-- Защита от повторной отправки: один телефон не может держать
-- две активные заявки на одно и то же время.
create unique index bookings_active_unique_idx
  on public.bookings (phone, booking_date, booking_time)
  where status in ('pending', 'confirmed');

-- ----------------------------------------------------------------------------
-- RLS: у anon и authenticated нет никакого доступа к персональным данным.
-- Пишет и читает только сервер (service_role обходит RLS).
-- ----------------------------------------------------------------------------
alter table public.bookings enable row level security;

revoke all on table public.bookings from anon, authenticated;
grant select, insert, update, delete on table public.bookings to service_role;

grant usage on type public.booking_status to service_role;
