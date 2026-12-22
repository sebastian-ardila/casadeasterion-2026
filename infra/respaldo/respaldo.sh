#!/usr/bin/env bash
# Copia diaria de Casa de Asterión: base de datos e imágenes, a un bucket privado.
# Leer la base cada día también evita que Supabase Free pause el proyecto.
# No imprime datos de clientes: solo conteos y tamaños.
#
# Variables: PGHOST PGPORT PGUSER PGPASSWORD PGDATABASE, SUPABASE_URL,
#            CLAVE_PUBLICA (la clave anon) y BUCKET.
set -euo pipefail
: "${PGHOST:?}" "${PGUSER:?}" "${PGPASSWORD:?}" "${SUPABASE_URL:?}" "${CLAVE_PUBLICA:?}" "${BUCKET:?}"
export PGSSLMODE="${PGSSLMODE:-require}" PGCONNECT_TIMEOUT=20
TMP="$(mktemp -d)"; trap 'rm -rf "$TMP"' EXIT
sql() { psql -X -qAt -v ON_ERROR_STOP=1 -c "$1"; }

# El pooler de Supabase puede recordar la clave anterior un momento después de rotarla.
for intento in 1 2 3 4 5 6; do
  if sql "select 1" >/dev/null 2>"$TMP/conexion"; then break; fi
  if [ "$intento" -eq 6 ]; then cat "$TMP/conexion" >&2; exit 1; fi
  echo "sin conexión, intento $intento"; sleep 10
done

# 1. Base de datos. Las sesiones y tokens no se copian: caducan y son sensibles.
dump="$TMP/base.dump"
pg_dump --format=custom --no-owner \
  --schema=public --schema=auth --schema=storage \
  --exclude-table-data='auth.sessions' --exclude-table-data='auth.refresh_tokens' \
  --exclude-table-data='auth.flow_state' --exclude-table-data='auth.one_time_tokens' \
  --exclude-table-data='auth.mfa_amr_claims' --exclude-table-data='auth.audit_log_entries' \
  --file="$dump"

# Una copia que no se puede leer, o sin libros ni pedidos, no es una copia.
for tabla in books purchase_intents subscribers; do
  origen="$(sql "select count(*) from public.$tabla")"
  copia="$(pg_restore --data-only --schema=public --table="$tabla" --file=- "$dump" |
    awk '/^COPY /{d=1;next} /^\\\.$/{d=0} d{n++} END{print n+0}')"
  echo "$tabla: $origen filas en la base, $copia en la copia"
  # Puede entrar una fila mientras corre: la copia no debe tener menos que lo esperado
  if [ "$origen" -gt 0 ] && [ "$copia" -eq 0 ]; then echo "ERROR: $tabla vacía en la copia" >&2; exit 1; fi
  if [ $((origen - copia)) -gt 5 ]; then echo "ERROR: faltan filas de $tabla" >&2; exit 1; fi
done
clave="base/$(date -u +%Y/%m/%d-%H%M%S).dump"
aws s3 cp --only-show-errors "$dump" "s3://$BUCKET/$clave"
echo "base: $(wc -c <"$dump" | tr -d ' ') bytes en $clave"

# 2. Imágenes: solo las que todavía no están en el bucket.
sql "select o.bucket_id || '/' || o.name from storage.objects o
     join storage.buckets b on b.id = o.bucket_id where b.public" | LC_ALL=C sort >"$TMP/hay"
aws s3api list-objects-v2 --bucket "$BUCKET" --prefix archivos/ --query 'Contents[].[Key]' --output text |
  sed -n 's#^archivos/##p' | LC_ALL=C sort >"$TMP/tengo"
LC_ALL=C comm -23 "$TMP/hay" "$TMP/tengo" >"$TMP/faltan"
fallos=0
while IFS= read -r ruta; do
  url="$(printf '%s' "$ruta" | jq -sRr '@uri | gsub("%2F"; "/")')"
  if curl -fsS --retry 2 --max-time 60 -o "$TMP/archivo" "$SUPABASE_URL/storage/v1/object/public/$url" &&
    aws s3 cp --only-show-errors "$TMP/archivo" "s3://$BUCKET/archivos/$ruta"; then :; else fallos=$((fallos + 1)); fi
done <"$TMP/faltan"
echo "imágenes: $(wc -l <"$TMP/hay" | tr -d ' ') en total, $(wc -l <"$TMP/faltan" | tr -d ' ') nuevas, $fallos con error"

# 3. Actividad: unas lecturas por la API pública, como haría un visitante.
for tabla in books authors posts categories collections; do
  curl -fsS --max-time 20 -o /dev/null -H "apikey: $CLAVE_PUBLICA" \
    "$SUPABASE_URL/rest/v1/$tabla?select=id&limit=1" || fallos=$((fallos + 1))
done

echo "tamaño de la base: $(sql "select pg_size_pretty(pg_database_size(current_database()))") (límite de Free: 500 MB)"
[ "$fallos" -eq 0 ] || { echo "ERROR: $fallos fallos; la base sí quedó copiada" >&2; exit 1; }
echo "listo"
