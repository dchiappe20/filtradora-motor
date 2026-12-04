-- coincidencias.sql — Lo que calza con las reglas de cada empresa, siempre al día
-- (plan MP Reader web, punto 3, fase 3c)
--
-- Sobre la base de búsqueda (busqueda.sql) y las reglas compiladas (reglas.sql):
--
--   · motor.coinc_compra_agil / motor.coinc_licitaciones: una fila por empresa,
--     producto y regla que calzó, con el trozo de texto que calzó. No copian los
--     datos vivos (llamado, cierres): se leen de la base de búsqueda al consultar.
--   · Lo NUEVO se filtra al entrar: `motor.bq_sincronizar()` (cada minuto) rehace
--     las cotizaciones y licitaciones que cambiaron y, en la misma pasada, filtra
--     sólo esas con las reglas de todas las empresas.
--   · Lo que SALE de la copia (2do cierre vencido, licitación que deja de estar
--     publicada) se va solo: las coincidencias cuelgan de la base de búsqueda con
--     ON DELETE CASCADE.
--   · Una regla nueva o editada queda «pendiente» (trigger de reglas.sql) y se
--     recalcula sobre todo lo publicado en la pasada siguiente (≤ 1 minuto). Una
--     regla borrada se lleva sus coincidencias (cascada).
--   · Bitácora de cada pasada y aviso si una empresa con reglas queda en 0.
--   · `core.por_que_no_aparecio(empresa, código)`: diagnóstico para Themein.
--
-- Los filtros que cada persona apaga (filtros_usuario) NO cambian esto: aquí va
-- todo lo de la empresa, y la web descuenta lo apagado al leer.

-- ── Tablas ───────────────────────────────────────────────────────────────────
alter table motor.reglas_compiladas add column if not exists pendiente boolean not null default true;
create index if not exists reglas_compiladas_pendiente_idx on motor.reglas_compiladas (compilada) where pendiente;

create table if not exists motor.coinc_compra_agil (
  empresa_id  uuid     not null,
  codigo      text     not null,
  n           smallint not null,
  regla_id    uuid     not null references motor.reglas_compiladas(regla_id) on delete cascade,
  trozo       text,
  primary key (empresa_id, codigo, n, regla_id),
  foreign key (codigo, n) references motor.bq_compra_agil_prod(codigo, n) on delete cascade
);
create index if not exists coinc_ca_producto_idx on motor.coinc_compra_agil (codigo, n);
create index if not exists coinc_ca_regla_idx on motor.coinc_compra_agil (regla_id);

create table if not exists motor.coinc_licitaciones (
  empresa_id  uuid     not null,
  codigo      text     not null,
  n           smallint not null,
  regla_id    uuid     not null references motor.reglas_compiladas(regla_id) on delete cascade,
  trozo       text,
  primary key (empresa_id, codigo, n, regla_id),
  foreign key (codigo, n) references motor.bq_licitaciones_item(codigo, n) on delete cascade
);
create index if not exists coinc_lic_producto_idx on motor.coinc_licitaciones (codigo, n);
create index if not exists coinc_lic_regla_idx on motor.coinc_licitaciones (regla_id);

create table if not exists motor.coinc_bitacora (
  id       bigint generated always as identity primary key,
  inicio   timestamptz not null default now(),
  tipo     text not null,          -- 'datos' | 'reglas' | 'aviso'
  detalle  jsonb not null
);
create index if not exists coinc_bitacora_inicio_idx on motor.coinc_bitacora (inicio);

-- Un aviso por empresa, tabla y día.
create table if not exists motor.coinc_avisos (
  empresa_id uuid not null,
  tabla      text not null,
  dia        date not null,
  primary key (empresa_id, tabla, dia)
);

alter table motor.coinc_compra_agil  enable row level security;
alter table motor.coinc_licitaciones enable row level security;
alter table motor.coinc_bitacora     enable row level security;
alter table motor.coinc_avisos       enable row level security;
revoke all on motor.coinc_compra_agil, motor.coinc_licitaciones, motor.coinc_bitacora, motor.coinc_avisos
  from anon, authenticated;


-- ── La regla nueva o editada queda pendiente ────────────────────────────────
create or replace function motor.reglas_compilar_tg()
returns trigger
language plpgsql
security definer
set search_path = motor, pg_catalog, pg_temp
as $$
begin
  if tg_op = 'DELETE' then
    delete from motor.reglas_compiladas where regla_id = old.id;   -- y sus coincidencias, en cascada
    return old;
  end if;
  insert into motor.reglas_compiladas as c (regla_id, empresa_id, categoria_id, orden, patrones, pendiente)
  values (new.id, new.empresa_id, new.categoria_id, new.orden, motor.regla_partes(new.texto), true)
  on conflict (regla_id) do update
     set pendiente    = c.pendiente
                        or c.patrones   is distinct from excluded.patrones
                        or c.empresa_id is distinct from excluded.empresa_id,
         empresa_id   = excluded.empresa_id,
         categoria_id = excluded.categoria_id,
         orden        = excluded.orden,
         patrones     = excluded.patrones,
         compilada    = now();
  return new;
end $$;


-- ── Filtrar: una regla sobre una tabla (todo, o sólo unos códigos) ───────────
-- Devuelve cuántas coincidencias agregó. Los patrones van escritos en la
-- consulta para que Postgres use el índice de fragmentos o, con pocos códigos,
-- la llave primaria.
create or replace function motor.coinc_aplicar(
  p_regla   motor.reglas_compiladas,
  p_tabla   text,
  p_codigos text[] default null
)
returns int
language plpgsql
security definer
set search_path = motor, pg_catalog, pg_temp
as $$
declare
  v_origen  text := case p_tabla when 'compra_agil'  then 'bq_compra_agil_prod'
                                 when 'licitaciones' then 'bq_licitaciones_item' end;
  v_destino text := case p_tabla when 'compra_agil'  then 'coinc_compra_agil'
                                 when 'licitaciones' then 'coinc_licitaciones' end;
  v_where   text;
  v_n       int;
begin
  if v_origen is null then
    raise exception 'tabla desconocida: %', p_tabla;
  end if;
  if p_regla.empresa_id is null or cardinality(p_regla.patrones) = 0 then
    return 0;
  end if;
  select string_agg(format('t.texto ~ %L', pat), ' and ') into v_where
    from unnest(p_regla.patrones) pat;
  execute format(
    'insert into motor.%I (empresa_id, codigo, n, regla_id, trozo)
     select %L::uuid, t.codigo, t.n, %L::uuid, left(substring(t.texto from %L), 200)
       from motor.%I t
      where %s %s
     on conflict do nothing',
    v_destino, p_regla.empresa_id, p_regla.regla_id, p_regla.patrones[1], v_origen, v_where,
    case when p_codigos is null then '' else 'and t.codigo = any($1)' end)
    using p_codigos;
  get diagnostics v_n = row_count;
  return v_n;
end $$;

-- Lo que acaba de entrar o cambiar: esos códigos, con todas las reglas al día.
-- (Las pendientes se recalculan enteras en `coinc_pendientes`.)
create or replace function motor.coinc_codigos(p_tabla text, p_codigos text[])
returns int
language plpgsql
security definer
set search_path = motor, pg_catalog, pg_temp
as $$
declare
  r   motor.reglas_compiladas;
  v_n int := 0;
begin
  if coalesce(cardinality(p_codigos), 0) = 0 then
    return 0;
  end if;
  for r in select * from motor.reglas_compiladas
            where not pendiente and empresa_id is not null and cardinality(patrones) > 0 loop
    v_n := v_n + motor.coinc_aplicar(r, p_tabla, p_codigos);
  end loop;
  return v_n;
end $$;

-- Reglas nuevas o editadas: se borra lo que tenían y se filtra todo de nuevo,
-- regla por regla, hasta agotar el tiempo de la pasada.
create or replace function motor.coinc_pendientes(p_max_ms int default 40000)
returns jsonb
language plpgsql
security definer
set search_path = motor, pg_catalog, pg_temp
as $$
declare
  t0  timestamptz := clock_timestamp();
  r   motor.reglas_compiladas;
  v_reglas int := 0;
  v_ca  int := 0;
  v_lic int := 0;
begin
  for r in select * from motor.reglas_compiladas where pendiente order by compilada, regla_id loop
    exit when extract(epoch from clock_timestamp() - t0) * 1000 > p_max_ms;
    delete from motor.coinc_compra_agil  where regla_id = r.regla_id;
    delete from motor.coinc_licitaciones where regla_id = r.regla_id;
    v_ca  := v_ca  + motor.coinc_aplicar(r, 'compra_agil');
    v_lic := v_lic + motor.coinc_aplicar(r, 'licitaciones');
    update motor.reglas_compiladas set pendiente = false
     where regla_id = r.regla_id and compilada = r.compilada;   -- si la editaron mientras tanto, sigue pendiente
    v_reglas := v_reglas + 1;
  end loop;
  return jsonb_build_object(
    'reglas', v_reglas, 'compra_agil', v_ca, 'licitaciones', v_lic,
    'quedan', (select count(*) from motor.reglas_compiladas where pendiente),
    'ms', round(extract(epoch from clock_timestamp() - t0) * 1000));
end $$;

-- Empresas con reglas que quedaron sin ninguna coincidencia en una tabla: casi
-- siempre es una regla mal escrita o un barrido que no trajo nada. Se anota una
-- vez por día (bitácora tipo 'aviso'), y Themein lo muestra.
create or replace function motor.coinc_revisar_ceros()
returns int
language plpgsql
security definer
set search_path = motor, pg_catalog, pg_temp
as $$
declare
  v_n int;
begin
  if exists (select 1 from motor.reglas_compiladas where pendiente) then
    return 0;   -- a medio recalcular, un 0 no significa nada
  end if;
  with ceros as (
    select e.empresa_id, t.tabla
      from (select distinct empresa_id from motor.reglas_compiladas
             where empresa_id is not null and cardinality(patrones) > 0) e
     cross join (values ('compra_agil'), ('licitaciones')) t(tabla)
     where (t.tabla = 'compra_agil'
            and not exists (select 1 from motor.coinc_compra_agil c where c.empresa_id = e.empresa_id))
        or (t.tabla = 'licitaciones'
            and not exists (select 1 from motor.coinc_licitaciones c where c.empresa_id = e.empresa_id))
  ), nuevos as (
    insert into motor.coinc_avisos (empresa_id, tabla, dia)
    select empresa_id, tabla, (now() at time zone 'America/Santiago')::date from ceros
    on conflict do nothing
    returning empresa_id, tabla
  )
  insert into motor.coinc_bitacora (tipo, detalle)
  select 'aviso', jsonb_build_object('empresa_id', empresa_id, 'tabla', tabla,
                                     'motivo', 'la empresa tiene reglas y ninguna coincidencia')
    from nuevos;
  get diagnostics v_n = row_count;
  return v_n;
end $$;

revoke all on function motor.coinc_aplicar(motor.reglas_compiladas, text, text[]) from public, anon, authenticated;
revoke all on function motor.coinc_codigos(text, text[]) from public, anon, authenticated;
revoke all on function motor.coinc_pendientes(int) from public, anon, authenticated;
revoke all on function motor.coinc_revisar_ceros() from public, anon, authenticated;


-- ── El ciclo de cada minuto: sincronizar, filtrar lo nuevo y lo pendiente ────
-- Reemplaza a la de busqueda.sql: hace lo mismo y además filtra los códigos que
-- acaba de rehacer, recalcula reglas pendientes y deja bitácora.
create or replace function motor.bq_sincronizar(p_completa boolean default false)
returns jsonb
language plpgsql
security definer
set search_path = motor, public, pg_catalog, pg_temp
as $$
declare
  t0          timestamptz := clock_timestamp();
  t1          timestamptz;
  v_marca     timestamptz;
  v_nueva     timestamptz;
  v_ca_cods   text[];
  v_lic_cods  text[];
  v_ca_borr   int;
  v_lic_borr  int;
  v_ca_prod   int;
  v_lic_item  int;
  v_ca_coinc  int;
  v_lic_coinc int;
  v_ms_filtro int;
  v_pend      jsonb;
  v_res       jsonb;
begin
  if not pg_try_advisory_xact_lock(hashtext('motor.bq_sincronizar')) then
    return jsonb_build_object('saltada', true);
  end if;

  ---------------------------------------------------------------- Compra Ágil
  select marca into v_marca from motor.bq_estado where tabla = 'compra_agil';
  select max(actualizado) into v_nueva from public.compra_agil where empresa_id is null;

  if p_completa or v_marca is null then
    select array_agg(distinct numero_adquisicion) into v_ca_cods
      from public.compra_agil where empresa_id is null and numero_adquisicion is not null;
  else
    select array_agg(distinct numero_adquisicion) into v_ca_cods
      from public.compra_agil
     where empresa_id is null and numero_adquisicion is not null
       and actualizado > v_marca - interval '2 minutes';
  end if;
  v_ca_cods := coalesce(v_ca_cods, '{}');

  delete from motor.bq_compra_agil
   where codigo in (select codigo from motor.bq_compra_agil
                    except
                    select numero_adquisicion from public.compra_agil where empresa_id is null);
  get diagnostics v_ca_borr = row_count;

  delete from motor.bq_compra_agil where codigo = any(v_ca_cods);

  insert into motor.bq_compra_agil
         (codigo, nombre, organismo, rut, publicada, cierre, cierre_1, cierre_2, llamado)
  select distinct on (numero_adquisicion)
         numero_adquisicion, nombre_adquisicion, organismo, rut_organismo,
         fecha_publicacion, fecha_cierre, fecha_cierre_1er_llamado,
         fecha_cierre_2do_llamado, llamado
    from public.compra_agil
   where empresa_id is null and numero_adquisicion = any(v_ca_cods)
   order by numero_adquisicion, id;

  insert into motor.bq_compra_agil_prod (codigo, n, nombre, descripcion, cantidad, texto)
  select numero_adquisicion,
         row_number() over (partition by numero_adquisicion order by id),
         nombre_producto, descripcion_producto, cantidad,
         motor.bq_norm(array_to_string(array[
           coalesce(numero_adquisicion, ''), coalesce(nombre_adquisicion, ''),
           coalesce(organismo, ''), coalesce(rut_organismo, ''),
           coalesce(fecha_publicacion, ''), coalesce(fecha_cierre, ''),
           coalesce(fecha_cierre_1er_llamado, ''), coalesce(fecha_cierre_2do_llamado, ''),
           coalesce(llamado, ''), coalesce(cantidad, ''),
           coalesce(descripcion_producto, ''), coalesce(nombre_producto, '')], ' '))
    from public.compra_agil
   where empresa_id is null and numero_adquisicion = any(v_ca_cods);
  get diagnostics v_ca_prod = row_count;

  insert into motor.bq_estado as e (tabla, marca, ultima)
  values ('compra_agil', coalesce(v_nueva, v_marca), now())
  on conflict (tabla) do update
     set marca = greatest(coalesce(e.marca, excluded.marca), excluded.marca),
         ultima = now();

  --------------------------------------------------------------- Licitaciones
  select marca into v_marca from motor.bq_estado where tabla = 'licitaciones';
  select max(actualizado) into v_nueva from public.licitaciones where empresa_id is null;

  if p_completa or v_marca is null then
    select array_agg(distinct numero_adquisicion) into v_lic_cods
      from public.licitaciones where empresa_id is null and numero_adquisicion is not null;
  else
    select array_agg(distinct numero_adquisicion) into v_lic_cods
      from public.licitaciones
     where empresa_id is null and numero_adquisicion is not null
       and actualizado > v_marca - interval '2 minutes';
  end if;
  v_lic_cods := coalesce(v_lic_cods, '{}');

  delete from motor.bq_licitaciones
   where codigo in (select codigo from motor.bq_licitaciones
                    except
                    select numero_adquisicion from public.licitaciones where empresa_id is null);
  get diagnostics v_lic_borr = row_count;

  delete from motor.bq_licitaciones where codigo = any(v_lic_cods);

  insert into motor.bq_licitaciones (codigo, nombre, organismo, rut, publicada, cierre)
  select distinct on (numero_adquisicion)
         numero_adquisicion, nombre_adquisicion, organismo, rut_organismo,
         fecha_publicacion, fecha_cierre
    from public.licitaciones
   where empresa_id is null and numero_adquisicion = any(v_lic_cods)
   order by numero_adquisicion, id;

  insert into motor.bq_licitaciones_item (codigo, n, descripcion, cantidad, texto_filtrado, texto)
  select numero_adquisicion,
         row_number() over (partition by numero_adquisicion order by id),
         descripcion_producto, cantidad, texto_filtrado,
         motor.bq_norm(array_to_string(array[
           coalesce(numero_adquisicion, ''), coalesce(nombre_adquisicion, ''),
           coalesce(organismo, ''), coalesce(rut_organismo, ''),
           coalesce(fecha_publicacion, ''), coalesce(fecha_cierre, ''),
           coalesce(cantidad, ''), coalesce(descripcion_producto, ''),
           coalesce(texto_filtrado, '')], ' '))
    from public.licitaciones
   where empresa_id is null and numero_adquisicion = any(v_lic_cods);
  get diagnostics v_lic_item = row_count;

  insert into motor.bq_estado as e (tabla, marca, ultima)
  values ('licitaciones', coalesce(v_nueva, v_marca), now())
  on conflict (tabla) do update
     set marca = greatest(coalesce(e.marca, excluded.marca), excluded.marca),
         ultima = now();

  ------------------------------------------------- Filtrar lo que acaba de entrar
  -- (en una carga completa no: ahí todo se recalcula como pendiente)
  t1 := clock_timestamp();
  if p_completa then
    update motor.reglas_compiladas set pendiente = true where not pendiente;
    v_ca_coinc := 0;
    v_lic_coinc := 0;
  else
    v_ca_coinc  := motor.coinc_codigos('compra_agil',  v_ca_cods);
    v_lic_coinc := motor.coinc_codigos('licitaciones', v_lic_cods);
  end if;
  v_ms_filtro := round(extract(epoch from clock_timestamp() - t1) * 1000);

  ------------------------------------------- Reglas nuevas o editadas, y ceros
  v_pend := motor.coinc_pendientes(40000);
  perform motor.coinc_revisar_ceros();

  v_res := jsonb_build_object(
    'compra_agil',  jsonb_build_object('rehechas', cardinality(v_ca_cods),  'productos', v_ca_prod,
                                       'borradas', v_ca_borr, 'coincidencias', v_ca_coinc),
    'licitaciones', jsonb_build_object('rehechas', cardinality(v_lic_cods), 'items', v_lic_item,
                                       'borradas', v_lic_borr, 'coincidencias', v_lic_coinc),
    'ms_filtro', v_ms_filtro,
    'reglas_pendientes', v_pend,
    'ms', round(extract(epoch from clock_timestamp() - t0) * 1000));

  update motor.bq_estado set detalle = v_res where tabla in ('compra_agil', 'licitaciones');

  if cardinality(v_ca_cods) + cardinality(v_lic_cods) + v_ca_borr + v_lic_borr > 0 then
    insert into motor.coinc_bitacora (tipo, detalle) values ('datos', v_res - 'reglas_pendientes');
  end if;
  if (v_pend->>'reglas')::int > 0 then
    insert into motor.coinc_bitacora (tipo, detalle) values ('reglas', v_pend);
  end if;
  delete from motor.coinc_bitacora where inicio < now() - interval '30 days';
  delete from motor.coinc_avisos where dia < current_date - 30;

  return v_res;
end $$;

revoke all on function motor.bq_sincronizar(boolean) from public, anon, authenticated;


-- ── Themein: ¿por qué no apareció? ───────────────────────────────────────────
-- Dada una empresa y un código (Compra Ágil o licitación), recorre sus reglas
-- contra cada producto y dice qué pieza de cada regla calzó y cuál no. Sólo el
-- equipo de RendApps.
create or replace function core.por_que_no_aparecio(p_empresa uuid, p_codigo text)
returns jsonb
language plpgsql
stable
security definer
set search_path = motor, core, public, pg_catalog, pg_temp
as $$
declare
  v_codigo text := btrim(coalesce(p_codigo, ''));
  v_tabla  text;
  v_nombre text;
  v_filas  jsonb;
  v_reglas jsonb;
  v_coinc  jsonb;
begin
  if not core.es_equipo_rendapps() then
    raise exception 'No autorizado' using errcode = '42501';
  end if;

  if exists (select 1 from motor.bq_compra_agil where codigo = v_codigo) then
    v_tabla := 'compra_agil';
    select nombre into v_nombre from motor.bq_compra_agil where codigo = v_codigo;
    select jsonb_agg(jsonb_build_object('n', n, 'producto', coalesce(nullif(nombre, ''), descripcion)) order by n)
      into v_filas from motor.bq_compra_agil_prod where codigo = v_codigo;
  elsif exists (select 1 from motor.bq_licitaciones where codigo = v_codigo) then
    v_tabla := 'licitaciones';
    select nombre into v_nombre from motor.bq_licitaciones where codigo = v_codigo;
    select jsonb_agg(jsonb_build_object('n', n, 'producto', descripcion) order by n)
      into v_filas from motor.bq_licitaciones_item where codigo = v_codigo;
  else
    return jsonb_build_object(
      'codigo', v_codigo, 'encontrado', false,
      'motivo', 'No está en la copia: aún no se descarga, ya cerró o el código está mal escrito.');
  end if;

  -- Por regla: qué piezas calzan en qué productos. Primero las que calzan,
  -- luego las que calzan a medias; las que no tocan nada se omiten.
  with textos as (
    select n, texto from motor.bq_compra_agil_prod  where v_tabla = 'compra_agil'  and codigo = v_codigo
    union all
    select n, texto from motor.bq_licitaciones_item where v_tabla = 'licitaciones' and codigo = v_codigo
  ), reglas as (
    select r.regla_id, r.patrones, f.texto as regla, c.nombre as categoria
      from motor.reglas_compiladas r
      join public.filtros_reglas f on f.id = r.regla_id
      left join public.filtros_categorias c on c.id = r.categoria_id
     where r.empresa_id = p_empresa and cardinality(r.patrones) > 0
  ), piezas as (            -- cada pieza de cada regla: en qué productos calza
    select g.regla_id, p.pos, p.patron,
           coalesce(jsonb_agg(t.n order by t.n) filter (where t.texto ~ p.patron), '[]'::jsonb) as calza_en
      from reglas g
     cross join lateral unnest(g.patrones) with ordinality p(patron, pos)
     cross join textos t
     group by g.regla_id, p.pos, p.patron
  ), por_fila as (          -- la regla calza si en UN producto calzan todas sus piezas
    select g.regla_id, t.n, bool_and(t.texto ~ p.patron) as todas
      from reglas g
     cross join lateral unnest(g.patrones) p(patron)
     cross join textos t
     group by g.regla_id, t.n
  ), por_regla as (
    select g.regla_id, g.regla, g.categoria,
           jsonb_agg(jsonb_build_object('pieza', q.patron, 'calza_en', q.calza_en) order by q.pos) as piezas,
           count(*) filter (where jsonb_array_length(q.calza_en) > 0) as piezas_que_calzan,
           count(*) as total_piezas,
           (select bool_or(todas) from por_fila f where f.regla_id = g.regla_id) as calza
      from reglas g
      join piezas q on q.regla_id = g.regla_id
     group by g.regla_id, g.regla, g.categoria
  )
  select coalesce(jsonb_agg(jsonb_build_object(
           'regla', regla, 'categoria', categoria, 'calza', coalesce(calza, false),
           'piezas_que_calzan', piezas_que_calzan, 'total_piezas', total_piezas, 'piezas', piezas)
         order by coalesce(calza, false) desc, piezas_que_calzan desc, regla), '[]'::jsonb)
    into v_reglas
    from por_regla
   where piezas_que_calzan > 0;

  if v_tabla = 'compra_agil' then
    select coalesce(jsonb_agg(distinct jsonb_build_object('n', n, 'trozo', trozo)), '[]'::jsonb) into v_coinc
      from motor.coinc_compra_agil where empresa_id = p_empresa and codigo = v_codigo;
  else
    select coalesce(jsonb_agg(distinct jsonb_build_object('n', n, 'trozo', trozo)), '[]'::jsonb) into v_coinc
      from motor.coinc_licitaciones where empresa_id = p_empresa and codigo = v_codigo;
  end if;

  return jsonb_build_object(
    'codigo', v_codigo, 'encontrado', true, 'tabla', v_tabla, 'nombre', v_nombre,
    'productos', coalesce(v_filas, '[]'::jsonb),
    'coincidencias_guardadas', v_coinc,
    'reglas', v_reglas,
    'reglas_pendientes', (select count(*) from motor.reglas_compiladas
                           where empresa_id = p_empresa and pendiente));
end $$;

revoke all on function core.por_que_no_aparecio(uuid, text) from public, anon;
grant execute on function core.por_que_no_aparecio(uuid, text) to authenticated;

-- Themein: estado del filtrado por empresa (coincidencias, reglas, avisos).
create or replace function core.filtrado_estado(p_empresa uuid)
returns jsonb
language sql
stable
security definer
set search_path = motor, core, pg_catalog, pg_temp
as $$
  select case when not core.es_equipo_rendapps() then null else jsonb_build_object(
    'reglas',            (select count(*) from motor.reglas_compiladas where empresa_id = p_empresa),
    'reglas_pendientes', (select count(*) from motor.reglas_compiladas where empresa_id = p_empresa and pendiente),
    'compra_agil',       (select count(distinct codigo) from motor.coinc_compra_agil  where empresa_id = p_empresa),
    'licitaciones',      (select count(distinct codigo) from motor.coinc_licitaciones where empresa_id = p_empresa),
    'ultima_pasada',     (select max(ultima) from motor.bq_estado),
    'avisos',            (select coalesce(jsonb_agg(jsonb_build_object('tabla', tabla, 'dia', dia) order by dia desc), '[]'::jsonb)
                            from motor.coinc_avisos where empresa_id = p_empresa and dia >= current_date - 7))
  end;
$$;
revoke all on function core.filtrado_estado(uuid) from public, anon;
grant execute on function core.filtrado_estado(uuid) to authenticated;


-- ── Para la prueba de equivalencia (Actions, clave de servicio) ─────────────
create or replace function public.bq_coincidencias_prueba(p_empresa uuid, p_tabla text)
returns table (codigo text, n smallint)
language sql
stable
security definer
set search_path = motor, pg_catalog, pg_temp
as $$
  select distinct codigo, n from motor.coinc_compra_agil  where p_tabla = 'compra_agil'  and empresa_id = p_empresa
  union
  select distinct codigo, n from motor.coinc_licitaciones where p_tabla = 'licitaciones' and empresa_id = p_empresa;
$$;
revoke all on function public.bq_coincidencias_prueba(uuid, text) from public, anon, authenticated;
grant execute on function public.bq_coincidencias_prueba(uuid, text) to service_role;
