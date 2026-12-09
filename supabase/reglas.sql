-- reglas.sql — Reglas de filtro compiladas en la base (plan MP Reader web, fase 3b)
--
-- Cada regla de `public.filtros_reglas` se traduce UNA vez, al guardarla, a la
-- lista de patrones que usa hoy `processor.obtener_partes_regla` en Python, ya
-- escritos para Postgres. Se guarda en `motor.reglas_compiladas` (una tabla
-- aparte: la app sigue leyendo y escribiendo `filtros_reglas` como siempre).
--
-- El lenguaje de reglas (processor.py):
--   · La regla se parte en piezas: «(a, b, c)» o una palabra con comodines.
--     Una fila calza si calzan TODAS las piezas (en cualquier orden).
--   · palabra   → \ypalabra\y          (palabra entera)
--   · palabra*  → \ypalabra\w*         (empieza así)
--   · *palabra  → \w*palabra\y         (termina así)
--   · (a, b c)  → (?:\ya\y|\yb\ c\y)   (cualquiera de las opciones)
--   · Minúsculas y sin á é í ó ú ä ë ï ö ü; lo demás va escapado como lo hace
--     `re.escape` de Python.
-- `\b` de Python es `\y` en Postgres (borde de palabra, ñ y ü incluidas: la base
-- está en en_US.UTF-8).
--
-- `pruebas/equivalencia_busqueda.py` exige que, para cada empresa, la base y
-- `processor.filtrar_licitaciones` encuentren exactamente las mismas filas.

-- ── Traducción ───────────────────────────────────────────────────────────────

-- `re.escape` de Python 3.7+: antepone \ a ()[]{}?*+-|^$\.&~# y a los espacios.
-- En Postgres, una \ seguida de algo que no es letra ni número es ese carácter
-- tal cual, así que el mismo escape sirve.
create or replace function motor.regla_escape(p text)
returns text
language sql
immutable
parallel safe
set search_path = pg_catalog
as $$
  select regexp_replace(p, '([]\[(){}?*+|^$\\.&~# \t\n\r\v\f-])', '\\\1', 'g');
$$;

-- `processor.token_a_regex`. Devuelve null si el token no aporta nada.
create or replace function motor.regla_token(p text)
returns text
language plpgsql
immutable
parallel safe
set search_path = motor, pg_catalog
as $$
declare
  t      text := translate(lower(btrim(coalesce(p, ''), E' \t\n\r\v\f')),
                           'áéíóúäëïöü', 'aeiouaeiou');
  partes text[];
  piezas text[] := '{}';
  x      text;
  r      text;
begin
  if t = '' then
    return null;
  end if;

  if left(t, 1) = '(' and right(t, 1) = ')' then
    select coalesce(array_agg(btrim(s, E' \t\n\r\v\f')), '{}') into partes
      from unnest(string_to_array(substr(t, 2, length(t) - 2), ',')) s
     where btrim(s, E' \t\n\r\v\f') <> '';
    if cardinality(partes) = 0 then
      return null;
    end if;
    foreach x in array partes loop
      r := motor.regla_token(x);
      if r is not null then
        piezas := piezas || r;
      end if;
    end loop;
    return '(?:' || array_to_string(piezas, '|') || ')';
  elsif length(t) > 2 and left(t, 1) = '*' and right(t, 1) = '*' then
    -- «*x*» (web, 09-12-2026): la palabra también dentro de otra («teleman» → «atelemans»).
    return motor.regla_escape(substr(t, 2, length(t) - 2));
  elsif right(t, 1) = '*' then
    return '\y' || motor.regla_escape(left(t, -1)) || '\w*';
  elsif left(t, 1) = '*' then
    return '\w*' || motor.regla_escape(substr(t, 2)) || '\y';
  else
    return '\y' || motor.regla_escape(t) || '\y';
  end if;
end $$;

-- `processor.obtener_partes_regla`: piezas «(…)» o palabras con comodines.
create or replace function motor.regla_partes(p text)
returns text[]
language sql
immutable
parallel safe
set search_path = motor, pg_catalog
as $$
  select coalesce(array_agg(x order by ord), '{}')
    from (select motor.regla_token(m[1]) as x, ord
            from regexp_matches(coalesce(p, ''), '(\([^)]+\)|[\w*]+)', 'g') with ordinality as t(m, ord)) s
   where x is not null and btrim(coalesce(p, '')) <> '';
$$;


-- ── Reglas compiladas ────────────────────────────────────────────────────────
create table if not exists motor.reglas_compiladas (
  regla_id     uuid primary key,
  empresa_id   uuid,
  categoria_id uuid,
  orden        smallint,
  patrones     text[] not null,
  compilada    timestamptz not null default now()
);
create index if not exists reglas_compiladas_empresa_idx on motor.reglas_compiladas (empresa_id);
alter table motor.reglas_compiladas enable row level security;
revoke all on motor.reglas_compiladas from anon, authenticated;

create or replace function motor.reglas_compilar_tg()
returns trigger
language plpgsql
security definer
set search_path = motor, pg_catalog, pg_temp
as $$
begin
  if tg_op = 'DELETE' then
    delete from motor.reglas_compiladas where regla_id = old.id;
    return old;
  end if;
  insert into motor.reglas_compiladas as c (regla_id, empresa_id, categoria_id, orden, patrones)
  values (new.id, new.empresa_id, new.categoria_id, new.orden, motor.regla_partes(new.texto))
  on conflict (regla_id) do update
     set empresa_id   = excluded.empresa_id,
         categoria_id = excluded.categoria_id,
         orden        = excluded.orden,
         patrones     = excluded.patrones,
         compilada    = now();
  return new;
end $$;

drop trigger if exists reglas_compilar on public.filtros_reglas;
create trigger reglas_compilar
  after insert or update or delete on public.filtros_reglas
  for each row execute function motor.reglas_compilar_tg();

-- Las que ya existen.
insert into motor.reglas_compiladas (regla_id, empresa_id, categoria_id, orden, patrones)
select id, empresa_id, categoria_id, orden, motor.regla_partes(texto)
  from public.filtros_reglas
on conflict (regla_id) do update
   set empresa_id = excluded.empresa_id, categoria_id = excluded.categoria_id,
       orden = excluded.orden, patrones = excluded.patrones, compilada = now();


-- ── Filtrar una empresa ──────────────────────────────────────────────────────
-- Las filas (producto) que calzan con alguna regla de la empresa, y con cuál.
-- Una consulta por regla, con los patrones escritos en la consulta para que
-- Postgres use el índice de fragmentos (pg_trgm) de busqueda.sql.
-- p_tabla: 'compra_agil' | 'licitaciones'. p_codigos: limitar a esos códigos
-- (null = todo).
create or replace function motor.filtrar_empresa(p_empresa uuid, p_tabla text, p_codigos text[] default null)
returns table (codigo text, n smallint, regla_id uuid)
language plpgsql
stable
security definer
set search_path = motor, pg_catalog, pg_temp
as $$
declare
  v_tabla text := case p_tabla when 'compra_agil'  then 'bq_compra_agil_prod'
                               when 'licitaciones' then 'bq_licitaciones_item' end;
  r       motor.reglas_compiladas;
  v_where text;
begin
  if v_tabla is null then
    raise exception 'tabla desconocida: %', p_tabla;
  end if;
  for r in select * from motor.reglas_compiladas c
            where c.empresa_id = p_empresa and cardinality(c.patrones) > 0
            order by c.categoria_id, c.orden, c.regla_id loop
    select string_agg(format('t.texto ~ %L', pat), ' and ') into v_where
      from unnest(r.patrones) pat;
    return query execute format(
      'select t.codigo, t.n, %L::uuid from motor.%I t where %s %s',
      r.regla_id, v_tabla, v_where,
      case when p_codigos is null then '' else 'and t.codigo = any($1)' end)
      using p_codigos;
  end loop;
end $$;

revoke all on function motor.filtrar_empresa(uuid, text, text[]) from public, anon, authenticated;

-- Para la prueba de equivalencia (Actions, clave de servicio): lo mismo, desde
-- el esquema público.
create or replace function public.bq_filtrar_prueba(p_empresa uuid, p_tabla text)
returns table (codigo text, n smallint, regla_id uuid)
language sql
stable
security definer
set search_path = motor, pg_catalog, pg_temp
as $$
  select * from motor.filtrar_empresa(p_empresa, p_tabla);
$$;
revoke all on function public.bq_filtrar_prueba(uuid, text) from public, anon, authenticated;
grant execute on function public.bq_filtrar_prueba(uuid, text) to service_role;


-- ── Diferencias de la prueba de equivalencia ─────────────────────────────────
-- Los registros de Actions son públicos: la prueba sólo imprime totales y deja
-- aquí el detalle (empresa, código, fila, regla), que es privado.
create table if not exists motor.bq_prueba_diferencias (
  id        bigint generated always as identity primary key,
  corrida   timestamptz not null,
  detalle   jsonb not null
);
alter table motor.bq_prueba_diferencias enable row level security;
revoke all on motor.bq_prueba_diferencias from anon, authenticated;

create or replace function public.bq_prueba_anotar(p_corrida timestamptz, p_detalles jsonb)
returns int
language sql
security definer
set search_path = motor, pg_catalog, pg_temp
as $$
  with fuera as (delete from motor.bq_prueba_diferencias where corrida < now() - interval '30 days'),
       dentro as (insert into motor.bq_prueba_diferencias (corrida, detalle)
                  select p_corrida, d from jsonb_array_elements(coalesce(p_detalles, '[]'::jsonb)) d
                  returning 1)
  select count(*)::int from dentro;
$$;
revoke all on function public.bq_prueba_anotar(timestamptz, jsonb) from public, anon, authenticated;
grant execute on function public.bq_prueba_anotar(timestamptz, jsonb) to service_role;

-- Las reglas de cada empresa, como las lee la app (para la prueba).
create or replace function public.bq_reglas_prueba()
returns table (empresa_id uuid, regla_id uuid, texto text)
language sql
stable
security definer
set search_path = public, pg_catalog, pg_temp
as $$
  select empresa_id, id, texto from public.filtros_reglas
   where empresa_id is not null and btrim(coalesce(texto, '')) <> ''
   order by empresa_id, categoria_id, orden, id;
$$;
revoke all on function public.bq_reglas_prueba() from public, anon, authenticated;
grant execute on function public.bq_reglas_prueba() to service_role;
