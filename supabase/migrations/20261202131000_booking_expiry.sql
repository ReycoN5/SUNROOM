-- ============================================================================
-- Sunroom — автоматическое истечение неподтверждённых заявок
--
-- Бизнес-правило: заявка в статусе pending живёт 15 минут с момента вставки.
-- Если администратор не подтвердил её, она переходит в expired, слот
-- освобождается, а сама заявка остаётся в таблице для истории.
--
-- Время считается только на сервере:
--   * created_at / expires_at — timestamptz;
--   * expires_at вычисляется триггером при вставке (created_at + 15 минут);
--   * изменить created_at / expires_at после вставки нельзя.
--
-- Освобождение слотов работает в двух местах:
--   1) в create_booking под тем же advisory lock, что и проверка занятости;
--   2) в expire_pending_bookings() — для периодического запуска (pg_cron).
--
-- Подтверждение — confirm_booking(): атомарно подтверждает pending, если срок
-- не истёк, иначе переводит в expired и возвращает booking_expired.
--
-- Миграция forward-only: предыдущие миграции не изменяются.
-- ============================================================================

-- ----------------------------------------------------------------------------
-- 1. Срок жизни заявки
-- ----------------------------------------------------------------------------
alter table public.bookings
  add column if not exists expires_at timestamptz;

-- Существующие записи получают срок от своего created_at.
update public.bookings
   set expires_at = created_at + interval '15 minutes'
 where expires_at is null;

alter table public.bookings
  alter column expires_at set default (now() + interval '15 minutes'),
  alter column expires_at set not null;

-- Срок всегда ровно 15 минут от создания. CHECK страхует от ручных правок.
alter table public.bookings
  add constraint bookings_expiry_check
  check (expires_at = created_at + interval '15 minutes');

comment on column public.bookings.expires_at is
  'Момент автоматического истечения pending-заявки: created_at + 15 минут.';

-- ----------------------------------------------------------------------------
-- 2. Триггер: серверное время и неизменяемость срока
-- ----------------------------------------------------------------------------
create or replace function public.bookings_enforce_expiry()
returns trigger
language plpgsql
set search_path = public, pg_temp
as $$
begin
  if tg_op = 'INSERT' then
    -- Не доверяем времени клиента: момент создания и срок задаёт база.
    new.created_at := now();
    new.expires_at := new.created_at + interval '15 minutes';
    return new;
  end if;

  -- Продлить или переписать срок после вставки нельзя.
  if new.created_at is distinct from old.created_at
     or new.expires_at is distinct from old.expires_at then
    raise exception 'expiry_is_immutable';
  end if;

  return new;
end;
$$;

drop trigger if exists bookings_enforce_expiry_trg on public.bookings;

create trigger bookings_enforce_expiry_trg
  before insert or update on public.bookings
  for each row execute function public.bookings_enforce_expiry();

-- ----------------------------------------------------------------------------
-- 3. Запрет возврата expired обратно в активные статусы
-- ----------------------------------------------------------------------------
create or replace function public.bookings_check_status_transition()
returns trigger
language plpgsql
set search_path = public, pg_temp
as $$
begin
  if old.status = 'expired' and new.status in ('pending', 'confirmed') then
    raise exception 'invalid_status_transition';
  end if;
  return new;
end;
$$;

drop trigger if exists bookings_status_transition_trg on public.bookings;

create trigger bookings_status_transition_trg
  before update of status on public.bookings
  for each row execute function public.bookings_check_status_transition();

-- ----------------------------------------------------------------------------
-- 4. Индекс для быстрого поиска просроченных pending
-- ----------------------------------------------------------------------------
create index if not exists bookings_pending_expiry_idx
  on public.bookings (expires_at)
  where status = 'pending';

-- Частичный уникальный индекс bookings_active_unique_idx уже ограничен
-- status in ('pending','confirmed'), поэтому expired не считается активным
-- дублем и не блокирует повторную запись. Менять его не требуется.

-- ----------------------------------------------------------------------------
-- 5. Фоновая очистка: единая безопасная точка входа
-- ----------------------------------------------------------------------------
create or replace function public.expire_pending_bookings()
returns integer
language plpgsql
security definer
set search_path = public, pg_temp
as $$
declare
  v_count integer;
begin
  -- skip locked: строки, которые прямо сейчас подтверждает/истекает другая
  -- транзакция, не блокируют очистку. Их обработает эта же транзакция-владелец
  -- или следующий запуск. Повторный запуск безопасен: уже expired не трогаем.
  with expired as (
    select id
      from public.bookings
     where status = 'pending'
       and expires_at <= now()
     order by id
     for update skip locked
  )
  update public.bookings b
     set status = 'expired'
    from expired e
   where b.id = e.id;

  get diagnostics v_count = row_count;
  return v_count;
end;
$$;

comment on function public.expire_pending_bookings() is
  'Переводит просроченные pending в expired. Возвращает число изменённых строк.';

-- ----------------------------------------------------------------------------
-- 6. Подтверждение администратором
-- ----------------------------------------------------------------------------
create or replace function public.confirm_booking(p_id uuid)
returns text
language plpgsql
security definer
set search_path = public, pg_temp
as $$
declare
  v_row    public.bookings;
  v_status public.booking_status;
begin
  if p_id is null then
    raise exception 'booking_not_found';
  end if;

  -- Один UPDATE решает исход атомарно: строка блокируется, конкурентное
  -- истечение ждёт и перепроверяет status = 'pending'.
  -- Если срок вышел — сразу ставим expired (результат сохраняется).
  update public.bookings
     set status = case
                    when expires_at <= now() then 'expired'::public.booking_status
                    else 'confirmed'::public.booking_status
                  end
   where id = p_id
     and status = 'pending'
  returning * into v_row;

  if not found then
    select status into v_status
      from public.bookings
     where id = p_id;

    if v_status is null then
      raise exception 'booking_not_found';
    elsif v_status = 'expired' then
      return 'booking_expired';
    else
      raise exception 'booking_not_pending';
    end if;
  end if;

  if v_row.status = 'expired' then
    return 'booking_expired';
  end if;

  return 'confirmed';
end;
$$;

comment on function public.confirm_booking(uuid) is
  'Подтверждает pending-заявку, если 15 минут не истекли. Иначе expired + booking_expired.';

-- ----------------------------------------------------------------------------
-- 7. create_booking: освобождаем просроченные слоты до проверки занятости
-- ----------------------------------------------------------------------------
create or replace function public.create_booking(
  p_client_name      text,
  p_phone            text,
  p_service          text,
  p_booking_date     date,
  p_booking_time     time,
  p_duration_minutes integer
)
returns public.booking_result
language plpgsql
security definer
set search_path = public, pg_temp
as $$
declare
  -- Настройки студии. Меняются здесь и применяются миграцией.
  c_open         constant time     := time '10:00';
  c_close        constant time     := time '20:00';
  c_cabins       constant integer  := 1;                 -- доступных кабин
  c_slot_minutes constant integer  := 30;                -- шаг сетки слотов
  c_horizon_days constant integer  := 90;                -- горизонт записи
  c_lead         constant interval := interval '15 minutes';
  c_cooldown     constant interval := interval '10 minutes';
  c_max_requests constant integer  := 3;                 -- заявок с одного номера за cooldown
  c_tz           constant text     := 'Asia/Novokuznetsk';

  v_name   text;
  v_phone  text;
  v_today  date;
  v_start  timestamp;
  v_end    timestamp;
  v_peak   integer;
  v_recent integer;
  v_row    public.bookings;
begin
  -- --------------------------------------------------------------------------
  -- 1. Обязательные поля и формат
  -- --------------------------------------------------------------------------
  v_name := regexp_replace(btrim(coalesce(p_client_name, '')), '\s+', ' ', 'g');
  if char_length(v_name) < 2 or char_length(v_name) > 60 then
    raise exception 'invalid_name';
  end if;

  v_phone := regexp_replace(coalesce(p_phone, ''), '[^0-9]', '', 'g');
  if char_length(v_phone) = 11 and left(v_phone, 1) in ('7', '8') then
    v_phone := '+7' || right(v_phone, 10);
  elsif char_length(v_phone) = 10 then
    v_phone := '+7' || v_phone;
  else
    v_phone := '+' || v_phone;
  end if;
  if v_phone !~ '^\+[1-9][0-9]{9,14}$' then
    raise exception 'invalid_phone';
  end if;

  if p_service is null or p_service not in ('sunbed_60', 'sunbed_120') then
    raise exception 'invalid_service';
  end if;
  if p_duration_minutes is null or p_duration_minutes not in (60, 120) then
    raise exception 'invalid_duration';
  end if;
  if (p_service = 'sunbed_60' and p_duration_minutes <> 60)
     or (p_service = 'sunbed_120' and p_duration_minutes <> 120) then
    raise exception 'invalid_duration';
  end if;

  if p_booking_date is null then
    raise exception 'invalid_date';
  end if;
  if p_booking_time is null then
    raise exception 'invalid_time';
  end if;
  if extract(second from p_booking_time) <> 0
     or (extract(minute from p_booking_time)::integer % c_slot_minutes) <> 0 then
    raise exception 'invalid_time';
  end if;

  -- --------------------------------------------------------------------------
  -- 2. Дата и время: прошлое, горизонт, рабочие часы (локальное время студии)
  -- --------------------------------------------------------------------------
  v_today := (now() at time zone c_tz)::date;

  if p_booking_date < v_today then
    raise exception 'past_date';
  end if;
  if p_booking_date > v_today + c_horizon_days then
    raise exception 'too_far';
  end if;

  v_start := p_booking_date + p_booking_time;
  v_end   := v_start + make_interval(mins => p_duration_minutes);

  -- Сравниваем полные timestamp: границы относятся к дате бронирования,
  -- поэтому переход через полночь не проходит проверку.
  if v_start < p_booking_date + c_open
     or v_end > p_booking_date + c_close then
    raise exception 'outside_hours';
  end if;
  if v_start < (now() at time zone c_tz) + c_lead then
    raise exception 'past_date';
  end if;

  -- --------------------------------------------------------------------------
  -- 3. Сериализация записи на эту дату.
  --    Блокировка держится до конца транзакции, поэтому освобождение
  --    просроченных, проверка занятости и вставка ниже атомарны.
  -- --------------------------------------------------------------------------
  perform pg_advisory_xact_lock(
    hashtextextended('sunroom:bookings:' || p_booking_date::text, 0)
  );

  -- --------------------------------------------------------------------------
  -- 4. Освобождаем просроченные pending на эту дату.
  --    Делаем до проверки дублей и занятости, чтобы истёкшая заявка не
  --    блокировала слот. Записи не удаляются — статус меняется на expired.
  -- --------------------------------------------------------------------------
  update public.bookings
     set status = 'expired'
   where booking_date = p_booking_date
     and status = 'pending'
     and expires_at <= now();

  -- --------------------------------------------------------------------------
  -- 5. Повторная отправка: та же заявка уже активна
  -- --------------------------------------------------------------------------
  if exists (
    select 1
      from public.bookings b
     where b.phone = v_phone
       and b.booking_date = p_booking_date
       and b.booking_time = p_booking_time
       and b.status in ('pending', 'confirmed')
  ) then
    raise exception 'duplicate';
  end if;

  -- --------------------------------------------------------------------------
  -- 6. Антиспам: слишком много заявок с одного номера за короткое время
  -- --------------------------------------------------------------------------
  select count(*)
    into v_recent
    from public.bookings b
   where b.phone = v_phone
     and b.created_at > now() - c_cooldown;

  if v_recent >= c_max_requests then
    raise exception 'rate_limited';
  end if;

  -- --------------------------------------------------------------------------
  -- 7. Занятость: максимальное число одновременных визитов в запрошенном
  --    интервале. Считаем события начала (+1) и конца (-1); конец визита
  --    освобождает кабину раньше, чем начинается следующий.
  -- --------------------------------------------------------------------------
  with overlapping as (
    select (b.booking_date + b.booking_time) as starts_at,
           (b.booking_date + b.booking_time
              + make_interval(mins => b.duration_minutes)) as ends_at
      from public.bookings b
     where b.status in ('pending', 'confirmed')
       and (b.booking_date + b.booking_time) < v_end
       and (b.booking_date + b.booking_time
              + make_interval(mins => b.duration_minutes)) > v_start
  ),
  events as (
    select starts_at as at, 1 as delta from overlapping
    union all
    select ends_at   as at, -1 as delta from overlapping
  )
  select coalesce(max(load), 0)
    into v_peak
    from (
      select sum(delta) over (
               order by at, delta
               rows between unbounded preceding and current row
             ) as load
        from events
    ) q;

  if v_peak >= c_cabins then
    raise exception 'slot_taken';
  end if;

  -- --------------------------------------------------------------------------
  -- 8. Вставка
  -- --------------------------------------------------------------------------
  insert into public.bookings (
    client_name, phone, service, booking_date, booking_time, duration_minutes, status
  )
  values (
    v_name, v_phone, p_service, p_booking_date, p_booking_time, p_duration_minutes, 'pending'
  )
  returning * into v_row;

  -- Возвращаем только то, что нужно клиенту: без персональных данных.
  return (
    v_row.id,
    v_row.status,
    v_row.booking_date,
    v_row.booking_time,
    v_row.duration_minutes
  )::public.booking_result;

exception
  when unique_violation then
    -- Страховка на случай гонки мимо advisory lock (например, ручная вставка).
    raise exception 'duplicate';
  when check_violation then
    raise exception 'invalid_data';
end;
$$;

comment on function public.create_booking(text, text, text, date, time, integer) is
  'Атомарно создаёт заявку: освобождает просроченные слоты, валидирует данные, проверяет занятость.';

-- ----------------------------------------------------------------------------
-- 8. Права: всё остаётся только у сервера
-- ----------------------------------------------------------------------------
revoke all on function public.create_booking(text, text, text, date, time, integer)
  from public, anon, authenticated;
grant execute on function public.create_booking(text, text, text, date, time, integer)
  to service_role;

revoke all on function public.expire_pending_bookings()
  from public, anon, authenticated;
grant execute on function public.expire_pending_bookings()
  to service_role;

revoke all on function public.confirm_booking(uuid)
  from public, anon, authenticated;
grant execute on function public.confirm_booking(uuid)
  to service_role;

revoke all on function public.bookings_enforce_expiry()
  from public, anon, authenticated;
revoke all on function public.bookings_check_status_transition()
  from public, anon, authenticated;

grant usage on type public.booking_result to service_role;
