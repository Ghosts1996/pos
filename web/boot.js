/* Запуск веб-кассы (айфон, айпад).
 *
 * Работает только со значка на экране «Домой»: открытая в Safari ссылка
 * теряет данные через неделю без работы и заняла бы лишнее место в тарифе.
 * В браузере эта страница показывает, как поставить кассу.
 */
"use strict";
(function () {
  const ua = navigator.userAgent;
  const touch = navigator.maxTouchPoints > 1;
  const device = /iPhone|iPod/.test(ua) ? "iPhone" : /iPad/.test(ua) || (/Macintosh/.test(ua) && touch) ? "iPad" : /Macintosh/.test(ua) ? "Mac" : "";
  const android = /Android/.test(ua);
  const installed = navigator.standalone === true || matchMedia("(display-mode: standalone)").matches || matchMedia("(display-mode: fullscreen)").matches;
  const box = document.getElementById("boot-body");
  // Ссылка заведения (…/kassa/?v=<код>): её же запоминает значок. Доступа она
  // не даёт — нужны код приглашения и PIN.
  const venue = (/[?&]v=([a-z0-9-]{2,60})(?:&|$)/.exec(location.search) || [])[1] || "";
  if (venue) document.querySelector('link[rel="manifest"]').href = "manifest.json?v=" + venue;

  const SHARE = '<svg viewBox="0 0 24 24" aria-hidden="true"><path d="M12 15V3.5M8 7l4-4 4 4M7 10.5H5.5v10h13v-10H17"/></svg>';
  const PLUS = '<svg viewBox="0 0 24 24" aria-hidden="true"><rect x="4" y="4" width="16" height="16" rx="4"/><path d="M12 8.5v7M8.5 12h7"/></svg>';

  function show(html) { box.innerHTML = html; }
  function loading(text) { show('<div class="bar"><i></i></div><p>' + text + "</p>"); }

  // ------------------------------------------------------------- плавность
  // Экран айфона втрое подробнее обычного, и рисовать столько точек на каждый
  // кадр старому телефону тяжело. Пока касса успевает — рисуем во всю резкость.
  // Видим, что под пальцем кадры рвутся, — рисуем вдвое, а не втрое подробнее:
  // точек меньше больше чем вдвое, а на глаз почти то же. Через неделю пробуем
  // снова. Сколько кадров телефон даёт в покое, меряем сами: в режиме экономии
  // заряда их 30 в секунду, и это не рывки.
  const KEY = "zal_soft_screen", WEEK = 7 * 864e5;
  function soften() {
    Object.defineProperty(window, "devicePixelRatio", { configurable: true, get: () => 2 });
    (window.visualViewport || window).dispatchEvent(new Event("resize")); // его слушает движок
  }
  function watchSmooth() {
    if (!(window.devicePixelRatio > 2)) return;
    try { if (Date.now() - Number(localStorage.getItem(KEY) || 0) < WEEK) return soften(); } catch (_) { return; }
    const NEED = 80;
    let moved = 0, last = 0, run = false, gaps = [], calm = [];
    const middle = (a) => a.slice().sort((x, y) => x - y)[a.length >> 1];
    function judge() {
      // Открыта клавиатура или экран читает диктор: размер сейчас не трогаем.
      const field = document.activeElement, voice = document.querySelector("flt-semantics-host");
      if ((field && /^(INPUT|TEXTAREA)$/.test(field.tagName)) || (voice && voice.childElementCount)) { gaps = []; return; }
      const usual = Math.min(34, middle(calm)); // в покое: 8, 17 или 33 мс
      const torn = gaps.filter((g) => g > Math.max(26, usual * 1.7)).length;
      if (torn > gaps.length * 0.2) {
        removeEventListener("touchmove", move, true);
        try { localStorage.setItem(KEY, String(Date.now())); } catch (_) { /* нет памяти — до перезапуска */ }
        return soften();
      }
      gaps = [];
    }
    function tick(now) {
      const gap = last ? now - last : 0, still = now - moved;
      last = now;
      if (still < 120) {
        if (gap && gaps.length < 400) gaps.push(gap);
        calm = [];
      } else if (gaps.length < NEED) {
        run = false;
        return;
      } else if (still > 900) { // список докатился — телефон отдыхает
        calm.push(gap);
        if (calm.length > 20) { run = false; return judge(); }
      }
      requestAnimationFrame(tick);
    }
    function move() {
      moved = performance.now();
      if (run) return;
      run = true;
      last = 0;
      requestAnimationFrame(tick);
    }
    addEventListener("touchmove", move, { capture: true, passive: true });
  }
  watchSmooth();

  let stuck = 0; // сторож: касса не открылась за минуту
  // ------------------------------------------------ обновления и работа без связи
  let reg = null, fresh = null, onFresh = null, reloading = false;
  function ready(worker) {
    fresh = worker;
    if (onFresh) onFresh();
  }
  /** Программа лежит в телефоне (sw.js). Первый раз — дождаться, пока
   *  скачается: иначе всё качалось бы дважды. true — страница сейчас
   *  откроется заново уже с новой версией. */
  async function worker() {
    if (!("serviceWorker" in navigator)) return false;
    let had = !!navigator.serviceWorker.controller;
    navigator.serviceWorker.addEventListener("controllerchange", () => {
      if (reloading) return;
      if (!had) { had = true; return; } // первый запуск: страница уже новая
      reloading = true;
      location.reload();
    });
    navigator.serviceWorker.addEventListener("message", (e) => {
      const p = e.data && e.data.part;
      if (!had && p >= 0 && document.getElementById("boot")) loading("Первый запуск: скачиваем кассу, " + Math.min(99, Math.round(p * 100)) + " %");
    });
    reg = await navigator.serviceWorker.register("sw.js", { updateViaCache: "none" });
    if (reg.waiting && had) {
      reg.waiting.postMessage("take"); // скачалась в прошлый раз
      return true;
    }
    reg.addEventListener("updatefound", () => {
      const w = reg.installing;
      if (w) w.addEventListener("statechange", () => { if (w.state === "installed" && navigator.serviceWorker.controller) ready(w); });
    });
    if (!had) {
      const w = reg.installing || reg.waiting || reg.active;
      await new Promise((done) => {
        const check = () => { if (w.state === "activated" || w.state === "redundant") done(); };
        w.addEventListener("statechange", check);
        check();
      });
    }
    return false;
  }

  window.zalHost = {
    device,
    venue,
    takeOver() {
      if (!navigator.locks) return Promise.resolve(true);
      return new Promise((done) => {
        navigator.locks.request("zal-kassa", { ifAvailable: true }, (lock) => {
          done(!!lock);
          return lock ? new Promise(() => {}) : null; // держим, пока касса открыта
        }).catch(() => done(true));
      });
    },
    onUpdate(f) { onFresh = f; if (fresh) f(); },
    async checkUpdate() { try { if (reg) await reg.update(); } catch (_) { /* нет связи */ } },
    applyUpdate() {
      if (fresh) fresh.postMessage("take"); else location.reload();
    },
    started() { clearTimeout(stuck); const b = document.getElementById("boot"); if (b) b.remove(); },
  };

  // ------------------------------------------------ не со значка — как поставить
  if (!installed) {
    if (venue) {
      fetch("manifest.json?v=" + venue).then((r) => r.json()).then((m) => {
        if (!m.venue) return;
        document.querySelector('meta[name="apple-mobile-web-app-title"]').content = m.short_name;
        const p = document.createElement("p"), b = document.createElement("b");
        b.textContent = m.venue;
        p.append("Заведение: ", b);
        box.prepend(p);
      }).catch(() => { /* имя — не главное */ });
    }
    if (device === "iPhone" || device === "iPad") {
      // Поделиться → «На экран Домой» есть в Safari; во встроенных окнах других программ — нет.
      const other = /CriOS|FxiOS|YaBrowser|OPT\/|EdgiOS|GSA\//.test(ua) || !/Safari\//.test(ua);
      show((other ? "<p>Откройте эту страницу в Safari — оттуда касса ставится на экран.</p>" : "<p>Поставьте кассу на экран — дальше она открывается со значка, как обычное приложение.</p>") +
        "<ol><li>Нажмите " + SHARE + " «Поделиться»<small>" + (device === "iPad" ? "Вверху экрана" : "Внизу экрана; в новых версиях — за кнопкой с тремя точками") + "</small></li>" +
        "<li>Выберите " + PLUS + " «На экран „Домой“»<small>Если пункта не видно, пролистайте список вниз</small></li>" +
        "<li>Нажмите «Добавить» и откройте значок ZalPOS<small>Понадобятся код заведения и код приглашения: кабинет, раздел «Устройства»</small></li></ol>" +
        "<p><small>Каждый айфон с кассой занимает одно место в тарифе.</small></p>");
    } else if (device === "Mac") {
      show("<p>Поставьте кассу на компьютер: в Safari — «Файл», затем «Добавить в Dock». Дальше открывайте её значком.</p>");
    } else {
      show("<p>Это касса для айфона и айпада. Откройте адрес этой страницы на них.</p>" +
        '<a class="btn" href="https://zalpos.ru/?to=demo">' + (android ? "Касса для Android" : "Касса для Windows и Android") + "</a>");
    }
    return;
  }

  // ------------------------------------------------ касса
  loading("Открываем кассу…");
  // Попросить не стирать данные кассы, когда на телефоне мало места.
  try { if (navigator.storage && navigator.storage.persist) navigator.storage.persist(); } catch (_) { /* не умеет */ }

  function failed(e) {
    clearTimeout(stuck);
    if (e) console.error("касса не открылась: " + e);
    if (document.getElementById("boot")) show("<p>Касса не открылась. Проверьте интернет и попробуйте ещё раз.</p><button type=\"button\">Повторить</button>");
    const again = box.querySelector("button");
    if (again) again.onclick = () => location.reload();
  }
  // Звук вызовов и новых заказов. Айфон разрешает звук после первого касания;
  // «playback» — чтобы он был слышен и в тихом режиме, как у плееров.
  let audio = null;
  function sound() {
    const A = window.AudioContext || window.webkitAudioContext;
    if (!A) return null;
    if (!audio) {
      try { if (navigator.audioSession) navigator.audioSession.type = "playback"; } catch (_) { /* старый Safari */ }
      audio = new A();
    }
    if (audio.state !== "running") audio.resume().catch(() => {});
    return audio;
  }
  for (const e of ["touchend", "click", "keydown"]) window.addEventListener(e, sound, { capture: true, passive: true });
  window.zalHost.beep = (urgent) => {
    const a = sound();
    if (!a) return;
    const notes = urgent ? [880, 1175, 880, 1175] : [988, 1319];
    notes.forEach((f, i) => {
      const t = a.currentTime + 0.02 + i * 0.19, o = a.createOscillator(), g = a.createGain();
      o.type = "triangle";
      o.frequency.value = f;
      g.gain.setValueAtTime(0.0001, t);
      g.gain.exponentialRampToValueAtTime(urgent ? 0.9 : 0.5, t + 0.015);
      g.gain.exponentialRampToValueAtTime(0.0001, t + 0.18);
      o.connect(g).connect(a.destination);
      o.start(t);
      o.stop(t + 0.2);
    });
    window.zalHost.beeps = (window.zalHost.beeps || 0) + 1;
  };
  /** Отдать файл: «Поделиться» айфона — в «Файлы», почту, таблицы. */
  window.zalHost.saveFile = async (name, text, type) => {
    const file = new File([text], name, { type });
    if (navigator.canShare && navigator.canShare({ files: [file] })) {
      try { await navigator.share({ files: [file] }); return true; } catch (e) { if (e.name === "AbortError") return true; }
    }
    const link = document.createElement("a");
    link.href = URL.createObjectURL(file);
    link.download = name;
    link.click();
    setTimeout(() => URL.revokeObjectURL(link.href), 60000);
    return true;
  };
  window.zalHost.failed = failed;
  function run() {
    loading("Открываем кассу…");
    stuck = setTimeout(() => failed(), 60000);
    const s = document.createElement("script");
    s.src = "flutter_bootstrap.js";
    s.onerror = () => failed();
    document.body.appendChild(s);
  }
  worker().catch(() => false).then((swapping) => { if (!swapping) run(); });
})();
