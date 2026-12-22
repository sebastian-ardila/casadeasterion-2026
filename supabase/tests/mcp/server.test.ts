// De punta a punta: clientes MCP oficiales → servidor → Postgres. El SDK 1.30
// es el que usa Muginn; el 2.6 habla 2026-07-28, la versión que pide Claude.
import assert from "node:assert/strict";
import { Client as ModernClient, StreamableHTTPClientTransport as ModernTransport } from "@modelcontextprotocol/client";
import { Client as LegacyClient } from "@modelcontextprotocol/sdk/client/index.js";
import { StreamableHTTPClientTransport as LegacyTransport } from "@modelcontextprotocol/sdk/client/streamableHttp.js";
import { createHandler, type Rpc, toText } from "../../functions/mcp/server.ts";
import { TOOLS } from "../../functions/mcp/tools.ts";
import { as, connection, order, OWNER, ORDER, rpc, seed, sql } from "./fixture.ts";

const URL_ = "https://proyecto.example/functions/v1/mcp";
const handler = createHandler(rpc);
const t = (name: string, fn: () => Promise<void>) =>
  Deno.test({ name, sanitizeOps: false, sanitizeResources: false, fn: async () => { await seed(); await fn(); } });

const fetchTo = (h = handler) => ((input: string | URL | Request, init?: RequestInit) => h(new Request(input, init))) as typeof fetch;
async function legacy(key: string) {
  const c = new LegacyClient({ name: "muginn", version: "1" });
  await c.connect(new LegacyTransport(new URL(URL_), { fetch: fetchTo(), requestInit: { headers: { Authorization: `Bearer ${key}` } } }));
  return c;
}
async function modern(key: string) {
  const c = new ModernClient({ name: "claude", version: "1" }, { versionNegotiation: { mode: { pin: "2026-07-28" } } });
  await c.connect(new ModernTransport(new URL(URL_), { fetch: fetchTo(), requestInit: { headers: { Authorization: `Bearer ${key}` } } }));
  return c;
}
let rid = 0;
/** Petición 2026-07-28 a mano, para ver el formato exacto de la respuesta. */
async function raw(key: string, method: string, params: Record<string, unknown> = {}, name?: string) {
  const res = await handler(new Request(URL_, {
    method: "POST",
    headers: {
      authorization: `Bearer ${key}`, "content-type": "application/json", accept: "application/json, text/event-stream",
      "mcp-protocol-version": "2026-07-28", "mcp-method": method, ...(name ? { "mcp-name": name } : {}),
    },
    body: JSON.stringify({ jsonrpc: "2.0", id: ++rid, method, params: { ...params, _meta: {
      "io.modelcontextprotocol/protocolVersion": "2026-07-28", "io.modelcontextprotocol/clientCapabilities": {},
      "io.modelcontextprotocol/clientInfo": { name: "t", version: "1" } } } }),
  }));
  // deno-lint-ignore no-explicit-any
  return { status: res.status, body: await res.json() as any };
}
// deno-lint-ignore no-explicit-any
const textOf = (r: any) => r.content[0].text as string;

for (const [who, connect] of [["Muginn (SDK 1.30)", legacy], ["2026-07-28 (SDK 2.6)", modern]] as const) {
  t(`${who}: lista solo lo concedido y ejecuta`, async () => {
    const { key } = await connection(["catalogo:leer"]);
    // deno-lint-ignore no-explicit-any
    const c = await connect(key) as any;
    const names = (await c.listTools()).tools.map((x: { name: string }) => x.name).sort();
    assert.deepEqual(names, ["buscar_autores", "buscar_libros", "leer_guia", "resumen_catalogo", "ver_libro"]);
    assert.match(c.getInstructions(), /buscar-en-catalogo/);
    const r = JSON.parse(textOf(await c.callTool({ name: "buscar_libros", arguments: { consulta: "ruinas" } })));
    assert.equal(r.resultados[0].precio, 50000);
    // No concedida: el servidor no la conoce y la base tampoco la ejecuta.
    const denied = await c.callTool({ name: "listar_pedidos", arguments: {} }).catch((e: Error) => ({ isError: true, e }));
    assert.equal(denied.isError, true);
    assert.match(textOf(await c.callTool({ name: "leer_guia", arguments: { guia: "buscar-en-catalogo" } })), /# Buscar en el catálogo/);
    assert.doesNotMatch(textOf(await c.callTool({ name: "leer_guia", arguments: { guia: "consultar-pedidos" } })), /pedidos/);
    await c.close();
  });

  t(`${who}: clave revocada no entra`, async () => {
    const { id, key } = await connection(["catalogo:leer"]);
    await as("authenticated", OWNER, (tx) => tx`select public.mcp_revoke_connection(${id})`);
    await assert.rejects(connect(key));
  });
}

t("skills: solo las de sus permisos, con el formato que pide Claude", async () => {
  const { key } = await connection(["catalogo:leer"]);
  const d = (await raw(key, "server/discover")).body.result;
  assert.ok(d.supportedVersions.includes("2026-07-28"));
  assert.ok(d.capabilities.resources && d.capabilities.extensions["io.modelcontextprotocol/skills"]);
  assert.equal(d.capabilities.extensions["io.modelcontextprotocol/events"], undefined);
  const list = (await raw(key, "skills/list")).body.result;
  assert.equal(list.resultType, "complete");
  assert.ok(Number.isInteger(list.ttlMs) && list.cacheScope);
  assert.deepEqual(list.skills.map((s: { uri: string }) => s.uri), ["skill://buscar-en-catalogo/SKILL.md"]);
  assert.match(list.skills[0].resources[0].digest, /^sha256:[0-9a-f]{64}$/);
  const uri = list.skills[0].uri;
  assert.equal((await raw(key, "skills/get", { uri })).body.result.skill.uri, uri);
  const read = (await raw(key, "resources/read", { uri }, uri)).body.result;
  assert.equal(read.contents.length, 1);
  assert.equal(read.contents[0].uri, uri);
  assert.ok((await raw(key, "resources/list")).body.result.resources);
  const other = "skill://consultar-pedidos/SKILL.md";
  assert.ok((await raw(key, "skills/get", { uri: other })).body.error);
  assert.ok((await raw(key, "resources/read", { uri: other }, other)).body.error);
});

t("todas las herramientas de la base tienen presentación, y al revés", async () => {
  const names = (await sql`select name from mcp.tools() where kind = 'tool'`).map((r) => r.name).sort();
  assert.deepEqual(names, Object.keys(TOOLS).sort());
});

t("alertas: desde ahora, sin repetir, sin perder y sin pedidos a medias", async () => {
  const { key } = await connection(["pedidos:leer", "pedidos:alertas"]);
  const poll = async (cursor: string | null) => {
    const r = await raw(key, "events/poll", { name: "pedido.nuevo", arguments: {}, cursor }, "pedido.nuevo");
    assert.ok(r.body.result, JSON.stringify(r.body));
    return r.body.result;
  };
  const [ev] = (await raw(key, "events/list")).body.result.events;
  assert.equal(ev.name, "pedido.nuevo");
  assert.deepEqual(ev.delivery, ["poll"]);

  const start = await poll(null);
  assert.deepEqual(start.events, []); // los viejos no se anuncian
  const back = `${new Date(Date.now() - 10 * 60_000).toISOString()}|00000000-0000-0000-0000-000000000000`;
  await order("c1b2c3d4-0000-4000-8000-000000000003", "Luis Paz", "2 minutes");
  await order("d1b2c3d4-0000-4000-8000-000000000004", "Eva Sol", "1 minute");
  await order("e1b2c3d4-0000-4000-8000-000000000005", "Sin Libros", "6 minutes", false);
  await order("f1b2c3d4-0000-4000-8000-000000000006", "Muy Reciente", "2 seconds");
  const first = await poll(back);
  assert.deepEqual(first.events.map((e: { data: { cliente: string } }) => e.data.cliente), ["Luis P.", "Eva S."]);
  assert.ok(!JSON.stringify(first).match(/secreta|3001234567|NOTA/));
  const again = await poll(first.cursor);
  assert.deepEqual(again.events, []);
  await sql`update public.purchase_intents set created_at = now() - interval '11 seconds' where id = 'f1b2c3d4-0000-4000-8000-000000000006'`;
  const later = await poll(again.cursor);
  assert.deepEqual(later.events.map((e: { data: { pedido: string } }) => e.data.pedido), ["f1b2c3d4"]);

  // Uno lento en guardar sus libros detiene al siguiente: ninguno se pierde.
  const slow = "a2b2c3d4-0000-4000-8000-000000000007";
  await sql`update public.purchase_intents set created_at = created_at - interval '2 minutes' where id = 'f1b2c3d4-0000-4000-8000-000000000006'`;
  const from = `${new Date(Date.now() - 50_000).toISOString()}|00000000-0000-0000-0000-000000000000`;
  await order(slow, "Lento", "40 seconds", false);
  await order("b2b2c3d4-0000-4000-8000-000000000008", "Rápido", "20 seconds");
  const held = await poll(from);
  assert.deepEqual(held.events, []);
  await sql`insert into public.purchase_intent_items (intent_id, book_title, book_slug, unit_price, quantity) values (${slow}, 'L', 'l', 1, 1)`;
  assert.deepEqual((await poll(held.cursor)).events.map((e: { data: { pedido: string } }) => e.data.pedido), ["a2b2c3d4", "b2b2c3d4"]);
});

t("alertas: sin permiso no existen", async () => {
  const { key } = await connection(["pedidos:leer"]);
  const r = await raw(key, "events/poll", { name: "pedido.nuevo", arguments: {}, cursor: null }, "pedido.nuevo");
  assert.ok(r.body.error);
});

t("HTTP: sin clave 401, GET 405, límite 429, base caída 503", async () => {
  const post = (h: Record<string, string>, on = handler) => on(new Request(URL_, { method: "POST", headers: { "content-type": "application/json", ...h }, body: "{}" }));
  assert.equal((await post({})).status, 401);
  assert.equal((await post({ authorization: "Bearer cda_" + "0".repeat(64) })).status, 401);
  assert.equal((await handler(new Request(URL_))).status, 405);
  const auth = { authorization: "Bearer cda_" + "1".repeat(64) };
  const limited: Rpc = () => Promise.resolve({ ok: false, error: "rate_limited" });
  assert.equal((await post(auth, createHandler(limited))).status, 429);
  const down: Rpc = () => Promise.reject(new Error("x"));
  assert.equal((await post(auth, createHandler(down))).status, 503);
});

t("un error interno no filtra detalles", async () => {
  const { key } = await connection(["pedidos:leer"]);
  await sql`alter table public.purchase_intent_items rename to items_rotos`;
  try {
    const c = await legacy(key);
    const r = await c.callTool({ name: "ver_pedido", arguments: { pedido: ORDER } });
    assert.equal(r.isError, true);
    assert.doesNotMatch(textOf(r), /items|relation|Zapata/);
  } finally {
    await sql`alter table public.items_rotos rename to purchase_intent_items`;
  }
});

t("las respuestas caben en 8.000 caracteres y la paginación no se salta nada", async () => {
  for (let i = 0; i < 25; i++) {
    await sql`insert into public.books (slug, title, subtitle, status, published_at)
      values (${"libro-" + i}, ${"Título larguísimo ".repeat(12) + i}, ${"Subtítulo ".repeat(25)}, 'published', now() - ${i + 1 + " days"}::interval)`;
  }
  const { key } = await connection(["catalogo:leer", "articulos:leer"]);
  const c = await legacy(key);
  const seen = new Set<string>();
  for (let desde: number | undefined = 0; desde !== undefined && desde !== null;) {
    const text = textOf(await c.callTool({ name: "buscar_libros", arguments: { desde } }));
    assert.ok(text.length <= 8000, String(text.length));
    const page = JSON.parse(text);
    for (const b of page.resultados) seen.add(b.slug);
    desde = page.siguiente ?? undefined;
  }
  assert.equal(seen.size, 26);
  const art = textOf(await c.callTool({ name: "ver_articulo", arguments: { articulo: "sobre-la-razon" } }));
  assert.ok(art.length <= 8000 && JSON.parse(art).partes === 3);
});

Deno.test("toText recorta y corrige siguiente", () => {
  const data = { total: 9, desde: 3, siguiente: null, resultados: Array.from({ length: 6 }, () => "x".repeat(3000)) };
  const out = JSON.parse(toText(data));
  assert.equal(out.resultados.length, 2);
  assert.equal(out.siguiente, 5);
});

Deno.test("cierre", async () => { await sql.end(); });
