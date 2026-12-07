-- filtros_web.sql — Filtros desde MP Reader web (plan MP Reader, fase 6a, 04-12-2026)
--
-- 1. public.guardar_filtros_de_empresa conserva las reglas que no cambian.
--    Antes borraba y recreaba todas las reglas de cada categoría enviada: cada
--    guardado (también desde el escritorio) borraba en cascada las
--    coincidencias de la empresa, que quedaba en 0 hasta la pasada siguiente
--    de bq_sincronizar. Ahora se empareja por texto: lo que sigue igual
--    conserva su id (y sus coincidencias), sólo se mueve el orden; se borra lo
--    que ya no viene y se inserta lo nuevo. Mismo contrato que antes.
--    Además exige el permiso «Editar filtros» de MP Reader (o super admin).
--    Sin sesión (service_role) sigue funcionando como antes.
-- 2. core.mp_filtros(): categorías y reglas de la empresa, con cuántas
--    cotizaciones y licitaciones calza cada una y si la persona la apagó.
-- 3. core.mp_probar_regla(texto): qué traería una regla antes de guardarla.

-- ── 1. Guardar sin perder lo que no cambió ───────────────────────────────────
create or replace function public.guardar_filtros_de_empresa(p_datos jsonb, p_empresa_id uuid default null)
returns integer
language plpgsql
set search_path = public, core, pg_catalog, pg_temp
as $$
declare
  v_empresa uuid := coalesce(p_empresa_id, core.empresa_del_usuario());
  v_cat     text;
  v_cat_id  public.filtros_categorias.id%type;
  v_total   integer := 0;
begin
  if v_empresa is null then
    raise exception 'Sin empresa: no se sabe de quién son estos filtros.'
      using errcode = 'invalid_parameter_value';
  end if;

  if auth.uid() is not null
     and not core.es_super_admin()
     and not core.tengo_permiso('filt', 'filtros.editar') then
    raise exception 'Su rol no permite editar los filtros de la empresa.' using errcode = '42501';
  end if;

  if p_datos is null or jsonb_typeof(p_datos) <> 'object' then
    raise exception 'Los filtros deben venir como objeto {categoría: [reglas]}.'
      using errcode = 'invalid_parameter_value';
  end if;

  -- Un objeto vacío borraría TODAS las reglas de la empresa. Casi siempre es
  -- un fallo de la app (el cache aún sin cargar), así que se rechaza. Para
  -- vaciar de verdad se manda la categoría con la lista vacía.
  if p_datos = '{}'::jsonb then
    raise exception 'No se guardan filtros vacíos: parece un error, no un borrado.'
      using errcode = 'invalid_parameter_value';
  end if;

  -- ---- 1. Fuera las categorías que ya no vienen ------------------------------
  delete from public.filtros_reglas r
   where r.empresa_id = v_empresa
     and r.categoria_id in (select c.id from public.filtros_categorias c
                             where c.empresa_id = v_empresa and not (p_datos ? c.nombre));
  delete from public.filtros_categorias c
   where c.empresa_id = v_empresa and not (p_datos ? c.nombre);

  -- ---- 2. Cada categoría: emparejar por texto ------------------------------
  for v_cat in select jsonb_object_keys(p_datos) loop
    select c.id into v_cat_id
      from public.filtros_categorias c
     where c.empresa_id = v_empresa and c.nombre = v_cat;
    if not found then
      insert into public.filtros_categorias (nombre, empresa_id)
      values (v_cat, v_empresa)
      returning id into v_cat_id;
    end if;

    -- `k` numera los repetidos: si la misma regla viene dos veces, la segunda
    -- se empareja con la segunda que ya existía (o se inserta).
    with nuevas as (
      select t.texto, (t.pos - 1)::int as orden,
             row_number() over (partition by t.texto order by t.pos) as k
        from jsonb_array_elements_text(p_datos -> v_cat) with ordinality as t(texto, pos)
       where btrim(t.texto) <> ''
    ), viejas as (
      select r.id, r.texto, row_number() over (partition by r.texto order by r.orden, r.id) as k
        from public.filtros_reglas r
       where r.categoria_id = v_cat_id and r.empresa_id = v_empresa
    ), borradas as (
      delete from public.filtros_reglas r
       using viejas v
       where r.id = v.id
         and not exists (select 1 from nuevas n where n.texto = v.texto and n.k = v.k)
    ), movidas as (
      update public.filtros_reglas r
         set orden = n.orden
        from viejas v join nuevas n on n.texto = v.texto and n.k = v.k
       where r.id = v.id and r.orden is distinct from n.orden
    )
    insert into public.filtros_reglas (categoria_id, texto, orden, empresa_id)
    select v_cat_id, n.texto, n.orden, v_empresa
      from nuevas n
     where not exists (select 1 from viejas v where v.texto = n.texto and v.k = n.k);
  end loop;

  -- El total real, igual que lo contará `core.consumo_actual()`.
  select count(*) into v_total from public.filtros_reglas where empresa_id = v_empresa;
  return v_total;
end $$;


-- ── 2. Las reglas de la empresa, para la web ─────────────────────────────────
-- {puede_editar, tope, total, categorias: [{id, nombre, reglas: [{id, texto,
--   apagada, ca, li, pendiente}]}]}
create or replace function core.mp_filtros(p_empresa uuid default null)
returns jsonb
language plpgsql
stable
security definer
set search_path = core, public, motor, pg_catalog, pg_temp
as $$
declare
  v_empresa uuid := core.mp_empresa(p_empresa);
  v_uid     uuid := auth.uid();
  v_res     jsonb;
begin
  with apagadas as (
    select item from core.marcas
     where usuario_id = v_uid and tipo = 'ajuste' and modulo = 'filtros_ocultos'
  ), ca as (
    select regla_id, count(distinct codigo) as n from motor.coinc_compra_agil
     where empresa_id = v_empresa group by regla_id
  ), li as (
    select regla_id, count(distinct codigo) as n from motor.coinc_licitaciones
     where empresa_id = v_empresa group by regla_id
  )
  select jsonb_build_object(
    'puede_editar', core.es_super_admin() or core.tengo_permiso('filt', 'filtros.editar'),
    'total', (select count(*) from public.filtros_reglas where empresa_id = v_empresa),
    'categorias', coalesce((
      select jsonb_agg(jsonb_build_object(
               'id', c.id,
               'nombre', c.nombre,
               'reglas', coalesce((
                 select jsonb_agg(jsonb_build_object(
                          'id', r.id,
                          'texto', r.texto,
                          'apagada', r.texto in (select item from apagadas),
                          'ca', coalesce(ca.n, 0),
                          'li', coalesce(li.n, 0),
                          'pendiente', coalesce(rc.pendiente, true),
                          'sin_calce_30', coalesce(rk.ultima, rk.desde) < now() - interval '30 days'
                        ) order by r.orden, r.texto)
                   from public.filtros_reglas r
                   left join ca on ca.regla_id = r.id
                   left join li on li.regla_id = r.id
                   left join motor.reglas_compiladas rc on rc.regla_id = r.id
                   left join motor.reglas_calce rk on rk.regla_id = r.id  -- reglas_calce.sql
                  where r.categoria_id = c.id), '[]'::jsonb)
             ) order by c.nombre)
        from public.filtros_categorias c
       where c.empresa_id = v_empresa), '[]'::jsonb))
    into v_res;
  return v_res;
end $$;
revoke all on function core.mp_filtros(uuid) from public, anon;
grant execute on function core.mp_filtros(uuid) to authenticated;


-- ── 3. Probar una regla antes de guardarla ───────────────────────────────────
-- Con lo que hay hoy en la copia: cuántas cotizaciones y licitaciones traería,
-- cuántas de ésas son nuevas para la empresa y hasta 8 ejemplos de cada una.
-- Sólo para quien puede editar filtros. La regla se compila igual que al
-- guardarla (motor.regla_partes), así lo que se prueba es lo que se guarda.
create or replace function core.mp_probar_regla(p_texto text, p_empresa uuid default null)
returns jsonb
language plpgsql
stable
security definer
set search_path = core, motor, pg_catalog, pg_temp
as $$
declare
  v_empresa  uuid := core.mp_empresa(p_empresa);
  v_patrones text[];
  v_where    text;
  v_ca       jsonb;
  v_li       jsonb;
begin
  if not (core.es_super_admin() or core.tengo_permiso('filt', 'filtros.editar')) then
    raise exception 'Su rol no permite editar los filtros de la empresa.' using errcode = '42501';
  end if;
  v_patrones := motor.regla_partes(left(coalesce(p_texto, ''), 400));
  if cardinality(v_patrones) = 0 then
    return jsonb_build_object('valida', false);
  end if;
  select string_agg(format('t.texto ~ %L', pat), ' and ') into v_where from unnest(v_patrones) pat;

  execute format($q$
    with hits as (
      select t.codigo, min(t.n) as n from motor.bq_compra_agil_prod t where %s group by t.codigo
    )
    select jsonb_build_object(
      'total', (select count(*) from hits),
      'nuevas', (select count(*) from hits h where not exists
                  (select 1 from motor.coinc_compra_agil k where k.empresa_id = $1 and k.codigo = h.codigo)),
      'muestra', coalesce((select jsonb_agg(x) from (
          select jsonb_build_object('codigo', b.codigo, 'nombre', b.nombre, 'organismo', b.organismo,
                   'producto', left(coalesce(nullif(p.nombre, ''), p.descripcion), 160)) as x
            from hits h
            join motor.bq_compra_agil b on b.codigo = h.codigo
            left join motor.bq_compra_agil_prod p on p.codigo = h.codigo and p.n = h.n
           order by motor.ca_api_ts(b.publicada) desc nulls last
           limit 8) s), '[]'::jsonb))
  $q$, v_where) using v_empresa into v_ca;

  execute format($q$
    with hits as (
      select t.codigo, min(t.n) as n from motor.bq_licitaciones_item t where %s group by t.codigo
    )
    select jsonb_build_object(
      'total', (select count(*) from hits),
      'nuevas', (select count(*) from hits h where not exists
                  (select 1 from motor.coinc_licitaciones k where k.empresa_id = $1 and k.codigo = h.codigo)),
      'muestra', coalesce((select jsonb_agg(x) from (
          select jsonb_build_object('codigo', b.codigo, 'nombre', b.nombre, 'organismo', b.organismo,
                   'producto', left(i.descripcion, 160)) as x
            from hits h
            join motor.bq_licitaciones b on b.codigo = h.codigo
            left join motor.bq_licitaciones_item i on i.codigo = h.codigo and i.n = h.n
           order by motor.ca_api_ts(b.publicada) desc nulls last
           limit 8) s), '[]'::jsonb))
  $q$, v_where) using v_empresa into v_li;

  return jsonb_build_object('valida', true, 'compra_agil', v_ca, 'licitaciones', v_li);
end $$;
revoke all on function core.mp_probar_regla(text, uuid) from public, anon;
grant execute on function core.mp_probar_regla(text, uuid) to authenticated;
