-- ============================================================================
-- Sunroom — фактическое время вместо now() в механизме истечения
--
-- now() возвращает время начала транзакции. Если транзакция ждёт блокировку,
-- это время устаревает: подтверждение могло пройти уже после фактического
-- истечения, а created_at не отражал момент вставки.
--
-- Исправление: clock_timestamp() (фактическое время) один раз в локальную
-- переменную, затем последовательное использование.
--
--   * bookings_enforce_expiry() — created_at = фактический момент вставки,
--     expires_at = created_at + 15 минут (ровно);
--   * create_booking() — время для проверки даты/запаса и, после ожидания
--     advisory lock, свежее время для освобождения слота и cooldown;
--   * confirm_booking() — блокируем строку, ждём при необходимости и только
--     потом фиксируем фактическое время;
--   * expire_pending_bookings() — фактическое время запуска очистки.
--
-- Default expires_at и CHECK expires_at = created_at + 15 минут не меняются:
-- триггер задаёт оба поля из одной отметки, ограничение остаётся корректным.
--
-- Миграция forward-only: предыдущие миграции не изменяются.
-- ============================================================================

-- ----------------------------------------------------------------------------
-- 1. Триггер: created_at — фактический момент вставки
-- ----------------------------------------------------------------------------
create or replace function public.bookings_enforce_expiry()
returns trigger
language plpgsql
set search_path = public, pg_temp
as $$
declare
  v_now timestamptz;
begin
  if tg_op = 'INSERT' then
    -- Одна отметка на обе колонки: expires_at ровно на 15 минут позже.
    v_now := clock_timestamp();
    new.created_at := v_now;
    new.expires_at := v_now + interval '15 minutes';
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

-- ----------------------------------------------------------------------------
-- 2. Фоновая очистка: фактическое время запуска
-- ----------------------------------------------------------------------------
create or replace function public.expire_pending_bookings()
returns integer
language plpgsql
security definer
set search_path = public, pg_temp
as $$
declare
  v_now   timestamptz;
  v_count integer;
begin
  -- Фактическое время, а не время начала транзакции.
  v_now := clock_timestamp();

  with expired as (
    select id
      from public.bookings
     where status = 'pending'
       and expires_at <= v_now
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
  'Переводит просроченные pending в expired по фактическому времени. Возвращает число строк.';

-- ----------------------------------------------------------------------------
-- 3. Подтверждение: время фиксируется после ожидания блокировки
-- ----------------------------------------------------------------------------
create or replace function public.confirm_booking(p_id uuid)
returns text
language plpgsql
security definer
set search_path = public, pg_temp
as $$
declare
  v_row public.bookings;
  v_now timestamptz;
begin
  if p_id is null then
    raise exception 'booking_not_found';
  end if;

  -- Блокируем строку. Если её держит другая транзакция (истечение или
  -- параллельное подтверждение), ждём и читаем актуальную версию.
  select * into v_row
    from public.bookings
   where id = p_id
   for update;

  if not found then
    raise exception 'booking_not_found';
  end if;

  -- Время — только после ожидания блокировки, а не в начале транзакции.
  v_now := clock_timestamp();

  if v_row.status = 'expired' then
    return 'booking_expired';
  end if;

  if v_row.status <> 'pending' then
    raise exception 'booking_not_pending';
  end if;

  if v_row.expires_at <= v_now then
    -- Срок вышел, пока ждали блокировку. Фиксируем expired.
    update public.bookings
       set status = 'expired'
     where id = p_id;
    return 'booking_expired';
  end if;

  update public.bookings
     set status = 'confirmed'
   where id = p_id;

  return 'confirmed';
end;
$$;

comment on function public.confirm_booking(uuid) is
  'Подтверждает pending-заявку по фактическому времени. Иначе expired + booking_expired.';

-- ----------------------------------------------------------------------------
-- 4. create_booking: свежее время после ожидания advisory lock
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

  v_now    timestamptz;
  v_name   text;
  v_phone  text;
  v_today  date;
  v_start  timestamp;
  v_end    timestamp;
  v_peak   integer;
  v_recent integer;
  v_row    public.bookings;
begin
  -- Фактическое время для проверок до блокировки.
  v_now := clock_timestamp();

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
  v_today := (v_now at time zone c_tz)::date;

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
  if v_start < (v_now at time zone c_tz) + c_lead then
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

  -- После ожидания блокировки время могло измениться. Для освобождения
  -- слотов и cooldown берём фактическое время заново.
  v_now := clock_timestamp();

  -- --------------------------------------------------------------------------
  -- 4. Освобождаем просроченные pending на эту дату.
  --    Делаем до проверки дублей и занятости, чтобы истёкшая заявка не
  --    блокировала слот. Записи не удаляются — статус меняется на expired.
  -- --------------------------------------------------------------------------
  update public.bookings
     set status = 'expired'
   where booking_date = p_booking_date
     and status = 'pending'
     and expires_at <= v_now;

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
     and b.created_at > v_now - c_cooldown;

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
  -- 8. Вставка. created_at/expires_at задаёт триггер по clock_timestamp().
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
  'Атомарно создаёт заявку: освобождает просроченные слоты по фактическому времени, проверяет занятость.';

-- ----------------------------------------------------------------------------
-- 5. Права не меняются: всё остаётся только у сервера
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

grant usage on type public.booking_result to service_role;
