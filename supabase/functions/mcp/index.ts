// POST /functions/v1/mcp — servidor MCP de Casa de Asterión (Streamable HTTP).
// Cabecera: Authorization: Bearer cda_…   (clave creada en el CMS › Conexiones)
//
// Se despliega con verify_jwt = false: la clave no es un JWT de Supabase.
//
// NO usar aquí SUPABASE_SERVICE_ROLE_KEY. La función habla con la base con la
// clave pública y solo llama a mcp_open y mcp_call, que exigen la clave de la
// conexión y comprueban sus permisos (migración 0050).

import { createHandler, type Rpc } from "./server.ts";

const url = Deno.env.get("SUPABASE_URL")!;

function publicKey(): string {
  const legacy = Deno.env.get("SUPABASE_ANON_KEY");
  if (legacy) return legacy;
  const keys = JSON.parse(Deno.env.get("SUPABASE_PUBLISHABLE_KEYS") ?? "{}") as Record<string, string>;
  return keys.default ?? Object.values(keys)[0] ?? "";
}
const apikey = publicKey();

const rpc: Rpc = async (fn, args) => {
  const res = await fetch(`${url}/rest/v1/rpc/${fn}`, {
    method: "POST",
    headers: { "content-type": "application/json", apikey },
    body: JSON.stringify(args),
    signal: AbortSignal.timeout(8_000), // Muginn espera 10 s al conectar
  });
  if (!res.ok) {
    await res.body?.cancel();
    throw new Error(`rpc ${fn}: HTTP ${res.status}`);
  }
  return await res.json();
};

Deno.serve(createHandler(rpc));
