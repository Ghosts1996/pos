"use strict";
/**
 * Что проверяет сторож (watchman.js) и что умеет чинить. Всё приходит
 * параметрами (d), поэтому каждую проверку можно испортить в тесте.
 *
 * Чинить разрешено только обратимое: удалить уже ненужные сборки, повторить
 * упавшую сборку, сделать резервную копию, продолжить остановленное
 * обновление. Данные заведений, деньги, подписки и код сторож не трогает.
 */

const MIN = 60000;
const HOUR = 60 * MIN;
const DAY = 24 * HOUR;
const GB = 1024 ** 3;
const MB = 1024 ** 2;
const gb = (x) => `${(x / GB).toFixed(1).replace(".", ",")} ГБ`;
const ms = (v) => (v && typeof v.toMillis === "function" ? v.toMillis() : 0);
const plural = (n, a, b, c) => (n % 10 === 1 && n % 100 !== 11 ? a : [2, 3, 4].includes(n % 10) && ![12, 13, 14].includes(n % 100) ? b : c);

/** Через сколько дней кончится место, если тратится как в последние дни. */
function daysLeft(days, reserve) {
  if (days.length < 4) return null;
  const a = days[0], b = days[days.length - 1];
  const perDay = (a.free - b.free) / Math.max(1, (b.at - a.at) / DAY);
  return perDay > 50 * MB ? Math.max(0, (b.free - reserve) / perDay) : null;
}

/** Обычное значение для этого часа суток: учится само, выбросы не запоминает. */
function usual(mem, hour, value, limit) {
  mem.h = mem.h || {};
  const was = mem.h[hour];
  const odd = value > Math.max(limit, (was === undefined ? 0 : was) * 5);
  if (!odd) mem.h[hour] = was === undefined ? value : Math.round((was * 0.8 + value * 0.2) * 100) / 100;
  return { odd, was: was || 0 };
}

function watchChecks(d) {
  const now = d.now || (() => Date.now());
  return [
    {
      id: "disk", title: "Место на диске сервера", every: 10 * MIN, needs: 1, urgent: true, fixEvery: 30 * MIN,
      advice: "освободите место на сервере или увеличьте диск у хостинга; что занимает место — в журнале «Обновление сервера», раздел «Место на диске».",
      async run(mem) {
        const free = d.diskFree();
        const day = Math.floor(now() / DAY);
        mem.days = (mem.days || []).filter((x) => now() - x.at < 14 * DAY);
        if (!mem.days.length || Math.floor(mem.days[mem.days.length - 1].at / DAY) !== day) mem.days.push({ at: now(), free });
        if (free < 1.5 * GB) return `Осталось ${gb(free)}. Когда место кончится, кассы не смогут сохранять чеки на сервере.`;
        const left = daysLeft(mem.days, 1.5 * GB);
        return left !== null && left < 5 ? `Осталось ${gb(free)}, и оно быстро тает: при таком расходе хватит примерно на ${Math.max(1, Math.round(left))} дн.` : null;
      },
      async fix() {
        const before = d.diskFree();
        await d.sweepBuilds();
        const got = d.diskFree() - before;
        return got > 20 * MB ? `удалил старые сборки приложений, освободилось ${gb(got)}` : null;
      },
    },
    {
      id: "db", title: "База данных", every: MIN, needs: 2, urgent: true, causes: ["disk", "slow"],
      advice: "если не прошло за 10 минут — перезагрузите сервер в панели хостинга. Чеки не пропадут: кассы держат их у себя и отправят сами.",
      async run() {
        const at = now();
        await d.dbPulse();
        const took = now() - at;
        return took > 3000 ? `Запись идёт ${Math.round(took / 1000)} с вместо долей секунды — кассы работают из своей памяти, данные приходят с опозданием.` : null;
      },
    },
    {
      id: "site", title: "Сайт и связь касс с сервером", every: 3 * MIN, needs: 2, urgent: true,
      advice: "проверьте, открывается ли zalpos.ru с телефона. Не открывается — перезагрузите сервер в панели хостинга.",
      async run(mem) {
        const bad = [];
        for (const [name, url] of d.publicUrls) {
          const r = await d.httpGet(url).catch((e) => ({ status: 0, error: e.message || String(e) }));
          if (r.status !== 200) bad.push(`${name}: ${r.status ? `ответ ${r.status}` : /certificate|CERT/i.test(r.error) ? "ошибка сертификата" : "не отвечает"}`);
        }
        if (!bad.length) mem.ok = true;
        // Ни разу не открылось — значит, отсюда сервер просто не видит сам себя.
        return bad.length && mem.ok ? `Снаружи не открывается — ${bad.join("; ")}.` : null;
      },
    },
    {
      id: "pii", title: "Справочник имён и телефонов", every: 2 * MIN, needs: 3, urgent: true,
      advice: "сервер сам перезапускает его каждые две минуты; не поднялся за 15 минут — перезагрузите сервер в панели хостинга.",
      async run() {
        const r = await d.httpGet(d.piiHealth).catch((e) => ({ status: 0, error: e.message }));
        return r.status === 200 ? null : "Не отвечает: на кассах вместо имён гостей и сотрудников будут прочерки, новые гости не сохранятся.";
      },
    },
    {
      id: "slow", title: "Сервер отвечает медленно", every: MIN, needs: 4, urgent: true, causes: ["disk", "memory"],
      advice: "если сейчас вечер пятницы — это нагрузка, подождите. Если нет и длится больше часа — напишите разработчику.",
      async run() {
        const lag = d.loopLag();
        return lag > 700 ? `Каждый запрос ждёт по ${(lag / 1000).toFixed(1).replace(".", ",")} с: сервер занят чем-то тяжёлым.` : null;
      },
    },
    {
      id: "memory", title: "Память сервера", every: 2 * MIN, needs: 4,
      advice: "перезагрузите сервер в тихое время; повторяется каждую неделю — нужен тариф хостинга с большей памятью.",
      async run() {
        const free = d.memFree();
        return free < 90 * MB ? `Свободно ${Math.round(free / MB)} МБ, сервис занимает ${Math.round(d.memUsed() / MB)} МБ.` : null;
      },
    },
    {
      id: "crash500", title: "Внутренние ошибки сервера", every: MIN, needs: 2, urgent: true, causes: ["disk", "db"],
      advice: "перешлите это сообщение разработчику: по адресу видно, где искать.",
      async run() {
        const top = d.errors500.top();
        const n = d.errors500.count();
        return n >= 8 ? `За 10 минут ${n} ${plural(n, "запрос", "запроса", "запросов")} закончились ошибкой, чаще всего ${top.key}.` : null;
      },
    },
    {
      id: "clients", title: "Ошибка на экранах у людей", every: 2 * MIN, needs: 1, urgent: true, causes: ["db", "site"],
      advice: "перешлите это сообщение разработчику. Если началось сразу после обновления — дело в нём.",
      async run() {
        const top = d.clientErrors.top();
        return top && top.who >= 4 ? `Одна и та же ошибка у ${top.who} человек за 20 минут: ${top.key}.` : null;
      },
    },
    {
      id: "kassas", title: "Кассы разом пропали со связи", every: MIN, needs: 3, urgent: true, causes: ["db", "site"],
      advice: "спросите любое заведение, есть ли связь. Кассы работают и без сервера: чеки уйдут сами, когда связь вернётся.",
      async run(mem) {
        const n = d.kassasOnline();
        if (d.uptime() < 10 * MIN) { mem.peak = []; return null; } // после перезапуска кассы возвращаются не сразу
        mem.peak = (mem.peak || []).filter((x) => now() - x.at < 15 * MIN);
        const peak = Math.max(0, ...mem.peak.map((x) => x.n));
        const lost = peak >= 5 && n <= peak * 0.3;
        if (!lost) mem.peak.push({ at: now(), n });
        return lost ? `Было ${peak}, осталось ${n} — так бывает, когда рвётся связь с сервером, а не у заведений.` : null;
      },
    },
    {
      id: "mail", title: "Почта сервера", every: 30 * MIN, needs: 3, urgent: true,
      advice: "проверьте почтовый ящик сервера: не сменился ли пароль и не ограничена ли отправка. Без почты нельзя зарегистрироваться и войти по коду.",
      async run() { const why = await d.mailProblem(); return why ? `Письма не уходят: ${why}` : null; },
    },
    {
      id: "builds", title: "Сборка приложений для касс", every: 10 * MIN, needs: 1, fixEvery: 45 * MIN,
      advice: "откройте «Устройства» этого заведения и нажмите «Собрать приложения»; не поможет — перешлите разработчику.",
      async run(mem) {
        const list = await d.failedBuilds();
        mem.ids = list.map((x) => x.tenantId).slice(0, 5);
        if (!list.length) return null;
        return `Не собралось у ${list.length} ${plural(list.length, "заведения", "заведений", "заведений")}: ${list.slice(0, 3).map((x) => `«${x.name}» (${x.why})`).join(", ")}. Кассы работают на прежней версии.`;
      },
      async fix(_, mem) {
        let n = 0;
        for (const id of mem.ids || []) if (await d.rebuild(id)) n += 1;
        return n ? "запустил сборку заново" : null;
      },
    },
    {
      id: "rollout", title: "Обновление касс остановилось", every: 10 * MIN, needs: 1, causes: ["builds"], fixEvery: 2 * HOUR,
      advice: "Панель → «Обновить приложения всем». Остановилось снова — перешлите причину разработчику.",
      async run() {
        const r = await d.rollout();
        if (r.state === "paused") return `Обновление приостановлено: ${r.reason || "причина не записана"}.`;
        return r.state === "running" && now() - r.startedAt > 8 * HOUR ? `Обновление идёт уже ${Math.round((now() - r.startedAt) / HOUR)} ч и не заканчивается.` : null;
      },
    },
    {
      id: "pull", title: "Связь с GitHub", every: 10 * MIN, needs: 2, causes: ["disk"],
      advice: "кассы и сервер работают, но обновления могут не доходить. Перешлите это сообщение разработчику.",
      run: async () => d.pull(),
    },
    {
      id: "reach", title: "Обновление не доходит до касс", every: HOUR, needs: 2, causes: ["builds", "rollout", "site"],
      advice: "на одной из этих касс откройте меню ☰ → «Обновления» и посмотрите, что она пишет; перешлите скриншот разработчику.",
      async run() {
        const r = await d.reach();
        // Обновить может только человек, поэтому одна-две кассы на прежней версии — не беда.
        return r && r.total >= 3 && r.updated === 0 && now() - r.doneAt > 24 * HOUR
          ? `Сборки готовы уже ${Math.round((now() - r.doneAt) / HOUR)} ч, но ни одна касса из ${r.total}, что были на связи, новую версию не поставила.` : null;
      },
    },
    {
      id: "jobs", title: "Задачи по расписанию", every: 15 * MIN, needs: 1, causes: ["db"],
      advice: "перешлите это сообщение разработчику.",
      async run() {
        const bad = d.jobs().filter((j) => j.fails >= 2);
        return bad.length ? `Не выполняются: ${bad.slice(0, 4).map((j) => `${j.name} (${j.error})`).join("; ")}.` : null;
      },
    },
    {
      id: "backup", title: "Резервная копия на сервере", every: HOUR, needs: 2, causes: ["disk"], fixEvery: 3 * HOUR,
      advice: "откройте Панель → «Безопасность» → «Сделать копию сейчас» и посмотрите, что ответит.",
      async run() {
        const at = await d.lastBackupAt();
        const age = at ? now() - at : 0;
        return !at ? "Копии базы на сервере нет ни одной." : age > 30 * HOUR ? `Последней копии ${Math.round(age / HOUR)} ч, а должна делаться каждые сутки.` : null;
      },
      async fix() { return (await d.makeBackup()) ? "сделал копию" : null; },
    },
    {
      id: "noise", title: "Необычно много ошибок в журнале", every: HOUR, needs: 1, causes: ["db", "disk", "site", "pii", "mail", "crash500", "jobs"],
      advice: "перешлите это сообщение разработчику: сами по себе ошибки могут не мешать, но так начинаются поломки.",
      async run(mem) {
        const { count, top } = d.logErrors();
        const hour = new Date(now() + 3 * HOUR).getUTCHours();
        const u = usual(mem, hour, count, 40);
        return u.odd ? `За час ${count}, обычно в это время около ${Math.round(u.was)}. Чаще всего: ${top}` : null;
      },
    },
  ];
}

module.exports = { watchChecks, daysLeft, usual, ms };
