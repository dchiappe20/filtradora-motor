-- Enciende (:activo = true) o apaga (false) los trabajos del motor en la base compartida.
select cron.alter_job(jobid, active := :activo)
  from cron.job
 where command ~ 'motor\.' and jobname <> 'limpiar-registros';
select count(*) filter (where active) activos_motor from cron.job where command ~ 'motor\.';
