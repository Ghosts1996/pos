"use strict";
// Яндекс Еда и Купер (aggregators.js): ключи из кабинета, токен Яндекса,
// меню без табака/кальянов/алкоголя/весового, стоп-лист, заказ → заказ с
// собой на кассе (цены из меню, без ПДн, комментарий вычищен), повтор не
// дублирует, статус кассы → статус Яндекса, отмена агрегатором; Купер.
const fs = require("fs");
const os = require("os");
const path = require("path");
const http = require("http");
const dir = fs.mkdtempSync(path.join(os.tmpdir(), "agg-"));
const PORT = 8098;
Object.assign(process.env, {
  PORT: String(PORT), DATA_BACKEND: "local", AUTH_BACKEND: "own", DATA_DB_FILE: path.join(dir, "data.sqlite"), SUPPORT_DB_FILE: path.join(dir, "support-db.json"),
  AUTH_DB_FILE: path.join(dir, "auth.json"), BACKUP_DIR: path.join(dir, "backups"), DATA_AUTO_MIGRATE: "0", GITHUB_PAT: "",
  TELEGRAM_SECRET_KEY: process.env.TELEGRAM_SECRET_KEY || "agg-secret-key-0123456789abcdef0123",
});
const assert = require("assert/strict");
const server = require("./server.js");
const store = server.localDataStore();
const doc = (p) => store.collection(p.split("/").slice(0, -1).join("/")).doc(p.split("/").pop());
const set = (p, d) => doc(p).set(d);

function req(method, p, { token, body, raw, headers = {} } = {}) {
  const payload = raw !== undefined ? raw : body ? JSON.stringify(body) : undefined;
  return new Promise((resolve, reject) => {
    const r = http.request({ hostname: "127.0.0.1", port: PORT, path: p, method,
      headers: { "Content-Type": raw !== undefined ? "application/x-www-form-urlencoded" : "application/json",
        ...(payload !== undefined ? { "Content-Length": Buffer.byteLength(payload) } : {}),
        ...(token ? { Authorization: `Bearer ${token}` } : {}), ...headers } }, (res) => {
      let out = "";
      res.on("data", (c) => (out += c));
      res.on("end", () => { let j = null; try { j = JSON.parse(out); } catch (_) {} resolve({ status: res.statusCode, json: j, raw: out, type: res.headers["content-type"] }); });
    });
    r.on("error", reject);
    r.end(payload);
  });
}

(async () => {
  await new Promise((r) => setTimeout(r, 300));
  let failed = 0;
  try {
    const sign = async (email) => (await req("POST", "/auth/signup", { body: { email, password: "secret-123456" } })).json;
    const me = await sign("owner-a@test.ru");
    const other = await sign("other-a@test.ru");
    await set("tenants/a1", { name: "Пицца", status: "active", ownerUserId: me.uid, timezone: "Europe/Moscow" });
    await set(`tenantMembers/a1_${me.uid}`, { tenantId: "a1", userId: me.uid, role: "owner", status: "active" });
    await set("tenants/a1/meta/venueProfile", { deliveryEnabled: true });
    await set("tenants/a1/settings/orderCounter", { last: 7 });
    await set("tenants/a1/menuCategories/c1", { name: "Пицца", order: 1 });
    await set("tenants/a1/menuCategories/c2", { name: "Кальяны", kind: "hookah" });
    await set("tenants/a1/menuCategories/c3", { name: "Пиво" });
    await set("tenants/a1/menuItems/marg", { name: "Маргарита", price: 590, categoryId: "c1", weight: 450, modifierGroups: [{ name: "Борт", min: 0, max: 1, options: [{ name: "Сырный", price: 90 }] }] });
    await set("tenants/a1/menuItems/pep", { name: "Пепперони", price: 690, categoryId: "c1", available: false });
    await set("tenants/a1/menuItems/hook", { name: "Кальян", price: 1500, categoryId: "c2" });
    await set("tenants/a1/menuItems/beer", { name: "Пиво светлое", price: 300, categoryId: "c3" });
    await set("tenants/a1/menuItems/cheese", { name: "Сыр", price: 1290, categoryId: "c1", byWeight: true });

    // Кабинет: только владелец/админ, секрет — один раз.
    assert.equal((await req("POST", "/aggregatorLink", { token: other.idToken, body: { tenantId: "a1", kind: "yandex" } })).status, 403);
    let r = await req("POST", "/aggregatorLink", { token: me.idToken, body: { tenantId: "a1", kind: "yandex", action: "create" } });
    assert.equal(r.status, 200, r.raw);
    const { url, clientId, secret } = r.json;
    assert.ok(secret && clientId && url.endsWith(`/agg/yandex/${clientId}`));
    assert.equal((await req("POST", "/aggregatorLink", { token: me.idToken, body: { tenantId: "a1", kind: "yandex" } })).json.secret, "", "секрет второй раз не показываем");
    const base = `/agg/yandex/${clientId}`;

    // Токен Яндекса
    assert.equal((await req("POST", `${base}/security/oauth/token`, { raw: `client_id=${clientId}&client_secret=wrong&grant_type=client_credentials` })).status, 401);
    r = await req("POST", `${base}/security/oauth/token`, { raw: `client_id=${clientId}&client_secret=${secret}&grant_type=client_credentials&scope=read write` });
    assert.equal(r.status, 200, r.raw);
    const tok = r.json.access_token;
    assert.equal((await req("GET", `${base}/menu/${clientId}/composition`)).status, 401, "без токена — нельзя");

    // Меню и стоп-лист
    r = await req("GET", `${base}/menu/${clientId}/composition`, { token: tok });
    assert.equal(r.status, 200, r.raw);
    assert.deepEqual(r.json.items.map((i) => i.id).sort(), ["marg", "pep"], "без кальянов, алкоголя и весового");
    const marg = r.json.items.find((i) => i.id === "marg");
    assert.equal(marg.modifierGroups[0].modifiers[0].id, "marg~0~0");
    {
      // Обязательные поля и значения из описания Яндекс Еды (menu.composition.v2).
      assert.match(r.type, /^application\/vnd\.eats\.menu\.composition\.v2\+json/);
      for (const i of r.json.items) {
        assert.ok(["г", "мл", "g", "ml"].includes(i.measureUnit) && Number.isInteger(i.measure) && i.measure > 0, `${i.id}: ${i.measure} ${i.measureUnit}`);
        assert.ok(i.vat === undefined || i.vat >= 0, "отрицательных ставок НДС нет");
        for (const im of i.images) assert.match(im.hash, /^[0-9a-f]{40}$/);
      }
      const at = r.json.lastChange;
      assert.ok(Date.parse(at) > 0);
      r = await req("GET", `${base}/menu/${clientId}/composition`, { token: tok });
      assert.equal(r.json.lastChange, at, "меню то же — дата та же");
      await set("tenants/a1/menuItems/juice", { name: "Сок", price: 200, categoryId: "c1", weight: 0.33, weightUnit: "l", imageUrl: "https://x.ru/j.webp" });
      await new Promise((ok) => setTimeout(ok, 5));
      r = await req("GET", `${base}/menu/${clientId}/composition`, { token: tok });
      assert.notEqual(r.json.lastChange, at);
      const j = r.json.items.find((i) => i.id === "juice");
      assert.deepEqual([j.measure, j.measureUnit, j.images.length], [330, "мл", 1]);
      const link = (await req("POST", "/aggregatorLink", { token: me.idToken, body: { tenantId: "a1", kind: "yandex" } })).json;
      assert.deepEqual([link.menuCount, link.noMeasure, link.noPhoto], [3, 1, 2], "кабинет видит, где не указан выход и нет фото");
      await doc("tenants/a1/menuItems/juice").delete();
    }
    assert.deepEqual((await req("GET", `${base}/restaurants/availability`, { token: tok })).json, { places: [{ id: clientId, enabled: true }] });
    assert.deepEqual((await req("GET", `${base}/menu/${clientId}/promos`, { token: tok })).json, { promoItems: [] });
    assert.match((await req("GET", `${base}/restaurants`, { token: "x" })).json.reason, /expired/, "401 — как в описании, Яндекс возьмёт новый токен");
    r = await req("GET", `${base}/menu/${clientId}/availability`, { token: tok });
    assert.deepEqual(r.json.items, [{ itemId: "pep", stock: 0 }]);
    {
      const m = new Date(Date.now() + 3 * 3600e3);
      const min = m.getUTCHours() * 60 + m.getUTCMinutes();
      const w = (a, b) => ({ from: (min + a + 1440) % 1440, to: (min + b + 1440) % 1440, days: [1, 2, 3, 4, 5, 6, 7] });
      await set("tenants/a1/menuCategories/morning", { name: "Завтраки", serve: w(120, 240) });
      await set("tenants/a1/menuItems/kasha", { name: "Каша", price: 200, categoryId: "morning" });
      r = await req("GET", `${base}/menu/${clientId}/availability`, { token: tok });
      assert.deepEqual(r.json.items.map((i) => i.itemId).sort(), ["kasha", "pep"], "вне часов подачи — как в стопе");
      await set("tenants/a1/menuCategories/morning", { name: "Завтраки", serve: w(-60, 60) });
      r = await req("GET", `${base}/menu/${clientId}/availability`, { token: tok });
      assert.deepEqual(r.json.items.map((i) => i.itemId), ["pep"]);
    }

    // Заказ
    const order = { eatsId: "220122-555", restaurantId: clientId, comment: "Позвоните +7 900 123-45-67, домофон 5",
      deliveryInfo: { clientName: "Иван", phoneNumber: "+79001234567", courierArrivementDate: "2026-11-22T19:30:00+03:00", pickupCode: "4821" }, persons: 2, discriminator: "yandex",
      paymentInfo: { paymentType: "CARD", itemsCost: 1270 },
      items: [{ id: "marg", name: "Маргарита", quantity: 2, price: 590, modifications: [{ id: "marg~0~0", name: "Сырный", quantity: 1, price: 90 }] },
        { id: "hook", name: "Кальян", quantity: 1, price: 1500 }] };
    r = await req("POST", `${base}/order`, { token: tok, body: order });
    assert.equal(r.status, 200, r.raw);
    assert.equal(r.json.result, "OK");
    const sid = r.json.orderId;
    const s = (await doc(`tenants/a1/sessions/${sid}`).get()).data();
    assert.equal(s.source, "yandex_eda");
    assert.equal(s.orderNo, 8);
    assert.equal(s.payMethod, "aggregator");
    assert.equal(s.deliveryStatus, "new");
    assert.equal(s.appTotal, 1360, "цены из меню: (590 + 90) × 2, кальян не продаётся");
    assert.ok(!JSON.stringify(s).includes("Иван") && !JSON.stringify(s).includes("900 123"), "без имени и телефона гостя");
    assert.ok(s.deliveryComment.includes("домофон 5"));
    assert.ok(s.deliveryComment.includes("Код курьера: 4821") && s.deliveryComment.includes("Приборов: 2"), s.deliveryComment);
    assert.match(s.deliveryComment, /Нет в этом чеке, свяжитесь с Яндекс Едой: Кальян ×1/, "кассир знает, что гость ждёт ещё");
    const go = (await store.collection("tenants/a1/guestOrders").get()).docs.map((d) => d.data());
    assert.equal(go.length, 1);
    assert.deepEqual(go[0].items.map((i) => [i.menuItemId, i.qty, i.price, i.mods]), [["marg", 2, 680, ["Сырный"]]]);
    // Повтор того же заказа — не дублируем.
    r = await req("POST", `${base}/order`, { token: tok, body: order });
    assert.equal(r.json.orderId, sid);
    assert.equal((await store.collection("tenants/a1/guestOrders").get()).docs.length, 1);

    // Статус: касса двигает заказ — Яндекс видит.
    assert.equal((await req("GET", `${base}/order/${sid}/status`, { token: tok })).json.status, "NEW");
    await doc(`tenants/a1/sessions/${sid}`).update({ deliveryStatus: "cooking" });
    assert.equal((await req("GET", `${base}/order/${sid}/status`, { token: tok })).json.status, "COOKING");
    await doc(`tenants/a1/sessions/${sid}`).update({ deliveryStatus: "ready" });
    assert.equal((await req("GET", `${base}/order/${sid}/status`, { token: tok })).json.status, "READY");
    // Отмена Яндексом — касса получает сигнал.
    r = await req("DELETE", `${base}/order/${sid}`, { token: tok, body: { eatsId: "220122-555", comment: "Клиент передумал" } });
    assert.equal(r.status, 200, r.raw);
    assert.equal((await doc(`tenants/a1/sessions/${sid}`).get()).data().deliveryStatus, "cancelled");
    assert.ok((await store.collection("tenants/a1/waiterCalls").get()).docs.some((d) => /Яндекс Еда отменила заказ №8/.test(d.data().comment)));
    assert.equal((await req("GET", `${base}/order/nope/status`, { token: tok })).status, 404);

    // Меню поменяли местами после выгрузки: добавку узнаём по названию, а не
    // по месту; незнакомую — показываем кассиру.
    const calls = async (re) => (await store.collection("tenants/a1/waiterCalls").get()).docs.map((d) => d.data().comment).filter((c) => re.test(c));
    const margWas = (await doc("tenants/a1/menuItems/marg").get()).data();
    await doc("tenants/a1/menuItems/marg").update({ modifierGroups: [{ name: "Борт", min: 0, max: 2, options: [{ name: "Острый", price: 50 }, { name: "Сырный", price: 90 }] }] });
    r = await req("POST", `${base}/order`, { token: tok, body: { eatsId: "x-10", items: [
      { id: "marg", name: "Маргарита", quantity: 1, modifications: [{ id: "marg~0~0", name: "Сырный" }, { id: "marg~5~5", name: "Двойной сыр" }] },
      { id: "нет такого", name: "Ролл дня", quantity: 2 }] } });
    assert.equal(r.status, 200, r.raw);
    const s2 = await doc(`tenants/a1/sessions/${r.json.orderId}`).get();
    assert.equal(s2.data().appTotal, 680, "сырный борт, а не острый");
    assert.match(s2.data().deliveryComment, /Маргарита: Двойной сыр/);
    assert.match(s2.data().deliveryComment, /Ролл дня ×2/);
    r = await req("POST", `${base}/order`, { token: tok, body: { eatsId: "x-11", items: [{ id: "marg", name: "Маргарита", quantity: 1, modifications: [{ id: "marg~0~0", name: "Пикантный" }] }] } });
    assert.match((await doc(`tenants/a1/sessions/${r.json.orderId}`).get()).data().deliveryComment, /Проверьте: Маргарита: в заказе «Пикантный», в чеке «Острый»/);
    await doc("tenants/a1/menuItems/marg").update({ modifierGroups: margWas.modifierGroups });

    // Яндекс изменил состав — кассир видит новый, один раз.
    const put = { eatsId: "x-10", items: [{ id: "marg", name: "Маргарита", quantity: 3 }] };
    for (let i = 0; i < 2; i++) assert.equal((await req("PUT", `${base}/order/${s2.id}`, { token: tok, body: put })).status, 200);
    assert.deepEqual((await calls(/изменила заказ/)).map((c) => /Теперь: Маргарита ×3\. Сверьте с чеком/.test(c)), [true]);
    // Отмена уже закрытого чека: деньги проведены — чек не трогаем, но сигнал есть.
    await doc(`tenants/a1/sessions/${s2.id}`).update({ status: "closed", deliveryStatus: "done" });
    for (let i = 0; i < 2; i++) await req("DELETE", `${base}/order/${s2.id}`, { token: tok, body: { comment: "Не довезли" } });
    assert.equal((await doc(`tenants/a1/sessions/${s2.id}`).get()).data().deliveryStatus, "done");
    assert.equal((await calls(/чек уже закрыт, оформите возврат/)).length, 1);
    // Битое тело — понятный отказ, а не «внутренняя ошибка».
    for (const raw of ["{", "null", "[1]", "5"]) assert.equal((await req("POST", `${base}/order`, { token: tok, raw })).status, 400, raw);

    // Заказ уже оплачен: из-за стоп-листа, снятой позиции, обязательной
    // добавки или большого количества его не отклоняем — кассир видит, что не так.
    await doc("tenants/a1/menuItems/marg").update({ available: false, modifierGroups: [{ name: "Борт", min: 1, max: 1, options: [{ name: "Сырный", price: 90 }] }] });
    r = await req("POST", `${base}/order`, { token: tok, body: { eatsId: "x-20", paymentInfo: { itemsCost: 24000 }, items: [
      { id: "marg", name: "Маргарита", quantity: 40 }, { id: "gone1", name: "Пирог", quantity: 1 }] } });
    assert.equal(r.status, 200, r.raw);
    const s20 = (await doc(`tenants/a1/sessions/${r.json.orderId}`).get()).data();
    assert.equal(s20.appTotal, 590 * 40);
    assert.match(s20.deliveryComment, /Нет в этом чеке.*Пирог ×1/);
    assert.match(s20.deliveryComment, /«Маргарита» сейчас в стоп-листе; «Маргарита»: проверьте добавки/);
    assert.equal(s20.deliveryOpen, true, "оплаченный, но не отданный заказ не пропадёт из списка");
    await doc("tenants/a1/menuItems/marg").update({ available: true, modifierGroups: margWas.modifierGroups });

    // Отменили до подтверждения на кассе — заказ уходит целиком, на кухню его уже не отправить.
    await req("DELETE", `${base}/order/${r.json.orderId}`, { token: tok, body: { comment: "Клиент передумал" } });
    const gone = (await doc(`tenants/a1/sessions/${r.json.orderId}`).get()).data();
    assert.deepEqual([gone.status, gone.deliveryStatus, gone.deliveryOpen], ["cancelled", "cancelled", false]);
    assert.ok(!(await doc("tenants/a1/tables/takeaway").get()).data().activeSessionIds.includes(r.json.orderId), "служебный стол свободен от него");
    const left = (await store.collection("tenants/a1/guestOrders").where("sessionId", "==", r.json.orderId).get()).docs.map((d) => d.data().status);
    assert.deepEqual(left, ["rejected"]);
    assert.equal((await req("GET", `${base}/order/${r.json.orderId}/status`, { token: tok })).json.status, "CANCELLED");

    // Наценка: одна и та же цена в меню агрегатора и в чеке; скрытый раздел не отдаём.
    assert.equal((await req("POST", "/aggregatorLink", { token: me.idToken, body: { tenantId: "a1", kind: "yandex", action: "settings", markupPct: -5 } })).status, 400);
    r = await req("POST", "/aggregatorLink", { token: me.idToken, body: { tenantId: "a1", kind: "yandex", action: "settings", markupPct: 15 } });
    assert.equal(r.json.markupPct, 15);
    await set("tenants/a1/menuCategories/c9", { name: "Черновики", hidden: true });
    await set("tenants/a1/menuItems/draft", { name: "Проба", price: 100, categoryId: "c9" });
    await set("tenants/a1/settings/integrations", { kassaVat: "vat5" });
    r = await req("GET", `${base}/menu/${clientId}/composition`, { token: tok });
    const up = r.json.items.find((i) => i.id === "marg");
    assert.deepEqual([up.price, up.modifierGroups[0].modifiers[0].price, up.vat], [679, 104, 5]);
    assert.ok(!r.json.items.some((i) => i.id === "draft"));
    r = await req("POST", `${base}/order`, { token: tok, body: { eatsId: "x-21", paymentInfo: { itemsCost: 1566 }, items: [
      { id: "marg", name: "Маргарита", quantity: 2, modifications: [{ id: "marg~0~0", name: "Сырный" }] }] } });
    const s21 = (await doc(`tenants/a1/sessions/${r.json.orderId}`).get()).data();
    assert.equal(s21.appTotal, 1566);
    assert.equal(s21.deliveryComment, undefined, "всё сошлось — замечаний нет");
    assert.deepEqual(s21.pricedLines, [{ id: "marg", name: "Маргарита", qty: 2, price: 783, mods: ["Сырный"] }]);
    r = await req("GET", `${base}/order/${r.json.orderId}`, { token: tok });
    assert.deepEqual(r.json.items, [{ id: "marg", name: "Маргарита", quantity: 2, price: 783, modifications: [], promos: [] }]);
    assert.deepEqual([r.json.discriminator, r.json.platform, r.json.paymentInfo.itemsCost], ["yandex", "YE", 1566]);
    r = await req("POST", `${base}/order`, { token: tok, body: { eatsId: "x-22", paymentInfo: { itemsCost: 500 }, items: [{ id: "marg", quantity: 1 }] } });
    assert.match((await doc(`tenants/a1/sessions/${r.json.orderId}`).get()).data().deliveryComment, /гость заплатил 500 ₽, в чеке 679 ₽/);
    await req("POST", "/aggregatorLink", { token: me.idToken, body: { tenantId: "a1", kind: "yandex", action: "settings", markupPct: 0 } });

    // Везёт само заведение: кассир знает, где адрес; «выдан» для Яндекса — «доставлен». Яндекс отменяет статусом.
    r = await req("POST", `${base}/order`, { token: tok, body: { eatsId: "x-23", discriminator: "marketplace", items: [{ id: "marg", quantity: 1 }], deliveryInfo: { clientName: "Анна", phoneNumber: "+79005556677", deliveryAddress: { full: "Ленина 1" } } } });
    const mid = r.json.orderId;
    const ms = (await doc(`tenants/a1/sessions/${mid}`).get()).data();
    assert.match(ms.deliveryComment, /Везёт само заведение: адрес и телефон гостя — в приложении Яндекс Еды/);
    assert.ok(!/Анна|5556677|Ленина/.test(JSON.stringify(ms)), "личные данные гостя в заказ не попали");
    await doc(`tenants/a1/sessions/${mid}`).update({ deliveryStatus: "done" });
    assert.equal((await req("GET", `${base}/order/${mid}/status`, { token: tok })).json.status, "DELIVERED");
    r = await req("POST", `${base}/order`, { token: tok, body: { eatsId: "x-24", discriminator: "yandex", items: [{ id: "marg", quantity: 1 }] } });
    assert.equal((await req("PUT", `${base}/order/${r.json.orderId}/status`, { token: tok, body: { status: "TAKEN_BY_COURIER" } })).status, 204);
    assert.equal((await req("PUT", `${base}/order/${r.json.orderId}/courier`, { token: tok, body: { courier: { name: "К" } } })).status, 204);
    assert.equal((await doc(`tenants/a1/sessions/${r.json.orderId}`).get()).data().deliveryStatus, "new");
    assert.equal((await req("PUT", `${base}/order/${r.json.orderId}/status`, { token: tok, body: { status: "CANCELLED", attributes: ["paid"], comment: "нет курьера" } })).status, 204);
    const off24 = (await doc(`tenants/a1/sessions/${r.json.orderId}`).get()).data();
    assert.equal(off24.deliveryStatus, "cancelled");
    assert.match(off24.cancelReason, /нет курьера\. Яндекс Еда обещает оплатить/);

    // Выключены «с собой и доставка» — заказ не принимаем.
    await set("tenants/a1/meta/venueProfile", { deliveryEnabled: false });
    r = await req("POST", `${base}/order`, { token: tok, body: { ...order, eatsId: "x-2" } });
    assert.equal(r.status, 409);
    await set("tenants/a1/meta/venueProfile", { deliveryEnabled: true });

    // Купер
    r = await req("POST", "/aggregatorLink", { token: me.idToken, body: { tenantId: "a1", kind: "kuper", action: "create" } });
    const kbase = new URL(r.json.url).pathname.replace(/^\/saas/, "");
    const ktok = r.json.secret;
    assert.equal((await req("POST", kbase, { body: { id: "K1", items: [] } })).status, 401);
    r = await req("POST", kbase, { token: ktok, body: { event: "order.created", order: { id: "K-100", items: [{ external_id: "marg", quantity: 1 }], comment: "без лука" } } });
    assert.equal(r.status, 200, r.raw);
    const kno = r.json.number;
    assert.equal(kno, 16);
    const ks = (await doc(`tenants/a1/sessions/${r.json.orderId}`).get()).data();
    assert.equal(ks.source, "kuper");
    assert.equal((await req("GET", `${kbase}/orders/K-100`, { token: ktok })).json.status, "new");
    // Повтор и изменение состава — тот же заказ; чужой статус — не новый заказ.
    r = await req("POST", kbase, { token: ktok, body: { event: "order.updated", order: { id: "K-100", items: [{ external_id: "marg", quantity: 5 }] } } });
    assert.equal(r.json.number, kno);
    assert.equal((await calls(/Купер изменил заказ/)).length, 1);
    r = await req("POST", kbase, { token: ktok, body: { event: "order.delivered", order: { id: "K-777", items: [{ external_id: "marg", quantity: 1 }] } } });
    assert.equal(r.json.orderId, undefined);
    r = { json: { orderId: (await store.collection("tenants/a1/sessions").where("source", "==", "kuper").get()).docs[0].id } };
    await req("POST", kbase, { token: ktok, body: { event: "order.canceled", order: { id: "K-100", cancel_reason: "нет курьера" } } });
    assert.equal((await doc(`tenants/a1/sessions/${r.json.orderId}`).get()).data().deliveryStatus, "cancelled");

    // Токен заголовком client-token или паролем Basic; событие — объектом { type, payload }.
    const ev = (id, type, more = {}) => ({ event: { type, payload: { orderId: id, positions: [{ id: "marg", quantity: 1 }], total: { totalPrice: "590.00" }, ...more } } });
    assert.equal((await req("POST", kbase, { headers: { "client-token": "нет".length + "x" }, body: ev("K-201", "order.created") })).status, 401);
    r = await req("POST", kbase, { headers: { "client-token": ktok }, body: ev("K-201", "order.created") });
    assert.equal(r.status, 200, r.raw);
    assert.equal((await doc(`tenants/a1/sessions/${r.json.orderId}`).get()).data().aggregatorTotal, 590);
    const k201 = r.json.orderId;
    const basic = `Basic ${Buffer.from(`kuper:${ktok}`).toString("base64")}`;
    r = await req("POST", kbase, { headers: { Authorization: basic }, body: ev("K-201", "order.canceled") });
    assert.equal(r.status, 200, r.raw);
    assert.equal((await doc(`tenants/a1/sessions/${k201}`).get()).data().deliveryStatus, "cancelled");

    // Новые ключи — старые не работают; отключение.
    r = await req("POST", "/aggregatorLink", { token: me.idToken, body: { tenantId: "a1", kind: "yandex", action: "rotate" } });
    assert.notEqual(r.json.clientId, clientId);
    assert.equal((await req("POST", `${base}/security/oauth/token`, { raw: `client_id=${clientId}&client_secret=${secret}` })).status, 404);
    assert.equal((await req("GET", `${base}/order/${sid}/status`, { token: tok })).status, 404, "старый адрес не работает");
    r = await req("POST", "/aggregatorLink", { token: me.idToken, body: { tenantId: "a1", kind: "kuper", action: "disable" } });
    assert.equal(r.json.connected, false);
  } catch (e) {
    failed++;
    console.error(e);
  }
  if (failed) { console.error("aggregators: ОШИБКИ"); process.exit(1); }
  console.log("aggregators: ok");
  process.exit(0);
})();
