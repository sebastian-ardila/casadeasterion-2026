-- Lo mínimo de Supabase que las migraciones dan por hecho. Solo para pruebas.
create role anon nologin;
create role authenticated nologin;
create role service_role nologin bypassrls;
create role authenticator login noinherit;
grant anon, authenticated, service_role to authenticator;

create schema extensions; create schema auth; create schema storage;
create schema vault; create schema cron; create schema net;
grant usage on schema public, extensions, auth to anon, authenticated, service_role;
alter default privileges in schema public grant all on tables to anon, authenticated, service_role;
alter default privileges in schema public grant all on functions to anon, authenticated, service_role;
alter default privileges in schema public grant all on sequences to anon, authenticated, service_role;

create table auth.users (id uuid primary key, email text, raw_user_meta_data jsonb default '{}', last_sign_in_at timestamptz);
create function auth.uid() returns uuid language sql stable as
  $$ select nullif(current_setting('request.jwt.claim.sub', true), '')::uuid $$;
grant execute on function auth.uid() to public;

create table storage.buckets (id text primary key, name text, public boolean, file_size_limit bigint, allowed_mime_types text[]);
create table storage.objects (id uuid, bucket_id text, name text);
create view vault.decrypted_secrets as select ''::text as name, ''::text as decrypted_secret where false;
create table cron.job (jobid bigint generated always as identity, jobname text, schedule text, command text);
create function cron.schedule(text, text, text) returns bigint language sql as
  $$ insert into cron.job (jobname, schedule, command) values ($1, $2, $3) returning jobid $$;
create function cron.unschedule(bigint) returns boolean language sql as
  $$ delete from cron.job where jobid = $1 returning true $$;
create function net.http_post(url text, body jsonb default '{}', params jsonb default '{}', headers jsonb default '{}', timeout_milliseconds int default 5000)
  returns bigint language sql as $$ select 1::bigint $$;
alter database postgres set search_path = "$user", public, extensions;
create table cron.job_run_details (runid bigint, start_time timestamptz); -- la limpia 0049
