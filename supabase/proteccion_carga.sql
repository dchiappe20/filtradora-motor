-- ===========================================================================
-- Protección de carga (16-12-2026)
--
-- El 16-12, de 10:10 a 13:30, el motor trabó toda la base compartida: un
-- cierre de corrida de Compra Ágil lento, más bq_sincronizar y salud_revisar
-- leyendo public.compra_agil a la vez, y cada minuto entraban más trabajos.
-- Sin conexiones libres, pg_cron dejó de iniciar trabajos y las apps
-- (MP Reader, Gatheryx, Leadyx, Themein) quedaron colgadas.
--
-- 1. salud_medir buscaba la publicación más nueva aplicando ca_api_ts a cada
--    fila. ca_api_ts es IMMUTABLE: con estos índices es una lectura.
-- 2. Ningún trabajo del motor puede durar más de 2 min ni esperar un bloqueo
--    más de 15 s: falla, y el siguiente minuto lo vuelve a intentar.
-- ===========================================================================

create index if not exists compra_agil_pub_ts_idx
  on public.compra_agil (motor.ca_api_ts(fecha_publicacion)) where empresa_id is null;
create index if not exists licitaciones_pub_ts_idx
  on public.licitaciones (motor.ca_api_ts(fecha_publicacion)) where empresa_id is null;

select cron.alter_job(jobid,
         command := 'set statement_timeout = ''120s''; set lock_timeout = ''15s''; ' || command)
  from cron.job
 where command like '%motor.%'
   and command not like '%statement_timeout%';
