-- reglas_calce.sql — Marca «0 en 30 días» en Filtros (plan web, tanda 4, 07-12-2026)
--
-- Las coincidencias (motor.coinc_*) son sólo de lo vigente, así que no dicen si
-- una regla trajo algo el mes pasado. Cada hora se anota, por regla, la última
-- vez que tenía alguna coincidencia. «0 en 30 días» = nada desde hace 30 días
-- (o desde que se empezó a anotar, si es más nueva). Recién a 30 días de creada
-- esta tabla aparecen las primeras marcas.

create table if not exists motor.reglas_calce (
  regla_id uuid primary key,
  desde    timestamptz not null default now(),
  ultima   timestamptz
);
alter table motor.reglas_calce enable row level security;
revoke all on motor.reglas_calce from anon, authenticated;

create or replace function motor.reglas_calce_anotar()
returns void
language sql
security definer
set search_path = motor, public, pg_catalog, pg_temp
as $$
  insert into motor.reglas_calce (regla_id, ultima)
  select r.id,
         case when exists (select 1 from motor.coinc_compra_agil k where k.regla_id = r.id)
                or exists (select 1 from motor.coinc_licitaciones k where k.regla_id = r.id) then now() end
    from public.filtros_reglas r
  on conflict (regla_id) do update set ultima = coalesce(excluded.ultima, motor.reglas_calce.ultima);
  delete from motor.reglas_calce k where not exists (select 1 from public.filtros_reglas r where r.id = k.regla_id);
$$;
revoke all on function motor.reglas_calce_anotar() from public, anon, authenticated;

select motor.reglas_calce_anotar();

do $$
begin
  perform cron.unschedule(jobname) from cron.job where jobname = 'mp-reglas-calce';
  perform cron.schedule('mp-reglas-calce', '23 * * * *', 'select motor.reglas_calce_anotar()');
end $$;
