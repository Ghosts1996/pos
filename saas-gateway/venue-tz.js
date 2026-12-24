"use strict";
// Часовой пояс заведения. Владелец выбирает его в кабинете — он лежит в
// settings/general, а в самом документе заведения с создания стоит Москва.
// Доставка, киоск, график смен, бот и другие модули читают документ и считали
// часы работы по Москве. Держим документ в согласии с настройкой.

const validTz = (tz) => {
  try { new Intl.DateTimeFormat("ru", { timeZone: tz }); return true; } catch (_) { return false; }
};

/** Перенести выбранный пояс в документы заведений. → сколько поправили. */
async function syncTimezones(db) {
  const snap = await db().collection("tenants").get();
  let fixed = 0;
  for (const d of snap.docs) {
    const t = d.data() || {};
    if (t.status === "deleted") continue;
    const g = await d.ref.collection("settings").doc("general").get();
    const tz = String((g.exists && (g.data() || {}).timezone) || "");
    if (!tz || tz === t.timezone || !validTz(tz)) continue;
    await d.ref.update({ timezone: tz });
    fixed++;
  }
  return fixed;
}

module.exports = { syncTimezones };
