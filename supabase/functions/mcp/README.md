# Servidor MCP de Casa de Asterión

Conecta Muginn, Claude u otro cliente MCP a la editorial con una clave por
conexión. El dueño crea las claves y elige los permisos en el CMS › Conexiones.

- URL: `https://ebseegzxfrvblpwhpmhr.supabase.co/functions/v1/mcp`
- Cabecera: `Authorization: Bearer cda_…`

Los permisos se comprueban en la base (`supabase/migrations/0050_mcp_connections.sql`),
en cada llamada. Esta función usa solo la clave pública de Supabase: **no usar
aquí la service key**.

## Conectar

- **Muginn:** Redes y Apps › Servicios › Servidores MCP › Privado. Pega la URL y
  la clave, y marca las herramientas que puede usar el asistente. No des permisos
  de pedidos a un flujo que atienda a lectores: las herramientas quedan
  disponibles para cualquiera que le escriba.
- **claude.ai y Claude Desktop:** añade un conector personalizado con la URL y
  elige «API key», enviada como `Authorization: Bearer`. Para cambiar la clave hay
  que quitar el conector y volver a añadirlo.
- **Claude Code:** guarda la clave en una variable de entorno y ejecuta
  `claude mcp add --transport http casa-de-asterion <URL> --header "Authorization: Bearer $CDA_MCP_KEY"`
- **ChatGPT:** no acepta claves fijas; exige OAuth, que este servidor no tiene.

## Skills y alertas

- Las guías de `guides.ts` se publican como skills (SEP-2640) y con la
  herramienta `leer_guia`, para los clientes que aún no leen skills.
- `pedido.nuevo` es un evento MCP (SEP-3415, beta) de consulta: el cliente llama
  `events/poll` con su cursor, una vez por minuto. Exige el permiso
  `pedidos:alertas` y un cliente que implemente la extensión Events.

## Añadir una herramienta

1. Migración: la función `mcp.t_…`, su fila en `mcp.tools()` y su rama en `mcp_call`.
2. `tools.ts`: título, descripción y argumentos.
3. Pruebas. Una comprueba que las dos listas coinciden.

## Probar

    supabase/tests/mcp/run.sh

Levanta un Postgres 17 desechable con las migraciones reales y conecta los SDK
oficiales, incluida la versión que usa Muginn. No toca producción.

## Desplegar

Primero la migración 0050 y después la función, con `verify_jwt = false` (la clave
no es un JWT). No necesita secretos nuevos.
