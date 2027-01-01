#!/bin/bash
# Приём готовых файлов от GitHub (forced-command ключей доставки, см.
# saas/README.md) и от pull-github.js. Ставит update-server.sh под двумя именами:
#   deploy-tenant-apk.sh — "<заведение> <сборка> [размер]"
#   deploy-public-apk.sh — "[размер]", касса для сайта
# Файл подменяется целиком и только если пришёл весь: связь рвётся посреди
# передачи, и раньше обрезанный файл ложился на место готового.
set -euo pipefail
if [[ "$(basename "$0")" == deploy-public-apk.sh ]]; then
  SIZE="${SSH_ORIGINAL_COMMAND:-}"
  DIR="${PUBLIC_DIR:-/var/www/downloads}"; FILE=hookah-pos-public.apk; OWNER=""
else
  # Только буквы и цифры, чтобы путь нельзя было подменить.
  read -r TENANT_ID JOB_ID SIZE <<< "${SSH_ORIGINAL_COMMAND:-}"
  [[ "$TENANT_ID" =~ ^[A-Za-z0-9]+$ ]] || { echo "bad tenant id" >&2; exit 2; }
  [[ "$JOB_ID" =~ ^[A-Za-z0-9]+$ ]] || { echo "bad job id" >&2; exit 2; }
  DIR="${BUILDS_DIR:-/opt/saas-gateway/tenant-builds}/$TENANT_ID"; FILE="$JOB_ID.apk"; OWNER=saas-gateway
fi
[[ "$SIZE" =~ ^[0-9]{0,12}$ ]] || { echo "bad size" >&2; exit 2; }
mkdir -p "$DIR"
find "$DIR" -maxdepth 1 -name '.upload.*' -mmin +120 -delete
TMP=$(mktemp "$DIR/.upload.XXXXXX")
trap 'rm -f "$TMP"' EXIT
cat > "$TMP"
GOT=$(stat -c %s "$TMP")
if [[ -n "$SIZE" && "$GOT" != "$SIZE" ]]; then echo "пришло $GOT из $SIZE байт" >&2; exit 75; fi
# Файл отдаёт nginx от своего пользователя; снаружи он доступен только
# по одноразовой ссылке сервера.
chmod 644 "$TMP"
mv "$TMP" "$DIR/$FILE"
[[ -z "$OWNER" ]] || { chown -R "$OWNER:$OWNER" "$DIR" 2>/dev/null || [[ -n "${BUILDS_DIR:-}" ]]; }
chmod 755 "$DIR"
