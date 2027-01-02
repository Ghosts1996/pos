#!/bin/bash
# Автообновление сервера: GitHub Actions (.github/workflows/server-deploy.yml)
# после каждого пуша заходит по SSH и запускает этот скрипт.
#
# Ставится как /usr/local/bin/zalpos-auto-deploy.sh и работает ТОЛЬКО как
# forced-command ключа (authorized_keys: command="…",restrict — см.
# setup-auto-deploy.sh): этим ключом нельзя получить shell или выполнить
# свою команду — только обновить код из GitHub и перезапустить сервисы.
# Единственное, что передаёт GitHub, — имя ветки и, через «@», версия,
# прошедшая автотесты («production@<sha>»); и то и другое проверяется.
set -euo pipefail

REPO=/root/pos-deploy
BRANCH="${SSH_ORIGINAL_COMMAND:-}"
if [[ "$BRANCH" =~ ^([A-Za-z0-9._/-]{1,100})@([0-9a-f]{40})$ ]]; then
  BRANCH="${BASH_REMATCH[1]}"
  ZAL_SHA="${BASH_REMATCH[2]}"
fi
[[ "$BRANCH" =~ ^[A-Za-z0-9._/-]{1,100}$ ]] || { echo "ожидается имя ветки" >&2; exit 2; }

# Два пуша подряд — обновления по очереди, а не одновременно.
exec 9>/var/lock/zalpos-auto-deploy.lock
flock -w 900 9

cd "$REPO"
# Репозиторий закрытый — код скачивается с токеном GITHUB_PAT из
# /etc/saas-gateway.env (у токена должно быть право Contents: Read).
# Без токена или если он не подошёл — обычный fetch, как у открытого.
PAT=$(grep -m1 '^GITHUB_PAT=' /etc/saas-gateway.env 2>/dev/null | cut -d= -f2- | tr -d "\"' \r" || true)
if [[ -n "$PAT" ]] && git -c "http.https://github.com/.extraheader=AUTHORIZATION: basic $(printf 'x-access-token:%s' "$PAT" | base64 -w0)" \
     fetch --quiet origin "$BRANCH" 2>/dev/null; then
  echo "код скачан с токеном"
else
  git fetch --quiet origin "$BRANCH"
fi
unset PAT
# Какую версию ставим: ровно ту, что прошла тесты; не названа — конец ветки.
TARGET=$(git rev-parse FETCH_HEAD)
if [[ "${ZAL_SHA:-}" =~ ^[0-9a-f]{40}$ ]]; then
  git merge-base --is-ancestor "$ZAL_SHA" "$TARGET" || { echo "версии ${ZAL_SHA:0:8} нет в ветке" >&2; exit 4; }
  TARGET=$ZAL_SHA
fi
# GitHub мог долго не соединяться, а сервер за это время обновился сам.
MARK=/var/lib/zalpos/deployed
if [[ "$(cat "$MARK" 2>/dev/null)" == "$TARGET" && -n "$(find "$MARK" -mmin -30)" ]]; then
  echo "версия ${TARGET:0:8} уже стоит, обновлена только что"
  exit 0
fi
# Задачи GitHub идут по очереди и могут опоздать: на старую версию не возвращаемся.
HAVE=$(cat "$MARK" 2>/dev/null || true)
if [[ -n "${ZAL_SHA:-}" && "$HAVE" =~ ^[0-9a-f]{40}$ && "$HAVE" != "$TARGET" ]] && git merge-base --is-ancestor "$TARGET" "$HAVE" 2>/dev/null; then
  echo "на сервере уже более новая версия ${HAVE:0:8} — ${TARGET:0:8} в ней есть"
  exit 0
fi
# Что стояло до нас: упадёт обновление — сервер не сочтёт новую версию поставленной.
[[ -f "$MARK" ]] || { mkdir -p "$(dirname "$MARK")"; git rev-parse HEAD > "$MARK"; }
# Копия на сервере — точное состояние ветки из GitHub (правок руками в
# ней нет: настройки лежат в /etc, а не в репозитории). FETCH_HEAD, а не
# origin/<ветка>: копия могла быть склонирована с одной веткой, и тогда
# origin/<ветка> не обновляется.
# -f: сборка сайта (build-blog) перезаписывает в копии сгенерированные
# страницы — без -f git отказывался обновляться («local changes would be
# overwritten», 23.12.2026). Неотслеживаемые файлы (state/, данные) -f не трогает.
git checkout --quiet -f -B "$BRANCH" "$TARGET"
echo "код: $(git rev-parse --short HEAD) ($BRANCH)"

bash "$REPO/saas-gateway/update-server.sh"
mkdir -p /var/lib/zalpos && echo "$TARGET" > "$MARK"

# Свежая версия этого же скрипта — на следующий раз.
install -m 755 "$REPO/saas-gateway/auto-deploy.sh" /usr/local/bin/zalpos-auto-deploy.sh.new
sed -i "s#^REPO=.*#REPO=$REPO#" /usr/local/bin/zalpos-auto-deploy.sh.new
mv /usr/local/bin/zalpos-auto-deploy.sh.new /usr/local/bin/zalpos-auto-deploy.sh
