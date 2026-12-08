-- equipo_web.sql — Equipo de MP Reader web (plan web, tanda 5, 07-12-2026)
--
-- Para quien tiene «Gestionar el equipo» (usuarios.gestionar) en MP Reader:
--   · core.mp_equipo_sesiones(): por persona de su empresa, la última entrada
--     (auth.users.last_sign_in_at) y las sesiones abiertas de MP Reader
--     (core.sesiones_app, Themein sql/150-151; PC y web suman hasta 3).
--   · core.mp_cerrar_sesion(usuario, sesion): cierra una a distancia (la
--     revoca en Auth). No deja cerrar la propia sesión en uso.
-- core.cerrar_sesion_app (Themein) pide el rol heredado «admin»; estas usan el
-- permiso de MP Reader, igual que el resto del módulo.

create or replace function core.mp_equipo_sesiones()
returns jsonb
language plpgsql
stable
security definer
set search_path = core, auth, pg_catalog, pg_temp
as $$
declare
  v_empresa uuid := core.mp_empresa(null);
  v_sid     uuid;
begin
  if not (core.es_super_admin() or core.tengo_permiso('filt', 'usuarios.gestionar')) then
    raise exception 'No autorizado' using errcode = '42501';
  end if;
  begin
    v_sid := nullif(auth.jwt() ->> 'session_id', '')::uuid;
  exception when others then
    v_sid := null;
  end;
  return coalesce((
    select jsonb_agg(jsonb_build_object(
             'usuario_id', u.id,
             'ultima_entrada', au.last_sign_in_at,
             'sesiones', coalesce((
               select jsonb_agg(jsonb_build_object(
                        'sesion', s.auth_session_id, 'equipo', s.equipo, 'iniciada', s.iniciada,
                        'ultimo_latido', s.ultimo_latido, 'esta', s.auth_session_id = v_sid)
                      order by s.ultimo_latido desc)
                 from core.sesiones_app s
                 join core.apps a on a.id = s.app_id and a.codigo = 'filt'
                where s.usuario_id = u.id
                  and exists (select 1 from auth.sessions x where x.id = s.auth_session_id)), '[]'::jsonb)))
      from core.usuarios u
      left join auth.users au on au.id = u.id
     where u.empresa_id = v_empresa), '[]'::jsonb);
end $$;
revoke all on function core.mp_equipo_sesiones() from public, anon;
grant execute on function core.mp_equipo_sesiones() to authenticated;


create or replace function core.mp_cerrar_sesion(p_usuario uuid, p_sesion uuid)
returns integer
language plpgsql
security definer
set search_path = core, auth, pg_catalog, pg_temp
as $$
declare
  v_empresa uuid := core.mp_empresa(null);
  v_sid     uuid;
  v_n       int;
begin
  if not (core.es_super_admin() or core.tengo_permiso('filt', 'usuarios.gestionar')) then
    raise exception 'No autorizado' using errcode = '42501';
  end if;
  begin
    v_sid := nullif(auth.jwt() ->> 'session_id', '')::uuid;
  exception when others then
    v_sid := null;
  end;
  if p_sesion = v_sid then
    raise exception 'Ésta es la sesión que está usando. Para salir use «Cerrar sesión».' using errcode = 'P0001';
  end if;
  with fuera as (
    delete from core.sesiones_app s
     using core.apps a
     where a.id = s.app_id and a.codigo = 'filt'
       and s.usuario_id = p_usuario and s.auth_session_id = p_sesion
       and s.empresa_id = v_empresa
    returning s.auth_session_id
  ), revocadas as (
    delete from auth.sessions where id in (select auth_session_id from fuera)
  )
  select count(*) into v_n from fuera;
  return v_n;
end $$;
revoke all on function core.mp_cerrar_sesion(uuid, uuid) from public, anon;
grant execute on function core.mp_cerrar_sesion(uuid, uuid) to authenticated;
