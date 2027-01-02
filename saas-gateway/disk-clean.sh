#!/bin/bash
# Уборка диска: удаляет только то, что заново появится само или уже никому не
# нужно. Запускают: каждую ночь — таймер zalpos-clean, при обновлении —
# update-server.sh, когда место кончается — сторож self-heal.sh.
#
# Никогда не трогает: данные и базы, резервные копии, фото и вложения, Docker,
# nginx, собранную карту, действующие сборки приложений (их старые версии
# убирает сам сервер — sweepTenantBuilds).
#
#   disk-clean.sh [--quiet]     # --quiet — писать, только если что-то убрано
# CLEAN_ROOT — другой корень (для теста): системные команды тогда не зовутся.
set -u
R="${CLEAN_ROOT:-}"
REPO="$(cd "$(dirname "$0")/.." && pwd)"
QUIET=0; [[ "${1:-}" == "--quiet" ]] && QUIET=1

free_mb() { [[ -n "${CLEAN_FREE_MB:-}" ]] && echo "$CLEAN_FREE_MB" || df -Pm "${R:-/}" | awk 'NR==2 {print $4}'; }
used_kb() { df -Pk "${R:-/}" | awk 'NR==2 {print $3}'; }
said=""
note() { said+="  $*"$'\n'; }
system() { [[ -z "$R" ]]; }

before=$(used_kb)
# Мало места — убираем смелее (те же виды мусора, только свежее).
tight=0; (( $(free_mb) < 4096 )) && tight=1

# Журнал systemd: обычно до 200 МБ и месяца, в тесноте — до 50 МБ.
if system; then
  if (( tight )); then journalctl --vacuum-size=50M >/dev/null 2>&1; else journalctl --vacuum-size=200M --vacuum-time=30d >/dev/null 2>&1; fi
  # Скачанные пакеты apt и npm: нужны только в момент установки.
  apt-get clean >/dev/null 2>&1
  npm cache clean --force >/dev/null 2>&1
fi

# Прокрученные и сжатые журналы: старше двух недель, в тесноте — двух дней.
days=14; (( tight )) && days=2
find "$R/var/log" -xdev -type f \( -name '*.gz' -o -name '*.[0-9]' -o -name '*.old' \) -mtime +$days -delete 2>/dev/null

# Свои журналы ZalPOS: больше 50 МБ — остаются последние 5 МБ.
for f in "$R"/var/log/zalpos-*.log; do
  [[ -f "$f" ]] || continue
  if (( $(stat -c %s "$f") > 52428800 )); then
    tail -c 5242880 "$f" > "$f.cut" && cat "$f.cut" > "$f" && rm -f "$f.cut" && note "журнал ${f#"$R"} укорочен до 5 МБ"
  fi
done

# Временные файлы крупнее 1 МБ, которые не открывали неделю (в тесноте — день).
age=7; (( tight )) && age=1
find "$R/tmp" "$R/var/tmp" -xdev -type f -size +1M -atime +$age -not -path '*/systemd-private-*' -delete 2>/dev/null

# Недоделанное: сборка сайта, выгрузка копии или загрузка файла оборвалась.
# Живая такая папка существует минуты, старше суток — брошенная.
while IFS= read -r d; do
  rm -rf -- "$d" && note "убрано брошенное: ${d#"$R"}"
done < <(find "$R/opt" "$R/var/tmp" -xdev -maxdepth 1 -type d \( -name '.zalpos-site.??????' -o -name 'zalpos-offsite.??????' \) -mtime +0 2>/dev/null)
find "$R/opt/saas-gateway/tenant-builds" -xdev -type f -name '.upload.??????' -mtime +0 -delete 2>/dev/null

# Карта: остатки прерванной сборки — только когда она не идёт.
map_running() {
  system || return 1
  [[ "$(systemctl show -p ActiveState --value zalpos-map.service 2>/dev/null)" =~ ^(active|activating|reloading|deactivating)$ ]] || pgrep -f 'map-build.js' >/dev/null 2>&1
}
M="$R/opt/zalpos-maps"
if [[ -d "$M" ]] && ! map_running; then
  rm -rf "$M/work" 2>/dev/null
  find "$M" -maxdepth 1 -type f \( -name '*.new' -o -name '*.part' -o -name '*.tmp' -o -name 'dry.pmtiles' \) -delete 2>/dev/null
fi

if system; then
  # Старые выключенные версии snap-пакетов.
  if command -v snap >/dev/null 2>&1; then
    while read -r n r; do
      snap remove "$n" --revision="$r" >/dev/null 2>&1 && note "snap: убрана старая версия $n ($r)"
    done < <(snap list --all 2>/dev/null | awk '/disabled/ {print $1, $3}')
  fi
  # История git в папке обновления: в тесноте сжимаем полностью, бережно к памяти.
  if (( tight )); then
    nice -n 15 git -C "$REPO" -c pack.threads=1 -c pack.windowMemory=64m gc --prune=now --quiet >/dev/null 2>&1
  else
    git -C "$REPO" gc --auto --quiet >/dev/null 2>&1
  fi
fi

got=$(( (before - $(used_kb)) / 1024 )); (( got < 0 )) && got=0
if (( ! QUIET || got >= 5 )) || [[ -n "$said" ]]; then
  printf '%s' "$said"
  echo "  $(date '+%F %H:%M') освобождено: ${got} МБ, свободно: $(free_mb) МБ$( (( tight )) && echo ' (места мало — убрано и более свежее)')"
fi
exit 0
