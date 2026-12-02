-- ============================================================================
-- Sunroom — регрессия автоматического истечения заявок
--
-- Запуск:
--   psql "$DATABASE_URL" -v ON_ERROR_STOP=1 -f supabase/tests/booking_expiry_regression.sql
--
-- Скрипт работает в одной транзакции и откатывает тестовые данные.
-- Время не ждём: срок «состаривается» через pg_temp.age_booking, которая
-- временно отключает защитный триггер и выставляет created_at/expires_at
-- согласованно с CHECK. В production срок остаётся 15 минут.
-- ============================================================================

begin;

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

create or replace function pg_temp.day_plus(p_days integer)
returns date
language sql
stable
as $$
  select (now() at time zone 'Asia/Novokuznetsk')::date + p_days
$$;

-- Сдвигает заявку в прошлое. Триггер неизменяемости временно отключается,
-- created_at и expires_at остаются согласованными (разница ровно 15 минут).
create or replace function pg_temp.age_booking(p_id uuid, p_age interval)
returns void
language plpgsql
as $$
begin
  execute 'alter table public.bookings disable trigger bookings_enforce_expiry_trg';
  update public.bookings
     set created_at = now() - p_age,
         expires_at = now() - p_age + interval '15 minutes'
   where id = p_id;
  execute 'alter table public.bookings enable trigger bookings_enforce_expiry_trg';
end;
$$;

-- ----------------------------------------------------------------------------
-- 1. Новая заявка: pending и срок ровно 15 минут
-- ----------------------------------------------------------------------------
do $$
declare
  v public.booking_result;
  r public.bookings;
begin
  v := public.create_booking('Тест', '+79002220001', 'sunbed_60',
                             pg_temp.day_plus(5), time '12:00', 60);
  select * into r from public.bookings where id = v.id;

  if r.status <> 'pending' then
    raise exception 'FAIL: новая заявка в статусе %', r.status;
  end if;
  if r.expires_at <> r.created_at + interval '15 minutes' then
    raise exception 'FAIL: срок не равен created_at + 15 минут';
  end if;
end;
$$;

-- ----------------------------------------------------------------------------
-- 2. До истечения слот занят
-- ----------------------------------------------------------------------------
select pg_temp.assert_error(
  'slot_taken',
  format($q$select public.create_booking('Другой','+79002220002','sunbed_60', %L::date, time '12:00', 60)$q$,
         pg_temp.day_plus(5))
);

-- ----------------------------------------------------------------------------
-- 3. После истечения: старая заявка -> expired, слот свободен
-- ----------------------------------------------------------------------------
do $$
declare
  v_id uuid;
  v2   public.booking_result;
  r    public.bookings;
begin
  select id into v_id
    from public.bookings
   where phone = '+79002220001'
     and booking_date = pg_temp.day_plus(5)
     and booking_time = time '12:00'
     and status = 'pending';

  perform pg_temp.age_booking(v_id, interval '20 minutes');

  v2 := public.create_booking('Новый', '+79002220003', 'sunbed_60',
                              pg_temp.day_plus(5), time '12:00', 60);

  select * into r from public.bookings where id = v_id;

  if r.status <> 'expired' then
    raise exception 'FAIL: просроченная заявка в статусе %', r.status;
  end if;
  if v2.id is null then
    raise exception 'FAIL: слот не освободился';
  end if;
end;
$$;

-- ----------------------------------------------------------------------------
-- 4. После истечения тот же номер может записаться снова (не duplicate)
-- ----------------------------------------------------------------------------
do $$
declare
  v  public.booking_result;
  v2 public.booking_result;
begin
  v := public.create_booking('Тест', '+79002220004', 'sunbed_60',
                             pg_temp.day_plus(6), time '12:00', 60);
  perform pg_temp.age_booking(v.id, interval '20 minutes');

  v2 := public.create_booking('Тест', '+79002220004', 'sunbed_60',
                              pg_temp.day_plus(6), time '12:00', 60);
  if v2.id is null then
    raise exception 'FAIL: повторная запись после истечения не создана';
  end if;
end;
$$;

-- ----------------------------------------------------------------------------
-- 5. Подтверждение до истечения работает
-- ----------------------------------------------------------------------------
do $$
declare
  v   public.booking_result;
  r   public.bookings;
  res text;
begin
  v := public.create_booking('Тест', '+79002220005', 'sunbed_60',
                             pg_temp.day_plus(7), time '12:00', 60);
  res := public.confirm_booking(v.id);
  select * into r from public.bookings where id = v.id;

  if res <> 'confirmed' then
    raise exception 'FAIL: confirm вернул %', res;
  end if;
  if r.status <> 'confirmed' then
    raise exception 'FAIL: статус после confirm = %', r.status;
  end if;
end;
$$;

-- ----------------------------------------------------------------------------
-- 6. Подтверждение после истечения отклоняется, заявка становится expired
-- ----------------------------------------------------------------------------
do $$
declare
  v   public.booking_result;
  r   public.bookings;
  res text;
begin
  v := public.create_booking('Тест', '+79002220006', 'sunbed_60',
                             pg_temp.day_plus(8), time '12:00', 60);
  perform pg_temp.age_booking(v.id, interval '20 minutes');
  res := public.confirm_booking(v.id);
  select * into r from public.bookings where id = v.id;

  if res <> 'booking_expired' then
    raise exception 'FAIL: confirm после истечения вернул %', res;
  end if;
  if r.status <> 'expired' then
    raise exception 'FAIL: статус после позднего confirm = %', r.status;
  end if;
end;
$$;

-- ----------------------------------------------------------------------------
-- 7. Подтверждённая заявка не истекает
-- ----------------------------------------------------------------------------
do $$
declare
  v public.booking_result;
  r public.bookings;
begin
  v := public.create_booking('Тест', '+79002220007', 'sunbed_60',
                             pg_temp.day_plus(9), time '12:00', 60);
  perform public.confirm_booking(v.id);
  perform pg_temp.age_booking(v.id, interval '20 minutes');
  perform public.expire_pending_bookings();

  select * into r from public.bookings where id = v.id;
  if r.status <> 'confirmed' then
    raise exception 'FAIL: confirmed изменился на %', r.status;
  end if;
end;
$$;

-- ----------------------------------------------------------------------------
-- 8. rejected / cancelled не меняются автоматически
-- ----------------------------------------------------------------------------
do $$
declare
  v public.booking_result;
  r public.bookings;
begin
  v := public.create_booking('Тест', '+79002220008', 'sunbed_60',
                             pg_temp.day_plus(10), time '12:00', 60);
  update public.bookings set status = 'rejected' where id = v.id;
  perform pg_temp.age_booking(v.id, interval '20 minutes');
  perform public.expire_pending_bookings();
  select * into r from public.bookings where id = v.id;
  if r.status <> 'rejected' then
    raise exception 'FAIL: rejected изменился на %', r.status;
  end if;

  v := public.create_booking('Тест', '+79002220009', 'sunbed_60',
                             pg_temp.day_plus(11), time '12:00', 60);
  update public.bookings set status = 'cancelled' where id = v.id;
  perform pg_temp.age_booking(v.id, interval '20 minutes');
  perform public.expire_pending_bookings();
  select * into r from public.bookings where id = v.id;
  if r.status <> 'cancelled' then
    raise exception 'FAIL: cancelled изменился на %', r.status;
  end if;
end;
$$;

-- ----------------------------------------------------------------------------
-- 9. expired нельзя вернуть в pending
-- ----------------------------------------------------------------------------
do $$
declare
  v public.booking_result;
begin
  v := public.create_booking('Тест', '+79002220010', 'sunbed_60',
                             pg_temp.day_plus(12), time '12:00', 60);
  perform pg_temp.age_booking(v.id, interval '20 minutes');
  perform public.expire_pending_bookings();

  begin
    update public.bookings set status = 'pending' where id = v.id;
    raise exception 'FAIL: expired -> pending разрешён';
  exception when others then
    if sqlerrm <> 'invalid_status_transition' then
      raise;
    end if;
  end;
end;
$$;

-- ----------------------------------------------------------------------------
-- 10. Срок нельзя продлить
-- ----------------------------------------------------------------------------
do $$
declare
  v public.booking_result;
begin
  v := public.create_booking('Тест', '+79002220011', 'sunbed_60',
                             pg_temp.day_plus(13), time '12:00', 60);
  begin
    update public.bookings set expires_at = expires_at + interval '1 hour' where id = v.id;
    raise exception 'FAIL: срок удалось продлить';
  exception when others then
    if sqlerrm <> 'expiry_is_immutable' then
      raise;
    end if;
  end;
end;
$$;

-- ----------------------------------------------------------------------------
-- 11. Повторное подтверждение неpending-заявки запрещено
-- ----------------------------------------------------------------------------
do $$
declare
  v public.booking_result;
begin
  v := public.create_booking('Тест', '+79002220012', 'sunbed_60',
                             pg_temp.day_plus(14), time '12:00', 60);
  perform public.confirm_booking(v.id);
  begin
    perform public.confirm_booking(v.id);
    raise exception 'FAIL: повторное подтверждение разрешено';
  exception when others then
    if sqlerrm <> 'booking_not_pending' then
      raise;
    end if;
  end;
end;
$$;

-- ----------------------------------------------------------------------------
-- 12. Подтверждение несуществующей заявки
-- ----------------------------------------------------------------------------
select pg_temp.assert_error(
  'booking_not_found',
  'select public.confirm_booking(gen_random_uuid())'
);

-- ----------------------------------------------------------------------------
-- 13. Повторная очистка безопасна и не меняет уже истёкшие записи
-- ----------------------------------------------------------------------------
do $$
declare
  v    public.booking_result;
  r    public.bookings;
  n1   integer;
  n2   integer;
  ts   timestamptz;
begin
  v := public.create_booking('Тест', '+79002220013', 'sunbed_60',
                             pg_temp.day_plus(15), time '12:00', 60);
  perform pg_temp.age_booking(v.id, interval '20 minutes');

  n1 := public.expire_pending_bookings();
  select expires_at into ts from public.bookings where id = v.id;

  n2 := public.expire_pending_bookings();
  select * into r from public.bookings where id = v.id;

  if n1 < 1 then
    raise exception 'FAIL: очистка не изменила ни одной строки';
  end if;
  if n2 <> 0 then
    raise exception 'FAIL: повторная очистка вернула %', n2;
  end if;
  if r.status <> 'expired' then
    raise exception 'FAIL: статус после очистки = %', r.status;
  end if;
  if r.expires_at <> ts then
    raise exception 'FAIL: expires_at изменился при повторной очистке';
  end if;
end;
$$;

-- ----------------------------------------------------------------------------
-- 14. Частичный уникальный индекс не включает expired
-- ----------------------------------------------------------------------------
do $$
begin
  -- Две истёкшие заявки с одинаковыми phone/date/time допустимы.
  insert into public.bookings
    (client_name, phone, service, booking_date, booking_time, duration_minutes, status)
  values
    ('AA', '+79002220014', 'sunbed_60', pg_temp.day_plus(16), time '12:00', 60, 'expired'),
    ('BB', '+79002220014', 'sunbed_60', pg_temp.day_plus(16), time '12:00', 60, 'expired');
end;
$$;

do $$
begin
  raise notice 'booking_expiry_regression: все проверки пройдены';
end;
$$;

rollback;
