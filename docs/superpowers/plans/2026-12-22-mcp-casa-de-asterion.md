# Servidor MCP de Casa de Asterión — plan

**Spec:** `docs/superpowers/specs/2026-12-22-mcp-casa-de-asterion-design.md`

**Restricciones:** migraciones desde la 0050; nada de service key; no aplicar,
desplegar ni hacer push sin el sí de Sebastián; repos públicos.

- [x] **1. Migración 0050.** `mcp_open(p_key) → {ok, error?, name, scopes, tools, events}`
      y `mcp_call(p_key, p_tool, p_args) → {ok, error?, data?}`; RPC del dueño.
      Prueba: `supabase/tests/mcp/run.sh` sobre un Postgres local desechable.
- [x] **2. Edge function `mcp`.** `createHandler({ rpc })`, probado con los clientes
      oficiales v2 (2026-07-28) y 1.30 (el de Muginn) contra ese mismo Postgres.
- [ ] **3. CMS `/connections`.** Solo `owner`; la clave se muestra una vez.
- [ ] **4. Migración 0051, rama aparte.** RLS de pedidos por permiso `orders`.

**Casos que deben tener prueba:** clave sin permiso no ve ni ejecuta; revocada y
rotada no entran; admin y editor no gestionan conexiones; borrador invisible sin
permiso; pedido sin libros no se anuncia; argumentos con tipos inválidos;
respuesta de menos de 8.000 caracteres; ningún dato personal en `mcp.calls`.
