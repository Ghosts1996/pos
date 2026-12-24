"use strict";
/**
 * «Долгий ответ» для кабинета. Перед сервером стоит nginx: он ждёт ответа
 * минуту и обрывает соединение, а ИИ читает меню, накладную или план зала
 * дольше — владелец видел ошибку, хотя распознавание шло (и было оплачено).
 * Так же долго отвечают «Меркурий» (несколько ВСД сразу), ЭДО и 1С.
 *
 * С полем bg: true обработчик работает дальше сам, а в ответ сразу уходит
 * номер задания; кабинет спрашивает результат полем bgResult раз в
 * несколько секунд (callSlow в console.js). Без bg — всё как раньше.
 * Задания — в памяти, 15 минут, только тому, кто начал.
 */
const crypto = require("crypto");

function createBgAnswer({ verifyAuth, parseJsonBody, sendJson, HttpError, now = () => Date.now(), ttlMs = 15 * 60000, perUser = 4 }) {
  const jobs = new Map(); // id → { uid, status, code, body, at }

  function sweep() {
    for (const [id, j] of jobs) if (now() - j.at > ttlMs) jobs.delete(id);
  }

  /** Обработчик пишет ответ сюда, а не в соединение. */
  function capture() {
    const out = { code: 200, text: "" };
    return {
      out, req: { method: "POST", headers: {} }, headersSent: false,
      getHeader: () => undefined, setHeader: () => {},
      writeHead(code) { out.code = code; this.headersSent = true; return this; },
      end(b) { out.text = b ? b.toString("utf8") : ""; },
    };
  }

  const wrap = (handler) => async (req, res) => {
    const body = await parseJsonBody(req, 1048576);
    // Тело запроса читается один раз — обработчик возьмёт его отсюда.
    if (typeof req._zalBody !== "string") req._zalBody = JSON.stringify(body);
    if (body.bg !== true && body.bgResult === undefined) return handler(req, res);
    const { uid } = await verifyAuth(req);
    sweep();
    if (body.bgResult !== undefined) {
      const j = jobs.get(String(body.bgResult));
      if (!j || j.uid !== uid) throw new HttpError(404, "Задание не найдено — отправьте ещё раз");
      // Ответ мог не дойти — держим его до конца срока, а не до первой выдачи.
      return sendJson(res, 200, j.status === "running" ? { status: "running" } : { status: "done", code: j.code, body: j.body });
    }
    if ([...jobs.values()].filter((j) => j.uid === uid && j.status === "running").length >= perUser) {
      throw new HttpError(429, "Предыдущие снимки ещё читаются — дождитесь их");
    }
    const id = crypto.randomBytes(12).toString("hex");
    const job = { uid, status: "running", code: 0, body: null, at: now() };
    jobs.set(id, job);
    const fake = capture();
    Promise.resolve().then(() => handler(req, fake)).then(() => {
      Object.assign(job, { status: "done", code: fake.out.code, body: JSON.parse(fake.out.text || "{}"), at: now() });
    }).catch((e) => {
      const known = e instanceof HttpError;
      if (!known) console.error(`saas-gateway ${String(req.url || "").split("?")[0]} (задание):`, e && e.stack ? e.stack : e);
      Object.assign(job, { status: "done", code: known ? e.status : 500, at: now(),
        body: { error: known ? e.message : "Внутренняя ошибка сервера — попробуйте ещё раз чуть позже", ...(known && e.code ? { code: e.code } : {}) } });
    });
    return sendJson(res, 200, { bg: id });
  };

  return { wrap, jobs };
}

module.exports = { createBgAnswer };
