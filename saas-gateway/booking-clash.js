/**
 * Два гостя бронируют один стол в одну секунду: каждый проверил, что стол
 * свободен, и записал свою бронь. Решает сервер — он пишет по очереди: второй
 * получает «стол только что заняли» и выбирает другой. Кассу не трогаем: у неё
 * бронь могла ждать связи, а хостес видит оба имени и решает сам.
 */
const ms = (t) => (t && typeof t.toMillis === "function" ? t.toMillis() : NaN);
const BUSY = ["new", "confirmed"]; // как ReservationStatus.blocksTable в кассе

function span(r) {
  const from = ms(r.startTime);
  const min = Number(r.durationMinutes);
  return [from, from + (min > 0 ? min : 90) * 60000];
}

/** Стол этой новой брони гостя уже занят другой бронью на то же время. */
function bookingClash(store, auth, path, before, after) {
  const m = /^(tenants\/[^/]+\/reservations)\/[^/]+$/.exec(path);
  if (!m || before !== undefined || !after || !after.tableId || after.clientUid !== (auth && auth.uid)) return false;
  const [from, to] = span(after);
  if (!(to > from)) return false;
  return store.runSpec({ col: m[1], filters: [["tableId", "==", String(after.tableId)]] }).some((p) => {
    const r = store.raw(p);
    if (p === path || !BUSY.includes(r.status)) return false;
    const [a, b] = span(r);
    return a < to && b > from;
  });
}

module.exports = { bookingClash };
