#!/bin/bash
# Отдать готовый файл нашему серверу:
#   deliver.sh "<заведение> <сборка>" файл | "publicdemo <имя>" файл | "public kassa" файл
#
# Часть машин GitHub не может соединиться с сервером вообще, а сам сервер до
# GitHub достаёт всегда. Поэтому не достучались — файл шифруется и остаётся
# артефактом запуска (следующий шаг workflow), а сервер забирает его сам в
# течение пары минут (saas-gateway/pull-github.js).
#   SSH_KEY, SSH_HOST — ключ и адрес; HANDOFF_KEY — BUILD_CALLBACK_SECRET
#   HANDOFF_ONLY=true — сразу запасной путь (проверка)
#   → handoff, file в $GITHUB_OUTPUT, если файл должен забрать сервер
# Тест — saas-gateway/test.pull-github.js.
set -euo pipefail
target="$1"; file="$2"
[[ "$target" =~ ^[A-Za-z0-9]{1,64}\ [A-Za-z0-9]{1,64}$ ]] || { echo "::error::Непонятно, куда доставлять"; exit 2; }
size="$(wc -c < "$file" | tr -d ' ')"
host="${SSH_HOST:-pii.zalpos.ru}"

if [ -z "${SSH_KEY:-}" ]; then echo "::error::Нет ключа доставки (см. saas/README.md, «Сборки приложений»)"; exit 1; fi
if [ "${HANDOFF_ONLY:-}" != "true" ]; then
  mkdir -p ~/.ssh
  key=~/.ssh/deliver_key
  (umask 077; printf '%s\n' "$SSH_KEY" > "$key")
  try=1
  while [ "$try" -le 2 ]; do
    # Размер — чтобы сервер не принял файл, оборванный на середине.
    if [ "$target" = "public kassa" ]; then cmd="$size"; else cmd="$target${size:+ $size}"; fi
    code=0
    timeout 900 ssh -i "$key" -o BatchMode=yes -o StrictHostKeyChecking=accept-new -o ConnectTimeout=20 \
      -o ServerAliveInterval=15 -o ServerAliveCountMax=4 root@"$host" "$cmd" < "$file" || code=$?
    if [ "$code" -eq 0 ]; then echo "Файл на сервере ($size байт)"; exit 0; fi
    # Прежний приёмник на сервере размера не знает и отвечает отказом — шлём без него.
    if [ "$code" -eq 1 ] && [ -n "$size" ]; then size=""; continue; fi
    # 255 — нет связи, 124 — зависла, 75 — пришёл не весь файл.
    case "$code" in 255|124|75) ;; *) echo "::error::Сервер не принял файл (код $code)"; exit "$code" ;; esac
    echo "Связь с сервером не удалась (код $code), попытка $try из 2"
    try=$((try + 1)); [ "$try" -le 2 ] && sleep 10
  done
fi
out="${RUNNER_TEMP:-/tmp}/handoff.bin"
node "$(dirname "$0")/handoff.js" "$target" "$file" "$out"
{ echo "handoff=handoff-${target// /-}-${GITHUB_RUN_ATTEMPT:-1}"; echo "file=$out"; } >> "$GITHUB_OUTPUT"
echo "::notice::К серверу с этой машины не пройти — файл остаётся на GitHub, сервер заберёт его сам."
