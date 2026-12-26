#!/bin/bash
# Пределы nginx: защита от перегрузки ещё до нашей программы. От root:
#
#   bash /root/pos-deploy/saas-gateway/nginx-limits.sh          # включить
#   bash /root/pos-deploy/saas-gateway/nginx-limits.sh --off    # убрать
#
# Что делает:
#   * с одного адреса — не больше 100 запросов в секунду (запас — 1000 разом)
#     и 400 одновременных соединений, сверх — ответ 429. Это мягче, чем щит
#     шлюза (shield.js, 2000 в минуту): кассы заведения, гости одного Wi-Fi и
#     мобильный оператор с общим адресом сюда не упираются;
#   * запрос, который «капает» по байту, не держит соединение: заголовки —
#     20 с, пауза в теле — 30 с (ответы и поток данных касс это не задевает);
#   * всего соединений — 4096 (в Ubuntu 768: каждая касса и каждый открытый
#     телефон гостя держат по соединению, и один адрес занял бы все).
#
# Настройки сайта, API и заведений не переписывает: пределы — в своём файле,
# в nginx.conf меняется только число соединений. Перед правкой — копия; nginx
# не принял или сайт ответил иначе, чем до правки, — возвращает как было.
# Обновление сервера (update-server.sh) этот файл не запускает.
set -euo pipefail

DIR="${NGINX_DIR:-/etc/nginx}"
CONF="$DIR/conf.d/00-zalpos-limits.conf"
MAIN="$DIR/nginx.conf"
BACKUP="${BACKUP_DIR:-/root}/nginx-backup-$(date +%Y%m%d-%H%M%S)"
URLS="${CHECK_URLS:-https://zalpos.ru/ https://pii.zalpos.ru/saas/health}"
TOTAL=4096
FILES=16384

die() { echo; echo "ОШИБКА: $*" >&2; exit 1; }
ngt() { nginx -t -c "$MAIN" 2>&1; }
reload() { if [[ -n "${RELOAD_CMD:-}" ]]; then $RELOAD_CMD; else systemctl reload nginx; fi; }
# Ответы адресов подряд: «200 200». Пробуем несколько раз: nginx применяет
# настройки не мгновенно, а одиночный обрыв сети — не повод откатываться.
codes() {
  local u c out=""
  for u in $URLS; do
    for _ in 1 2 3; do
      c="$(curl -s -o /dev/null -w '%{http_code}' --max-time 15 "$u" || true)"
      [[ "$c" == 200 ]] && break
      sleep 2
    done
    out="$out$c "
  done
  echo "${out% }"
}

[[ $EUID -eq 0 ]] || die "запустите от root"
command -v nginx >/dev/null || die "nginx не установлен"
[[ -f "$MAIN" ]] || die "не нашёл $MAIN"
ngt >/dev/null || die "в нынешних настройках nginx уже есть ошибка — ничего не менял: nginx -t"

before="$(codes)"
[[ "$before" =~ ^200(\ 200)*$ ]] || die "сайт или API сейчас отвечают не как обычно ($before) — ничего не менял"

mkdir -p "$BACKUP"
cp -a "$MAIN" "$BACKUP/nginx.conf"
[[ -f "$CONF" ]] && cp -a "$CONF" "$BACKUP/limits.conf"
echo "копия настроек nginx: $BACKUP"

restore() {
  cp -a "$BACKUP/nginx.conf" "$MAIN"
  if [[ -f "$BACKUP/limits.conf" ]]; then cp -a "$BACKUP/limits.conf" "$CONF"; else rm -f "$CONF"; fi
  if ngt >/dev/null; then reload || true; fi
}
# Любой выход до «ok» — ошибка команды, Ctrl+C, свой die — возвращает настройки.
ok=0
trap '[[ $ok == 1 ]] || { restore; echo "вернул настройки nginx как было" >&2; }' EXIT
trap 'exit 130' INT TERM

if [[ "${1:-}" == "--off" ]]; then
  rm -f "$CONF"
else
  # Свои адреса (проверки сторожа, запросы сервера к самому себе) — без предела.
  own=""
  for ip in $(hostname -I 2>/dev/null || true); do own="$own    $ip 0;"$'\n'; done
  cat > "$CONF" <<CONFEOF
# Пределы на адрес посетителя — создано nginx-limits.sh, руками не править.
geo \$zalpos_guest {
    default 1;
    127.0.0.0/8 0;
    ::1 0;
$own}

# IPv6: у одного человека целая сеть /64 — считаем её одним адресом.
map \$remote_addr \$zalpos_addr {
    default \$binary_remote_addr;
    "~^(?<zalpos_net>[0-9a-f]+:[0-9a-f]+:[0-9a-f]+:[0-9a-f]+):" \$zalpos_net;
}

# Пустой ключ — предела нет.
map \$zalpos_guest \$zalpos_key {
    default \$zalpos_addr;
    0 "";
}

limit_req_zone \$zalpos_key zone=zalpos_req:10m rate=100r/s;
limit_conn_zone \$zalpos_key zone=zalpos_conn:10m;
limit_req zone=zalpos_req burst=1000 nodelay;
limit_conn zalpos_conn 400;
limit_req_status 429;
limit_conn_status 429;

client_header_timeout 20s;
client_body_timeout 30s;
CONFEOF
  now="$(grep -Eo '^[[:space:]]*worker_connections[[:space:]]+[0-9]+' "$MAIN" | grep -Eo '[0-9]+$' | head -1 || true)"
  if [[ -n "$now" ]] && (( now < TOTAL )); then
    sed -i -E "s/^([[:space:]]*worker_connections[[:space:]]+)[0-9]+/\1$TOTAL/" "$MAIN"
    # Файлов на процесс нужно вдвое больше: посетитель + соединение со шлюзом.
    grep -Eq '^[[:space:]]*worker_rlimit_nofile' "$MAIN" || sed -i -E "0,/^[[:space:]]*worker_processes[^;]*;/s//&\nworker_rlimit_nofile $FILES;/" "$MAIN"
    echo "соединений всего: было $now, стало $TOTAL"
  fi
fi

if ! out="$(ngt)"; then
  echo "$out" >&2
  die "nginx не принял настройку"
fi
reload || die "nginx не перечитал настройки"
sleep 2
after="$(codes)"
if [[ "$after" != "$before" ]]; then
  die "после правки ответы стали другими ($before → $after)"
fi
ok=1

if [[ "${1:-}" == "--off" ]]; then
  echo "Готово: пределы убраны, сайт и API отвечают ($after)."
else
  echo "Готово: пределы включены, сайт и API отвечают ($after)."
  echo "Кого они остановили, видно в /var/log/nginx/error.log (слова «limiting»)."
  echo "Убрать: bash $0 --off"
fi
