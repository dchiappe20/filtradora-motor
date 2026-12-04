-- prueba_api_compra_agil.sql — Prueba en paralelo de la API oficial de Compra Ágil (v2)
--
-- Plan de MP Reader web, punto 2.1: durante 1 o 2 semanas, la función
-- `compra-agil-api` pregunta cada 5 minutos a la API v2 qué cambió y lo guarda
-- aquí, SIN tocar la copia compartida (public.compra_agil) ni nada de lo que ven
-- los clientes. Al mismo tiempo se anota cuándo aparece cada cotización en la
-- copia que llena el buscador del portal, para comparar:
--
--   · Cobertura: ¿trae la API todo lo que trae el portal, y al revés?
--   · Rapidez: ¿quién ve antes una cotización nueva y un paso a 2do llamado?
--   · Datos: ¿coinciden llamado, cierres y cantidad de productos?
--   · Salud: tiempos, errores 429 y 504, y consultas al ticket por día.
--
-- Cómo leer los resultados:
--   select * from motor.ca_api_resumen_diario;   -- comparación por día
--   select * from motor.ca_api_salud_diaria;     -- corridas, consultas y errores
--
-- Para terminar la prueba: borrar los dos trabajos de pg_cron (ca-api-prueba y
-- ca-portal-marcar) y luego `drop table motor.ca_api, motor.ca_portal,
-- motor.ca_api_corridas, motor.ca_api_estado cascade;`.
--
-- Fechas: la API manda la hora de Chile rotulada como UTC («…Z»). Aquí todo se
-- guarda como `timestamp` sin zona, en hora de Chile, igual que lo muestra el
-- portal. Lo que es «cuándo lo vimos nosotros» va en `timestamptz`.

-- ── Tablas ───────────────────────────────────────────────────────────────────

create table if not exists motor.ca_api_estado (
  id      int primary key default 1 check (id = 1),
  inicio  timestamptz not null default now(),
  cursor  timestamp   -- el último `fecha_ultimo_cambio` visto (hora de Chile)
);
insert into motor.ca_api_estado (id) values (1) on conflict do nothing;

-- Lo que trae la API, una fila por cotización.
create table if not exists motor.ca_api (
  codigo            text primary key,
  estado            text,
  llamado           int,
  publicada         timestamp,
  cierre            timestamp,
  cierre_1          timestamp,
  cierre_2          timestamp,
  ultimo_cambio     timestamp,
  organismo         text,
  rut               text,
  region            int,
  monto             bigint,
  ofertas           int,
  visto_primero     timestamptz not null default now(),
  visto_ultimo      timestamptz not null default now(),
  veces_cambiada    int not null default 0,
  llamado2_desde    timestamptz,
  detalle_en        timestamptz,
  detalle_fallos    int not null default 0,
  productos         jsonb           -- [{nombre, descripcion, cantidad, unidad}]
);
create index if not exists ca_api_sin_detalle_idx on motor.ca_api (visto_primero)
  where detalle_en is null;
create index if not exists ca_api_publicada_idx on motor.ca_api (publicada);

-- Lo que trae el buscador del portal (public.compra_agil), una fila por cotización.
create table if not exists motor.ca_portal (
  codigo          text primary key,
  visto_primero   timestamptz not null,
  visto_ultimo    timestamptz not null default now(),
  llamado         int,
  llamado2_desde  timestamptz,
  publicada       timestamp,
  cierre_1        timestamp,
  cierre_2        timestamp,
  productos       int
);
create index if not exists ca_portal_publicada_idx on motor.ca_portal (publicada);

-- Una fila por pasada de la función.
create table if not exists motor.ca_api_corridas (
  id          bigint generated always as identity primary key,
  inicio      timestamptz not null default now(),
  detalle     jsonb not null
);
create index if not exists ca_api_corridas_inicio_idx on motor.ca_api_corridas (inicio);

alter table motor.ca_api_estado   enable row level security;
alter table motor.ca_api          enable row level security;
alter table motor.ca_portal       enable row level security;
alter table motor.ca_api_corridas enable row level security;
revoke all on motor.ca_api_estado, motor.ca_api, motor.ca_portal, motor.ca_api_corridas
  from anon, authenticated;


-- ── Utilidades ───────────────────────────────────────────────────────────────

-- «2026-12-01 15:44», «2026-12-03T10:00:00Z» o «2026-12-05T04:15:07.050Z»
-- → timestamp en hora de Chile. La «Z» de la API es mentira: es hora de Chile.
create or replace function motor.ca_api_ts(p text)
returns timestamp
language plpgsql
immutable
set search_path = pg_catalog
as $$
begin
  if p is null or btrim(p) = '' then
    return null;
  end if;
  return replace(replace(btrim(p), 'T', ' '), 'Z', '')::timestamp;
exception when others then
  return null;
end $$;


-- ── Lo que llama la función (con la clave de servicio) ───────────────────────

-- Desde dónde preguntar. Sin cursor (primera vez), 10 minutos atrás.
create or replace function public.ca_api_cursor()
returns timestamp
language sql
stable
security definer
set search_path = motor, pg_catalog, pg_temp
as $$
  select coalesce(cursor, (now() at time zone 'America/Santiago') - interval '10 minutes')
    from motor.ca_api_estado where id = 1;
$$;

-- Guarda una página del listado. Devuelve cuántas eran nuevas y cuántas cambiaron.
create or replace function public.ca_api_guardar_lista(p_items jsonb)
returns jsonb
language plpgsql
security definer
set search_path = motor, pg_catalog, pg_temp
as $$
declare
  v_nuevas int := 0;
  v_cambiadas int := 0;
  v_llamado2 int := 0;
begin
  with entrada as (
    select distinct on (i->>'codigo')
           i->>'codigo'                                          as codigo,
           i #>> '{estado,codigo}'                               as estado,
           nullif(i #>> '{convocatoria,estado_convocatoria}', '')::int as llamado,
           motor.ca_api_ts(i #>> '{fechas,fecha_publicacion}')            as publicada,
           motor.ca_api_ts(i #>> '{fechas,fecha_cierre}')                 as cierre,
           motor.ca_api_ts(i #>> '{fechas,fecha_cierre_primer_llamado}')  as cierre_1,
           motor.ca_api_ts(i #>> '{fechas,fecha_cierre_segundo_llamado}') as cierre_2,
           motor.ca_api_ts(i #>> '{fechas,fecha_ultimo_cambio}')          as ultimo_cambio,
           i #>> '{institucion,organismo_comprador}'             as organismo,
           i #>> '{institucion,rut}'                             as rut,
           nullif(i #>> '{institucion,region}', '')::int         as region,
           nullif(i #>> '{montos,monto_disponible_clp}', '')::numeric::bigint as monto,
           nullif(i #>> '{resumen,total_ofertas_recibidas}', '')::int as ofertas
      from jsonb_array_elements(coalesce(p_items, '[]'::jsonb)) i
     where coalesce(i->>'codigo', '') <> ''
     order by i->>'codigo', motor.ca_api_ts(i #>> '{fechas,fecha_ultimo_cambio}') desc nulls last
  ), escrito as (
    insert into motor.ca_api as a
           (codigo, estado, llamado, publicada, cierre, cierre_1, cierre_2, ultimo_cambio,
            organismo, rut, region, monto, ofertas, llamado2_desde)
    select codigo, estado, llamado, publicada, cierre, cierre_1, cierre_2, ultimo_cambio,
           organismo, rut, region, monto, ofertas,
           case when llamado = 2 then now() end
      from entrada
    on conflict (codigo) do update
       set estado         = excluded.estado,
           llamado        = excluded.llamado,
           publicada      = excluded.publicada,
           cierre         = excluded.cierre,
           cierre_1       = excluded.cierre_1,
           cierre_2       = excluded.cierre_2,
           ultimo_cambio  = excluded.ultimo_cambio,
           organismo      = excluded.organismo,
           rut            = excluded.rut,
           region         = excluded.region,
           monto          = excluded.monto,
           ofertas        = excluded.ofertas,
           visto_ultimo   = now(),
           veces_cambiada = a.veces_cambiada
                            + case when excluded.ultimo_cambio is distinct from a.ultimo_cambio
                                   then 1 else 0 end,
           llamado2_desde = coalesce(a.llamado2_desde,
                                     case when excluded.llamado = 2 then now() end)
    returning (xmax = 0) as nueva
  )
  select count(*) filter (where nueva), count(*) filter (where not nueva)
    into v_nuevas, v_cambiadas
    from escrito;

  -- Respaldo del 04-12 (respaldo_segundo_llamado.sql): el paso a 2do llamado
  -- va a la copia compartida al tiro.
  v_llamado2 := motor.ca_api_pasar_segundo_llamado(
    array(select i->>'codigo' from jsonb_array_elements(coalesce(p_items, '[]'::jsonb)) i
           where i #>> '{convocatoria,estado_convocatoria}' = '2'));

  return jsonb_build_object('nuevas', v_nuevas, 'cambiadas', v_cambiadas, 'a_segundo_llamado', v_llamado2);
end $$;

-- Las que aún no tienen detalle (productos), las más antiguas primero.
-- Sólo las publicadas desde que empezó la prueba: las anteriores ya las tiene la
-- copia, y pedir el detalle de cada una que cambia (unas 1.500 por hora en hora
-- punta) se comería el cupo del ticket. Después de 3 intentos fallidos se dejan
-- de pedir, y con 7.000 consultas en el día (70% del cupo) se dejan para mañana:
-- Licitaciones, que sí ven los clientes, tiene prioridad.
create or replace function public.ca_api_sin_detalle(p_limite int default 80)
returns text[]
language sql
stable
security definer
set search_path = motor, pg_catalog, pg_temp
as $$
  select coalesce(array_agg(codigo), '{}')
    from (select a.codigo
            from motor.ca_api a, motor.ca_api_estado e
           where e.id = 1
             and a.detalle_en is null and a.detalle_fallos < 3
             and a.publicada >= (e.inicio at time zone 'America/Santiago')
             and (select coalesce(sum(consultas), 0) from motor.consumo_ticket
                   where dia = (now() at time zone 'UTC')::date) < 7000
           order by a.visto_primero
           limit greatest(coalesce(p_limite, 80), 0)) x;
$$;

-- Cierra la pasada: productos de los detalles, fallos, cursor y registro.
-- p_detalles: [{codigo, productos: [...]} | {codigo, fallo: true}]
create or replace function public.ca_api_cerrar_corrida(
  p_detalles jsonb,
  p_cursor   timestamp,
  p_corrida  jsonb
)
returns int
language plpgsql
security definer
set search_path = motor, pg_catalog, pg_temp
as $$
declare
  v_pendientes int;
begin
  update motor.ca_api a
     set detalle_en = now(),
         productos  = (
           select coalesce(jsonb_agg(jsonb_build_object(
                    'nombre',      p->>'nombre',
                    'descripcion', p->>'descripcion',
                    'cantidad',    p->'cantidad',
                    'unidad',      p->>'unidad_medida')), '[]'::jsonb)
             from jsonb_array_elements(coalesce(d->'productos', '[]'::jsonb)) p)
    from jsonb_array_elements(coalesce(p_detalles, '[]'::jsonb)) d
   where a.codigo = d->>'codigo' and coalesce((d->>'fallo')::boolean, false) = false;

  update motor.ca_api a
     set detalle_fallos = a.detalle_fallos + 1
    from jsonb_array_elements(coalesce(p_detalles, '[]'::jsonb)) d
   where a.codigo = d->>'codigo' and coalesce((d->>'fallo')::boolean, false);

  if p_cursor is not null then
    update motor.ca_api_estado set cursor = greatest(coalesce(cursor, p_cursor), p_cursor) where id = 1;
  end if;

  select count(*) into v_pendientes
    from motor.ca_api a, motor.ca_api_estado e
   where e.id = 1 and a.detalle_en is null and a.detalle_fallos < 3
     and a.publicada >= (e.inicio at time zone 'America/Santiago');

  insert into motor.ca_api_corridas (detalle)
  values (coalesce(p_corrida, '{}'::jsonb) || jsonb_build_object('pendientes_al_cerrar', v_pendientes));

  -- La prueba no debe crecer sin fin: 30 días bastan.
  delete from motor.ca_api where visto_ultimo < now() - interval '30 days';
  delete from motor.ca_portal where visto_ultimo < now() - interval '30 days';
  delete from motor.ca_api_corridas where inicio < now() - interval '30 days';

  return v_pendientes;
end $$;

revoke all on function public.ca_api_cursor() from public, anon, authenticated;
revoke all on function public.ca_api_guardar_lista(jsonb) from public, anon, authenticated;
revoke all on function public.ca_api_sin_detalle(int) from public, anon, authenticated;
revoke all on function public.ca_api_cerrar_corrida(jsonb, timestamp, jsonb) from public, anon, authenticated;
grant execute on function public.ca_api_cursor() to service_role;
grant execute on function public.ca_api_guardar_lista(jsonb) to service_role;
grant execute on function public.ca_api_sin_detalle(int) to service_role;
grant execute on function public.ca_api_cerrar_corrida(jsonb, timestamp, jsonb) to service_role;


-- ── El lado del portal: cuándo aparece cada cotización en la copia ───────────
-- Corre cada 5 minutos. `visto_primero` es la hora en que la copia la guardó
-- por primera vez (su `actualizado` más antiguo), así que la resolución no
-- depende de cada cuánto corre esto.
create or replace function motor.ca_portal_marcar()
returns int
language plpgsql
security definer
set search_path = motor, public, pg_catalog, pg_temp
as $$
declare
  v_n int;
begin
  with copia as (
    select numero_adquisicion as codigo,
           min(actualizado) as primero,
           max(case when llamado ilike '2%' then 2 when llamado ilike '1%' then 1 end) as llamado,
           max(motor.ca_api_ts(fecha_publicacion))        as publicada,
           max(motor.ca_api_ts(fecha_cierre_1er_llamado)) as cierre_1,
           max(motor.ca_api_ts(fecha_cierre_2do_llamado)) as cierre_2,
           count(*)::int as productos
      from public.compra_agil
     where empresa_id is null
     group by numero_adquisicion
  ), escrito as (
    insert into motor.ca_portal as p
           (codigo, visto_primero, llamado, llamado2_desde, publicada, cierre_1, cierre_2, productos)
    select codigo,
           least(coalesce(primero, now()), now()),
           llamado,
           case when llamado = 2 then now() end,
           publicada, cierre_1, cierre_2, productos
      from copia
    on conflict (codigo) do update
       set visto_ultimo   = now(),
           llamado        = excluded.llamado,
           llamado2_desde = coalesce(p.llamado2_desde,
                                     case when excluded.llamado = 2 then now() end),
           publicada      = excluded.publicada,
           cierre_1       = excluded.cierre_1,
           cierre_2       = excluded.cierre_2,
           productos      = excluded.productos
    returning 1
  )
  select count(*) into v_n from escrito;
  return v_n;
end $$;

revoke all on function motor.ca_portal_marcar() from public, anon, authenticated;


-- ── Disparo desde pg_cron ────────────────────────────────────────────────────
-- Usa la misma clave del Vault que compra-agil-reciente (mismo dueño y mismo fin).
create or replace function motor.disparar_ca_api_prueba()
returns text
language plpgsql
security definer
set search_path = motor, extensions, vault, public
as $$
declare
  secreto text;
  req     bigint;
begin
  select decrypted_secret into secreto
    from vault.decrypted_secrets where name = 'compra_agil_reciente_secreto';
  if secreto is null then
    raise exception 'Falta compra_agil_reciente_secreto en el Vault.';
  end if;

  select net.http_post(
    url     := 'https://tbvqpsearfgazjnqvrng.supabase.co/functions/v1/compra-agil-api',
    body    := '{}'::jsonb,
    headers := jsonb_build_object('Content-Type', 'application/json', 'x-cron-secreto', secreto),
    timeout_milliseconds := 10000
  ) into req;
  return 'disparado';
end $$;

revoke all on function motor.disparar_ca_api_prueba() from public, anon, authenticated;


-- ── Resultados ───────────────────────────────────────────────────────────────
-- Sólo cuentan las publicadas desde que empezó la prueba (lo anterior no se vio
-- nacer por ninguno de los dos lados).
create or replace view motor.ca_api_resumen_diario as
with inicio as (
  select (inicio at time zone 'America/Santiago') as desde from motor.ca_api_estado where id = 1
), todas as (
  select coalesce(a.codigo, p.codigo) as codigo,
         coalesce(a.publicada, p.publicada) as publicada,
         a.codigo is not null as en_api,
         p.codigo is not null as en_portal,
         extract(epoch from (p.visto_primero - a.visto_primero)) / 60 as api_antes_min,
         extract(epoch from (p.llamado2_desde - a.llamado2_desde)) / 60 as llamado2_api_antes_min,
         a.cierre_1, p.cierre_1 as p_cierre_1, a.cierre_2, p.cierre_2 as p_cierre_2,
         jsonb_array_length(a.productos) as productos_api, p.productos as productos_portal
    from motor.ca_api a
    full join motor.ca_portal p on p.codigo = a.codigo
)
select publicada::date as dia,
       count(*) filter (where en_api)                    as en_api,
       count(*) filter (where en_portal)                 as en_portal,
       count(*) filter (where en_api and en_portal)      as en_ambos,
       count(*) filter (where en_api and not en_portal)  as solo_api,
       count(*) filter (where en_portal and not en_api)  as solo_portal,
       round((percentile_cont(0.5) within group (order by api_antes_min))::numeric, 1)
                                                         as api_antes_min_mediana,
       count(*) filter (where api_antes_min > 0)         as api_vio_antes,
       count(*) filter (where api_antes_min < 0)         as portal_vio_antes,
       round((percentile_cont(0.5) within group (order by llamado2_api_antes_min))::numeric, 1)
                                                         as llamado2_api_antes_min_mediana,
       count(*) filter (where en_api and en_portal
                          and (date_trunc('minute', cierre_1) is distinct from p_cierre_1
                               or date_trunc('minute', cierre_2) is distinct from p_cierre_2))
                                                         as cierres_distintos,
       count(*) filter (where productos_api is not null and productos_portal is not null
                          and productos_api <> productos_portal)
                                                         as productos_distintos
  from todas, inicio
 where publicada >= inicio.desde
 group by 1
 order by 1 desc;

create or replace view motor.ca_api_salud_diaria as
select (inicio at time zone 'America/Santiago')::date as dia,
       count(*)                                                as corridas,
       sum((detalle->>'consultas')::int)                       as consultas,
       sum((detalle->>'paginas')::int)                         as paginas,
       sum((detalle->>'nuevas')::int)                          as nuevas,
       sum((detalle->>'cambiadas')::int)                       as cambiadas,
       sum((detalle->>'detalles')::int)                        as detalles,
       sum(coalesce((detalle #>> '{errores,429}')::int, 0))    as errores_429,
       sum(coalesce((detalle #>> '{errores,504}')::int, 0))    as errores_504,
       sum(coalesce((detalle #>> '{errores,otros}')::int, 0))  as otros_errores,
       count(*) filter (where (detalle->>'cortada')::boolean)  as corridas_cortadas,
       round(avg((detalle->>'ms_listado_promedio')::numeric))  as ms_listado_promedio,
       round(avg((detalle->>'ms_detalle_promedio')::numeric))  as ms_detalle_promedio,
       max((detalle->>'ms')::int)                              as ms_max,
       max((detalle->>'pendientes_al_cerrar')::int)            as pendientes_max
  from motor.ca_api_corridas
 group by 1
 order by 1 desc;

revoke all on motor.ca_api_resumen_diario, motor.ca_api_salud_diaria from anon, authenticated;


-- ── pg_cron ──────────────────────────────────────────────────────────────────
-- Programados el 01-12-2026 (al encenderlos se reinicia `inicio`):
--
--   select cron.schedule('ca-api-prueba',    '3-59/5 * * * *', $$ select motor.disparar_ca_api_prueba() $$);
--   select cron.schedule('ca-portal-marcar', '4-59/5 * * * *', $$ select motor.ca_portal_marcar() $$);
--
-- Cada 5 minutos, todo el día: así también se mide cuánto cambia de noche.
