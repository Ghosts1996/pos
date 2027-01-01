"use strict";
// Страница счёта по QR с предчека: весь счёт, поровну, свои блюда или своя
// сумма, чаевые — и в банк. Остаток общий: пока один платит, вторую такую же
// сумму страница другому не предложит (считает сервер, guest-pay.js).
(() => {
  const $ = (id) => document.getElementById(id);
  const app = $("app");
  const key = location.hash.slice(1);
  const esc = (v) => String(v == null ? "" : v).replace(/[&<>"']/g, (c) => ({ "&": "&amp;", "<": "&lt;", ">": "&gt;", '"': "&quot;", "'": "&#39;" }[c]));
  const r2 = (v) => Math.round((Number(v) || 0) * 100) / 100;
  const money = (v) => `${r2(v).toLocaleString("ru-RU", { minimumFractionDigits: r2(v) % 1 ? 2 : 0, maximumFractionDigits: 2 })}\u00a0₽`;
  const store = {
    get: (k) => { try { return localStorage.getItem(k); } catch (_) { return null; } },
    set: (k, v) => { try { v == null ? localStorage.removeItem(k) : localStorage.setItem(k, v); } catch (_) { /* приватный режим */ } },
  };
  let who = store.get("zalBillWho");
  if (!/^[a-z0-9]{16,40}$/.test(who || "")) {
    who = [...crypto.getRandomValues(new Uint8Array(20))].map((b) => (b % 36).toString(36)).join("");
    store.set("zalBillWho", who);
  }

  let bill = null, error = "", busy = false, gone = false, thanks = 0;
  const st = { mode: "all", people: 2, picked: new Set(), custom: "", tip: 0, tipOwn: "" };

  async function call(path, body) {
    const ctl = new AbortController();
    const timer = setTimeout(() => ctl.abort(), 25000);
    try {
      const res = await fetch(path, {
        method: body ? "POST" : "GET", cache: "no-store", signal: ctl.signal,
        headers: { "X-Bill-Key": key, "X-Bill-Who": who, ...(body ? { "Content-Type": "application/json" } : {}) },
        body: body ? JSON.stringify({ ...body, who }) : undefined,
      });
      const data = await res.json().catch(() => ({}));
      if (!res.ok) throw Object.assign(new Error(data.error || "Сервер не ответил"), { status: res.status });
      return data;
    } catch (e) {
      if (e.status) throw e;
      throw new Error("Нет связи. Проверьте интернет и попробуйте ещё раз");
    } finally {
      clearTimeout(timer);
    }
  }

  /** Сколько гость платит за еду при выбранном способе. */
  function share() {
    if (!bill) return 0;
    const left = bill.left;
    if (st.mode === "even") return Math.min(left, Math.ceil(bill.bill * 100 / st.people - 1e-6) / 100);
    if (st.mode === "mine") {
      const food = bill.lines.filter((l) => !l.common).reduce((a, l) => a + l.pay, 0);
      const common = bill.lines.filter((l) => l.common).reduce((a, l) => a + l.pay, 0);
      const mine = [...st.picked].reduce((a, i) => a + (bill.lines[i] && !bill.lines[i].common ? bill.lines[i].pay : 0), 0);
      return Math.min(left, r2(mine + (food > 0 ? common * mine / food : 0)));
    }
    if (st.mode === "own") return Math.min(left, r2(String(st.custom).replace(/\s/g, "").replace(",", ".")));
    return left;
  }
  const tip = () => (st.tip === "own" ? Math.max(0, Math.round(r2(String(st.tipOwn).replace(",", ".")))) : Math.round(share() * st.tip / 100));

  const btn = (on, attrs, text) => `<button type="button" aria-pressed="${on}" ${attrs}>${text}</button>`;

  function splitHtml() {
    const modes = [["all", bill.paid > 0 ? "Остаток" : "Весь счёт"], ["even", "Поровну"], ["mine", "Свои блюда"], ["own", "Своя сумма"]];
    let more = "";
    if (st.mode === "even") {
      more = `<div class="step"><button type="button" data-people="-1" aria-label="Меньше гостей">−</button><b>${st.people} ${st.people < 5 ? "гостя" : "гостей"}</b><button type="button" data-people="1" aria-label="Больше гостей">+</button></div>`;
    } else if (st.mode === "mine") {
      more = `<div class="picks">${bill.lines.map((l, i) => (l.common ? "" : `<button type="button" class="pick" data-pick="${i}" aria-pressed="${st.picked.has(i)}"><span class="box">${st.picked.has(i) ? "✓" : ""}</span><span class="what">${esc(l.name)}${l.qty > 1 ? ` × ${l.qty}` : ""}</span><span class="num">${money(l.pay)}</span></button>`)).join("")}</div>`;
    } else if (st.mode === "own") {
      more = `<input id="custom" inputmode="decimal" autocomplete="off" placeholder="Сумма, ₽" aria-label="Сумма, ₽" value="${esc(st.custom)}">`;
    }
    return `<section class="card"><h2>Сколько оплатить</h2><div class="seg">${modes.map(([id, t]) => btn(st.mode === id, `data-mode="${id}"`, t)).join("")}</div>${more}</section>`;
  }

  function tipsHtml() {
    if (!bill.tips) return "";
    const opts = [[0, "Нет"], [5, "5 %"], [10, "10 %"], ["own", "Своя"]];
    return `<section class="card"><h2>Чаевые</h2><div class="tips">${opts.map(([v, t]) => btn(st.tip === v, `data-tip="${v}"`, t)).join("")}</div>
      ${st.tip === "own" ? `<input id="tipOwn" inputmode="numeric" autocomplete="off" placeholder="Сумма, ₽" aria-label="Чаевые, ₽" value="${esc(st.tipOwn)}">` : ""}</section>`;
  }

  function barHtml() {
    const sum = share(), t = tip(), ready = sum >= 1 && !busy;
    return `<div class="bar"><div>${t > 0 && sum >= 1 ? `<p class="sum">Счёт ${money(sum)}, чаевые ${money(t)}</p>` : ""}
      <button class="pay" id="pay" type="button" ${ready ? "" : "disabled"}>${busy ? "Открываю банк…" : sum >= 1 ? `Оплатить ${money(sum + t)}` : "Выберите сумму"}</button></div></div>`;
  }

  function draw() {
    if (!bill) {
      app.innerHTML = error ? `<div class="center"><h1>Счёт не открылся</h1><p>${esc(error)}</p><button class="ghost" id="again" type="button">Попробовать ещё раз</button></div>` : '<p class="wait">Открываю счёт…</p>';
      bind();
      return;
    }
    if (!bill.open) {
      app.innerHTML = `<div class="center"><p class="venue">${esc(bill.venue)}</p><h1>${thanks ? "Спасибо! Счёт закрыт" : "Счёт закрыт"}</h1><p>${thanks ? "Оплата прошла. Кассовый чек выдаст заведение." : "Если вы ещё не платили, попросите у официанта новый счёт."}</p></div>`;
      return;
    }
    const full = bill.due < 1;
    const lines = bill.lines.map((l) => `<div class="row"><span class="what">${esc(l.name)}${l.qty > 1 ? ` × ${l.qty}` : ""}${l.mods.length ? `<small>${esc(l.mods.join(", "))}</small>` : ""}</span><span class="num">${money(l.sum)}</span></div>`).join("");
    const sum = r2(bill.lines.reduce((a, l) => a + l.sum, 0));
    const mine = bill.mine;
    app.innerHTML = `
      <p class="venue">${esc(bill.venue)}</p><h1>${esc(bill.table || "Ваш счёт")}</h1>
      ${thanks ? `<p class="note" role="status">Оплата ${money(thanks)} прошла. Спасибо!${full ? " Счёт оплачен полностью." : ""}</p>` : ""}
      ${error ? `<p class="err" role="alert">${esc(error)}</p>` : ""}
      <section class="card">${lines}
        ${sum - bill.bill > 0.004 ? `<div class="row"><span>Скидка ${bill.discount} %</span><span class="num">−${money(sum - bill.bill)}</span></div>` : ""}
        ${bill.tipsAsked > 0 ? `<div class="row"><span>Чаевые к счёту</span><span class="num">${money(bill.tipsAsked)}</span></div>` : ""}
        <div class="row total"><span>Итого</span><span class="num">${money(bill.bill + bill.tipsAsked)}</span></div>
        ${bill.paid > 0 ? `<div class="row ok"><span>Уже оплачено</span><span class="num">${money(bill.paid)}</span></div>${full ? "" : `<div class="row total"><span>Осталось</span><span class="num">${money(bill.due)}</span></div>`}` : ""}
        ${bill.held > 0 ? `<div class="row"><span>Сейчас платят с другого телефона</span><span class="num">${money(bill.held)}</span></div>` : ""}
      </section>
      ${full ? '<p class="note">Платить больше не нужно. Кассовый чек выдаст заведение.</p>' : mine ? "" : !bill.ready ? '<p class="err">Онлайн-оплата сейчас не работает. Оплатите, пожалуйста, на месте.</p>'
        : bill.left < 1 ? '<p class="note">Остаток прямо сейчас оплачивают с другого телефона. Страница обновится сама.</p>' : splitHtml() + tipsHtml()}
      <footer>${bill.seller.name ? `<p>Продавец: ${esc(bill.seller.name)}${bill.seller.inn ? `, ИНН ${esc(bill.seller.inn)}` : ""}</p>` : ""}
        <p>${bill.demo ? "Демо: деньги не списываются." : `Оплата проходит в банке${bill.bank ? `: ${esc(bill.bank)}` : ""}. Данные карты заведение не видит.`}</p></footer>
      ${full || !bill.ready ? "" : mine ? `<div class="bar"><div><a class="pay" id="go" href="${/^https:\/\//.test(mine.url) ? esc(mine.url) : "#"}">Продолжить оплату ${money(mine.amount)}</a><button class="ghost" id="cancel" type="button">Отменить и выбрать другую сумму</button></div></div>`
        : bill.left >= 1 ? barHtml() : ""}`;
    bind();
  }

  function bind() {
    const on = (id, f) => { const e = $(id); if (e) e.onclick = f; };
    on("again", () => { error = ""; draw(); load(); });
    on("pay", pay);
    on("cancel", cancel);
    app.querySelectorAll("[data-mode]").forEach((e) => { e.onclick = () => { st.mode = e.dataset.mode; error = ""; draw(); if (st.mode === "own") $("custom").focus(); }; });
    app.querySelectorAll("[data-people]").forEach((e) => { e.onclick = () => { st.people = Math.min(30, Math.max(2, st.people + Number(e.dataset.people))); draw(); }; });
    app.querySelectorAll("[data-pick]").forEach((e) => { e.onclick = () => { const i = Number(e.dataset.pick); st.picked.has(i) ? st.picked.delete(i) : st.picked.add(i); draw(); }; });
    app.querySelectorAll("[data-tip]").forEach((e) => { e.onclick = () => { st.tip = e.dataset.tip === "own" ? "own" : Number(e.dataset.tip); draw(); if (st.tip === "own") $("tipOwn").focus(); }; });
    // Печатают — меняем только кнопку внизу: поле и клавиатура остаются.
    const typed = (id, name) => { const e = $(id); if (e) e.oninput = () => { st[name] = e.value; const bar = app.querySelector(".bar"); if (bar) { bar.outerHTML = barHtml(); on("pay", pay); } }; };
    typed("custom", "custom");
    typed("tipOwn", "tipOwn");
  }

  async function pay() {
    if (busy) return;
    busy = true;
    error = "";
    draw();
    try {
      const r = await call("start", { amount: share(), tip: tip() });
      store.set(`zalBillPay:${key}`, r.paymentId);
      if (r.status === "paid") return await settle(r.paymentId);
      if (!/^https:\/\//.test(r.url)) throw new Error("Банк не вернул страницу оплаты");
      location.href = r.url;
      await load();
    } catch (e) {
      error = e.message;
      await load(true);
    } finally {
      busy = false;
      draw();
    }
  }

  async function cancel() {
    const id = bill.mine && bill.mine.paymentId;
    if (!id) return;
    try {
      const r = await call("cancel", { paymentId: id });
      if (r.status === "paid") { thanks = r.amount; store.set(`zalBillPay:${key}`, null); }
    } catch (e) {
      error = e.message;
    }
    await load(true);
  }

  /** Вернулись из банка: узнаём, прошла ли наша оплата. */
  async function settle(id) {
    const r = await call("status", { paymentId: id }).catch((e) => (e.status === 404 ? { status: "failed" } : null));
    if (!r || r.status === "pending") return;
    store.set(`zalBillPay:${key}`, null);
    if (r.status === "paid") { thanks = r.amount; error = ""; st.mode = "all"; st.picked.clear(); st.tip = 0; }
    await load(true);
  }

  let loading = false, shown = "";
  async function load(force) {
    if (loading) return;
    loading = true;
    try {
      const next = await call("data");
      const text = JSON.stringify(next);
      const typing = document.activeElement && document.activeElement.tagName === "INPUT";
      const changed = text !== shown;
      shown = text;
      bill = next;
      document.title = next.table ? `Счёт: ${next.table}` : "Счёт";
      if (force || (changed && !typing)) draw();
    } catch (e) {
      gone = e.status === 404;
      if (!bill || gone) { bill = e.status === 404 ? null : bill; error = e.message; draw(); }
    } finally {
      loading = false;
    }
  }

  async function tick() {
    if (document.hidden || busy) return;
    const id = store.get(`zalBillPay:${key}`);
    if (id) await settle(id);
    if (!gone && (!bill || bill.open)) await load();
  }

  if (!/^[A-Za-z0-9]{24}$/.test(key)) {
    error = "Наведите камеру на QR в счёте ещё раз или попросите официанта показать новый.";
    draw();
    return;
  }
  tick();
  setInterval(tick, 5000);
  document.addEventListener("visibilitychange", () => { if (!document.hidden) tick(); });
  window.addEventListener("pageshow", () => tick());
})();
