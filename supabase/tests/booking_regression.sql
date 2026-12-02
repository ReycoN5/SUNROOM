-- ============================================================================
-- Sunroom — регрессионные проверки серверной части бронирования
--
-- Запуск:
--   psql "$DATABASE_URL" -v ON_ERROR_STOP=1 -f supabase/tests/booking_regression.sql
--
-- Скрипт выполняется в транзакции и откатывает все тестовые данные.
-- Параллельная запись проверяется отдельно (несколько сессий), см. README.
-- ============================================================================

begin;

-- Ожидает конкретное сообщение (наши коды ошибок, SQLSTATE P0001).
create or replace function pg_temp.assert_error(p_expected text, p_call text)
returns void
language plpgsql
as $$
begin
  begin
    execute p_call;
  exception when others then
    if sqlerrm <> p_expected then
      raise exception 'FAIL: ожидали ошибку "%", получили "%" (%)',
        p_expected, sqlerrm, sqlstate;
    end if;
    return;
  end;

  raise exception 'FAIL: ожидали ошибку "%", но вызов прошёл', p_expected;
end;
$$;

-- Ожидает конкретный SQLSTATE (например, 23514 — нарушение CHECK).
create or replace function pg_temp.assert_sqlstate(p_state text, p_call text)
returns void
language plpgsql
as $$
begin
  begin
    execute p_call;
  exception when others then
    if sqlstate <> p_state then
      raise exception 'FAIL: ожидали SQLSTATE %, получили % (%)',
        p_state, sqlstate, sqlerrm;
    end if;
    return;
  end;

  raise exception 'FAIL: ожидали SQLSTATE %, но вызов прошёл', p_state;
end;
$$;

create or replace function pg_temp.day_plus(p_days integer)
returns date
language sql
stable
as $$
  select (now() at time zone 'Asia/Novokuznetsk')::date + p_days
$$;

-- ----------------------------------------------------------------------------
-- 1. Рабочие часы: переход через полночь больше не проходит
-- ----------------------------------------------------------------------------
select pg_temp.assert_error(
  'outside_hours',
  format($q$select public.create_booking('Тест','+79001110001','sunbed_60', %L::date, time '23:00', 60)$q$,
         pg_temp.day_plus(5))
);

select pg_temp.assert_error(
  'outside_hours',
  format($q$select public.create_booking('Тест','+79001110002','sunbed_120', %L::date, time '22:00', 120)$q$,
         pg_temp.day_plus(5))
);

-- 19:00 + 60 заканчивается ровно в 20:00 — допустимо
do $$
declare
  v public.booking_result;
begin
  v := public.create_booking('Тест', '+79001110003', 'sunbed_60', pg_temp.day_plus(5), time '19:00', 60);
  if v.id is null or v.status <> 'pending' then
    raise exception 'FAIL: бронь 19:00 + 60 не создана';
  end if;
end;
$$;

-- 18:00 + 120 заканчивается в 20:00 — допустимо
do $$
declare
  v public.booking_result;
begin
  v := public.create_booking('Тест', '+79001110004', 'sunbed_120', pg_temp.day_plus(6), time '18:00', 120);
  if v.id is null then
    raise exception 'FAIL: бронь 18:00 + 120 не создана';
  end if;
end;
$$;

-- 19:30 + 60 заканчивается в 20:30 — отказ
select pg_temp.assert_error(
  'outside_hours',
  format($q$select public.create_booking('Тест','+79001110005','sunbed_60', %L::date, time '19:30', 60)$q$,
         pg_temp.day_plus(5))
);

-- ----------------------------------------------------------------------------
-- 2. Обычная бронь внутри графика
-- ----------------------------------------------------------------------------
do $$
declare
  v public.booking_result;
begin
  v := public.create_booking('Тест', '+79001110006', 'sunbed_60', pg_temp.day_plus(7), time '12:00', 60);
  if v.id is null then
    raise exception 'FAIL: обычная бронь не создана';
  end if;
  if v.duration_minutes <> 60 then
    raise exception 'FAIL: длительность в ответе %', v.duration_minutes;
  end if;
end;
$$;

-- ----------------------------------------------------------------------------
-- 3. Дубли и занятость не сломаны
-- ----------------------------------------------------------------------------
select pg_temp.assert_error(
  'duplicate',
  format($q$select public.create_booking('Тест','+79001110006','sunbed_60', %L::date, time '12:00', 60)$q$,
         pg_temp.day_plus(7))
);

select pg_temp.assert_error(
  'slot_taken',
  format($q$select public.create_booking('Другой','+79001110007','sunbed_60', %L::date, time '12:00', 60)$q$,
         pg_temp.day_plus(7))
);

-- ----------------------------------------------------------------------------
-- 4. Вторая линия защиты: CHECK работает и для прямых вставок
-- ----------------------------------------------------------------------------
select pg_temp.assert_sqlstate(
  '23514',
  format($q$insert into public.bookings
            (client_name, phone, service, booking_date, booking_time, duration_minutes)
            values ('Прямая', '+79001110008', 'sunbed_60', %L::date, time '23:00', 60)$q$,
         pg_temp.day_plus(8))
);

select pg_temp.assert_sqlstate(
  '23514',
  format($q$insert into public.bookings
            (client_name, phone, service, booking_date, booking_time, duration_minutes)
            values ('Прямая', '+79001110009', 'sunbed_120', %L::date, time '19:00', 120)$q$,
         pg_temp.day_plus(8))
);

do $$
begin
  insert into public.bookings
    (client_name, phone, service, booking_date, booking_time, duration_minutes)
  values
    ('Прямая', '+79001110010', 'sunbed_60', pg_temp.day_plus(8), time '19:00', 60);
end;
$$;

do $$
begin
  raise notice 'booking_regression: все проверки пройдены';
end;
$$;

rollback;
