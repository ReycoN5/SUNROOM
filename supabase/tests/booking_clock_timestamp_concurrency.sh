#!/usr/bin/env bash
# ============================================================================
# Sunroom — проверка гонки «confirm ждёт блокировку, срок уже истёк»
#
# Требуется PostgreSQL с применёнными миграциями и psql в PATH.
# Подключение должно иметь право вызывать public.confirm_booking
# (service_role или владелец БД).
#
# Запуск:
#   DATABASE_URL="postgres://..." bash supabase/tests/booking_clock_timestamp_concurrency.sh
#
# Сценарий:
#   1. создаётся pending-заявка со сроком +2 секунды;
#   2. сессия B блокирует строку FOR UPDATE и держит блокировку 4 секунды;
#   3. сессия A начинает транзакцию до истечения (через 1 секунду) и вызывает
#      confirm_booking — вызов ждёт блокировку;
#   4. после освобождения блокировки фактическое время уже больше expires_at,
#      поэтому confirm_booking обязан вернуть booking_expired и оставить expired.
#
# Тестовые данные фиктивные и удаляются в конце.
# ============================================================================
set -u

: "${DATABASE_URL:?DATABASE_URL is required}"

PSQL=(psql "$DATABASE_URL" -v ON_ERROR_STOP=1 -tA)
PHONE='+79006660001'

ok=0
fail=0
check() {
  if [ "$2" = "$3" ]; then
    ok=$((ok + 1)); printf '  ok   %-52s %s\n' "$1" "$3"
  else
    fail=$((fail + 1)); printf '  FAIL %-52s expected=%s got=%s\n' "$1" "$2" "$3"
  fi
}

# Дата и время далеко в будущем, чтобы не пересечься с реальными заявками.
D=$("${PSQL[@]}" -c "select (now() at time zone 'Asia/Novokuznetsk')::date + 13;")
SLOT='15:00'

# Чистим возможные остатки прошлого запуска.
"${PSQL[@]}" -c "delete from public.bookings where phone = '$PHONE';" >/dev/null 2>&1

ID=$("${PSQL[@]}" -c \
  "select (public.create_booking('LockTest','$PHONE','sunbed_60','$D','$SLOT',60)).id;" \
  | grep -E '^[0-9a-f]{8}-' | head -1)

if [ -z "$ID" ]; then
  echo "FAIL: не удалось создать тестовую заявку"
  exit 1
fi

# Срок — через 2 секунды от фактического времени. Одна отметка на обе колонки,
# поэтому CHECK expires_at = created_at + 15 минут сохраняется.
"${PSQL[@]}" >/dev/null <<SQL
alter table public.bookings disable trigger bookings_enforce_expiry_trg;
with t as materialized (select clock_timestamp() as now)
update public.bookings b
   set created_at = t.now - interval '15 minutes' + interval '2 seconds',
       expires_at = t.now + interval '2 seconds'
  from t
 where b.id = '$ID';
alter table public.bookings enable trigger bookings_enforce_expiry_trg;
SQL

# B держит блокировку 4 секунды.
"${PSQL[@]}" -c \
  "begin; select id from public.bookings where id='$ID' for update; select pg_sleep(4); commit;" \
  > /tmp/sunroom_lockB.out 2>&1 &
PB=$!

# A стартует через 1 секунду — до истечения (2 секунды), затем ждёт блокировку.
sleep 1
"${PSQL[@]}" -c \
  "begin; select public.confirm_booking('$ID'); commit;" \
  > /tmp/sunroom_confirmA.out 2>&1 &
PA=$!

wait "$PB" "$PA"

STATUS=$("${PSQL[@]}" -c "select status from public.bookings where id='$ID';" | tr -d '[:space:]')
RESULT=$(grep -o 'booking_expired' /tmp/sunroom_confirmA.out | head -1)

check "final status" "expired" "$STATUS"
check "confirm result" "booking_expired" "${RESULT:-missing}"

"${PSQL[@]}" -c "delete from public.bookings where id='$ID';" >/dev/null 2>&1

echo "passed=$ok failed=$fail"
exit "$fail"
