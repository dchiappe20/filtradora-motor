-- ===========================================================================
-- Licitaciones del día: una ficha que falla no se pide sin tope (17-12-2026)
--
-- El 17-12 la API oficial no entregaba ~27 de cada 30 fichas y
-- licitaciones-reciente las volvía a pedir cada minuto: el ticket (10.000
-- consultas al día) llegó al 80 % a las 13:45 (5.206 sólo de esta función).
-- Si se agota, la API deja de contestar hasta las 21:00 de Chile y se paran
-- licitaciones y el paso a 2do llamado.
--
-- Ahora: 3 intentos seguidos, después uno por hora hasta 6 en el día; lo que
-- quede lo trae el barrido nocturno. Además el cron pasa a cada 5 minutos.
-- ===========================================================================
create table if not exists public.licitaciones_pedidas (
  codigo text not null,
  dia    date not null,
  veces  integer not null default 0,
  ultima timestamptz not null default now(),
  primary key (codigo, dia)
);
alter table public.licitaciones_pedidas enable row level security;

create or replace function public.licitaciones_codigos_nuevos(p_codigos text[], p_dia date)
returns text[] language plpgsql volatile security definer set search_path to 'public', 'pg_temp' as $$
declare
  v_res text[];
begin
  select coalesce(array_agg(u.c order by u.o), '{}'::text[]) into v_res
    from (select u.c, u.o
            from unnest(p_codigos) with ordinality as u(c, o)
            left join public.licitaciones_pedidas p on p.codigo = u.c and p.dia = p_dia
           where not exists (select 1 from public.licitaciones l
                              where l.empresa_id is null and l.numero_adquisicion = u.c)
             and not exists (select 1 from public.licitaciones_vistas v
                              where v.codigo = u.c and v.dia = p_dia)
             and (p.codigo is null or p.veces < 3
                  or (p.veces < 6 and p.ultima < now() - interval '60 minutes'))
           order by u.o
           limit 60) u;                       -- MAX_FICHAS de la función

  insert into public.licitaciones_pedidas (codigo, dia, veces, ultima)
  select c, p_dia, 1, now() from unnest(v_res) c
  on conflict (codigo, dia) do update set veces = licitaciones_pedidas.veces + 1, ultima = now();

  delete from public.licitaciones_pedidas where dia < current_date - 3;
  return v_res;
end $$;
revoke all on function public.licitaciones_codigos_nuevos(text[], date) from public, anon, authenticated;
grant execute on function public.licitaciones_codigos_nuevos(text[], date) to service_role;

select cron.alter_job(jobid, schedule := '*/5 * * * *') from cron.job where jobname = 'licitaciones-reciente';

-- El disparador saltaba los minutos impares («cada 2 minutos»): con el cron cada
-- 5 min eso lo dejaba en cada 10. La frecuencia ahora la decide sólo el cron.
do $$ begin
  execute replace(pg_get_functiondef('motor.disparar_licitaciones_reciente(boolean)'::regprocedure),
    E'  if not p_forzar and extract(minute from ahora_cl)::int % 2 = 1 then\n    return ''cada 2 minutos'';\n  end if;\n',
    E'  -- La frecuencia la decide el cron (cada 5 min desde el 17-12).\n');
end $$;
