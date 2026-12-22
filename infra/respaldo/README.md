# Copia diaria de Casa de Asterión

Cada día a las 3:40 a. m. (Colombia), CodeBuild copia la base y las imágenes nuevas al bucket
privado `casadeasterion-respaldo-<cuenta>`. Esas lecturas son también la actividad diaria que
evita la pausa de Supabase Free. Si falla, llega un correo.

- `base/AAAA/MM/DD-HHMMSS.dump`: esquemas `public`, `auth` y `storage`; se borran a los 35 días.
- `archivos/<bucket>/<ruta>`: imágenes; no se borran.
- No se copian: sesiones y tokens, los secretos de Vault, la configuración de Auth (Google) ni las
  Edge Functions, que están en este repo.

Instalar o rotar la clave: `CORREO=… PGHOST=… bash infra/respaldo/instalar.sh`

Leer una copia (contiene datos personales; borrarla al terminar):
`pg_restore --list archivo.dump` y `pg_restore --data-only --schema=public --table=books --file=- archivo.dump`

Restaurar en un proyecto nuevo: aplicar `supabase/migrations/`, volver a crear los secretos de Vault,
y cargar los datos de `auth.users`, `auth.identities` y `public` con `pg_restore --data-only`.
