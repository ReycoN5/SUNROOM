-- ============================================================================
-- Sunroom — новый статус «expired» (истекла)
--
-- Отдельная forward-миграция: PostgreSQL не позволяет использовать новое
-- значение enum в той же транзакции, где оно добавлено. Следующая миграция
-- (20261202131000_booking_expiry.sql) уже может на него ссылаться.
--
-- Существующие записи и значения не меняются, порядок значений не важен.
-- ============================================================================

alter type public.booking_status add value if not exists 'expired';

comment on type public.booking_status is
  'Статус бронирования Sunroom: pending, confirmed, rejected, cancelled, completed, expired';
