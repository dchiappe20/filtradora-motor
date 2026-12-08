-- lectura_web.sql — Lo que lee MP Reader web (plan MP Reader, fase 4, 04-12-2026)
--
-- La web NUNCA lee las tablas completas de la copia. Pide esto, que entrega
-- sólo lo de la empresa de quien pregunta, ya filtrado en la base
-- (coincidencias.sql), con lo que es de cada persona:
--
--   · Filtros apagados por la persona (core.marcas tipo 'ajuste', módulo
--     'filtros_ocultos', item = texto de la regla; igual que filtros_usuario.py):
--     una cotización aparece si calza con al menos UNA regla encendida.
--   · Leídas (core.marcas 'visto') y fijadas ('fijado'), por módulo.
--   · Compradores que sigue (core.marcas 'cliente', módulo 'compradores', por RUT).
--   · Preferencia de llamado de la empresa (public.preferencias_empresa).
--
-- Funciones (schema core, para usuarios con sesión):
--   core.mp_compra_agil(p_empresa)   una fila por cotización (jsonb)
--   core.mp_licitaciones(p_empresa)  una fila por licitación (jsonb)
--   core.mp_detalle(p_tabla, p_codigo, p_empresa)  productos y qué calzó
--   core.mp_estado()                 última actualización, reglas en cola y llamado
-- `p_empresa` sólo lo puede usar un super admin (ver como una empresa, para
-- soporte); a los demás se les ignora y ven la suya.
--
-- Para marcar se usan las que ya existen: core.marcar, core.desmarcar,
-- core.mis_marcas, core.compartir_lectura, core.lecturas_pendientes y
-- core.responder_lectura. Para la preferencia, public.guardar_preferencia_llamado.

-- ── ¿Qué empresa ve quien pregunta? ──────────────────────────────────────────
create or replace function core.mp_empresa(p_empresa uuid default null)
returns uuid
language plpgsql
stable
security definer
set search_path = core, pg_catalog, pg_temp
as $$
declare
  v_uid    uuid := auth.uid();
  v_email  text;
  v_acceso jsonb;
begin
  if v_uid is null then
    raise exception 'Hay que estar autenticado' using errcode = '42501';
  end if;
  if p_empresa is not null and core.es_super_usuario(v_uid) then
    return p_empresa;
  end if;
  select email into v_email from auth.users where id = v_uid;
  v_acceso := core.verificar_acceso_app(v_email, 'filt');
  if not coalesce((v_acceso->>'autorizado')::boolean, false) then
    raise exception 'Sin acceso a MP Reader' using errcode = '42501';
  end if;
  return core.empresa_del_usuario();
end $$;
revoke all on function core.mp_empresa(uuid) from public, anon, authenticated;


-- Reglas de la empresa que ESTA persona tiene encendidas, con su categoría.
create or replace function core.mp_reglas_encendidas(p_empresa uuid)
returns table (regla_id uuid, texto text, categoria text)
language sql
stable
security definer
set search_path = core, public, motor, pg_catalog, pg_temp
as $$
  select f.id, f.texto, c.nombre
    from public.filtros_reglas f
    left join public.filtros_categorias c on c.id = f.categoria_id
   where f.empresa_id = p_empresa
     and not exists (select 1 from core.marcas m
                      where m.usuario_id = auth.uid() and m.tipo = 'ajuste'
                        and m.modulo = 'filtros_ocultos' and m.item = f.texto);
$$;
revoke all on function core.mp_reglas_encendidas(uuid) from public, anon, authenticated;


-- ── Compra Ágil ──────────────────────────────────────────────────────────────
-- Una entrada por cotización:
--   codigo, nombre, organismo, rut, publicada, cierre_1, cierre_2, llamado (1|2),
--   productos (cuántos), producto (el primero que calzó), trozo (lo que calzó),
--   categorias [..], reglas (cuántas calzaron), leida, fijada, cliente_seguido
-- Fechas como texto «YYYY-MM-DD HH:MI» (hora de Chile, como en el portal).
-- La lista completa de productos va en core.mp_detalle (la ficha).
create or replace function core.mp_compra_agil(p_empresa uuid default null)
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
  with encendidas as (
    select * from core.mp_reglas_encendidas(v_empresa)
  ), por_cot as (
    select k.codigo,
           count(*) as calces,
           array_agg(distinct e.categoria) filter (where e.categoria is not null) as categorias,
           (array_agg(k.n order by k.n))[1] as n,
           (array_agg(k.trozo order by k.n))[1] as trozo
      from motor.coinc_compra_agil k
      join encendidas e on e.regla_id = k.regla_id
     where k.empresa_id = v_empresa
     group by k.codigo
  ), mias as (
    select tipo, item from core.marcas
     where usuario_id = v_uid and modulo = 'compra_agil' and tipo in ('visto', 'fijado')
  ), clientes as (
    select distinct lower(regexp_replace(item, '[^0-9kK]', '', 'g')) as rut
      from core.marcas where usuario_id = v_uid and tipo = 'cliente' and modulo = 'compradores'
  ), prod as (
    select p.codigo, count(*) as total
      from motor.bq_compra_agil_prod p
     where p.codigo in (select codigo from por_cot)
     group by p.codigo
  )
  select coalesce(jsonb_agg(jsonb_build_object(
           'codigo',     b.codigo,
           'nombre',     b.nombre,
           'organismo',  b.organismo,
           'rut',        b.rut,
           'publicada',  b.publicada,
           'cierre_1',   b.cierre_1,
           'cierre_2',   b.cierre_2,
           'llamado',    case when b.llamado ilike '2%' then 2 else 1 end,
           'productos',  coalesce(pr.total, 0),
           'producto',   left(coalesce(nullif(p1.nombre, ''), p1.descripcion), 160),
           'trozo',      pc.trozo,
           'categorias', to_jsonb(coalesce(pc.categorias, '{}')),
           'reglas',     pc.calces,
           'leida',      v.item is not null,
           'fijada',     f.item is not null,
           'cliente_seguido', c.rut is not null
         ) order by motor.ca_api_ts(b.publicada) desc nulls last), '[]'::jsonb)
    into v_res
    from por_cot pc
    join motor.bq_compra_agil b on b.codigo = pc.codigo
    left join prod pr on pr.codigo = pc.codigo
    left join motor.bq_compra_agil_prod p1 on p1.codigo = pc.codigo and p1.n = pc.n
    left join mias v on v.tipo = 'visto'  and v.item = pc.codigo
    left join mias f on f.tipo = 'fijado' and f.item = pc.codigo
    left join clientes c on c.rut = lower(regexp_replace(coalesce(b.rut, ''), '[^0-9kK]', '', 'g'));
  return v_res;
end $$;
revoke all on function core.mp_compra_agil(uuid) from public, anon;
grant execute on function core.mp_compra_agil(uuid) to authenticated;


-- ── Licitaciones ─────────────────────────────────────────────────────────────
create or replace function core.mp_licitaciones(p_empresa uuid default null)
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
  with encendidas as (
    select * from core.mp_reglas_encendidas(v_empresa)
  ), por_lic as (
    select k.codigo,
           count(*) as calces,
           array_agg(distinct e.categoria) filter (where e.categoria is not null) as categorias,
           (array_agg(k.n order by k.n))[1] as n,
           (array_agg(k.trozo order by k.n))[1] as trozo
      from motor.coinc_licitaciones k
      join encendidas e on e.regla_id = k.regla_id
     where k.empresa_id = v_empresa
     group by k.codigo
  ), mias as (
    select tipo, item from core.marcas
     where usuario_id = v_uid and modulo = 'licitaciones' and tipo in ('visto', 'fijado')
  ), clientes as (
    select distinct lower(regexp_replace(item, '[^0-9kK]', '', 'g')) as rut
      from core.marcas where usuario_id = v_uid and tipo = 'cliente' and modulo = 'compradores'
  ), items as (
    select i.codigo, count(*) as total
      from motor.bq_licitaciones_item i
     where i.codigo in (select codigo from por_lic)
     group by i.codigo
  )
  select coalesce(jsonb_agg(jsonb_build_object(
           'codigo',     b.codigo,
           'nombre',     b.nombre,
           'organismo',  b.organismo,
           'rut',        b.rut,
           'publicada',  to_char(motor.ca_api_ts(b.publicada), 'YYYY-MM-DD HH24:MI'),
           'cierre',     to_char(motor.ca_api_ts(b.cierre), 'YYYY-MM-DD HH24:MI'),
           'productos',  coalesce(it.total, 0),
           'producto',   left(i1.descripcion, 160),
           'trozo',      pl.trozo,
           'categorias', to_jsonb(coalesce(pl.categorias, '{}')),
           'reglas',     pl.calces,
           'leida',      v.item is not null,
           'fijada',     f.item is not null,
           'cliente_seguido', c.rut is not null
         ) order by motor.ca_api_ts(b.publicada) desc nulls last), '[]'::jsonb)
    into v_res
    from por_lic pl
    join motor.bq_licitaciones b on b.codigo = pl.codigo
    left join items it on it.codigo = pl.codigo
    left join motor.bq_licitaciones_item i1 on i1.codigo = pl.codigo and i1.n = pl.n
    left join mias v on v.tipo = 'visto'  and v.item = pl.codigo
    left join mias f on f.tipo = 'fijado' and f.item = pl.codigo
    left join clientes c on c.rut = lower(regexp_replace(coalesce(b.rut, ''), '[^0-9kK]', '', 'g'));
  return v_res;
end $$;
revoke all on function core.mp_licitaciones(uuid) from public, anon;
grant execute on function core.mp_licitaciones(uuid) to authenticated;


-- ── Ficha: productos y qué calzó en cada uno ─────────────────────────────────
-- Sólo de algo que calza con la empresa o de un comprador que la persona sigue
-- (clientes_web.sql): no sirve para leer la copia entera.
create or replace function core.mp_detalle(p_tabla text, p_codigo text, p_empresa uuid default null)
returns jsonb
language plpgsql
stable
security definer
set search_path = core, public, motor, pg_catalog, pg_temp
as $$
declare
  v_empresa uuid := core.mp_empresa(p_empresa);
  v_res     jsonb;
begin
  if p_tabla = 'compra_agil' then
    if not exists (select 1 from motor.coinc_compra_agil where empresa_id = v_empresa and codigo = p_codigo)
       and not exists (select 1 from motor.bq_compra_agil b join core.marcas m
                         on m.usuario_id = auth.uid() and m.tipo = 'cliente' and m.modulo = 'compradores'
                        and core.mp_rut(m.item) = core.mp_rut(b.rut)
                       where b.codigo = p_codigo) then
      return null;
    end if;
    select jsonb_build_object(
             'codigo', b.codigo, 'nombre', b.nombre, 'organismo', b.organismo, 'rut', b.rut,
             'publicada', b.publicada, 'cierre_1', b.cierre_1, 'cierre_2', b.cierre_2,
             'llamado', case when b.llamado ilike '2%' then 2 else 1 end,
             'url', 'https://buscador.mercadopublico.cl/ficha?code=' || b.codigo,
             'productos', (select coalesce(jsonb_agg(jsonb_build_object(
                                 'n', p.n, 'nombre', p.nombre, 'descripcion', p.descripcion, 'cantidad', p.cantidad,
                                 'calza', exists (select 1 from motor.coinc_compra_agil k
                                                   where k.empresa_id = v_empresa and k.codigo = p.codigo and k.n = p.n),
                                 'reglas', (select coalesce(jsonb_agg(distinct jsonb_build_object('regla', f.texto, 'trozo', k.trozo)), '[]'::jsonb)
                                              from motor.coinc_compra_agil k join public.filtros_reglas f on f.id = k.regla_id
                                             where k.empresa_id = v_empresa and k.codigo = p.codigo and k.n = p.n)
                               ) order by p.n), '[]'::jsonb)
                             from motor.bq_compra_agil_prod p where p.codigo = b.codigo))
      into v_res
      from motor.bq_compra_agil b where b.codigo = p_codigo;
  elsif p_tabla = 'licitaciones' then
    if not exists (select 1 from motor.coinc_licitaciones where empresa_id = v_empresa and codigo = p_codigo)
       and not exists (select 1 from motor.bq_licitaciones b join core.marcas m
                         on m.usuario_id = auth.uid() and m.tipo = 'cliente' and m.modulo = 'compradores'
                        and core.mp_rut(m.item) = core.mp_rut(b.rut)
                       where b.codigo = p_codigo) then
      return null;
    end if;
    select jsonb_build_object(
             'codigo', b.codigo, 'nombre', b.nombre, 'organismo', b.organismo, 'rut', b.rut,
             'publicada', to_char(motor.ca_api_ts(b.publicada), 'YYYY-MM-DD HH24:MI'),
             'cierre', to_char(motor.ca_api_ts(b.cierre), 'YYYY-MM-DD HH24:MI'),
             'url', 'https://www.mercadopublico.cl/Procurement/Modules/RFB/DetailsAcquisition.aspx?idlicitacion=' || b.codigo,
             'productos', (select coalesce(jsonb_agg(jsonb_build_object(
                                 'n', i.n, 'descripcion', i.descripcion, 'cantidad', i.cantidad, 'rubro', i.texto_filtrado,
                                 'calza', exists (select 1 from motor.coinc_licitaciones k
                                                   where k.empresa_id = v_empresa and k.codigo = i.codigo and k.n = i.n),
                                 'reglas', (select coalesce(jsonb_agg(distinct jsonb_build_object('regla', f.texto, 'trozo', k.trozo)), '[]'::jsonb)
                                              from motor.coinc_licitaciones k join public.filtros_reglas f on f.id = k.regla_id
                                             where k.empresa_id = v_empresa and k.codigo = i.codigo and k.n = i.n)
                               ) order by i.n), '[]'::jsonb)
                             from motor.bq_licitaciones_item i where i.codigo = b.codigo))
      into v_res
      from motor.bq_licitaciones b where b.codigo = p_codigo;
  else
    raise exception 'tabla desconocida: %', p_tabla;
  end if;
  return v_res;
end $$;
revoke all on function core.mp_detalle(text, text, uuid) from public, anon;
grant execute on function core.mp_detalle(text, text, uuid) to authenticated;


-- ── Inicio y estado ──────────────────────────────────────────────────────────
create or replace function core.mp_estado()
returns jsonb
language sql
stable
security definer
set search_path = motor, pg_catalog, pg_temp
as $$
  select jsonb_build_object(
    'actualizado', (select max(ultima) from motor.bq_estado),
    'reglas_pendientes', (select count(*) from motor.reglas_compiladas
                           where pendiente and empresa_id = core.empresa_del_usuario()),
    'llamado', coalesce((select llamado_seguimiento from public.preferencias_empresa
                          where empresa_id = core.empresa_del_usuario()), 'todas'));
$$;
revoke all on function core.mp_estado() from public, anon;
grant execute on function core.mp_estado() to authenticated;


-- ── Buscador (plan 5.5): busca en nombre, comprador, ID y productos ─────────
-- Sólo entre lo que calza con la empresa. Cada palabra tiene que aparecer en
-- la cabecera o en algún producto (en `texto`, normalizado igual que en
-- busqueda.sql). Devuelve [{codigo, producto}], con el producto donde está la
-- palabra que no aparece en la cabecera (para mostrar «Producto · …»).
create or replace function core.mp_buscar(p_tabla text, p_q text, p_empresa uuid default null)
returns jsonb
language plpgsql
stable
security definer
set search_path = core, motor, pg_catalog, pg_temp
as $$
declare
  v_empresa  uuid := core.mp_empresa(p_empresa);
  v_palabras text[];
  v_res      jsonb;
begin
  select array_agg(replace(replace(replace(w, '\', '\\'), '%', '\%'), '_', '\_'))
    into v_palabras
    from (select w from unnest(regexp_split_to_array(motor.bq_norm(btrim(coalesce(p_q, ''))), '\s+')) as w
           where w <> '' limit 8) x;
  if v_palabras is null then
    return '[]'::jsonb;
  end if;

  if p_tabla = 'compra_agil' then
    with cand as (
      select b.codigo, motor.bq_norm(concat_ws(' ', b.codigo, b.nombre, b.organismo, b.rut)) as cab
        from motor.bq_compra_agil b
       where b.codigo in (select codigo from motor.coinc_compra_agil where empresa_id = v_empresa)
    )
    select coalesce(jsonb_agg(jsonb_build_object(
             'codigo', c.codigo,
             'producto', (select coalesce(nullif(p.nombre, ''), p.descripcion) from motor.bq_compra_agil_prod p
                           where p.codigo = c.codigo
                             and exists (select 1 from unnest(v_palabras) w
                                          where c.cab not like '%' || w || '%' and p.texto like '%' || w || '%')
                           order by p.n limit 1))), '[]'::jsonb)
      into v_res
      from cand c
     where not exists (select 1 from unnest(v_palabras) w
                        where c.cab not like '%' || w || '%'
                          and not exists (select 1 from motor.bq_compra_agil_prod p
                                           where p.codigo = c.codigo and p.texto like '%' || w || '%'));
  elsif p_tabla = 'licitaciones' then
    with cand as (
      select b.codigo, motor.bq_norm(concat_ws(' ', b.codigo, b.nombre, b.organismo, b.rut)) as cab
        from motor.bq_licitaciones b
       where b.codigo in (select codigo from motor.coinc_licitaciones where empresa_id = v_empresa)
    )
    select coalesce(jsonb_agg(jsonb_build_object(
             'codigo', c.codigo,
             'producto', (select i.descripcion from motor.bq_licitaciones_item i
                           where i.codigo = c.codigo
                             and exists (select 1 from unnest(v_palabras) w
                                          where c.cab not like '%' || w || '%' and i.texto like '%' || w || '%')
                           order by i.n limit 1))), '[]'::jsonb)
      into v_res
      from cand c
     where not exists (select 1 from unnest(v_palabras) w
                        where c.cab not like '%' || w || '%'
                          and not exists (select 1 from motor.bq_licitaciones_item i
                                           where i.codigo = c.codigo and i.texto like '%' || w || '%'));
  else
    raise exception 'tabla desconocida: %', p_tabla;
  end if;
  return v_res;
end $$;
revoke all on function core.mp_buscar(text, text, uuid) from public, anon;
grant execute on function core.mp_buscar(text, text, uuid) to authenticated;
