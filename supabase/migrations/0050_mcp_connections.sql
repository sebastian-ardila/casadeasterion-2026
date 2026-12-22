-- 0050_mcp_connections.sql
-- Servidor MCP de Casa de Asterión: conexiones con clave privada, permisos que
-- aprueba el dueño y registro de llamadas.
-- Diseño: docs/superpowers/specs/2026-12-22-mcp-casa-de-asterion-design.md
--
-- Todo vive en el schema `mcp`, que PostgREST no expone. Hacia fuera solo hay
-- funciones en `public`:
--   * las del dueño (authenticated + is_owner): listar, crear, actualizar,
--     rotar, revocar y ver llamadas;
--   * las del servidor (anon): mcp_open y mcp_call. Las puede invocar
--     cualquiera, a propósito: sin una clave válida (244 bits al azar) no
--     devuelven nada. Así la edge function no necesita la service key, y los
--     permisos se comprueban aquí aunque la edge function tenga un error.

create schema if not exists mcp;
revoke all on schema mcp from public, anon, authenticated;

-- # 1. Permisos ---------------------------------------------------------
create or replace function mcp.valid_scopes(p_scopes text[])
returns boolean language sql immutable set search_path = '' as $$
  select coalesce(
    array_length(p_scopes, 1) between 1 and 7
    and array_position(p_scopes, null) is null
    and p_scopes <@ array[
      'catalogo:leer','articulos:leer','borradores:leer','pedidos:leer',
      'pedidos:contacto','pedidos:estado','pedidos:alertas'
    ]::text[]
    -- Un permiso que amplía a otro no sirve sin él.
    and (not 'borradores:leer' = any(p_scopes)
         or p_scopes && array['catalogo:leer','articulos:leer']::text[])
    and (not p_scopes && array['pedidos:contacto','pedidos:estado','pedidos:alertas']::text[]
         or 'pedidos:leer' = any(p_scopes)),
    false);
$$;

-- # 2. Tablas -----------------------------------------------------------
create table if not exists mcp.connections (
  id                   uuid primary key default gen_random_uuid(),
  name                 text not null check (char_length(name) between 1 and 60),
  scopes               text[] not null check (mcp.valid_scopes(scopes)),
  -- SHA-256 en hex. La clave en claro no se guarda en ninguna parte.
  key_hash             text not null unique,
  key_hint             text not null,
  -- Clave anterior durante una rotación.
  prev_key_hash        text unique,
  prev_key_expires_at  timestamptz,
  created_by           uuid references public.profiles(id) on delete set null,
  created_at           timestamptz not null default now(),
  updated_at           timestamptz not null default now(),
  last_used_at         timestamptz,
  revoked_at           timestamptz
);
create index if not exists connections_created_by_idx on mcp.connections (created_by);
alter table mcp.connections enable row level security;

-- Sin argumentos ni datos personales. `detail` solo lo usan las escrituras:
-- referencia del pedido y cambio de estado.
create table if not exists mcp.calls (
  id             bigint generated always as identity primary key,
  connection_id  uuid not null references mcp.connections(id) on delete cascade,
  tool           text not null,
  outcome        text not null check (outcome in
                   ('ok','denied','invalid','not_found','rate_limited','error')),
  row_count      int not null default 0,
  detail         text,
  created_at     timestamptz not null default now()
);
create index if not exists calls_connection_created_idx
  on mcp.calls (connection_id, created_at desc);
create index if not exists calls_created_idx on mcp.calls (created_at);
alter table mcp.calls enable row level security;

revoke all on all tables in schema mcp from public, anon, authenticated;

select cron.schedule(
  'mcp_calls_gc',
  '23 6 * * *',
  -- El tope por conexión evita que un cliente en bucle llene los 500 MB de Free.
  $$ delete from mcp.calls where created_at < now() - interval '90 days'
        or id in (select id from (select id, row_number() over (partition by connection_id order by id desc) n
                                    from mcp.calls) t where n > 10000) $$
);

-- # 3. Qué permiso pide cada herramienta --------------------------------
-- Única fuente de verdad: el servidor lista lo que esta función concede.
create or replace function mcp.tools()
returns table (name text, scope text, kind text)
language sql immutable set search_path = '' as $$
  values
    ('leer_guia',             null,               'tool'),
    ('resumen_catalogo',      'catalogo:leer',    'tool'),
    ('buscar_libros',         'catalogo:leer',    'tool'),
    ('ver_libro',             'catalogo:leer',    'tool'),
    ('buscar_autores',        'catalogo:leer',    'tool'),
    ('buscar_articulos',      'articulos:leer',   'tool'),
    ('ver_articulo',          'articulos:leer',   'tool'),
    ('listar_pedidos',        'pedidos:leer',     'tool'),
    ('ver_pedido',            'pedidos:leer',     'tool'),
    ('resumen_pedidos',       'pedidos:leer',     'tool'),
    ('ver_contacto_pedido',   'pedidos:contacto', 'tool'),
    ('cambiar_estado_pedido', 'pedidos:estado',   'tool'),
    ('pedido.nuevo',          'pedidos:alertas',  'event');
$$;

-- # 4. Utilidades -------------------------------------------------------
-- MCP01 = argumento inválido, MCP04 = no existe. Sus mensajes sí llegan al
-- cliente; los de cualquier otro error, no.

create or replace function mcp.hash_key(p_key text)
returns text language sql immutable set search_path = '' as $$
  select encode(sha256(convert_to(p_key, 'UTF8')), 'hex');
$$;

create or replace function mcp.new_key()
returns text language sql volatile set search_path = '' as $$
  select 'cda_' || replace(gen_random_uuid()::text || gen_random_uuid()::text, '-', '');
$$;

create or replace function mcp.norm(p text)
returns text language sql stable set search_path = '' as $$
  select extensions.unaccent(lower(coalesce(p, '')));
$$;

-- ¿Están todas las palabras de la búsqueda en el texto?
create or replace function mcp.matches(p_haystack text, p_query text)
returns boolean language sql stable set search_path = '' as $$
  select p_query is null or not exists (
    select 1 from regexp_split_to_table(mcp.norm(p_query), '\s+') as w
    where w <> '' and strpos(mcp.norm(p_haystack), w) = 0
  );
$$;

create or replace function mcp.arg_text(p_args jsonb, p_name text)
returns text language plpgsql immutable set search_path = '' as $$
declare v jsonb := p_args -> p_name;
begin
  if v is null or jsonb_typeof(v) = 'null' then return null; end if;
  if jsonb_typeof(v) <> 'string' then
    raise exception 'El argumento «%» debe ser un texto.', p_name using errcode = 'MCP01';
  end if;
  return nullif(btrim(left(p_args ->> p_name, 200)), '');
end;
$$;

create or replace function mcp.arg_int(p_args jsonb, p_name text, p_default int, p_min int, p_max int)
returns int language plpgsql immutable set search_path = '' as $$
declare v jsonb := p_args -> p_name;
begin
  if v is null or jsonb_typeof(v) = 'null' then return p_default; end if;
  if jsonb_typeof(v) <> 'number' then
    raise exception 'El argumento «%» debe ser un número.', p_name using errcode = 'MCP01';
  end if;
  return least(greatest(trunc((v #>> '{}')::numeric), p_min), p_max)::int;
end;
$$;

-- publicado (por defecto) | borrador | todos → qué valores de status mostrar.
create or replace function mcp.arg_content_status(p_args jsonb, p_drafts boolean)
returns text[] language plpgsql immutable set search_path = '' as $$
declare v text := coalesce(mcp.arg_text(p_args, 'estado'), 'publicado');
begin
  if v not in ('publicado','borrador','todos') then
    raise exception 'Estado no válido: usa publicado, borrador o todos.' using errcode = 'MCP01';
  end if;
  if v <> 'publicado' and not p_drafts then
    raise exception 'Esta conexión no tiene permiso para ver borradores.' using errcode = 'MCP01';
  end if;
  return case v when 'publicado' then array['published']
                when 'borrador'  then array['draft']
                else array['published','draft'] end;
end;
$$;

create or replace function mcp.content_status_label(p text)
returns text language sql immutable set search_path = '' as $$
  select case p when 'published' then 'publicado' else 'borrador' end;
$$;

create or replace function mcp.order_status_label(p text)
returns text language sql immutable set search_path = '' as $$
  select case p when 'pending' then 'pendiente' when 'sent' then 'enviado'
                when 'cancelled' then 'cancelado' when 'completed' then 'completado' else p end;
$$;

create or replace function mcp.arg_order_status(p_args jsonb)
returns text language plpgsql immutable set search_path = '' as $$
declare v text := mcp.arg_text(p_args, 'estado'); r text;
begin
  if v is null then return null; end if;
  r := case v when 'pendiente' then 'pending' when 'enviado' then 'sent'
              when 'cancelado' then 'cancelled' when 'completado' then 'completed' end;
  if r is null then
    raise exception 'Estado no válido: usa pendiente, enviado, cancelado o completado.' using errcode = 'MCP01';
  end if;
  return r;
end;
$$;

-- «Ana María Pérez» → «Ana M.». submit-order guarda el email como nombre
-- cuando el cliente no lo escribe, así que todo lo que lleve @ o cifras se
-- cambia por «Cliente».
create or replace function mcp.masked_name(p text)
returns text language sql immutable set search_path = '' as $$
  select case
    when btrim(coalesce(p, '')) = '' or p ~ '[@0-9]' then 'Cliente'
    else left(split_part(regexp_replace(btrim(p), '\s+', ' ', 'g'), ' ', 1), 40)
      || coalesce(' ' || upper(nullif(left(split_part(regexp_replace(btrim(p), '\s+', ' ', 'g'), ' ', 2), 1), '')) || '.', '')
  end;
$$;

create or replace function mcp.local_time(p timestamptz)
returns text language sql stable set search_path = '' as $$
  select to_char(p at time zone 'America/Bogota', 'YYYY-MM-DD HH24:MI');
$$;

create or replace function mcp.page(p_total bigint, p_from int, p_rows jsonb)
returns jsonb language sql immutable set search_path = '' as $$
  select jsonb_build_object(
    'total', p_total,
    'desde', p_from,
    'siguiente', case when p_from + jsonb_array_length(p_rows) < p_total and jsonb_array_length(p_rows) > 0
                      then p_from + jsonb_array_length(p_rows) end,
    'resultados', p_rows);
$$;

-- # 5. Catálogo ---------------------------------------------------------
create or replace function mcp.book_people(p_book uuid, p_role text)
returns jsonb language sql stable set search_path = '' as $$
  select jsonb_agg(a.name order by j.sort_order, a.name)
  from (
    select author_id, sort_order from public.book_authors       where p_role = 'autor'       and book_id = p_book
    union all
    select author_id, sort_order from public.book_translators   where p_role = 'traductor'   and book_id = p_book
    union all
    select author_id, sort_order from public.book_prologuists   where p_role = 'prologuista' and book_id = p_book
    union all
    select author_id, sort_order from public.book_collaborators where p_role = 'colaborador' and book_id = p_book
  ) j join public.authors a on a.id = j.author_id;
$$;

create or replace function mcp.t_buscar_libros(p_args jsonb, p_drafts boolean)
returns jsonb language plpgsql stable set search_path = '' as $$
declare
  v_status text[] := mcp.arg_content_status(p_args, p_drafts);
  v_q      text := mcp.arg_text(p_args, 'consulta');
  v_author text := mcp.arg_text(p_args, 'autor');
  v_cat    text := mcp.arg_text(p_args, 'categoria');
  v_col    text := mcp.arg_text(p_args, 'coleccion');
  v_from   int  := mcp.arg_int(p_args, 'desde', 0, 0, 100000);
  v_limit  int  := mcp.arg_int(p_args, 'limite', 10, 1, 10);
  v_total  bigint;
  v_rows   jsonb;
begin
  with hits as materialized (
    select b.id, b.slug, b.title, b.subtitle, b.isbn, b.price_amount, b.price_currency,
           b.status, b.published_at, c.name as category, col.name as collection, p.people
    from public.books b
    left join public.categories c on c.id = b.category_id
    left join public.collections col on col.id = b.collection_id and (p_drafts or col.status = 'published')
    cross join lateral (select mcp.book_people(b.id, 'autor') as people) p
    where b.status = any(v_status)
      and mcp.matches(concat_ws(' ', b.title, b.subtitle, b.isbn, p.people::text), v_q)
      and mcp.matches(p.people::text, v_author)
      and (v_cat is null or mcp.matches(concat_ws(' ', c.name, c.slug), v_cat))
      and (v_col is null or mcp.matches(concat_ws(' ', col.name, col.slug), v_col))
  ), page as (
    select * from hits order by published_at desc nulls last, title, id offset v_from limit v_limit
  )
  select (select count(*) from hits),
         coalesce((select jsonb_agg(jsonb_strip_nulls(jsonb_build_object(
           'slug', slug, 'titulo', left(title, 200), 'subtitulo', left(subtitle, 200), 'autores', people,
           'precio', price_amount, 'moneda', case when price_amount is not null then price_currency end,
           'isbn', isbn, 'categoria', category, 'coleccion', collection,
           'estado', mcp.content_status_label(status),
           'url', case when status = 'published' then 'https://casadeasterionediciones.com/catalogo/' || slug end
         )) order by published_at desc nulls last, title, id) from page), '[]'::jsonb)
    into v_total, v_rows;
  return mcp.page(v_total, v_from, v_rows);
end;
$$;

create or replace function mcp.t_ver_libro(p_args jsonb, p_drafts boolean)
returns jsonb language plpgsql stable set search_path = '' as $$
declare
  v_ref text := mcp.arg_text(p_args, 'libro');
  v     jsonb;
begin
  if v_ref is null then
    raise exception 'Indica el libro por su slug o su ISBN.' using errcode = 'MCP01';
  end if;
  select jsonb_strip_nulls(jsonb_build_object(
    'slug', b.slug, 'titulo', b.title, 'subtitulo', b.subtitle,
    'autores', mcp.book_people(b.id, 'autor'),
    'traductores', mcp.book_people(b.id, 'traductor'),
    'prologuistas', mcp.book_people(b.id, 'prologuista'),
    'colaboradores', mcp.book_people(b.id, 'colaborador'),
    'precio', b.price_amount,
    'moneda', case when b.price_amount is not null then b.price_currency end,
    'isbn', b.isbn, 'paginas', b.pages, 'formato', b.format,
    'fecha_publicacion', b.publication_date,
    'categoria', c.name, 'coleccion', col.name,
    'estado', mcp.content_status_label(b.status),
    'descripcion', left(b.description_md, 3000),
    'descripcion_recortada', case when char_length(b.description_md) > 3000 then true end,
    'url', case when b.status = 'published' then 'https://casadeasterionediciones.com/catalogo/' || b.slug end
  )) into v
  from public.books b
  left join public.categories c on c.id = b.category_id
  left join public.collections col on col.id = b.collection_id and (p_drafts or col.status = 'published')
  where (b.slug = v_ref or replace(b.isbn, '-', '') = replace(v_ref, '-', ''))
    and (p_drafts or b.status = 'published')
  order by (b.slug = v_ref) desc
  limit 1;
  if v is null then
    raise exception 'No hay un libro con esa referencia. Búscalo con buscar_libros.' using errcode = 'MCP04';
  end if;
  return v;
end;
$$;

create or replace function mcp.t_buscar_autores(p_args jsonb, p_drafts boolean)
returns jsonb language plpgsql stable set search_path = '' as $$
declare
  v_q     text := mcp.arg_text(p_args, 'consulta');
  v_from  int  := mcp.arg_int(p_args, 'desde', 0, 0, 100000);
  v_limit int  := mcp.arg_int(p_args, 'limite', 10, 1, 10);
  v_total bigint;
  v_rows  jsonb;
begin
  select count(*) into v_total from public.authors a where mcp.matches(a.name, v_q);
  select coalesce(jsonb_agg(jsonb_strip_nulls(jsonb_build_object(
      'nombre', a.name, 'slug', a.slug,
      'roles', (select jsonb_agg(case r when 'author' then 'autor' when 'translator' then 'traductor'
                                        when 'prologuist' then 'prologuista' else 'colaborador' end)
                from unnest(a.role_tags) r),
      'resena', left(a.bio_md, 300),
      'libros', (select jsonb_agg(left(t.title, 120)) from (
                   select distinct b.title from public.books b
                   where (p_drafts or b.status = 'published')
                     and (exists (select 1 from public.book_authors x where x.book_id = b.id and x.author_id = a.id)
                       or exists (select 1 from public.book_translators x where x.book_id = b.id and x.author_id = a.id)
                       or exists (select 1 from public.book_prologuists x where x.book_id = b.id and x.author_id = a.id)
                       or exists (select 1 from public.book_collaborators x where x.book_id = b.id and x.author_id = a.id))
                   order by b.title limit 5) t)
    )) order by a.name, a.id), '[]'::jsonb) into v_rows
  from (select * from public.authors x where mcp.matches(x.name, v_q)
        order by x.name, x.id offset v_from limit v_limit) a;
  return mcp.page(v_total, v_from, v_rows);
end;
$$;

create or replace function mcp.t_resumen_catalogo(p_drafts boolean)
returns jsonb language sql stable set search_path = '' as $$
  select jsonb_strip_nulls(jsonb_build_object(
    'libros_publicados', (select count(*) from public.books where status = 'published'),
    'libros_publicados_sin_precio', (select count(*) from public.books where status = 'published' and price_amount is null),
    'libros_en_borrador', case when p_drafts then (select count(*) from public.books where status = 'draft') end,
    'personas', (select count(*) from public.authors),
    'categorias', coalesce((select jsonb_agg(jsonb_build_object('nombre', c.name,
        'libros', (select count(*) from public.books b where b.category_id = c.id and b.status = 'published'))
        order by c.sort_order, c.name) from public.categories c), '[]'::jsonb),
    'colecciones', coalesce((select jsonb_agg(jsonb_build_object('nombre', c.name,
        'libros', (select count(*) from public.books b where b.collection_id = c.id and b.status = 'published'))
        order by c.sort_order, c.name) from public.collections c where p_drafts or c.status = 'published'), '[]'::jsonb)));
$$;

-- # 6. Artículos --------------------------------------------------------
create or replace function mcp.post_authors(p_post uuid)
returns jsonb language sql stable set search_path = '' as $$
  select jsonb_agg(a.name order by j.sort_order, a.name)
  from public.post_authors j join public.authors a on a.id = j.author_id where j.post_id = p_post;
$$;

create or replace function mcp.t_buscar_articulos(p_args jsonb, p_drafts boolean)
returns jsonb language plpgsql stable set search_path = '' as $$
declare
  v_status text[] := mcp.arg_content_status(p_args, p_drafts);
  v_q      text := mcp.arg_text(p_args, 'consulta');
  v_cat    text := mcp.arg_text(p_args, 'categoria');
  v_from   int  := mcp.arg_int(p_args, 'desde', 0, 0, 100000);
  v_limit  int  := mcp.arg_int(p_args, 'limite', 10, 1, 10);
  v_total  bigint;
  v_rows   jsonb;
begin
  with hits as materialized (
    select p.id, p.slug, p.title, p.excerpt, p.status, p.published_at, c.name as category, a.people,
           b.title as book
    from public.posts p
    left join public.categories c on c.id = p.category_id
    left join public.books b on b.id = p.book_id and (p_drafts or b.status = 'published')
    cross join lateral (select mcp.post_authors(p.id) as people) a
    where p.status = any(v_status)
      and mcp.matches(concat_ws(' ', p.title, p.subtitle, p.excerpt, a.people::text, array_to_string(p.tags, ' ')), v_q)
      and (v_cat is null or mcp.matches(concat_ws(' ', c.name, c.slug), v_cat))
  ), page as (
    select * from hits order by published_at desc nulls last, title, id offset v_from limit v_limit
  )
  select (select count(*) from hits),
         coalesce((select jsonb_agg(jsonb_strip_nulls(jsonb_build_object(
           'slug', slug, 'titulo', left(title, 200), 'autores', people, 'extracto', left(excerpt, 250),
           'categoria', category, 'libro', left(book, 200), 'fecha', mcp.local_time(published_at),
           'estado', mcp.content_status_label(status),
           'url', case when status = 'published' then 'https://casadeasterionediciones.com/articulos/' || slug end
         )) order by published_at desc nulls last, title, id) from page), '[]'::jsonb)
    into v_total, v_rows;
  return mcp.page(v_total, v_from, v_rows);
end;
$$;

create or replace function mcp.t_ver_articulo(p_args jsonb, p_drafts boolean)
returns jsonb language plpgsql stable set search_path = '' as $$
declare
  v_slug text := mcp.arg_text(p_args, 'articulo');
  v_part int  := mcp.arg_int(p_args, 'parte', 1, 1, 10000);
  v      jsonb;
begin
  if v_slug is null then
    raise exception 'Indica el artículo por su slug.' using errcode = 'MCP01';
  end if;
  select jsonb_strip_nulls(jsonb_build_object(
    'slug', p.slug, 'titulo', p.title, 'subtitulo', p.subtitle, 'autores', mcp.post_authors(p.id),
    'categoria', c.name, 'libro', b.title, 'fecha', mcp.local_time(p.published_at),
    'estado', mcp.content_status_label(p.status),
    'url', case when p.status = 'published' then 'https://casadeasterionediciones.com/articulos/' || p.slug end,
    'parte', v_part,
    'partes', greatest(ceil(char_length(p.content_md) / 5000.0), 1),
    'contenido', substr(p.content_md, (v_part - 1) * 5000 + 1, 5000)
  )) into v
  from public.posts p
  left join public.categories c on c.id = p.category_id
  left join public.books b on b.id = p.book_id and (p_drafts or b.status = 'published')
  where p.slug = v_slug and (p_drafts or p.status = 'published');
  if v is null then
    raise exception 'No hay un artículo con ese slug. Búscalo con buscar_articulos.' using errcode = 'MCP04';
  end if;
  return v;
end;
$$;

-- # 7. Pedidos ----------------------------------------------------------
create or replace function mcp.order_id(p_args jsonb)
returns uuid language plpgsql stable set search_path = '' as $$
declare
  v_ref text := lower(mcp.arg_text(p_args, 'pedido'));
  v_ids uuid[];
begin
  if v_ref is null or v_ref !~ '^[0-9a-f][0-9a-f-]{7,35}$' then
    raise exception 'Indica el pedido por su referencia, por ejemplo a1b2c3d4.' using errcode = 'MCP01';
  end if;
  select array_agg(id) into v_ids from (
    select id from public.purchase_intents where starts_with(id::text, v_ref) limit 2) t;
  if v_ids is null then
    raise exception 'No hay un pedido con esa referencia.' using errcode = 'MCP04';
  end if;
  if array_length(v_ids, 1) > 1 then
    raise exception 'Hay más de un pedido con esa referencia: usa más caracteres.' using errcode = 'MCP01';
  end if;
  return v_ids[1];
end;
$$;

-- Lo que un pedido muestra sin permiso de contacto. No añadir aquí email,
-- teléfono, notas, nombre completo ni whatsapp_message.
create or replace function mcp.order_summary(o public.purchase_intents)
returns jsonb language sql stable set search_path = '' as $$
  select jsonb_build_object(
    'pedido', left(o.id::text, 8),
    'fecha', mcp.local_time(o.created_at),
    'estado', mcp.order_status_label(o.status),
    'cliente', mcp.masked_name(o.full_name),
    'ejemplares', (select coalesce(sum(i.quantity), 0) from public.purchase_intent_items i where i.intent_id = o.id),
    'total', o.total_amount,
    'moneda', o.currency,
    'url_cms', 'https://cms.casadeasterionediciones.com/orders/' || o.id);
$$;

create or replace function mcp.t_listar_pedidos(p_args jsonb)
returns jsonb language plpgsql stable set search_path = '' as $$
declare
  v_status text := mcp.arg_order_status(p_args);
  v_since  text := mcp.arg_text(p_args, 'desde_fecha');
  v_ts     timestamptz;
  v_from   int  := mcp.arg_int(p_args, 'desde', 0, 0, 100000);
  v_limit  int  := mcp.arg_int(p_args, 'limite', 10, 1, 20);
  v_total  bigint;
  v_rows   jsonb;
begin
  if v_since is not null then
    begin
      if v_since !~ '^\d{4}-\d{2}-\d{2}$' then raise datetime_field_overflow; end if;
      v_ts := v_since::date::timestamp at time zone 'America/Bogota';
    exception when datetime_field_overflow or invalid_datetime_format then
      raise exception 'La fecha debe tener el formato AAAA-MM-DD.' using errcode = 'MCP01';
    end;
  end if;
  select count(*) into v_total from public.purchase_intents o
   where (v_status is null or o.status = v_status) and (v_ts is null or o.created_at >= v_ts);
  select coalesce(jsonb_agg(mcp.order_summary(o) order by o.created_at desc, o.id), '[]'::jsonb) into v_rows
  from (select * from public.purchase_intents x
         where (v_status is null or x.status = v_status) and (v_ts is null or x.created_at >= v_ts)
         order by x.created_at desc, x.id offset v_from limit v_limit) o;
  return mcp.page(v_total, v_from, v_rows);
end;
$$;

-- Un pedido admite 50 libros; van de 20 en 20 para caber en la respuesta.
create or replace function mcp.t_ver_pedido(p_args jsonb)
returns jsonb language sql stable set search_path = '' as $$
  select mcp.order_summary(o) || jsonb_build_object(
    'libros_total', c.n, 'desde', d.v,
    'siguiente', case when c.n > d.v + 20 then d.v + 20 end,
    'actualizado', mcp.local_time(o.updated_at),
    'tiene_notas', coalesce(btrim(o.notes), '') <> '',
    'libros', coalesce((select jsonb_agg(jsonb_build_object(
        'titulo', left(i.book_title, 200), 'slug', i.book_slug, 'cantidad', i.quantity,
        'precio_unitario', i.unit_price) order by i.position, i.id)
      from (select * from public.purchase_intent_items where intent_id = o.id
             order by position, id offset d.v limit 20) i), '[]'::jsonb))
  from public.purchase_intents o
  cross join (select mcp.arg_int(p_args, 'desde', 0, 0, 1000) v) d
  cross join lateral (select count(*)::int n from public.purchase_intent_items where intent_id = o.id) c
  where o.id = mcp.order_id(p_args);
$$;

create or replace function mcp.t_resumen_pedidos(p_args jsonb)
returns jsonb language plpgsql stable set search_path = '' as $$
declare
  v_days int := mcp.arg_int(p_args, 'dias', 30, 1, 365);
  v_from timestamptz := now() - make_interval(days => v_days);
begin
  return jsonb_build_object(
    'dias', v_days,
    'por_estado', coalesce((select jsonb_agg(jsonb_build_object(
        'estado', mcp.order_status_label(t.status), 'pedidos', t.n, 'total', t.total, 'moneda', t.currency)
        order by t.n desc, t.status)
      from (select status, currency, count(*) n, sum(total_amount) total
              from public.purchase_intents where created_at >= v_from group by status, currency) t), '[]'::jsonb),
    'libros_mas_pedidos', coalesce((select jsonb_agg(jsonb_build_object('titulo', left(t.book_title, 200), 'ejemplares', t.n)
        order by t.n desc, t.book_title)
      from (select i.book_title, sum(i.quantity) n
              from public.purchase_intent_items i join public.purchase_intents o on o.id = i.intent_id
             where o.created_at >= v_from and o.status <> 'cancelled'
             group by i.book_title order by 2 desc, 1 limit 10) t), '[]'::jsonb));
end;
$$;

create or replace function mcp.t_ver_contacto_pedido(p_args jsonb)
returns jsonb language sql stable set search_path = '' as $$
  select jsonb_strip_nulls(jsonb_build_object(
    'pedido', left(o.id::text, 8), 'nombre', o.full_name, 'email', o.email,
    'telefono', o.phone, 'notas', nullif(btrim(o.notes), '')))
  from public.purchase_intents o where o.id = mcp.order_id(p_args);
$$;

-- La única escritura: cambia el estado y nada más.
create or replace function mcp.t_cambiar_estado_pedido(p_args jsonb, p_connection text)
returns jsonb language plpgsql volatile set search_path = '' as $$
declare
  v_id  uuid := mcp.order_id(p_args);
  v_new text := mcp.arg_order_status(p_args);
  v_old text;
begin
  if v_new is null then
    raise exception 'Indica el estado nuevo: pendiente, enviado, cancelado o completado.' using errcode = 'MCP01';
  end if;
  select status into v_old from public.purchase_intents where id = v_id for update;
  if v_old is distinct from v_new then
    -- Sin usuario, set_updated_by() dejaría a la última persona como autora.
    update public.purchase_intents set status = v_new, updated_by = null where id = v_id;
    -- El trigger de auditoría ignora los cambios sin usuario; este se anota aquí.
    insert into public.audit_log (actor_id, action, resource, table_name, record_id, record_label, details)
    values (null, 'update', 'orders', 'purchase_intents', v_id::text, 'Pedido ' || left(v_id::text, 8),
            jsonb_build_object('kind', 'mcp', 'connection', p_connection, 'old_status', v_old, 'new_status', v_new));
  end if;
  return jsonb_build_object(
    'pedido', left(v_id::text, 8),
    'estado_anterior', mcp.order_status_label(v_old),
    'estado', mcp.order_status_label(v_new),
    'cambio', v_old is distinct from v_new);
end;
$$;

-- # 8. Evento pedido.nuevo ----------------------------------------------
-- El cursor es «fecha|id» del último pedido entregado. Sin cursor, se empieza
-- desde ahora. Solo se anuncian pedidos con más de 10 segundos y con libros:
-- submit-order inserta primero la cabecera y la borra si los libros fallan, y
-- sin la espera un pedido lento quedaría detrás del cursor y se perdería. Por lo
-- mismo, un pedido aún sin libros detiene a los posteriores hasta 5 minutos.
create or replace function mcp.t_evento_pedido_nuevo(p_args jsonb)
returns jsonb language plpgsql stable set search_path = '' as $$
declare
  v_cursor text := mcp.arg_text(p_args, 'cursor');
  v_max    int  := mcp.arg_int(p_args, 'max', 20, 1, 50);
  v_until  timestamptz := now() - interval '10 seconds';
  v_ts     timestamptz;
  v_id     uuid;
  v_events jsonb;
  v_n      int;
  v_next   text;
begin
  select least(v_until, min(o.created_at) - interval '1 microsecond') into v_until
    from public.purchase_intents o
   where o.created_at > now() - interval '5 minutes'
     and not exists (select 1 from public.purchase_intent_items i where i.intent_id = o.id);
  if v_cursor is null then
    return jsonb_build_object('eventos', '[]'::jsonb, 'hay_mas', false,
      'cursor', to_char(v_until at time zone 'UTC', 'YYYY-MM-DD"T"HH24:MI:SS.US"Z"')
                || '|00000000-0000-0000-0000-000000000000');
  end if;
  begin
    v_ts := split_part(v_cursor, '|', 1)::timestamptz;
    v_id := split_part(v_cursor, '|', 2)::uuid;
  exception when others then
    raise exception 'El cursor no es válido.' using errcode = 'MCP01';
  end;

  with hits as (
    select o.* from public.purchase_intents o
     where (o.created_at, o.id) > (v_ts, v_id) and o.created_at <= v_until
       and exists (select 1 from public.purchase_intent_items i where i.intent_id = o.id)
     order by o.created_at, o.id limit v_max + 1
  ), page as (select * from hits order by created_at, id limit v_max)
  select (select count(*) from hits),
         coalesce((select jsonb_agg(jsonb_build_object(
           'id', p.id, 'fecha', to_char(p.created_at at time zone 'UTC', 'YYYY-MM-DD"T"HH24:MI:SS.MS"Z"'),
           'datos', mcp.order_summary(p.*::public.purchase_intents)) order by p.created_at, p.id) from page p), '[]'::jsonb),
         (select to_char(p.created_at at time zone 'UTC', 'YYYY-MM-DD"T"HH24:MI:SS.US"Z"') || '|' || p.id
            from page p order by p.created_at desc, p.id desc limit 1)
    into v_n, v_events, v_next;
  return jsonb_build_object('eventos', v_events, 'hay_mas', v_n > v_max, 'cursor', coalesce(v_next, v_cursor));
end;
$$;

-- # 9. Entrada del servidor ---------------------------------------------
create or replace function mcp.resolve(p_key text)
returns mcp.connections language sql stable set search_path = '' as $$
  select c from mcp.connections c
  where c.revoked_at is null
    and p_key is not null and char_length(p_key) <= 200
    and (c.key_hash = mcp.hash_key(p_key)
      or (c.prev_key_hash = mcp.hash_key(p_key) and c.prev_key_expires_at > now()))
  limit 1;
$$;

-- Qué puede hacer una clave. Devuelve solo lo concedido.
create or replace function public.mcp_open(p_key text)
returns jsonb language plpgsql volatile security definer set search_path = '' as $$
declare c mcp.connections;
begin
  c := mcp.resolve(p_key);
  if c.id is null then return jsonb_build_object('ok', false, 'error', 'unauthorized'); end if;
  if not public.check_rate_limit('mcp-open:' || c.id, 300, 60) then
    return jsonb_build_object('ok', false, 'error', 'rate_limited');
  end if;
  update mcp.connections set last_used_at = now()
   where id = c.id and (last_used_at is null or last_used_at < now() - interval '1 minute');
  return jsonb_build_object('ok', true, 'id', c.id, 'name', c.name, 'scopes', to_jsonb(c.scopes),
    'tools', (select jsonb_agg(t.name) from mcp.tools() t
               where t.kind = 'tool' and (t.scope is null or t.scope = any(c.scopes))),
    'events', (select coalesce(jsonb_agg(t.name), '[]'::jsonb) from mcp.tools() t
               where t.kind = 'event' and t.scope = any(c.scopes)));
end;
$$;

-- Ejecuta una herramienta. Vuelve a comprobar clave, límite y permiso.
create or replace function public.mcp_call(p_key text, p_tool text, p_args jsonb default '{}'::jsonb)
returns jsonb language plpgsql volatile security definer set search_path = '' as $$
declare
  c         mcp.connections;
  t         record;
  v_args    jsonb := case when jsonb_typeof(p_args) = 'object' then p_args else '{}'::jsonb end;
  v_drafts  boolean;
  v_data    jsonb;
  v_outcome text := 'ok';
  v_message text;
  v_detail  text;
begin
  c := mcp.resolve(p_key);
  if c.id is null then return jsonb_build_object('ok', false, 'error', 'unauthorized'); end if;

  select * into t from mcp.tools() x where x.name = p_tool;

  if not public.check_rate_limit('mcp-call:' || c.id, 60, 60) then
    -- Una sola fila por minuto: si no, el propio límite llenaría la tabla.
    insert into mcp.calls (connection_id, tool, outcome)
    select c.id, coalesce(t.name, '(desconocida)'), 'rate_limited'
    where not exists (select 1 from mcp.calls k where k.connection_id = c.id
      and k.outcome = 'rate_limited' and k.created_at > now() - interval '1 minute');
    return jsonb_build_object('ok', false, 'error', 'rate_limited');
  end if;

  update mcp.connections set last_used_at = now()
   where id = c.id and (last_used_at is null or last_used_at < now() - interval '1 minute');

  if t.name is null or not (t.scope is null or t.scope = any(c.scopes)) then
    -- El nombre desconocido no se guarda: lo escribe el cliente.
    insert into mcp.calls (connection_id, tool, outcome)
    values (c.id, coalesce(t.name, '(desconocida)'), 'denied');
    return jsonb_build_object('ok', false, 'error', 'not_allowed');
  end if;

  v_drafts := 'borradores:leer' = any(c.scopes);
  begin
    v_data := case t.name
      when 'leer_guia'             then '{}'::jsonb
      when 'resumen_catalogo'      then mcp.t_resumen_catalogo(v_drafts)
      when 'buscar_libros'         then mcp.t_buscar_libros(v_args, v_drafts)
      when 'ver_libro'             then mcp.t_ver_libro(v_args, v_drafts)
      when 'buscar_autores'        then mcp.t_buscar_autores(v_args, v_drafts)
      when 'buscar_articulos'      then mcp.t_buscar_articulos(v_args, v_drafts)
      when 'ver_articulo'          then mcp.t_ver_articulo(v_args, v_drafts)
      when 'listar_pedidos'        then mcp.t_listar_pedidos(v_args)
      when 'ver_pedido'            then mcp.t_ver_pedido(v_args)
      when 'resumen_pedidos'       then mcp.t_resumen_pedidos(v_args)
      when 'ver_contacto_pedido'   then mcp.t_ver_contacto_pedido(v_args)
      when 'cambiar_estado_pedido' then mcp.t_cambiar_estado_pedido(v_args, c.name)
      when 'pedido.nuevo'          then mcp.t_evento_pedido_nuevo(v_args)
    end;
  exception
    when sqlstate 'MCP01' then v_outcome := 'invalid';   v_message := sqlerrm;
    when sqlstate 'MCP04' then v_outcome := 'not_found'; v_message := sqlerrm;
    when others then
      v_outcome := 'error';
      -- Sin sqlerrm: podría citar valores de una fila.
      raise warning 'mcp_call %: sqlstate=%', t.name, sqlstate;
  end;

  if t.name = 'cambiar_estado_pedido' and v_outcome = 'ok' then
    v_detail := (v_data ->> 'pedido') || ': ' || (v_data ->> 'estado_anterior') || ' → ' || (v_data ->> 'estado');
  end if;

  -- Una consulta de alertas sin novedades no se anota: con una por minuto
  -- serían 43.000 filas al mes. El último uso sí queda en la conexión.
  if not (t.kind = 'event' and v_outcome = 'ok' and jsonb_array_length(v_data -> 'eventos') = 0) then
    insert into mcp.calls (connection_id, tool, outcome, row_count, detail)
    values (c.id, t.name, v_outcome, case
      when v_outcome <> 'ok' then 0
      when v_data ? 'resultados' then jsonb_array_length(v_data -> 'resultados')
      when t.kind = 'event' then jsonb_array_length(v_data -> 'eventos')
      else 1 end, v_detail);
  end if;

  if v_outcome <> 'ok' then
    return jsonb_strip_nulls(jsonb_build_object('ok', false, 'error', v_outcome, 'message', v_message));
  end if;
  return jsonb_build_object('ok', true, 'data', v_data);
end;
$$;

-- # 10. Gestión: solo el dueño ------------------------------------------
create or replace function mcp.assert_owner()
returns void language plpgsql stable set search_path = '' as $$
begin
  if auth.uid() is null or not public.is_owner(auth.uid()) then
    raise exception 'owner_only' using errcode = '42501';
  end if;
end;
$$;

create or replace function mcp.audit(p_action text, p_id uuid, p_name text, p_details jsonb)
returns void language sql volatile set search_path = '' as $$
  insert into public.audit_log (actor_id, action, resource, table_name, record_id, record_label, details)
  values (auth.uid(), p_action, 'connections', 'mcp.connections', p_id::text, p_name,
          jsonb_build_object('kind', 'mcp_connection') || p_details);
$$;

create or replace function public.mcp_list_connections()
returns table (id uuid, name text, scopes text[], key_hint text, prev_key_expires_at timestamptz,
               created_at timestamptz, last_used_at timestamptz, revoked_at timestamptz, calls_30d bigint)
language plpgsql stable security definer set search_path = '' as $$
begin
  perform mcp.assert_owner();
  return query
    select c.id, c.name, c.scopes, c.key_hint,
           case when c.prev_key_expires_at > now() then c.prev_key_expires_at end,
           c.created_at, c.last_used_at, c.revoked_at,
           (select count(*) from mcp.calls k where k.connection_id = c.id and k.created_at > now() - interval '30 days')
    from mcp.connections c order by (c.revoked_at is not null), c.created_at desc;
end;
$$;

create or replace function public.mcp_list_calls(p_id uuid, p_limit int default 50)
returns table (tool text, outcome text, row_count int, detail text, created_at timestamptz)
language plpgsql stable security definer set search_path = '' as $$
begin
  perform mcp.assert_owner();
  return query
    select k.tool, k.outcome, k.row_count, k.detail, k.created_at from mcp.calls k
    where k.connection_id = p_id order by k.created_at desc, k.id desc
    limit least(greatest(coalesce(p_limit, 50), 1), 200);
end;
$$;

-- Devuelve la clave en claro: es la única vez que se ve.
create or replace function public.mcp_create_connection(p_name text, p_scopes text[])
returns jsonb language plpgsql volatile security definer set search_path = '' as $$
declare v_key text := mcp.new_key(); v_id uuid; v_name text := btrim(coalesce(p_name, ''));
begin
  perform mcp.assert_owner();
  if char_length(v_name) not between 1 and 60 then raise exception 'invalid_name' using errcode = '22023'; end if;
  if not mcp.valid_scopes(p_scopes) then raise exception 'invalid_scopes' using errcode = '22023'; end if;
  if (select count(*) from mcp.connections where revoked_at is null) >= 20 then
    raise exception 'too_many_connections' using errcode = '22023';
  end if;
  insert into mcp.connections (name, scopes, key_hash, key_hint, created_by)
  values (v_name, p_scopes, mcp.hash_key(v_key), right(v_key, 4), auth.uid()) returning id into v_id;
  perform mcp.audit('create', v_id, v_name, jsonb_build_object('scopes', to_jsonb(p_scopes)));
  return jsonb_build_object('id', v_id, 'key', v_key);
end;
$$;

create or replace function public.mcp_update_connection(p_id uuid, p_name text, p_scopes text[])
returns void language plpgsql volatile security definer set search_path = '' as $$
declare v_name text := btrim(coalesce(p_name, '')); v_old text[];
begin
  perform mcp.assert_owner();
  if char_length(v_name) not between 1 and 60 then raise exception 'invalid_name' using errcode = '22023'; end if;
  if not mcp.valid_scopes(p_scopes) then raise exception 'invalid_scopes' using errcode = '22023'; end if;
  select scopes into v_old from mcp.connections where id = p_id and revoked_at is null for update;
  if not found then raise exception 'not_found' using errcode = 'P0002'; end if;
  update mcp.connections set name = v_name, scopes = p_scopes, updated_at = now() where id = p_id;
  perform mcp.audit('update', p_id, v_name,
    jsonb_build_object('old_scopes', to_jsonb(v_old), 'scopes', to_jsonb(p_scopes)));
end;
$$;

create or replace function public.mcp_rotate_connection(p_id uuid, p_cut_now boolean default false)
returns jsonb language plpgsql volatile security definer set search_path = '' as $$
declare v_key text := mcp.new_key(); v_name text;
begin
  perform mcp.assert_owner();
  -- Solo se guarda una clave anterior: rotar otra vez cortaría antes de tiempo
  -- la que aún está en uso.
  if not coalesce(p_cut_now, false) and exists (
    select 1 from mcp.connections where id = p_id and revoked_at is null and prev_key_expires_at > now()) then
    raise exception 'rotation_pending' using errcode = '22023';
  end if;
  update mcp.connections set
    prev_key_hash = case when p_cut_now then null else key_hash end,
    prev_key_expires_at = case when p_cut_now then null else now() + interval '24 hours' end,
    key_hash = mcp.hash_key(v_key), key_hint = right(v_key, 4), updated_at = now()
  where id = p_id and revoked_at is null returning name into v_name;
  if v_name is null then raise exception 'not_found' using errcode = 'P0002'; end if;
  perform mcp.audit('update', p_id, v_name, jsonb_build_object('rotated', true, 'cut_now', p_cut_now));
  return jsonb_build_object('id', p_id, 'key', v_key);
end;
$$;

create or replace function public.mcp_revoke_connection(p_id uuid)
returns void language plpgsql volatile security definer set search_path = '' as $$
declare v_name text;
begin
  perform mcp.assert_owner();
  update mcp.connections set revoked_at = now(), prev_key_hash = null, prev_key_expires_at = null, updated_at = now()
  where id = p_id and revoked_at is null returning name into v_name;
  if v_name is null then raise exception 'not_found' using errcode = 'P0002'; end if;
  perform mcp.audit('delete', p_id, v_name, '{}'::jsonb);
end;
$$;

-- # 11. Permisos de ejecución -------------------------------------------
revoke all on all functions in schema mcp from public, anon, authenticated;

revoke all on function public.mcp_open(text) from public, anon, authenticated;
revoke all on function public.mcp_call(text, text, jsonb) from public, anon, authenticated;
grant execute on function public.mcp_open(text) to anon;
grant execute on function public.mcp_call(text, text, jsonb) to anon;

revoke all on function public.mcp_list_connections() from public, anon, authenticated;
revoke all on function public.mcp_list_calls(uuid, int) from public, anon, authenticated;
revoke all on function public.mcp_create_connection(text, text[]) from public, anon, authenticated;
revoke all on function public.mcp_update_connection(uuid, text, text[]) from public, anon, authenticated;
revoke all on function public.mcp_rotate_connection(uuid, boolean) from public, anon, authenticated;
revoke all on function public.mcp_revoke_connection(uuid) from public, anon, authenticated;
grant execute on function public.mcp_list_connections() to authenticated;
grant execute on function public.mcp_list_calls(uuid, int) to authenticated;
grant execute on function public.mcp_create_connection(text, text[]) to authenticated;
grant execute on function public.mcp_update_connection(uuid, text, text[]) to authenticated;
grant execute on function public.mcp_rotate_connection(uuid, boolean) to authenticated;
grant execute on function public.mcp_revoke_connection(uuid) to authenticated;
