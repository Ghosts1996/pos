"use strict";
// «Долгий ответ» (bg-answer.js): распознавание снимков в кабинете идёт
// заданием — соединение живёт минуту, а ИИ читает дольше.
const assert = require("assert");
const { createBgAnswer } = require("./bg-answer");

class HttpError extends Error { constructor(status, message) { super(message); this.status = status; } }
let t = 1000;
const bg = createBgAnswer({
  HttpError, now: () => t, perUser: 2,
  verifyAuth: async (req) => { if (!req.uid) throw new HttpError(401, "войдите"); return { uid: req.uid }; },
  parseJsonBody: async (req) => JSON.parse(req._zalBody || req.raw),
  sendJson: (res, code, obj) => { res.writeHead(code, {}); res.end(Buffer.from(JSON.stringify(obj), "utf8")); },
});
let release;
let seenBody = null;
const slow = bg.wrap(async (req, res) => {
  const body = JSON.parse(req._zalBody);
  seenBody = body;
  if (body.fail) throw Object.assign(new HttpError(422, "не прочитали"), { code: "NO_ROWS" });
  if (body.crash) throw new Error("секрет внутри");
  if (body.wait) await new Promise((r) => { release = r; });
  res.writeHead(200, {}); res.end(Buffer.from(JSON.stringify({ rows: [body.x] })));
});
const call = async (uid, body) => {
  const out = { code: 0, json: null };
  const res = { writeHead(c) { out.code = c; }, end(b) { out.json = JSON.parse(b.toString()); } };
  try { await slow({ uid, raw: JSON.stringify(body), headers: {}, url: "/menuImportAi" }, res); } catch (e) { out.code = e.status; out.json = { error: e.message }; }
  return out;
};
const tick = () => new Promise((r) => setTimeout(r, 5));

(async () => {
  // Без bg — как раньше: ответ сразу.
  assert.deepEqual((await call("u1", { x: 1 })).json, { rows: [1] });
  assert.equal((await call(null, { bg: true })).code, 401);

  // Заданием: номер сразу, потом «идёт», потом готовый ответ — и повторно тоже.
  const start = await call("u1", { x: 2, wait: true, bg: true });
  assert.match(start.json.bg, /^[0-9a-f]{24}$/);
  await tick();
  assert.equal(seenBody.x, 2);
  assert.deepEqual((await call("u1", { bgResult: start.json.bg })).json, { status: "running" });
  assert.equal((await call("u2", { bgResult: start.json.bg })).code, 404, "чужое задание не видно");
  release(); await tick();
  const done = { status: "done", code: 200, body: { rows: [2] } };
  assert.deepEqual((await call("u1", { bgResult: start.json.bg })).json, done);
  assert.deepEqual((await call("u1", { bgResult: start.json.bg })).json, done, "ответ потерялся по дороге — повтор получает тот же");

  // Ошибка обработчика — с её текстом; сбой сервера — без подробностей.
  const f = await call("u1", { fail: true, bg: true }); await tick();
  assert.deepEqual((await call("u1", { bgResult: f.json.bg })).json, { status: "done", code: 422, body: { error: "не прочитали", code: "NO_ROWS" } });
  const log = console.error; console.error = () => {};
  const c = await call("u1", { crash: true, bg: true }); await tick(); console.error = log;
  const cr = (await call("u1", { bgResult: c.json.bg })).json;
  assert.equal(cr.code, 500);
  assert.ok(!JSON.stringify(cr).includes("секрет"));

  // Не больше двух сразу; через 15 минут задание забыто.
  await call("u1", { wait: true, bg: true }); await call("u1", { wait: true, bg: true });
  assert.equal((await call("u1", { bg: true })).code, 429);
  t += 16 * 60000;
  assert.equal((await call("u1", { bgResult: start.json.bg })).code, 404);
  assert.equal((await call("u1", { x: 3, bg: true })).code, 200);
  console.log("bg-answer: все проверки прошли");
})().catch((e) => { console.error(e); process.exit(1); });
