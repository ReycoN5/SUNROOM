-- ============================================================================
-- Sunroom — планирование фоновой очистки просроченных заявок
--
-- Задача pg_cron раз в минуту вызывает public.expire_pending_bookings().
-- Функция сама безопасна для повторных и конкурентных запусков.
--
-- Миграция не падает, если pg_cron недоступен (локально, Yandex Cloud):
-- тогда блок просто пропускается, а очистку можно вызывать внешним
-- планировщиком тем же SQL:
--   select public.expire_pending_bookings();
--
-- Публичный HTTP-endpoint для очистки не создаётся.
-- ============================================================================

do $$
begin
  if exists (select 1 from pg_extension where extname = 'pg_cron')
     and to_regprocedure('cron.schedule(text,text,text)') is not null then
    -- Пересоздаём задачу, чтобы миграция была идемпотентной.
    execute $sql$
      select cron.unschedule(jobid)
        from cron.job
       where jobname = 'sunroom-expire-pending'
    $sql$;

    execute $sql$
      select cron.schedule(
        'sunroom-expire-pending',
        '* * * * *',
        'select public.expire_pending_bookings();'
      )
    $sql$;
  end if;
end;
$$;
