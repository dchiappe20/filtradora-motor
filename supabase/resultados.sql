-- resultados.sql — «Quién ganó» y la campanita de MP Reader.
--
-- QUÉ SE VIGILA
--
-- `motor.vigiladas` guarda una copia chica de cada cotización / licitación que
-- importa a alguien: la que calzó con los filtros de alguna empresa, la de un
-- comprador que alguien sigue, la que alguien fijó y la que una empresa marcó
-- «Oferté en esta» (foros). La copia hace falta porque las tablas de trabajo
-- (`bq_*`) sueltan todo lo que deja de estar publicado, y justo después de eso
-- es cuando pasa lo interesante: se adjudica, queda desierta, se revoca.
--
-- QUÉ SE ANOTA
--
--   · `motor.cambios`: cada cosa que vale un aviso. Cierre movido, 2do llamado
--     y cierre del 2do llamado los ve `motor.vigiladas_refrescar()` (cada 5 min,
--     comparando con la copia). Estado y resultado los anota el runner
--     `resultados.py` (GitHub Actions) con `public.mp_resultados_guardar`.
--   · `motor.resultados`: quién ofertó / ganó y a qué precio. En Compra Ágil el
--     portal muestra TODAS las cotizaciones (con el ganador marcado); en
--     licitaciones, sólo lo adjudicado por producto.
--
-- QUIÉN SE ENTERA (core.mp_avisos, lo que lee la campanita)
--
--   · «Ganaste»: siempre, si el RUT ganador es el de la empresa.
--   · Quién ganó / desierta / revocada: de todo lo que calza con la empresa y de
--     lo que la persona sigue.
--   · Cierre movido, 2do llamado, suspendida…: sólo de lo que la persona fijó,
--     lo que su empresa ofertó y lo de sus compradores seguidos.
--   · Publicaciones nuevas de sus compradores seguidos (3 días).

-- ── Tablas ───────────────────────────────────────────────────────────────────
create table if not exists motor.vigiladas (
  tabla         text not null check (tabla in ('compra_agil', 'licitaciones')),
  codigo        text not null,
  nombre        text,
  organismo     text,
  rut           text,
  publicada     text,
  cierre        text,
  cierre_1      text,
  cierre_2      text,
  llamado       text,
  empresas      uuid[] not null default '{}',   -- empresas con las que calzó (alguna vez)
  abierta       boolean not null default true,  -- sigue en las tablas de trabajo
  cerrada_en    timestamptz,
  estado        text,                           -- último estado que dio el portal
  estado_id     int,
  final         boolean not null default false, -- adjudicada / desierta / revocada / cancelada: no se pregunta más
  revisada_en   timestamptz,
  oferentes     int,
  url_acta      text,
  adjudicada_en timestamptz,
  orden_compra  text,
  monto_total   numeric,
  creada_en     timestamptz not null default now(),
  vista_en      timestamptz not null default now(),
  primary key (tabla, codigo)
);
create index if not exists vigiladas_pendientes_idx on motor.vigiladas (tabla, revisada_en) where not abierta and not final;

create table if not exists motor.resultados (
  tabla       text not null,
  codigo      text not null,
  rut         text not null,
  proveedor   text,
  ganador     boolean not null default false,
  monto_total numeric,
  detalle     jsonb not null default '[]'::jsonb,   -- [{descripcion, cantidad, precio_unitario}]
  primary key (tabla, codigo, rut)
);
create index if not exists resultados_rut_idx on motor.resultados (rut);

create table if not exists motor.cambios (
  id      bigint generated always as identity primary key,
  tabla   text not null,
  codigo  text not null,
  tipo    text not null check (tipo in ('cierre', 'cierre_2', 'llamado', 'estado', 'resultado')),
  antes   text,
  despues text,
  detalle jsonb,
  en      timestamptz not null default now()
);
create index if not exists cambios_en_idx on motor.cambios (en);
create index if not exists cambios_codigo_idx on motor.cambios (tabla, codigo);

alter table motor.vigiladas  enable row level security;
alter table motor.resultados enable row level security;
alter table motor.cambios    enable row level security;
revoke all on motor.vigiladas, motor.resultados, motor.cambios from anon, authenticated;

-- ── Refresco cada 5 minutos (sólo SQL, sin portal) ───────────────────────────
create or replace function motor.vigiladas_refrescar()
returns jsonb
language plpgsql
security definer
set search_path = motor, core, public, pg_catalog, pg_temp
as $$
declare
  v_cambios  int := 0;
  v_nuevas   int := 0;
  v_cerradas int := 0;
  n          int;
begin
  if not pg_try_advisory_xact_lock(hashtext('motor.vigiladas_refrescar')) then
    return jsonb_build_object('saltada', true);
  end if;

  create temp table _cand on commit drop as
  with ruts as (
    select distinct core.mp_rut(item) as r from core.marcas where tipo = 'cliente' and modulo = 'compradores'
  ), fij as (
    select distinct modulo, item from core.marcas where tipo = 'fijado' and modulo in ('compra_agil', 'licitaciones')
  )
  select 'compra_agil'::text as tabla, b.codigo, b.nombre, b.organismo, b.rut, b.publicada,
         b.cierre, b.cierre_1, b.cierre_2, b.llamado,
         coalesce((select array_agg(distinct k.empresa_id) from motor.coinc_compra_agil k where k.codigo = b.codigo), '{}'::uuid[]) as empresas
    from motor.bq_compra_agil b
   where exists (select 1 from motor.coinc_compra_agil k where k.codigo = b.codigo)
      or core.mp_rut(b.rut) in (select r from ruts)
      or b.codigo in (select item from fij where modulo = 'compra_agil')
  union all
  select 'licitaciones', b.codigo, b.nombre, b.organismo, b.rut, b.publicada,
         b.cierre, null, null, null,
         coalesce((select array_agg(distinct k.empresa_id) from motor.coinc_licitaciones k where k.codigo = b.codigo), '{}'::uuid[])
    from motor.bq_licitaciones b
   where exists (select 1 from motor.coinc_licitaciones k where k.codigo = b.codigo)
      or core.mp_rut(b.rut) in (select r from ruts)
      or b.codigo in (select item from fij where modulo = 'licitaciones')
      or b.codigo in (select codigo from public.foro_ofertadas);

  -- Lo que cambió desde la última vez (fechas comparadas como fechas, no como texto).
  insert into motor.cambios (tabla, codigo, tipo, antes, despues)
  select c.tabla, c.codigo, x.tipo, x.antes, x.despues
    from _cand c
    join motor.vigiladas v on v.tabla = c.tabla and v.codigo = c.codigo
   cross join lateral (values
     ('cierre',   case when c.tabla = 'compra_agil' then v.cierre_1 else v.cierre end,
                  case when c.tabla = 'compra_agil' then c.cierre_1 else c.cierre end),
     ('cierre_2', v.cierre_2, c.cierre_2),
     ('llamado',  v.llamado,  c.llamado)
   ) as x(tipo, antes, despues)
   where coalesce(btrim(x.antes), '') <> '' and coalesce(btrim(x.despues), '') <> ''
     and case when x.tipo = 'llamado'
              then lower(btrim(x.antes)) <> lower(btrim(x.despues))
              else motor.ca_api_ts(x.antes) is distinct from motor.ca_api_ts(x.despues)
                   and motor.ca_api_ts(x.antes) is not null and motor.ca_api_ts(x.despues) is not null
         end;
  get diagnostics v_cambios = row_count;

  insert into motor.vigiladas as v
         (tabla, codigo, nombre, organismo, rut, publicada, cierre, cierre_1, cierre_2, llamado, empresas, abierta, vista_en)
  select tabla, codigo, nombre, organismo, rut, publicada, cierre, cierre_1, cierre_2, llamado, empresas, true, now()
    from _cand
  on conflict (tabla, codigo) do update
     set nombre = excluded.nombre, organismo = excluded.organismo, rut = excluded.rut,
         publicada = excluded.publicada, cierre = excluded.cierre, cierre_1 = excluded.cierre_1,
         cierre_2 = excluded.cierre_2, llamado = excluded.llamado,
         empresas = (select coalesce(array_agg(distinct e), '{}'::uuid[]) from unnest(v.empresas || excluded.empresas) e),
         -- Reabierta (2do llamado): vuelve a vigilarse como abierta.
         abierta = true, cerrada_en = null, final = false, vista_en = now();
  get diagnostics n = row_count;
  v_nuevas := n;

  -- Dejó las tablas de trabajo: cerró. Desde aquí la pregunta es al portal.
  -- Si una tabla de trabajo viniera casi vacía (sincronización caída), no se
  -- cierra nada de ella: sería dar por cerrado lo que sólo no se ve.
  update motor.vigiladas v
     set abierta = false, cerrada_en = now()
   where v.abierta
     and not exists (select 1 from _cand c where c.tabla = v.tabla and c.codigo = v.codigo)
     and case v.tabla
           when 'compra_agil' then (select count(*) from motor.bq_compra_agil) > 500
                               and not exists (select 1 from motor.bq_compra_agil b where b.codigo = v.codigo)
           else (select count(*) from motor.bq_licitaciones) > 500
                and not exists (select 1 from motor.bq_licitaciones b where b.codigo = v.codigo)
         end;
  get diagnostics v_cerradas = row_count;

  -- Limpieza: avisos de más de 120 días y vigiladas terminadas hace más de un año
  -- (los resultados se quedan: son el historial de precios).
  delete from motor.cambios where en < now() - interval '120 days';
  delete from motor.vigiladas where final and cerrada_en < now() - interval '365 days';

  return jsonb_build_object('cambios', v_cambios, 'vigiladas', v_nuevas, 'cerradas', v_cerradas);
end $$;
revoke all on function motor.vigiladas_refrescar() from public, anon, authenticated;

-- ── Para el runner (service_role) ────────────────────────────────────────────
-- Lo que ya cerró y todavía no tiene resultado. Compra Ágil se decide en días;
-- una licitación puede tardar semanas en adjudicarse.
create or replace function public.mp_resultados_pendientes(p_tabla text, p_limite int default 800)
returns jsonb
language sql
stable
security definer
set search_path = motor, public, pg_catalog, pg_temp
as $$
  select coalesce(jsonb_agg(jsonb_build_object(
           'codigo', v.codigo, 'publicada', v.publicada, 'estado', v.estado, 'estado_id', v.estado_id)
           order by v.revisada_en nulls first, v.cerrada_en), '[]'::jsonb)
    from (select * from motor.vigiladas v
           where v.tabla = p_tabla and not v.abierta and not v.final
             and v.cerrada_en > now() - case when p_tabla = 'compra_agil' then interval '20 days' else interval '90 days' end
             and (v.revisada_en is null or v.revisada_en < now() - interval '3 hours')
           order by v.revisada_en nulls first, v.cerrada_en
           limit p_limite) v;
$$;
revoke all on function public.mp_resultados_pendientes(text, int) from public, anon, authenticated;
grant execute on function public.mp_resultados_pendientes(text, int) to service_role;

-- Guarda lo que dijo el portal de una lista de códigos:
--   [{tabla, codigo, estado, estado_id, final, oferentes, url_acta, adjudicada_en,
--     orden_compra, monto_total, ofertas: [{rut, proveedor, ganador, monto_total, detalle}]}]
-- `ofertas` ausente = no se tocan los resultados guardados.
create or replace function public.mp_resultados_guardar(p jsonb)
returns jsonb
language plpgsql
security definer
set search_path = motor, core, public, pg_catalog, pg_temp
as $$
declare
  r        jsonb;
  v        motor.vigiladas;
  v_gan    jsonb;
  v_estado int := 0;
  v_result int := 0;
begin
  for r in select * from jsonb_array_elements(coalesce(p, '[]'::jsonb)) loop
    select * into v from motor.vigiladas where tabla = r->>'tabla' and codigo = r->>'codigo';
    if not found then continue; end if;

    if r ? 'ofertas' then
      delete from motor.resultados where tabla = v.tabla and codigo = v.codigo;
      insert into motor.resultados (tabla, codigo, rut, proveedor, ganador, monto_total, detalle)
      select distinct on (core.mp_rut(o->>'rut'))
             v.tabla, v.codigo, core.mp_rut(o->>'rut'), o->>'proveedor', coalesce((o->>'ganador')::boolean, false),
             nullif(o->>'monto_total', '')::numeric, coalesce(o->'detalle', '[]'::jsonb)
        from jsonb_array_elements(r->'ofertas') o
       where coalesce(o->>'rut', '') <> ''
       order by core.mp_rut(o->>'rut'), coalesce((o->>'ganador')::boolean, false) desc;
    end if;

    select coalesce(jsonb_agg(jsonb_build_object('rut', x.rut, 'proveedor', x.proveedor, 'monto', x.monto_total)
                              order by x.monto_total desc nulls last), '[]'::jsonb)
      into v_gan
      from motor.resultados x where x.tabla = v.tabla and x.codigo = v.codigo and x.ganador;

    if jsonb_array_length(v_gan) > 0
       and not exists (select 1 from motor.cambios c where c.tabla = v.tabla and c.codigo = v.codigo and c.tipo = 'resultado') then
      insert into motor.cambios (tabla, codigo, tipo, antes, despues, detalle)
      values (v.tabla, v.codigo, 'resultado', v.estado, r->>'estado',
              jsonb_build_object('ganadores', v_gan, 'oferentes', nullif(r->>'oferentes', '')::int,
                                 'orden_compra', r->>'orden_compra', 'url_acta', r->>'url_acta'));
      v_result := v_result + 1;
    elsif coalesce(r->>'estado', '') <> '' and r->>'estado' is distinct from v.estado
          and lower(r->>'estado') not in ('adjudicada', 'proveedor seleccionado') then
      insert into motor.cambios (tabla, codigo, tipo, antes, despues)
      values (v.tabla, v.codigo, 'estado', v.estado, r->>'estado');
      v_estado := v_estado + 1;
    end if;

    update motor.vigiladas
       set estado        = coalesce(nullif(r->>'estado', ''), estado),
           estado_id     = coalesce(nullif(r->>'estado_id', '')::int, estado_id),
           final         = coalesce((r->>'final')::boolean, final),
           revisada_en   = now(),
           oferentes     = coalesce(nullif(r->>'oferentes', '')::int, oferentes),
           url_acta      = coalesce(nullif(r->>'url_acta', ''), url_acta),
           adjudicada_en = coalesce(nullif(r->>'adjudicada_en', '')::timestamptz, adjudicada_en),
           orden_compra  = coalesce(nullif(r->>'orden_compra', ''), orden_compra),
           monto_total   = coalesce(nullif(r->>'monto_total', '')::numeric, monto_total)
     where tabla = v.tabla and codigo = v.codigo;
  end loop;
  return jsonb_build_object('estados', v_estado, 'resultados', v_result);
end $$;
revoke all on function public.mp_resultados_guardar(jsonb) from public, anon, authenticated;
grant execute on function public.mp_resultados_guardar(jsonb) to service_role;

-- ── La campanita ─────────────────────────────────────────────────────────────
create or replace function core.mp_avisos(p_empresa uuid default null)
returns jsonb
language plpgsql
stable
security definer
set search_path = core, motor, public, pg_catalog, pg_temp
as $$
declare
  v_empresa uuid := core.mp_empresa(p_empresa);
  v_uid     uuid := auth.uid();
  v_rut     text;
  v_visita  timestamptz;
  v_res     jsonb;
begin
  select core.mp_rut(rut) into v_rut from core.empresas where id = v_empresa;
  select m.creada_en into v_visita from core.marcas m
   where m.usuario_id = v_uid and m.tipo = 'ajuste' and m.modulo = 'avisos_visita' and m.item = 'ultima';

  with ruts as (
    select core.mp_rut(item) as r from core.marcas where usuario_id = v_uid and tipo = 'cliente' and modulo = 'compradores'
  ), c as (
    select c.id, c.tabla, c.codigo, c.tipo, c.antes, c.despues, c.detalle, c.en,
           v.nombre, v.organismo, v.abierta,
           v_empresa = any(v.empresas) as calza,
           exists (select 1 from core.marcas f where f.usuario_id = v_uid and f.tipo = 'fijado'
                    and f.modulo = c.tabla and f.item = c.codigo) as fijada,
           (c.tabla = 'licitaciones' and exists (select 1 from public.foro_ofertadas o
                    where o.empresa_id = v_empresa and o.codigo = c.codigo)) as ofertada,
           core.mp_rut(v.rut) in (select r from ruts) as cliente,
           (c.tipo = 'resultado' and v_rut is not null and exists (
              select 1 from jsonb_array_elements(coalesce(c.detalle->'ganadores', '[]'::jsonb)) g
               where core.mp_rut(g->>'rut') = v_rut)) as ganaste
      from motor.cambios c
      join motor.vigiladas v on v.tabla = c.tabla and v.codigo = c.codigo
     where c.en > now() - interval '30 days'
  ), a as (
    select c.id::text as id, case when c.ganaste then 'ganaste' else c.tipo end as tipo, c.tabla, c.codigo,
           c.nombre, c.organismo, c.antes, c.despues, c.detalle, c.en, c.abierta,
           case when c.ganaste then 'ganaste' when c.ofertada then 'ofertada' when c.fijada then 'fijada'
                when c.cliente then 'cliente' else 'calza' end as motivo
      from c
     where c.ganaste
        or (c.tipo = 'resultado' and (c.calza or c.fijada or c.ofertada or c.cliente))
        or (c.tipo in ('cierre', 'cierre_2', 'llamado') and (c.fijada or c.ofertada or c.cliente))
        or (c.tipo = 'estado' and (c.calza or c.fijada or c.ofertada or c.cliente)
            and lower(coalesce(c.despues, '')) in ('desierta', 'revocada', 'suspendida', 'cancelada'))
    union all
    -- Lo nuevo de los compradores seguidos (3 días).
    select 'n:' || b.codigo, 'nueva', 'compra_agil', b.codigo, b.nombre, b.organismo, null, null, null,
           (motor.ca_api_ts(b.publicada) at time zone 'America/Santiago'), true, 'cliente'
      from motor.bq_compra_agil b
     where core.mp_rut(b.rut) in (select r from ruts)
       and motor.ca_api_ts(b.publicada) > (now() at time zone 'America/Santiago') - interval '3 days'
    union all
    select 'n:' || b.codigo, 'nueva', 'licitaciones', b.codigo, b.nombre, b.organismo, null, null, null,
           (motor.ca_api_ts(b.publicada) at time zone 'America/Santiago'), true, 'cliente'
      from motor.bq_licitaciones b
     where core.mp_rut(b.rut) in (select r from ruts)
       and motor.ca_api_ts(b.publicada) > (now() at time zone 'America/Santiago') - interval '3 days'
  )
  select jsonb_build_object(
           'ultima_visita', v_visita,
           'avisos', coalesce(jsonb_agg(jsonb_build_object(
              'id', x.id, 'tipo', x.tipo, 'tabla', x.tabla, 'codigo', x.codigo, 'nombre', x.nombre,
              'organismo', x.organismo, 'antes', x.antes, 'despues', x.despues, 'detalle', x.detalle,
              'en', x.en, 'abierta', x.abierta, 'motivo', x.motivo) order by x.en desc), '[]'::jsonb))
    into v_res
    from (select * from a order by en desc limit 150) x;
  return v_res;
end $$;
revoke all on function core.mp_avisos(uuid) from public, anon;
grant execute on function core.mp_avisos(uuid) to authenticated;

create or replace function core.mp_avisos_visto()
returns void
language sql
security definer
set search_path = core, pg_catalog, pg_temp
as $$
  insert into core.marcas (usuario_id, tipo, modulo, item, creada_en)
  select auth.uid(), 'ajuste', 'avisos_visita', 'ultima', now() where auth.uid() is not null
  on conflict (usuario_id, tipo, modulo, item) do update set creada_en = now();
$$;
revoke all on function core.mp_avisos_visto() from public, anon;
grant execute on function core.mp_avisos_visto() to authenticated;

-- ── Cada 5 minutos ───────────────────────────────────────────────────────────
select cron.unschedule(jobname) from cron.job where jobname = 'mp-vigiladas';
select cron.schedule('mp-vigiladas', '2-59/5 * * * *', $cron$ select motor.vigiladas_refrescar() $cron$);

-- 07:00, 13:00 y 19:00 Chile — preguntarle al portal por lo que cerró.
select cron.unschedule(jobname) from cron.job where jobname in ('resultados-07', 'resultados-13', 'resultados-19');
select cron.schedule('resultados-07', '0 * * * *',
  $cron$ select motor.disparar_si_toca('resultados.yml', 7, '{"ranura":"07"}'::jsonb) $cron$);
select cron.schedule('resultados-13', '0 * * * *',
  $cron$ select motor.disparar_si_toca('resultados.yml', 13, '{"ranura":"13"}'::jsonb) $cron$);
select cron.schedule('resultados-19', '0 * * * *',
  $cron$ select motor.disparar_si_toca('resultados.yml', 19, '{"ranura":"19"}'::jsonb) $cron$);

-- ── Módulo «Resultados» de MP Reader (tanda 3) ───────────────────────────────
-- Lo que ya cerró y le importa a la empresa (calzó, ofertó, fijó o es de un
-- cliente seguido), con su ganador, y el ranking de quién gana. El detalle de
-- cada una (todas las ofertas con precios por producto) va aparte para no
-- traer megas de golpe.
create or replace function core.mp_visibles(p_empresa uuid, p_uid uuid)
returns table (tabla text, codigo text)
language sql
stable
security definer
set search_path = core, motor, public, pg_catalog, pg_temp
as $$
  select v.tabla, v.codigo
    from motor.vigiladas v
   where p_empresa = any(v.empresas)
      or exists (select 1 from core.marcas f where f.usuario_id = p_uid and f.tipo = 'fijado'
                  and f.modulo = v.tabla and f.item = v.codigo)
      or (v.tabla = 'licitaciones' and exists (select 1 from public.foro_ofertadas o
                  where o.empresa_id = p_empresa and o.codigo = v.codigo))
      or core.mp_rut(v.rut) in (select core.mp_rut(m.item) from core.marcas m
                  where m.usuario_id = p_uid and m.tipo = 'cliente' and m.modulo = 'compradores');
$$;
revoke all on function core.mp_visibles(uuid, uuid) from public, anon, authenticated;

create or replace function core.mp_resultados(p_empresa uuid default null, p_dias int default 90)
returns jsonb
language plpgsql
stable
security definer
set search_path = core, motor, public, pg_catalog, pg_temp
as $$
declare
  v_empresa uuid := core.mp_empresa(p_empresa);
  v_uid     uuid := auth.uid();
  v_rut     text;
  v_res     jsonb;
begin
  select core.mp_rut(rut) into v_rut from core.empresas where id = v_empresa;
  with vis as (
    select v.* from motor.vigiladas v
      join core.mp_visibles(v_empresa, v_uid) s on s.tabla = v.tabla and s.codigo = v.codigo
     where not v.abierta and v.cerrada_en > now() - make_interval(days => least(greatest(p_dias, 1), 400))
  ), ofe as (
    select r.* from motor.resultados r join vis on vis.tabla = r.tabla and vis.codigo = r.codigo
  )
  select jsonb_build_object(
    'rut_empresa', v_rut,
    'resultados', coalesce((select jsonb_agg(jsonb_build_object(
        'tabla', v.tabla, 'codigo', v.codigo, 'nombre', v.nombre, 'organismo', v.organismo, 'rut', v.rut,
        'publicada', v.publicada, 'cerrada_en', v.cerrada_en, 'estado', v.estado, 'final', v.final,
        'oferentes', v.oferentes, 'orden_compra', v.orden_compra, 'monto_total', v.monto_total,
        'url_acta', v.url_acta, 'calza', v_empresa = any(v.empresas),
        'ganadores', (select coalesce(jsonb_agg(jsonb_build_object('rut', o.rut, 'proveedor', o.proveedor, 'monto', o.monto_total)
                                       order by o.monto_total desc nulls last), '[]'::jsonb)
                        from ofe o where o.tabla = v.tabla and o.codigo = v.codigo and o.ganador),
        'ofertas', (select count(*) from ofe o where o.tabla = v.tabla and o.codigo = v.codigo),
        'mi_oferta', (select jsonb_build_object('monto', o.monto_total, 'ganador', o.ganador)
                        from ofe o where o.tabla = v.tabla and o.codigo = v.codigo and o.rut = v_rut limit 1)
      ) order by v.cerrada_en desc) from vis v), '[]'::jsonb),
    'ranking', coalesce((select jsonb_agg(x order by (x->>'ganadas')::int desc, (x->>'monto_ganado')::numeric desc nulls last) from (
        select jsonb_build_object(
                 'rut', o.rut, 'proveedor', max(o.proveedor),
                 'ganadas', count(*) filter (where o.ganador),
                 'ofertas', count(*),
                 'ofertas_ca', count(*) filter (where o.tabla = 'compra_agil'),
                 'ganadas_ca', count(*) filter (where o.tabla = 'compra_agil' and o.ganador),
                 'monto_ganado', sum(o.monto_total) filter (where o.ganador),
                 'ultima', max(v.cerrada_en),
                 'eres_tu', o.rut = v_rut) as x
          from ofe o join vis v on v.tabla = o.tabla and v.codigo = o.codigo
         group by o.rut
         order by count(*) filter (where o.ganador) desc, sum(o.monto_total) filter (where o.ganador) desc nulls last
         limit 300) y), '[]'::jsonb))
    into v_res;
  return v_res;
end $$;
revoke all on function core.mp_resultados(uuid, int) from public, anon;
grant execute on function core.mp_resultados(uuid, int) to authenticated;

create or replace function core.mp_resultado_detalle(p_tabla text, p_codigo text, p_empresa uuid default null)
returns jsonb
language plpgsql
stable
security definer
set search_path = core, motor, public, pg_catalog, pg_temp
as $$
declare
  v_empresa uuid := core.mp_empresa(p_empresa);
begin
  if not exists (select 1 from core.mp_visibles(v_empresa, auth.uid()) s where s.tabla = p_tabla and s.codigo = p_codigo) then
    return null;
  end if;
  return (select coalesce(jsonb_agg(jsonb_build_object('rut', r.rut, 'proveedor', r.proveedor, 'ganador', r.ganador,
                                                       'monto', r.monto_total, 'detalle', r.detalle)
                                    order by r.ganador desc, r.monto_total nulls last), '[]'::jsonb)
            from motor.resultados r where r.tabla = p_tabla and r.codigo = p_codigo);
end $$;
revoke all on function core.mp_resultado_detalle(text, text, uuid) from public, anon;
grant execute on function core.mp_resultado_detalle(text, text, uuid) to authenticated;

-- Último precio pagado: por cada palabra que calzó en un producto (el «trozo»),
-- las últimas compras ganadas cuyo producto la contiene. Sólo de lo que la
-- empresa ve en Resultados.
create or replace function core.mp_precios(p_trozos text[], p_empresa uuid default null)
returns jsonb
language plpgsql
stable
security definer
set search_path = core, motor, public, pg_catalog, pg_temp
as $$
declare
  v_empresa uuid := core.mp_empresa(p_empresa);
  v_res     jsonb;
begin
  with t as (
    select distinct lower(btrim(x)) as trozo from unnest(coalesce(p_trozos, '{}')) x where length(btrim(x)) >= 3 limit 40
  ), lineas as (
    select t.trozo, v.tabla, v.codigo, v.organismo, v.cerrada_en, r.proveedor,
           d->>'descripcion' as descripcion, nullif(d->>'cantidad', '')::numeric as cantidad,
           nullif(d->>'precio_unitario', '')::numeric as precio
      from t
      join motor.resultados r on r.ganador
      join motor.vigiladas v on v.tabla = r.tabla and v.codigo = r.codigo
                            and v.cerrada_en > now() - interval '365 days'
      join core.mp_visibles(v_empresa, auth.uid()) s on s.tabla = v.tabla and s.codigo = v.codigo
     cross join lateral jsonb_array_elements(r.detalle) d
     where motor.bq_norm(d->>'descripcion') like '%' || replace(replace(motor.bq_norm(t.trozo), '%', ''), '_', '') || '%'
       and nullif(d->>'precio_unitario', '')::numeric > 1
  ), ult as (
    select *, row_number() over (partition by trozo order by cerrada_en desc) as n from lineas
  )
  select coalesce(jsonb_object_agg(trozo, lista), '{}'::jsonb) into v_res
    from (select trozo, jsonb_agg(jsonb_build_object('tabla', tabla, 'codigo', codigo, 'organismo', organismo,
                   'fecha', cerrada_en, 'proveedor', proveedor, 'descripcion', left(descripcion, 160),
                   'cantidad', cantidad, 'precio', precio) order by cerrada_en desc) as lista
            from ult where n <= 5 group by trozo) z;
  return v_res;
end $$;
revoke all on function core.mp_precios(text[], uuid) from public, anon;
grant execute on function core.mp_precios(text[], uuid) to authenticated;
