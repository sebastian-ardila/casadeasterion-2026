// La base decide los permisos: estas pruebas llaman las funciones sin pasar por
// el servidor, como lo haría alguien con la clave pública de Supabase.
import assert from "node:assert/strict";
import { ADMIN, as, connection, CUSTOMER, EDITOR, ORDER, OWNER, rpc, SECRETS, seed, sql } from "./fixture.ts";

const t = (name: string, fn: () => Promise<void>) =>
  Deno.test({ name, sanitizeOps: false, sanitizeResources: false, fn: async () => { await seed(); await fn(); } });
// deno-lint-ignore no-explicit-any
const call = (key: string, tool: string, args: unknown = {}) => rpc("mcp_call", { p_key: key, p_tool: tool, p_args: args }) as Promise<any>;
// deno-lint-ignore no-explicit-any
const open = (key: string) => rpc("mcp_open", { p_key: key }) as Promise<any>;

const ALL = ["catalogo:leer", "articulos:leer", "borradores:leer", "pedidos:leer", "pedidos:contacto", "pedidos:estado", "pedidos:alertas"];
const NEEDS: Record<string, string[]> = {
  resumen_catalogo: ["catalogo:leer"], buscar_libros: ["catalogo:leer"], ver_libro: ["catalogo:leer"],
  buscar_autores: ["catalogo:leer"], buscar_articulos: ["articulos:leer"], ver_articulo: ["articulos:leer"],
  listar_pedidos: ["pedidos:leer"], ver_pedido: ["pedidos:leer"], resumen_pedidos: ["pedidos:leer"],
  ver_contacto_pedido: ["pedidos:contacto"], cambiar_estado_pedido: ["pedidos:estado"], "pedido.nuevo": ["pedidos:alertas"],
};

t("cada herramienta: sin su permiso ni se lista ni se ejecuta", async () => {
  for (const [tool, [scope]] of Object.entries(NEEDS)) {
    // Todo menos ese permiso y los que dependen de él.
    const others = ALL.filter((s) => s !== scope && !(scope === "pedidos:leer" && s.startsWith("pedidos:")));
    const { key } = await connection(others);
    const o = await open(key);
    assert.ok(![...o.tools, ...o.events].includes(tool), `${tool} se lista sin ${scope}`);
    assert.deepEqual(await call(key, tool, { pedido: ORDER, estado: "enviado", libro: "x", articulo: "x" }), { ok: false, error: "not_allowed" });
  }
  const [{ status }] = await sql`select status from public.purchase_intents where id = ${ORDER}`;
  assert.equal(status, "pending");
});

t("con todos los permisos, todas funcionan", async () => {
  const { key } = await connection(ALL);
  for (const tool of Object.keys(NEEDS)) {
    const r = await call(key, tool, { pedido: "a1b2c3d4", libro: "pensamiento-en-ruinas", articulo: "sobre-la-razon",
      ...(tool === "cambiar_estado_pedido" ? { estado: "enviado" } : {}) });
    assert.equal(r.ok, true, `${tool}: ${JSON.stringify(r)}`);
  }
});

t("clave inventada, vacía o nula: no entra", async () => {
  for (const k of ["cda_" + "0".repeat(64), "", null as unknown as string]) {
    assert.deepEqual(await open(k), { ok: false, error: "unauthorized" });
    assert.deepEqual(await call(k, "leer_guia"), { ok: false, error: "unauthorized" });
  }
});

t("revocar corta la clave al momento, también la anterior", async () => {
  const c = await connection(["catalogo:leer"]);
  const [{ r }] = await as("authenticated", OWNER, (tx) => tx`select public.mcp_rotate_connection(${c.id}) as r`);
  assert.equal((await open(c.key)).ok, true);
  await as("authenticated", OWNER, (tx) => tx`select public.mcp_revoke_connection(${c.id})`);
  for (const k of [c.key, r.key]) {
    assert.equal((await open(k)).error, "unauthorized");
    assert.equal((await call(k, "buscar_libros")).error, "unauthorized");
  }
});

t("rotar: la anterior vale 24 h, o nada si se corta ya", async () => {
  const c = await connection(["catalogo:leer"]);
  const rotate = async (cut: boolean) =>
    (await as("authenticated", OWNER, (tx) => tx`select public.mcp_rotate_connection(${c.id}, ${cut}) as r`))[0].r.key as string;
  const second = await rotate(false);
  assert.ok((await open(c.key)).ok && (await open(second)).ok);
  await sql`update mcp.connections set prev_key_expires_at = now() - interval '1 second'`;
  assert.equal((await open(c.key)).ok, false);
  const again = await rotate(false);
  await assert.rejects(rotate(false), /rotation_pending/); // no corta antes de lo prometido
  assert.ok((await open(second)).ok && (await open(again)).ok);
  const third = await rotate(true);
  assert.equal((await open(again)).ok, false);
  assert.equal((await open(second)).ok, false);
  assert.equal((await open(third)).ok, true);
});

t("quitar un permiso vale desde la siguiente llamada", async () => {
  const c = await connection(["catalogo:leer", "pedidos:leer"]);
  assert.equal((await call(c.key, "listar_pedidos")).ok, true);
  await as("authenticated", OWNER, (tx) => tx`select public.mcp_update_connection(${c.id}, 'Prueba', ${["catalogo:leer"]})`);
  assert.equal((await call(c.key, "listar_pedidos")).error, "not_allowed");
});

t("solo el owner gestiona conexiones", async () => {
  const c = await connection(["catalogo:leer"]);
  for (const uid of [ADMIN, EDITOR, CUSTOMER, null]) {
    for (const q of [
      (tx: typeof sql) => tx`select public.mcp_create_connection('x', ${["pedidos:leer"]})`,
      (tx: typeof sql) => tx`select public.mcp_update_connection(${c.id}, 'x', ${["pedidos:leer"]})`,
      (tx: typeof sql) => tx`select public.mcp_rotate_connection(${c.id})`,
      (tx: typeof sql) => tx`select public.mcp_revoke_connection(${c.id})`,
      (tx: typeof sql) => tx`select * from public.mcp_list_connections()`,
      (tx: typeof sql) => tx`select * from public.mcp_list_calls(${c.id})`,
    ]) {
      await assert.rejects(as("authenticated", uid, q), /owner_only/);
      await assert.rejects(as("anon", null, q), /permission denied/);
    }
  }
  for (const role of ["anon", "authenticated"] as const) {
    await assert.rejects(as(role, OWNER, (tx) => tx`select * from mcp.connections`), /permission denied/);
    await assert.rejects(as(role, OWNER, (tx) => tx`select mcp.t_ver_contacto_pedido('{}')`), /permission denied/);
  }
});

t("de la clave solo se guarda el hash", async () => {
  const { key } = await connection(["catalogo:leer"]);
  const [row] = await sql`select c::text as txt, key_hash = encode(sha256(${key}::bytea), 'hex') as same from mcp.connections c`;
  assert.ok(!row.txt.includes(key) && row.same);
  const [a] = await sql`select coalesce(string_agg(x::text, ''), '') as txt from public.audit_log x`;
  assert.ok(a.txt.includes("mcp_connection") && !a.txt.includes(key));
});

t("permisos incoherentes o desconocidos se rechazan", async () => {
  for (const s of [[], ["otro"], ["pedidos:contacto"], ["pedidos:estado"], ["pedidos:alertas"], ["borradores:leer"], ["borradores:leer", "pedidos:leer"]]) {
    await assert.rejects(connection(s), /invalid_scopes/);
  }
});

t("sin permiso de contacto no sale ningún dato personal, ni queda en el registro", async () => {
  const { key } = await connection(ALL.filter((s) => s !== "pedidos:contacto"));
  let out = "";
  for (const [tool, args] of [["listar_pedidos", {}], ["ver_pedido", { pedido: ORDER }], ["resumen_pedidos", {}],
    ["ver_pedido", { pedido: "b1b2c3d4" }], ["cambiar_estado_pedido", { pedido: ORDER, estado: "enviado" }],
    ["pedido.nuevo", { cursor: "2020-01-01T00:00:00Z|00000000-0000-0000-0000-000000000000" }],
    ["buscar_libros", { consulta: "ana.secreta@example.com" }]] as const) {
    const r = await call(key, tool, args);
    assert.equal(r.ok, true, tool);
    out += JSON.stringify(r);
  }
  assert.ok(out.includes("Ana Z.") && out.includes("Cliente"));
  const [log] = await sql`select (select string_agg(c::text, '') from mcp.calls c) || (select string_agg(a::text, '') from public.audit_log a) as txt`;
  for (const s of SECRETS) assert.ok(!out.includes(s) && !log.txt.includes(s), s);
});

t("con permiso de contacto sí, y solo del pedido pedido", async () => {
  const { key } = await connection(["pedidos:leer", "pedidos:contacto"]);
  assert.deepEqual((await call(key, "ver_contacto_pedido", { pedido: "a1b2c3d4" })).data,
    { pedido: "a1b2c3d4", nombre: "Ana Zapata", email: "ana.secreta@example.com", telefono: "3001234567", notas: "NOTA-PRIVADA" });
});

t("borradores: invisibles sin permiso, visibles con él", async () => {
  const a = await connection(["catalogo:leer", "articulos:leer"]);
  const b = await connection(["catalogo:leer", "articulos:leer", "borradores:leer"]);
  assert.equal((await call(a.key, "buscar_libros", {})).data.total, 1);
  assert.equal((await call(a.key, "buscar_libros", { estado: "todos" })).error, "invalid");
  assert.equal((await call(a.key, "ver_libro", { libro: "libro-secreto" })).error, "not_found");
  assert.equal((await call(a.key, "ver_articulo", { articulo: "post-borrador" })).error, "not_found");
  assert.equal((await call(a.key, "buscar_articulos", { estado: "borrador" })).error, "invalid");
  assert.equal((await call(b.key, "buscar_libros", { estado: "todos" })).data.total, 2);
  assert.equal((await call(b.key, "ver_libro", { libro: "libro-secreto" })).data.estado, "borrador");
});

t("la búsqueda ignora tildes y encuentra por autor o ISBN", async () => {
  const { key } = await connection(["catalogo:leer"]);
  for (const consulta of ["PENSAMIENTO ruinas", "maria zambrano", "9786280247977", "978-628"]) {
    const r = await call(key, "buscar_libros", { consulta });
    if (consulta === "9786280247977") assert.equal((await call(key, "ver_libro", { libro: consulta })).ok, true);
    else assert.equal(r.data.total, 1, consulta);
  }
  assert.equal((await call(key, "buscar_libros", { consulta: "100%" })).data.total, 0);
});

t("un pedido de más de 20 libros se lee completo por partes", async () => {
  await sql`insert into public.purchase_intent_items (intent_id, book_title, book_slug, unit_price, quantity, position)
    select ${ORDER}, 'Libro ' || n, 'libro-' || n, 1, 1, n from generate_series(1, 44) n`;
  const { key } = await connection(["pedidos:leer"]);
  const slugs = new Set<string>();
  let desde: number | null = 0;
  while (desde !== null) {
    const { data } = await call(key, "ver_pedido", { pedido: ORDER, desde });
    assert.equal(data.libros_total, 45);
    for (const l of data.libros) slugs.add(l.slug);
    desde = data.siguiente;
  }
  assert.equal(slugs.size, 45);
});

t("el registro conserva como mucho 10.000 filas por conexión", async () => {
  const { id } = await connection(["catalogo:leer"]);
  await sql`insert into mcp.calls (connection_id, tool, outcome) select ${id}, 'leer_guia', 'ok' from generate_series(1, 10050)`;
  const src = await Deno.readTextFile(new URL("../../migrations/0050_mcp_connections.sql", import.meta.url));
  await sql.unsafe(/\$\$ (delete from mcp\.calls[\s\S]*?) \$\$/.exec(src)![1]);
  assert.equal((await sql`select count(*)::int as n from mcp.calls`)[0].n, 10000);
});

t("cambiar estado: solo el estado, queda registrado y repetir no duplica", async () => {
  const { key } = await connection(["pedidos:leer", "pedidos:estado"]);
  await sql`update public.purchase_intents set updated_by = ${ADMIN} where id = ${ORDER}`;
  const [before] = await sql`select to_jsonb(o) - 'status' - 'updated_at' - 'updated_by' as j from public.purchase_intents o where id = ${ORDER}`;
  const r = await call(key, "cambiar_estado_pedido", { pedido: ORDER, estado: "enviado" });
  assert.deepEqual(r.data, { pedido: "a1b2c3d4", estado_anterior: "pendiente", estado: "enviado", cambio: true });
  assert.equal((await call(key, "cambiar_estado_pedido", { pedido: ORDER, estado: "enviado" })).data.cambio, false);
  const [after] = await sql`select status, updated_by, to_jsonb(o) - 'status' - 'updated_at' - 'updated_by' as j from public.purchase_intents o where id = ${ORDER}`;
  assert.equal(after.status, "sent");
  assert.equal(after.updated_by, null); // no se le atribuye a la última persona
  assert.deepEqual(after.j, before.j);
  assert.equal((await sql`select 1 from public.audit_log where resource = 'orders'`).length, 1);
  assert.equal((await call(key, "cambiar_estado_pedido", { pedido: ORDER, estado: "sent'; drop" })).error, "invalid");
  assert.equal((await call(key, "cambiar_estado_pedido", { pedido: ORDER })).error, "invalid");
});

t("argumentos raros dan un error claro, no uno interno", async () => {
  const { key } = await connection(ALL);
  for (const [tool, args] of [["buscar_libros", { consulta: 5 }], ["buscar_libros", { limite: "diez" }], ["ver_libro", {}],
    ["ver_pedido", { pedido: "%" }], ["ver_pedido", { pedido: { a: 1 } }], ["listar_pedidos", { desde_fecha: "2026-13-45" }],
    ["listar_pedidos", { desde_fecha: "ayer" }], ["pedido.nuevo", { cursor: "basura" }]] as const) {
    assert.equal((await call(key, tool, args)).error, "invalid", `${tool} ${JSON.stringify(args)}`);
  }
  assert.equal((await call(key, "buscar_libros", { limite: 1e30, desde: -1e30 })).ok, true);
  assert.equal((await call(key, "buscar_libros", null)).ok, true);
  assert.equal((await call(key, "ver_pedido", { pedido: "ffffffff" })).error, "not_found");
});

t("límite de 60 llamadas por minuto y por clave", async () => {
  const a = await connection(["catalogo:leer"]);
  const b = await connection(["catalogo:leer"]);
  // Evita cruzar el cambio de minuto a mitad de la prueba.
  const s = new Date().getSeconds();
  if (s > 50) await new Promise((r) => setTimeout(r, (61 - s) * 1000));
  const rs = [];
  for (let i = 0; i < 63; i++) rs.push((await call(a.key, "leer_guia")).ok);
  assert.equal(rs.filter(Boolean).length, 60);
  assert.equal((await call(b.key, "leer_guia")).ok, true);
  assert.equal((await sql`select 1 from mcp.calls where outcome = 'rate_limited'`).length, 1);
});

t("una herramienta desconocida no deja su nombre en el registro", async () => {
  const { key } = await connection(["catalogo:leer"]);
  assert.equal((await call(key, "correo@example.com")).error, "not_allowed");
  assert.deepEqual((await sql`select tool, outcome from mcp.calls`).map((r) => ({ ...r })), [{ tool: "(desconocida)", outcome: "denied" }]);
});
