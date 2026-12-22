#!/usr/bin/env bash
# Instala (o actualiza) la copia diaria. Se puede repetir: rota la clave cada vez.
# Requisitos: migración 0049 aplicada, `supabase login`, y AWS CLI con la cuenta de la editorial.
# Uso: CORREO=alguien@ejemplo.com bash infra/respaldo/instalar.sh
set -euo pipefail
: "${CORREO:?Falta CORREO: recibe el aviso si una copia falla}"
REF=ebseegzxfrvblpwhpmhr
REGION=us-east-1
export AWS_PAGER=""
CUENTA="$(aws sts get-caller-identity --query Account --output text)"
BUCKET="casadeasterion-respaldo-$CUENTA"
AQUI="$(cd "$(dirname "$0")" && pwd)"
umask 077
TMP="$(mktemp -d)"
trap 'rm -f "$TMP/clave" "$TMP/rol.sql" "$TMP/anon" "$TMP/param.json"; rmdir "$TMP"' EXIT

# Host del pooler en modo sesión (Connect > Session pooler en el panel de Supabase).
# La conexión directa de Supabase es solo IPv6 y CodeBuild no la alcanza.
: "${PGHOST:?Falta PGHOST: el host del Session pooler}"

guardar() { # nombre, archivo con el valor: nunca pasa por la línea de comandos
  jq -n --arg n "/casadeasterion/respaldo/$1" --rawfile v "$2" \
    '{Name:$n,Value:$v,Type:"SecureString",Overwrite:true}' >"$TMP/param.json"
  aws ssm put-parameter --region "$REGION" --cli-input-json "file://$TMP/param.json" >/dev/null
}

openssl rand -hex 32 | tr -d '\n' >"$TMP/clave"
printf "alter role respaldo with login password '%s';" "$(cat "$TMP/clave")" >"$TMP/rol.sql"
supabase db query --linked --project-ref "$REF" -f "$TMP/rol.sql" >/dev/null
supabase projects api-keys --project-ref "$REF" --output json 2>/dev/null |
  jq -jr '(if type=="array" then . else .keys end) | map(select(.name=="anon"))[0].api_key // empty' >"$TMP/anon"
[ -s "$TMP/anon" ] || { echo "No encontré la clave anon" >&2; exit 1; }
guardar clave "$TMP/clave"
guardar anon "$TMP/anon"

aws cloudformation deploy --region "$REGION" --stack-name casadeasterion-respaldo \
  --template-file "$AQUI/plantilla.yaml" --capabilities CAPABILITY_IAM --no-fail-on-empty-changeset \
  --parameter-overrides Bucket="$BUCKET" Correo="$CORREO" PgHost="$PGHOST" \
  PgUsuario="respaldo.$REF" SupabaseUrl="https://$REF.supabase.co"
aws s3 cp --only-show-errors "$AQUI/respaldo.sh" "s3://$BUCKET/codigo/respaldo.sh"
aws codebuild start-build --region "$REGION" --project-name casadeasterion-respaldo --query build.id --output text
echo "Primera copia iniciada. Confirma el correo de suscripción de AWS para recibir avisos."
