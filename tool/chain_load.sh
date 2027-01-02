#!/bin/bash
# «Пятница» у сети: 7 точек по 20 сотрудников разом на настоящем сервере.
#   bash tool/chain_load.sh            VENUES=7 STAFF=20 ROUNDS=6 SEED=1
# Сервер — на одном ядре, как у нас; сверка — tool/chain_load_test.dart.
set -u
cd "$(dirname "$0")/.."
export VENUES=${VENUES:-7} STAFF=${STAFF:-20} ROUNDS=${ROUNDS:-6} SEED=${SEED:-1} STAND_PORT=${STAND_PORT:-8141}
LOG=$(mktemp)
taskset -c 0 node tool/chain_load_stand.js > "$LOG" 2>&1 & S=$!
trap 'kill $S 2>/dev/null' EXIT
for _ in $(seq 60); do grep -q ГОТОВ "$LOG" && break; sleep 0.5; done
flutter test --dart-define=SAAS_MODE=true --dart-define=SAAS_GATEWAY_URL="http://127.0.0.1:$STAND_PORT" tool/chain_load_test.dart; rc=$?
echo "журнал сервера:"; grep -v "ГОТОВ" "$LOG" | sort | uniq -c | sort -rn | cut -c1-220 | head -12
exit $rc
