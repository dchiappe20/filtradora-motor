-- clientes_web.sql — Módulo Clientes de MP Reader web (plan MP Reader, fase 6b, 05-12-2026)
--
-- Cada persona sigue hasta 100 compradores por RUT (core.marcas tipo
-- 'cliente', módulo 'compradores', item = RUT sin puntos ni guion; lo mismo
-- que el escritorio). Aquí:
--   core.mp_acceso()             ¿esta sesión entra a MP Reader? (para la función clientes-web)
--   core.mp_clientes()           lo vigente de sus compradores, con «calza» si entra en los filtros
--   core.mp_comprador_de(codigo) RUT y nombre del comprador de una compra que está en la copia
--   core.mp_detalle(...)         ahora abre también lo de un comprador que la persona sigue
-- La búsqueda por nombre o RUT va al autocompletado del portal desde la función
-- `clientes-web` (el navegador no puede llamarlo directo).

create or replace function core.mp_rut(p text)
returns text
language sql
immutable parallel safe
set search_path = pg_catalog
as $$ select upper(regexp_replace(coalesce(p, ''), '[^0-9kK]', '', 'g')) $$;

create or replace function core.mp_acceso()
returns boolean
language plpgsql
stable
security definer
set search_path = core, pg_catalog, pg_temp
as $$
begin
  perform core.mp_empresa(null);
  return true;
end $$;
revoke all on function core.mp_acceso() from public, anon;
grant execute on function core.mp_acceso() to authenticated;


-- {seguidos: [{rut, nombre, ca, li}], compra_agil: [...], licitaciones: [...]}
-- Las filas tienen la misma forma que core.mp_compra_agil / mp_licitaciones
-- (sin producto ni trozo) más `calza`. Sólo lo vigente: Compra Ágil cuyo 2do
-- cierre no pasó y licitaciones cuyo cierre no pasó.
create or replace function core.mp_clientes(p_empresa uuid default null)
returns jsonb
language plpgsql
stable
security definer
set search_path = core, motor, pg_catalog, pg_temp
as $$
declare
  v_empresa uuid := core.mp_empresa(p_empresa);
  v_uid     uuid := auth.uid();
  v_ahora   timestamp := (now() at time zone 'America/Santiago');
  v_res     jsonb;
  v_visita  timestamp;
begin
  -- Lo publicado después de la visita anterior al módulo es «nuevo» (tanda 3).
  select (m.creada_en at time zone 'America/Santiago') into v_visita from core.marcas m
   where m.usuario_id = v_uid and m.tipo = 'ajuste' and m.modulo = 'clientes_visita' and m.item = 'ultima';
  with ruts as (
    select distinct core.mp_rut(item) as rut from core.marcas
     where usuario_id = v_uid and tipo = 'cliente' and modulo = 'compradores'
  ), mias as (
    select tipo, modulo, item from core.marcas
     where usuario_id = v_uid and tipo in ('visto', 'fijado') and modulo in ('compra_agil', 'licitaciones')
  ), ca as (
    select b.*, core.mp_rut(b.rut) as r from motor.bq_compra_agil b
     where core.mp_rut(b.rut) in (select rut from ruts)
       and coalesce(motor.ca_api_ts(b.cierre_2), motor.ca_api_ts(b.cierre_1), v_ahora) >= v_ahora
  ), li as (
    select b.*, core.mp_rut(b.rut) as r from motor.bq_licitaciones b
     where core.mp_rut(b.rut) in (select rut from ruts)
       and coalesce(motor.ca_api_ts(b.cierre), v_ahora) >= v_ahora
  ), nombres as (
    select distinct on (r) r, organismo from (
      select r, organismo, motor.ca_api_ts(publicada) as f from ca
      union all select r, organismo, motor.ca_api_ts(publicada) from li
      union all select core.mp_rut(rut), organismo, motor.ca_api_ts(publicada) from motor.bq_compra_agil
       where core.mp_rut(rut) in (select rut from ruts)
      union all select core.mp_rut(rut), organismo, motor.ca_api_ts(publicada) from motor.bq_licitaciones
       where core.mp_rut(rut) in (select rut from ruts)
    ) x order by r, f desc nulls last
  )
  select jsonb_build_object(
    'ultima_visita', to_char(v_visita, 'YYYY-MM-DD HH24:MI'),
    'seguidos', coalesce((select jsonb_agg(jsonb_build_object(
        'rut', s.rut,
        'nombre', n.organismo,
        'ca', (select count(*) from ca where ca.r = s.rut),
        'li', (select count(*) from li where li.r = s.rut),
        'nuevas', (select count(*) from ca where ca.r = s.rut and motor.ca_api_ts(ca.publicada) > v_visita)
                + (select count(*) from li where li.r = s.rut and motor.ca_api_ts(li.publicada) > v_visita)) order by n.organismo nulls last, s.rut)
      from ruts s left join nombres n on n.r = s.rut), '[]'::jsonb),
    'compra_agil', coalesce((select jsonb_agg(jsonb_build_object(
        'codigo', b.codigo, 'nombre', b.nombre, 'organismo', b.organismo, 'rut', b.rut,
        'publicada', b.publicada, 'cierre_1', b.cierre_1, 'cierre_2', b.cierre_2,
        'llamado', case when b.llamado ilike '2%' then 2 else 1 end,
        'productos', (select count(*) from motor.bq_compra_agil_prod p where p.codigo = b.codigo),
        'producto', null, 'trozo', null, 'reglas', 0,
        'categorias', '[]'::jsonb,
        'calza', exists (select 1 from motor.coinc_compra_agil k where k.empresa_id = v_empresa and k.codigo = b.codigo),
        'leida', exists (select 1 from mias m where m.tipo = 'visto' and m.modulo = 'compra_agil' and m.item = b.codigo),
        'fijada', exists (select 1 from mias m where m.tipo = 'fijado' and m.modulo = 'compra_agil' and m.item = b.codigo),
        'cliente_seguido', true,
        'nueva', coalesce(motor.ca_api_ts(b.publicada) > v_visita, false)
      ) order by motor.ca_api_ts(b.publicada) desc nulls last) from ca b), '[]'::jsonb),
    'licitaciones', coalesce((select jsonb_agg(jsonb_build_object(
        'codigo', b.codigo, 'nombre', b.nombre, 'organismo', b.organismo, 'rut', b.rut,
        'publicada', to_char(motor.ca_api_ts(b.publicada), 'YYYY-MM-DD HH24:MI'),
        'cierre', to_char(motor.ca_api_ts(b.cierre), 'YYYY-MM-DD HH24:MI'),
        'productos', (select count(*) from motor.bq_licitaciones_item i where i.codigo = b.codigo),
        'producto', null, 'trozo', null, 'reglas', 0,
        'categorias', '[]'::jsonb,
        'calza', exists (select 1 from motor.coinc_licitaciones k where k.empresa_id = v_empresa and k.codigo = b.codigo),
        'leida', exists (select 1 from mias m where m.tipo = 'visto' and m.modulo = 'licitaciones' and m.item = b.codigo),
        'fijada', exists (select 1 from mias m where m.tipo = 'fijado' and m.modulo = 'licitaciones' and m.item = b.codigo),
        'cliente_seguido', true,
        'nueva', coalesce(motor.ca_api_ts(b.publicada) > v_visita, false)
      ) order by motor.ca_api_ts(b.publicada) desc nulls last) from li b), '[]'::jsonb))
    into v_res;
  return v_res;
end $$;
revoke all on function core.mp_clientes(uuid) from public, anon;
grant execute on function core.mp_clientes(uuid) to authenticated;

-- Anota la visita al módulo Clientes (la web la llama después de leer).
create or replace function core.mp_clientes_visita()
returns void
language sql
security definer
set search_path = core, pg_catalog, pg_temp
as $$
  insert into core.marcas (usuario_id, tipo, modulo, item, creada_en)
  select auth.uid(), 'ajuste', 'clientes_visita', 'ultima', now() where auth.uid() is not null
  on conflict (usuario_id, tipo, modulo, item) do update set creada_en = now();
$$;
revoke all on function core.mp_clientes_visita() from public, anon;
grant execute on function core.mp_clientes_visita() to authenticated;


-- El comprador de una cotización o licitación que está en la copia.
-- {rut, nombre} o null (entonces la web ofrece buscarlo por nombre).
create or replace function core.mp_comprador_de(p_codigo text)
returns jsonb
language plpgsql
stable
security definer
set search_path = core, motor, pg_catalog, pg_temp
as $$
declare
  v_cod text := upper(btrim(coalesce(p_codigo, '')));
  v_res jsonb;
begin
  perform core.mp_empresa(null);
  select jsonb_build_object('rut', core.mp_rut(rut), 'nombre', organismo) into v_res
    from (select rut, organismo from motor.bq_compra_agil where upper(codigo) = v_cod
          union all
          select rut, organismo from motor.bq_licitaciones where upper(codigo) = v_cod) x
   where core.mp_rut(rut) <> ''
   limit 1;
  return v_res;
end $$;
revoke all on function core.mp_comprador_de(text) from public, anon;
grant execute on function core.mp_comprador_de(text) to authenticated;

-- Índices por RUT normalizado (mp_clientes pasa de ~0,8 s a ~25 ms).
create index if not exists bq_compra_agil_rut_idx on motor.bq_compra_agil (core.mp_rut(rut));
create index if not exists bq_licitaciones_rut_idx on motor.bq_licitaciones (core.mp_rut(rut));
