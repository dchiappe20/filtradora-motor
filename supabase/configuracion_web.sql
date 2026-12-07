-- configuracion_web.sql — «Plan y uso» de Configuración (plan web, tanda 6, 07-12-2026)
-- Lo que lleva usado la empresa (y la persona, en clientes) frente a sus topes.
-- Los topes de filtros y usuarios vienen en el acceso y en core.cupo_de_app.
create or replace function core.mp_uso()
returns jsonb
language plpgsql
stable
security definer
set search_path = core, public, pg_catalog, pg_temp
as $$
declare
  v_empresa uuid := core.mp_empresa(null);
begin
  return jsonb_build_object(
    'filtros',        (select count(*) from public.filtros_reglas where empresa_id = v_empresa),
    'clientes',       (select count(distinct core.mp_rut(item)) from core.marcas
                        where usuario_id = auth.uid() and tipo = 'cliente' and modulo = 'compradores'),
    'tope_clientes',  100,
    'ofertadas',      (select count(*) from public.foro_ofertadas where empresa_id = v_empresa),
    'tope_ofertadas', 300);
end $$;
revoke all on function core.mp_uso() from public, anon;
grant execute on function core.mp_uso() to authenticated;
