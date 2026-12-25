// Экран на телефонах, планшетах и компьютерах: ничего не вылезает вбок, а
// часы с чёлкой сверху и полоска снизу не закрывают кнопки и надписи.
//   await checkDevices(page, { hashes: ["#/", "#/menu"], errors });
const SIZES = [
  ["телефон 320", 320, 568, 20, 0], ["iPhone SE", 375, 667, 20, 0], ["Android 360", 360, 740, 28, 24], ["iPhone 15", 393, 852, 59, 34],
  ["iPhone Pro Max", 430, 932, 59, 34], ["складной 344", 344, 882, 28, 24], ["iPhone боком", 852, 393, 0, 21, 59],
  ["планшет 768", 768, 1024, 24, 20], ["iPad боком", 1180, 820, 24, 20],
];

/** hashes — разделы (адрес после #), go(h) — свой переход; shots — папка снимков. */
async function checkDevices(page, { hashes = [""], errors = [], go, shots, name = "экран", wait = 350, sizes = SIZES } = {}) {
  const cdp = await page.context().newCDPSession(page);
  const home = page.viewportSize();
  for (const [device, width, height, top, bottom, side = 0] of sizes) {
    await page.setViewportSize({ width, height });
    await cdp.send("Emulation.setSafeAreaInsetsOverride", { insets: { top, bottom, left: side, right: side } });
    for (const h of hashes) {
      await (go ? go(h) : page.evaluate((x) => { location.hash = x; }, h));
      await page.waitForTimeout(wait);
      const bad = await page.evaluate(async ({ top, bottom, side }) => {
        const out = [];
        const root = document.scrollingElement;
        const label = (el) => (el.innerText || el.getAttribute("aria-label") || el.className || el.tagName).toString().trim().replace(/\s+/g, " ").slice(0, 40);
        const seen = () => [...document.querySelectorAll("button, a, input, select, textarea, [role=button], h1, h2, h3")].filter((el) => {
          const r = el.getBoundingClientRect();
          if (r.width < 2 || r.height < 2 || r.bottom <= 0 || r.top >= innerHeight || r.right <= 0 || r.left >= innerWidth) return false;
          if (!el.checkVisibility({ contentVisibilityAuto: true, opacityProperty: true, visibilityProperty: true })) return false; // свёрнутая статья
          const x = Math.min(Math.max(r.left + r.width / 2, 1), innerWidth - 2), y = Math.min(Math.max(r.top + r.height / 2, 1), innerHeight - 2);
          const hit = document.elementFromPoint(x, y);
          return hit && (el === hit || el.contains(hit) || hit.contains(el));
        });
        if (root.scrollWidth > innerWidth + 1) {
          const wide = [...document.body.querySelectorAll("*")].filter((e) => e.getBoundingClientRect().right > innerWidth + 1).slice(-1)[0];
          out.push(`шире экрана: ${root.scrollWidth} > ${innerWidth} (${wide ? label(wide) : "?"})`);
        }
        root.scrollTo({ top: 0, behavior: "instant" }); await new Promise((r) => setTimeout(r, 60));
        for (const el of seen()) { const r = el.getBoundingClientRect(); if (r.top < top - 1) out.push(`под часами: «${label(el)}» ${Math.round(r.top)} < ${top}`); }
        // Свой список внутри страницы ещё можно докрутить — его строки не в счёт.
        const rolls = (el) => { for (let p = el.parentElement; p && p !== root && p !== document.body; p = p.parentElement) if (p.scrollHeight > p.clientHeight + 2 && /auto|scroll/.test(getComputedStyle(p).overflowY)) return true; return false; };
        // Длинная страница дорисовывается по мере прокрутки — до настоящего низа.
        for (let was = -1, n = 0; was !== root.scrollHeight && n < 12; n++) { was = root.scrollHeight; root.scrollTo({ top: was, behavior: "instant" }); await new Promise((r) => setTimeout(r, 90)); }
        const down = root.scrollTop + innerHeight >= root.scrollHeight - 2; // страница ещё растёт — это не низ
        for (const el of seen()) {
          const r = el.getBoundingClientRect();
          if (bottom && down && !rolls(el) && r.bottom > innerHeight - bottom + 1 && r.bottom <= innerHeight + 1) out.push(`под полоской снизу: «${label(el)}» ${Math.round(r.bottom)} > ${innerHeight - bottom}`);
          if (side && (r.left < side - 1 && r.right > 0)) out.push(`под чёлкой сбоку: «${label(el)}» ${Math.round(r.left)} < ${side}`);
        }
        root.scrollTo(0, 0);
        return [...new Set(out)].slice(0, 6);
      }, { top, bottom, side });
      if (shots) await page.screenshot({ path: `${shots}/${name}-${device}-${String(h).replace(/\W+/g, "_")}.png` });
      for (const b of bad) errors.push(`${name} · ${device} · ${h || "главный"}: ${b}`);
    }
  }
  await cdp.send("Emulation.setSafeAreaInsetsOverride", { insets: {} });
  if (home) await page.setViewportSize(home);
  return errors;
}
module.exports = { checkDevices, SIZES };
