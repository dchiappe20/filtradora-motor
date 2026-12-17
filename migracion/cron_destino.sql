-- Enciende (:activo = true) o apaga los trabajos del motor en el proyecto nuevo.
select cron.alter_job(jobid, active := :activo)
  from cron.job
 where jobname not in ('copia-core', 'limpiar-cron-diario');
select count(*) filter (where active) activos from cron.job;
