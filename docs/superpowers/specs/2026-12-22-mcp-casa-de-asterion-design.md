# Servidor MCP de Casa de Asterión — diseño

Aprobado por Sebastián el 2026-12-22, con el permiso de escritura incluido y
apagado por defecto. Pidió además, si era posible, alertas de pedidos nuevos.

## Qué y por qué

Que el dueño conecte cualquier cliente MCP (Muginn, Claude u otro) a la
editorial con una clave privada por conexión, y que decida qué puede hacer cada
una. Un solo servidor, varias conexiones.

**No es objetivo:** OAuth (solo lo exige ChatGPT), servicios de pago, un MCP
específico para Muginn, editar contenido.

**Sería un fracaso si:** una clave ve o ejecuta algo que no se le concedió; sale
un email o teléfono sin su permiso; una clave revocada entra; o el servidor
necesita la service key.

## Enfoques considerados

1. **Funciones de Postgres que reciben la clave (elegido).** La edge function usa
   solo la clave pública. Los permisos se comprueban en la base en cada llamada.
2. Rol de solo lectura con contraseña y conexión directa: añade un secreto, y
   Supabase advierte de problemas entre `postgres.js` y su pooler.
3. Service key: un error en el código expondría toda la base. Descartado.

## Partes

- `supabase/migrations/0050_mcp_connections.sql`
  - `mcp.connections`: nombre, permisos, hash SHA-256 de la clave, últimos 4
    caracteres, clave anterior con vencimiento, último uso, revocación.
  - `mcp.calls`: herramienta, resultado, filas y hora. Sin argumentos ni datos
    personales. Se borra a los 90 días.
  - RPC del dueño (`is_owner`): crear, actualizar, rotar, revocar.
  - RPC del servidor (`anon`, exigen la clave): `mcp_open` y `mcp_call`.
- `supabase/functions/mcp/`: Streamable HTTP sin estado, SDK oficial v2, protocolo
  `2026-07-28` y anteriores.
- CMS: página `/connections`, solo `owner`.

## Permisos

| Permiso | Por defecto | Requiere |
|---|---|---|
| `catalogo:leer` | sí | |
| `articulos:leer` | sí | |
| `borradores:leer` | no | catálogo o artículos |
| `pedidos:leer` | no | |
| `pedidos:contacto` | no | `pedidos:leer` |
| `pedidos:estado` (escritura) | no | `pedidos:leer` |
| `pedidos:alertas` | no | `pedidos:leer` |

`pedidos:leer` da nombre de pila con inicial, libros, total y estado. El email,
el teléfono, las notas y el nombre completo solo salen con `pedidos:contacto`.

## Límites

- 60 llamadas a herramientas y 300 peticiones por minuto y conexión.
- Respuestas de menos de 8.000 caracteres (tope de Muginn).
- Al rotar, la clave anterior vale 24 horas más, salvo corte inmediato.

## Skills

Extensión `io.modelcontextprotocol/skills` (SEP-2640, beta). Cada conexión ve
solo las guías de sus permisos. Para clientes sin soporte: la herramienta
`leer_guia` con el mismo contenido, más `instructions`.

## Alertas de pedidos nuevos

Extensión `io.modelcontextprotocol/events` (SEP-3415, beta; experimental en el
SDK). Evento `pedido.nuevo`, modo **poll**: el cliente pregunta con un cursor y
recibe solo lo nuevo, sin perder ni repetir pedidos. Sin datos de contacto.

- Consultar cada minuto cuesta unas 43.000 invocaciones al mes, dentro de Free.
- `push` no: Supabase Free corta a los 150 s.
- Webhook queda para una segunda fase: necesita guardar secretos de suscripción,
  un despachador y reintentos.
- Se espera 10 segundos antes de anunciar un pedido, porque `submit-order` inserta
  la cabecera antes que los libros y borra la cabecera si los libros fallan.
- **Muginn no implementa Events hoy.** Hasta que lo haga, no recibirá alertas.
