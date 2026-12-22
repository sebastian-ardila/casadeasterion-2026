import postgres from "postgres";
import type { Rpc } from "../../functions/mcp/server.ts";

export const sql = postgres(Deno.env.get("TEST_DATABASE_URL")!, { max: 4, onnotice: () => {} });

export const OWNER = "00000000-0000-4000-8000-000000000001";
export const ADMIN = "00000000-0000-4000-8000-000000000002";
export const EDITOR = "00000000-0000-4000-8000-000000000003";
export const CUSTOMER = "00000000-0000-4000-8000-000000000004";
export const ORDER = "a1b2c3d4-0000-4000-8000-000000000001";
export const ORDER_NO_NAME = "b1b2c3d4-0000-4000-8000-000000000002";

/** Datos que no pueden aparecer sin permiso de contacto. */
export const SECRETS = ["ana.secreta@example.com", "3001234567", "NOTA-PRIVADA", "Zapata", "MENSAJE-WA"];

/** Llama una función como lo haría PostgREST: rol y usuario por transacción. */
// deno-lint-ignore no-explicit-any
export function as(role: "anon" | "authenticated", uid: string | null, q: (tx: any) => Promise<any>): Promise<any> {
  return sql.begin(async (tx) => {
    await tx`select set_config('request.jwt.claim.sub', ${uid ?? ""}, true)`;
    await tx.unsafe(`set local role ${role}`);
    return await q(tx);
  });
}

export const rpc: Rpc = async (fn, args) => {
  const [row] = await as("anon", null, (tx) =>
    fn === "mcp_open"
      ? tx`select public.mcp_open(${args.p_key as string}) as r`
      : tx`select public.mcp_call(${args.p_key as string}, ${args.p_tool as string}, ${tx.json(args.p_args ?? null)}) as r`);
  return row.r;
};

export async function connection(scopes: string[], name = "Prueba"): Promise<{ id: string; key: string }> {
  const [row] = await as("authenticated", OWNER, (tx) =>
    tx`select public.mcp_create_connection(${name}, ${scopes}) as r`);
  return row.r;
}

export async function seed() {
  await sql`truncate mcp.connections, public.purchase_intents, public.books, public.authors, public.posts, public.rate_limits, public.audit_log cascade`;
  for (const [id, email, role] of [
    [OWNER, "owner@example.com", "owner"], [ADMIN, "admin@example.com", "admin"],
    [EDITOR, "editor@example.com", "editor"], [CUSTOMER, "cliente@example.com", "viewer"],
  ]) {
    await sql`insert into auth.users (id, email) values (${id}, ${email}) on conflict do nothing`;
    await sql`insert into public.profiles (id, email, role) values (${id}, ${email}, ${role})
              on conflict (id) do update set role = excluded.role`;
  }
  const [author] = await sql`insert into public.authors (slug, name, role_tags) values ('maria-zambrano', 'María Zambrano', '{author}') returning id`;
  const [book] = await sql`insert into public.books (slug, title, isbn, price_amount, status, published_at, description_md)
    values ('pensamiento-en-ruinas', 'El pensamiento en ruinas', '978-628-024-797-7', 50000, 'published', now(), 'Ensayo.') returning id`;
  await sql`insert into public.books (slug, title, status) values ('libro-secreto', 'Borrador inédito', 'draft')`;
  await sql`insert into public.book_authors (book_id, author_id) values (${book.id}, ${author.id})`;
  await sql`insert into public.posts (slug, title, content_md, status, published_at)
    values ('sobre-la-razon', 'Sobre la razón poética', ${"palabra ".repeat(1500)}, 'published', now())`;
  await sql`insert into public.posts (slug, title, content_md) values ('post-borrador', 'Texto interno', 'x')`;
  await order(ORDER, "Ana Zapata", "1 hour");
  await order(ORDER_NO_NAME, "ana.secreta@example.com", "2 hours");
}

export async function order(id: string, name: string, ago: string, withItems = true) {
  await sql`insert into public.purchase_intents (id, profile_id, email, full_name, phone, notes, total_amount, whatsapp_message, created_at)
    values (${id}, ${CUSTOMER}, 'ana.secreta@example.com', ${name}, '3001234567', 'NOTA-PRIVADA', 100000, 'MENSAJE-WA', now() - ${ago}::interval)`;
  if (withItems) {
    await sql`insert into public.purchase_intent_items (intent_id, book_title, book_slug, unit_price, quantity)
      values (${id}, 'El pensamiento en ruinas', 'pensamiento-en-ruinas', 50000, 2)`;
  }
}
