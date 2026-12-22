-- Quién ve, cambia y borra pedidos. Correr en una base LOCAL con las
-- migraciones aplicadas:  psql -v ON_ERROR_STOP=1 -f supabase/tests/orders_rls.sql
-- Todo va en una transacción que se deshace.
begin;

insert into auth.users (id, email)
select ('00000000-0000-4000-8000-00000000000' || n)::uuid, 'u' || n || '@example.com' from generate_series(1, 7) n;
insert into public.profiles (id, email, role)
select ('00000000-0000-4000-8000-00000000000' || n)::uuid, 'u' || n || '@example.com',
       (array['owner','admin','editor','editor','editor','viewer','viewer'])[n]
from generate_series(1, 7) n
on conflict (id) do update set role = excluded.role;

delete from public.admin_permissions where profile_id::text like '00000000-0000-4000-8000-%';
insert into public.admin_permissions (profile_id, resource, level) values
  ('00000000-0000-4000-8000-000000000002', 'orders', 'edit'),
  ('00000000-0000-4000-8000-000000000003', 'orders', 'none'),
  ('00000000-0000-4000-8000-000000000004', 'orders', 'view'),
  ('00000000-0000-4000-8000-000000000005', 'orders', 'edit');

insert into public.purchase_intents (id, profile_id, email, full_name, total_amount, whatsapp_message)
values ('a0000000-0000-4000-8000-000000000001', '00000000-0000-4000-8000-000000000006', 'c@example.com', 'Cliente', 1, 'x');
insert into public.purchase_intent_items (intent_id, book_title, book_slug, unit_price, quantity)
values ('a0000000-0000-4000-8000-000000000001', 'Libro', 'libro', 1, 1);

create function pg_temp.probe(p_n int) returns text language plpgsql as $$
declare v int; i int; u int; d int := 0;
begin
  perform set_config('request.jwt.claim.sub', '00000000-0000-4000-8000-00000000000' || p_n, true);
  set local role authenticated;
  select count(*) into v from public.purchase_intents;
  select count(*) into i from public.purchase_intent_items;
  update public.purchase_intents set status = 'sent';
  get diagnostics u = row_count;
  begin
    delete from public.purchase_intents;
    get diagnostics d = row_count;
    raise exception 'deshacer' using errcode = 'P0099';
  exception when sqlstate 'P0099' then null;
  end;
  reset role;
  return format('ve %s/%s, cambia %s, borra %s', v, i, u, d);
end $$;

do $$
declare r record; got text;
begin
  for r in select * from (values
    (1, 'owner',              've 1/1, cambia 1, borra 1'),
    (2, 'admin con edición',  've 1/1, cambia 1, borra 1'),
    (3, 'editor sin permiso', 've 0/0, cambia 0, borra 0'),
    (4, 'editor con lectura', 've 1/1, cambia 0, borra 0'),
    (5, 'editor con edición', 've 1/1, cambia 1, borra 1'),
    (6, 'cliente, el suyo',   've 1/1, cambia 0, borra 0'),
    (7, 'otro cliente',       've 0/0, cambia 0, borra 0')) t(n, who, want)
  loop
    got := pg_temp.probe(r.n);
    raise notice '% → %', rpad(r.who, 20), got;
    if got <> r.want then raise exception 'FALLA %: esperaba «%», obtuvo «%»', r.who, r.want, got; end if;
  end loop;
end $$;

rollback;
