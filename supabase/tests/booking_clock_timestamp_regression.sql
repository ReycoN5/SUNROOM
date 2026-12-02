-- ============================================================================
-- Sunroom — регрессия фактического времени (clock_timestamp)
--
-- Запуск:
--   psql "$DATABASE_URL" -v ON_ERROR_STOP=1 -f supabase/tests/booking_clock_timestamp_regression.sql
--
-- Проверяет, что механизм истечения не использует время начала транзакции.
-- Сценарии с ожиданием блокировки между сессиями — в отдельном скрипте
-- supabase/tests/booking_clock_timestamp_concurrency.sh.
--
-- Скрипт выполняется в одной транзакции и откатывает тестовые данные.
-- ============================================================================

begin;

create or replace function pg_temp.day_plus(p_days integer)
returns date
language sql
stable
as $$
  select (now() at time zone 'Asia/Novokuznetsk')::date + p_days
$$;

-- Сдвигает заявку относительно фактического времени. Одна отметка на обе
-- колонки, поэтому CHECK expires_at = created_at + 15 минут сохраняется.
-- p_offset > 0 — срок ещё не вышел, p_offset < 0 — уже вышел.
create or replace function pg_temp.age_booking_clock(p_id uuid, p_offset interval)
returns timestamptz
language plpgsql
as $$
declare
  v_now timestamptz;
begin
  v_now := clock_timestamp();
  execute 'alter table public.bookings disable trigger bookings_enforce_expiry_trg';
  begin
    update public.bookings
       set created_at = v_now - interval '15 minutes' + p_offset,
           expires_at = v_now + p_offset
     where id = p_id;
  exception when others then
    execute 'alter table public.bookings enable trigger bookings_enforce_expiry_trg';
    raise;
  end;
  execute 'alter table public.bookings enable trigger bookings_enforce_expiry_trg';
  return v_now;
end;
$$;

-- ----------------------------------------------------------------------------
-- 1. Типы created_at и expires_at — timestamptz
-- ----------------------------------------------------------------------------
do $$
declare
  v_created text;
  v_expires text;
begin
  select data_type into v_created
    from information_schema.columns
   where table_schema = 'public'
     and table_name = 'bookings'
     and column_name = 'created_at';

  select data_type into v_expires
    from information_schema.columns
   where table_schema = 'public'
     and table_name = 'bookings'
     and column_name = 'expires_at';

  if v_created <> 'timestamp with time zone' then
    raise exception 'FAIL: created_at имеет тип %', v_created;
  end if;
  if v_expires <> 'timestamp with time zone' then
    raise exception 'FAIL: expires_at имеет тип %', v_expires;
  end if;
end;
$$;

-- ----------------------------------------------------------------------------
-- 2. created_at — фактический момент вставки, а не начало транзакции
--    expires_at — ровно на 15 минут позже
-- ----------------------------------------------------------------------------
do $$
declare
  v_start timestamptz;
  v       public.booking_result;
  r       public.bookings;
begin
  v_start := clock_timestamp();
  perform pg_sleep(2);

  v := public.create_booking('Тест', '+79003330001', 'sunbed_60',
                             pg_temp.day_plus(5), time '12:00', 60);
  select * into r from public.bookings where id = v.id;

  if r.created_at - v_start < interval '1.5 seconds' then
    raise exception 'FAIL: created_at=%, старт транзакции=% — время не фактическое',
      r.created_at, v_start;
  end if;
  if r.expires_at <> r.created_at + interval '15 minutes' then
    raise exception 'FAIL: expires_at <> created_at + 15 минут';
  end if;
end;
$$;

-- ----------------------------------------------------------------------------
-- 3. Очистка использует фактическое время, а не начало транзакции
--    Транзакция началась до истечения, но очистка вызвана после него.
-- ----------------------------------------------------------------------------
do $$
declare
  v     public.booking_result;
  v_ref timestamptz;
  n     integer;
  r     public.bookings;
begin
  v := public.create_booking('Тест', '+79003330002', 'sunbed_60',
                             pg_temp.day_plus(6), time '12:00', 60);
  v_ref := pg_temp.age_booking_clock(v.id, interval '1 second');

  perform pg_sleep(2);

  n := public.expire_pending_bookings();
  select * into r from public.bookings where id = v.id;

  if r.status <> 'expired' then
    raise exception 'FAIL: очистка не истекла заявку (status=%, n=%)', r.status, n;
  end if;
end;
$$;

-- ----------------------------------------------------------------------------
-- 4. confirm_booking использует фактическое время после ожидания
--    Транзакция началась до истечения, вызов — после.
-- ----------------------------------------------------------------------------
do $$
declare
  v     public.booking_result;
  v_ref timestamptz;
  res   text;
  r     public.bookings;
begin
  v := public.create_booking('Тест', '+79003330003', 'sunbed_60',
                             pg_temp.day_plus(7), time '12:00', 60);
  v_ref := pg_temp.age_booking_clock(v.id, interval '1 second');

  perform pg_sleep(2);

  res := public.confirm_booking(v.id);
  select * into r from public.bookings where id = v.id;

  if res <> 'booking_expired' then
    raise exception 'FAIL: confirm после фактического истечения вернул %', res;
  end if;
  if r.status <> 'expired' then
    raise exception 'FAIL: статус после фактического истечения = %', r.status;
  end if;
end;
$$;

-- ----------------------------------------------------------------------------
-- 5. Подтверждение до истечения по-прежнему работает
-- ----------------------------------------------------------------------------
do $$
declare
  v   public.booking_result;
  res text;
begin
  v := public.create_booking('Тест', '+79003330004', 'sunbed_60',
                             pg_temp.day_plus(8), time '12:00', 60);
  res := public.confirm_booking(v.id);

  if res <> 'confirmed' then
    raise exception 'FAIL: confirm до истечения вернул %', res;
  end if;
end;
$$;

do $$
begin
  raise notice 'booking_clock_timestamp_regression: все проверки пройдены';
end;
$$;

rollback;
