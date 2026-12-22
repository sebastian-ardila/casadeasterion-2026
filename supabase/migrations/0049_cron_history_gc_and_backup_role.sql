-- Preparar el paso a Supabase Free (límite: 500 MB de base de datos).
--
-- 1. pg_cron guarda una fila por corrida en cron.job_run_details y nunca la
--    borra. `debounced-rebuild` corre cada 15 s (~5.760 filas al día): a
--    dic-2026 ese historial ocupa 217 de los 234 MB de la base. No contiene
--    datos de la editorial, solo el registro de cada corrida.
-- 2. Rol de solo lectura para la copia diaria (infra/respaldo). Se crea SIN
--    login; infra/respaldo/instalar.sh le pone la clave y lo activa.

truncate cron.job_run_details;

-- Diario a las 08:17 UTC: conservar solo los últimos 3 días.
-- cron.schedule con nombre reemplaza el job si ya existe.
select cron.schedule(
  'cron_history_gc',
  '17 8 * * *',
  $$delete from cron.job_run_details where start_time < now() - interval '3 days'$$
);

do $$
begin
  if not exists (select 1 from pg_roles where rolname = 'respaldo') then
    create role respaldo nologin;
  end if;
end $$;

-- BYPASSRLS: pg_dump se niega a copiar tablas con RLS si el rol no la salta.
alter role respaldo with inherit bypassrls connection limit 3;
alter role respaldo set default_transaction_read_only = on;
grant pg_read_all_data to respaldo;
