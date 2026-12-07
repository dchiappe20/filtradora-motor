-- foros_seguimiento.sql — Foros inversos «Por responder» (plan MP Reader web, tanda 1, 07-12-2026)
--
-- foro_inverso_actuales se borra y se vuelve a escribir en cada revisión (escritorio,
-- nocturno y foros-web), así que no sirve para recordar cuándo apareció una pregunta
-- ni si alguien de la empresa ya la respondió. Eso vive aquí, por pregunta:
--   clave            el idp del portal o, si no viene, un md5 del texto
--   primera_deteccion cuándo se vio por primera vez (la fija el disparador)
--   respondida_*     «Ya respondí», marcado por alguien de la empresa
-- La próxima revisión igual dice si el portal la ve respondida (pendiente = false).

create table if not exists public.foro_seguimiento (
  empresa_id        uuid not null,
  codigo            text not null,
  clave             text not null,
  primera_deteccion timestamptz not null default now(),
  respondida_por    uuid,
  respondida_en     timestamptz,
  primary key (empresa_id, codigo, clave)
);
alter table public.foro_seguimiento enable row level security;
revoke all on public.foro_seguimiento from anon, authenticated;

create or replace function public.foro_clave(p_idp text, p_pregunta text)
returns text language sql immutable as $$
  select coalesce(nullif(btrim(p_idp), ''), 'h' || md5(coalesce(p_pregunta, '')))
$$;

create or replace function public.foro_seguimiento_registrar()
returns trigger
language plpgsql
security definer
set search_path = public, pg_catalog, pg_temp
as $$
begin
  insert into public.foro_seguimiento (empresa_id, codigo, clave)
  values (new.empresa_id, new.codigo, public.foro_clave(new.idp, new.pregunta))
  on conflict do nothing;
  return new;
end $$;

drop trigger if exists foro_seguimiento_registrar on public.foro_inverso_actuales;
create trigger foro_seguimiento_registrar after insert on public.foro_inverso_actuales
  for each row execute function public.foro_seguimiento_registrar();

-- Lo que ya existe entra con su fecha de detección.
insert into public.foro_seguimiento (empresa_id, codigo, clave, primera_deteccion)
select a.empresa_id, a.codigo, public.foro_clave(a.idp, a.pregunta),
       coalesce((left(a.fecha_deteccion, 19)::timestamp at time zone 'America/Santiago'), now())
  from public.foro_inverso_actuales a
 where a.empresa_id is not null
on conflict do nothing;


-- ── Lectura (reemplaza la de foros_web.sql: suma clave, detección y respondida) ──
create or replace function core.mp_foros(p_empresa uuid default null)
returns jsonb
language plpgsql
stable
security definer
set search_path = core, public, motor, pg_catalog, pg_temp
as $$
declare
  v_empresa uuid := core.mp_empresa(p_empresa);
  v_nombres text[];
begin
  select f.nombres into v_nombres from public.foro_nombres f where f.empresa_id = v_empresa;
  if coalesce(cardinality(v_nombres), 0) = 0 then
    select array[e.nombre] into v_nombres from core.empresas e where e.id = v_empresa;
  end if;
  return jsonb_build_object(
    'puede_revisar', core.es_super_admin() or core.tengo_permiso('filt', 'datos.descargar'),
    'puede_quitar', core.es_super_admin() or core.tengo_permiso('filt', 'ofertadas.eliminar'),
    'nombres', to_jsonb(coalesce(v_nombres, '{}')),
    'nombres_elegidos', exists (select 1 from public.foro_nombres f where f.empresa_id = v_empresa
                                 and coalesce(cardinality(f.nombres), 0) > 0),
    'tope_lista', 300,
    'tope_dia', 2,
    'revisiones_hoy', (select count(*) from public.foro_revisiones r
                        where r.empresa_id = v_empresa and r.fecha = (now() at time zone 'utc')::date),
    'ultima_revision', (select max(o.ultima_revision) from public.foro_ofertadas o where o.empresa_id = v_empresa),
    'ofertadas', coalesce((select jsonb_agg(jsonb_build_object(
        'codigo', o.codigo,
        'nombre', coalesce(nullif(o.nombre, ''), (select b.nombre from motor.bq_licitaciones b where b.codigo = o.codigo)),
        'estado', o.estado, 'foro_abierto', o.foro_abierto, 'estado_foro', o.estado_foro,
        'menciones', coalesce(o.menciones, 0), 'pendientes', coalesce(o.pendientes, 0),
        'fecha_alta', o.fecha_alta, 'ultima_revision', o.ultima_revision
      ) order by coalesce(o.pendientes, 0) desc, coalesce(o.menciones, 0) desc, o.fecha_alta desc)
      from public.foro_ofertadas o where o.empresa_id = v_empresa), '[]'::jsonb),
    'menciones', coalesce((select jsonb_agg(jsonb_build_object(
        'codigo', a.codigo, 'clave', public.foro_clave(a.idp, a.pregunta),
        'nombre', coalesce(nullif(o.nombre, ''), (select b.nombre from motor.bq_licitaciones b where b.codigo = a.codigo)),
        'cliente', a.cliente, 'pregunta', a.pregunta, 'fecha_pregunta', a.fecha_pregunta,
        'pendiente', a.pendiente, 'url_ficha', a.url_ficha, 'fecha_deteccion', a.fecha_deteccion,
        'primera_deteccion', s.primera_deteccion, 'respondida_en', s.respondida_en,
        'respondida_por', (select coalesce(nullif(u.nombre_completo, ''), u.nombre, u.email) from core.usuarios u where u.id = s.respondida_por)
      ) order by a.pendiente desc, s.primera_deteccion desc nulls last)
      from public.foro_inverso_actuales a
      left join public.foro_seguimiento s
        on s.empresa_id = a.empresa_id and s.codigo = a.codigo and s.clave = public.foro_clave(a.idp, a.pregunta)
      left join public.foro_ofertadas o on o.empresa_id = a.empresa_id and o.codigo = a.codigo
     where a.empresa_id = v_empresa
       and coalesce(left(a.fecha_deteccion, 19), '9999') >= to_char(now() - interval '30 days', 'YYYY-MM-DD"T"HH24:MI:SS')), '[]'::jsonb));
end $$;
revoke all on function core.mp_foros(uuid) from public, anon;
grant execute on function core.mp_foros(uuid) to authenticated;


-- ── «Ya respondí» (y deshacerlo) ────────────────────────────────────────────
create or replace function core.mp_foros_respondida(p_codigo text, p_clave text, p_respondida boolean default true)
returns boolean
language plpgsql
security definer
set search_path = core, public, pg_catalog, pg_temp
as $$
declare
  v_empresa uuid := core.mp_empresa(null);
begin
  update public.foro_seguimiento
     set respondida_en = case when p_respondida then now() end,
         respondida_por = case when p_respondida then auth.uid() end
   where empresa_id = v_empresa and codigo = p_codigo and clave = p_clave;
  return found;
end $$;
revoke all on function core.mp_foros_respondida(text, text, boolean) from public, anon;
grant execute on function core.mp_foros_respondida(text, text, boolean) to authenticated;


-- ── Para el menú y el Inicio: cuántas quedan por responder y la más antigua ──
create or replace function core.mp_foros_por_responder()
returns jsonb
language sql
stable
security definer
set search_path = core, public, motor, pg_catalog, pg_temp
as $$
  with e as (select core.mp_empresa(null) as id),
  p as (
    select a.codigo, a.cliente, s.primera_deteccion
      from public.foro_inverso_actuales a join e on a.empresa_id = e.id
      left join public.foro_seguimiento s
        on s.empresa_id = a.empresa_id and s.codigo = a.codigo and s.clave = public.foro_clave(a.idp, a.pregunta)
     where a.pendiente and s.respondida_en is null
       and coalesce(left(a.fecha_deteccion, 19), '9999') >= to_char(now() - interval '30 days', 'YYYY-MM-DD"T"HH24:MI:SS')
  )
  select jsonb_build_object(
    'total', (select count(*) from p),
    'mas_antigua', (select jsonb_build_object('codigo', codigo, 'cliente', cliente, 'desde', primera_deteccion)
                      from p order by primera_deteccion nulls last limit 1))
$$;
revoke all on function core.mp_foros_por_responder() from public, anon;
grant execute on function core.mp_foros_por_responder() to authenticated;
