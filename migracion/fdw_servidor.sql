-- En la base compartida: el servidor remoto «motor» (postgres_fdw).
-- Variables: host, port, dbname, user, pass.
create extension if not exists postgres_fdw with schema extensions;
drop server if exists motor cascade;
create server motor foreign data wrapper postgres_fdw
  options (host :'host', port :'port', dbname :'dbname', keep_connections 'off', fetch_size '1000');
create user mapping for public server motor options (user :'user', password :'pass');
grant usage on foreign server motor to postgres, authenticated, service_role, anon;
