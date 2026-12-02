-- ============================================================================
-- Sunroom — исправление обхода рабочих часов
--
-- Проблема: проверка `v_end::time > c_close` отбрасывала дату, поэтому бронь,
-- переходящая через полночь (например, 23:00 + 60 мин), проходила как
-- «00:00 > 20:00 = false».
--
-- Исправление: сравниваем полные timestamp относительно даты бронирования.
-- Дополнительно добавляем CHECK на уровне таблицы — он закрывает ту же дыру
-- для любых прямых вставок мимо функции.
--
-- Миграция forward-only: предыдущие миграции не изменяются.
-- ============================================================================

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
  -- поэтому переход через полночь больше не проходит проверку.
  if v_start < p_booking_date + c_open
     or v_end > p_booking_date + c_close then
    raise exception 'outside_hours';
  end if;
  if v_start < (now() at time zone c_tz) + c_lead then
    raise exception 'past_date';
  end if;

  -- --------------------------------------------------------------------------
  -- 3. Сериализация записи на эту дату.
  --    Блокировка держится до конца транзакции, поэтому проверка занятости
  --    и вставка ниже не могут быть обойдены параллельным запросом.
  -- --------------------------------------------------------------------------
  perform pg_advisory_xact_lock(
    hashtextextended('sunroom:bookings:' || p_booking_date::text, 0)
  );

  -- --------------------------------------------------------------------------
  -- 4. Повторная отправка: та же заявка уже активна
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
  -- 5. Антиспам: слишком много заявок с одного номера за короткое время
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
  -- 6. Занятость: максимальное число одновременных визитов в запрошенном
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
  -- 7. Вставка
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
    raise exception 'duplicate';
  when check_violation then
    raise exception 'invalid_data';
end;
$$;

comment on function public.create_booking(text, text, text, date, time, integer) is
  'Атомарно создаёт заявку: валидирует данные, проверяет занятость и число кабин.';

-- Права после create or replace сохраняются, но фиксируем их явно.
revoke all on function public.create_booking(text, text, text, date, time, integer)
  from public, anon, authenticated;
grant execute on function public.create_booking(text, text, text, date, time, integer)
  to service_role;

-- ----------------------------------------------------------------------------
-- Вторая линия защиты на уровне таблицы.
--
-- Проверка использует timestamp, а не time, поэтому не подвержена переходу
-- через полночь. Ограничение действует на все новые вставки, включая прямые
-- вставки мимо функции.
--
-- NOT VALID: не ломает миграцию, если в таблице уже есть старые некорректные
-- строки. Для новых строк ограничение работает сразу. После очистки старых
-- данных его можно проверить вручную:
--   alter table public.bookings validate constraint bookings_working_hours_check;
--
-- При изменении c_open / c_close в функции это ограничение нужно обновить
-- отдельной миграцией.
-- ----------------------------------------------------------------------------
alter table public.bookings
  add constraint bookings_working_hours_check
  check (
    booking_date + booking_time >= booking_date + time '10:00'
    and booking_date + booking_time
        + duration_minutes * interval '1 minute'
        <= booking_date + time '20:00'
  ) not valid;
