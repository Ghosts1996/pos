#!/bin/bash
# Шаги выкладки для .github/workflows/server-deploy.yml.
#   push    — обновить сервер; net=ok|down|off — в $GITHUB_OUTPUT
#   verify  — сервер отвечает новой версией, схема данных перенесена
#   outside — сайт, блог, инструкция и API открываются снаружи
# Тест — saas-gateway/test.server-deploy.js.
set -euo pipefail

push() {
  # Проверка запасного пути: не заходим, сервер должен обновиться сам (pull-github.js).
  if [[ "${MSG:-}" == *"[server pull]"* ]]; then
    echo "::notice::Сервер заберёт эту версию сам."
    echo "net=off" >> "$GITHUB_OUTPUT"
    return 0
  fi
  if [ -z "${SSH_KEY:-}" ]; then
    echo "::warning::Автообновление сервера не настроено: нет секрета SERVER_DEPLOY_KEY. Обновить вручную на сервере: bash /root/pos-deploy/saas-gateway/update-server.sh"
    echo "net=off" >> "$GITHUB_OUTPUT"
    return 0
  fi
  mkdir -p ~/.ssh
  printf '%s\n' "$SSH_KEY" > ~/.ssh/deploy_key
  chmod 600 ~/.ssh/deploy_key
  # Код 255 — нет соединения. Сеть не пускает к серверу отдельные машины
  # GitHub: с такой он не откроется и за 15 минут, а соседняя в ту же минуту
  # соединяется (01.01.2027). Поэтому здесь пробуем недолго, дальше берётся
  # машина с другим адресом. Повторный запуск обновления ничего не ломает.
  # Ставим ровно ту версию, что прошла автотесты: пока они шли, в ветку могли
  # слить следующую, ещё не проверенную. Код 2 — на сервере прежний скрипт
  # приёма, он знает только имя ветки.
  local tries=3 try code what="$BRANCH@$GITHUB_SHA"
  for try in $(seq 1 $tries); do
    code=0
    ssh -i ~/.ssh/deploy_key -o StrictHostKeyChecking=accept-new -o ServerAliveInterval=30 \
      -o ConnectTimeout=20 root@pii.zalpos.ru "$what" || code=$?
    if [ "$code" -eq 2 ] && [ "$what" != "$BRANCH" ]; then
      what="$BRANCH"; code=0
      ssh -i ~/.ssh/deploy_key -o StrictHostKeyChecking=accept-new -o ServerAliveInterval=30 \
        -o ConnectTimeout=20 root@pii.zalpos.ru "$what" || code=$?
    fi
    if [ "$code" -eq 0 ]; then echo "net=ok" >> "$GITHUB_OUTPUT"; return 0; fi
    [ "$code" -ne 255 ] && return "$code"
    if [ "$try" -lt "$tries" ]; then
      echo "Сервер не отвечает этой машине (попытка $try из $tries) — повтор через 15 с"
      sleep 15
    fi
  done
  echo "net=down" >> "$GITHUB_OUTPUT"
  if [ "${LAST:-}" = "1" ]; then
    echo "::error::Сервер не ответил четырём разным машинам GitHub — похоже, сбой у хостинга. Код в порядке: следующее обновление выложит всё само (или нажмите Re-run)."
    return 1
  fi
  echo "::notice::К серверу с этой машины не пройти — обновит другая."
}

verify() {
  # Схему сервер переносит через несколько секунд после запуска — ждём до 3 минут.
  # Сервер скачивает последнюю версию ветки: если за это время слили ещё
  # одно изменение, на сервере окажется более новая версия, которая уже
  # содержит нашу, — это тоже успех (сверка через GitHub compare).
  for i in $(seq 1 18); do
    got="$(curl -fsS --max-time 20 https://pii.zalpos.ru/saas/health || true)"
    echo "$got"
    ver="$(echo "$got" | sed -n 's/.*"version":"\([0-9a-f]\{7,40\}\)".*/\1/p')"
    if [ -n "$ver" ] && echo "$got" | grep -Eq '"vision":[1-9]'; then
      # Короткий хеш на сервере бывает длиннее 7 знаков — сверяем начало.
      if [ "${ver::7}" = "${GITHUB_SHA::7}" ]; then
        echo "Сервер обновлён, схема видеоконтроля перенесена"; exit 0
      fi
      st="$(curl -fsS --max-time 20 -H "Authorization: Bearer $GH_TOKEN" -H 'Accept: application/vnd.github+json' \
        "https://api.github.com/repos/$GITHUB_REPOSITORY/compare/$GITHUB_SHA...$ver" | jq -r .status 2>/dev/null || true)"
      if [ "$st" = "ahead" ] || [ "$st" = "identical" ]; then
        echo "На сервере уже более новая версия $ver (содержит ${GITHUB_SHA::7}) — обновление прошло"; exit 0
      fi
    fi
    sleep 10
  done
  echo "::error::Сервер не ответил версией ${GITHUB_SHA::7} со схемой видеоконтроля за 3 минуты"; exit 1
}

outside() {
  fail=0
  check() { # адрес, ожидаемый код, строка в ответе (необязательно)
    body="$(mktemp)"
    # Сеть хостинга может моргнуть — до 3 попыток с паузой 20 с.
    for n in 1 2 3; do
      code="$(curl -sS -o "$body" -w '%{http_code}' --max-time 30 "${@:4}" "$1" || echo 000)"
      [ "$code" = "$2" ] && break
      [ "$n" -lt 3 ] && sleep 20
    done
    if [ "$code" != "$2" ]; then echo "::error::$1 → $code (ждали $2)"; fail=1; return; fi
    if [ -n "$3" ] && ! grep -q "$3" "$body"; then echo "::error::$1 — нет «$3»"; fail=1; return; fi
    echo "ок $code $1"
  }
  check https://zalpos.ru/ 200 'ZalPOS'
  check https://zalpos.ru/blog/ 200 'Блог'
  check https://zalpos.ru/guide/videokontrol-kassy-i-rkn/ 200 'Роскомнадзор'
  check https://zalpos.ru/llms.txt 200 'ZalPOS'
  check https://pii.zalpos.ru/saas/vision/sign 200 'видеоконтроль'
  check https://pii.zalpos.ru/saas/vision/sign.svg 200 'видеоконтроль'
  # Вход событий камер: неизвестный адрес — 404, не JSON (картинка) — 415, без входа — 401.
  check https://pii.zalpos.ru/saas/api/v1/vision/inbound/AAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA 404 '' -X POST -H 'Content-Type: application/json' --data '{"event":"test"}'
  check https://pii.zalpos.ru/saas/api/v1/vision/inbound/AAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA 415 '' -X POST -H 'Content-Type: image/jpeg' --data 'x'
  check https://pii.zalpos.ru/saas/vision 401 '' -X POST -H 'Content-Type: application/json' --data '{"tenantId":"t1","action":"get"}'
  exit $fail
}

case "${1:-}" in
  push | verify | outside) "$1" ;;
  *) echo "push | verify | outside" >&2; exit 2 ;;
esac
