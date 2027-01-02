"use strict";
// Общие подделки для тестов шлюза: память вместо Firestore и admin.firestore.
const crypto = require("crypto");

// ---------- память вместо Firestore (только то, что нужно guest-pay.js)
function fakeDb() {
  const store = new Map();
  const ref = (path) => ({
    path,
    id: path.split("/").pop(),
    collection: (name) => col(`${path}/${name}`),
    get: async () => snap(path),
    set: async (data, opts) => { store.set(path, opts && opts.merge ? { ...(store.get(path) || {}), ...data } : { ...data }); },
    update: async (data) => { applyUpdate(path, data); },
    delete: async () => { store.delete(path); },
  });
  const snap = (path) => ({ exists: store.has(path), id: path.split("/").pop(), ref: ref(path), data: () => (store.has(path) ? { ...store.get(path) } : undefined) });
  function applyUpdate(path, data) {
    const cur = { ...(store.get(path) || {}) };
    for (const [k, v] of Object.entries(data)) {
      // «a.b.c» — вложенное поле, как в update() Firestore.
      const parts = k.split(".");
      let o = cur;
      for (const p of parts.slice(0, -1)) {
        o[p] = o[p] && typeof o[p] === "object" ? { ...o[p] } : {};
        o = o[p];
      }
      const last = parts[parts.length - 1];
      if (v && v.__del) delete o[last];
      else if (v && v.__inc !== undefined) o[last] = (Number(o[last]) || 0) + v.__inc;
      else if (v && v.__union) o[last] = [...new Set([...(o[last] || []), ...v.__union])];
      else o[last] = v;
    }
    store.set(path, cur);
  }
  function col(path) {
    const filters = [];
    let max = Infinity;
    const q = {
      doc: (id) => ref(`${path}/${id || crypto.randomBytes(6).toString("hex")}`),
      add: async (data) => { const r = ref(`${path}/${crypto.randomBytes(6).toString("hex")}`); await r.set(data); return r; },
      where: (f, op, v) => { filters.push([f, op, v]); return q; },
      limit: (n) => { max = n; return q; },
      get: async () => {
        const docs = [...store.keys()]
          .filter((k) => k.startsWith(`${path}/`) && !k.slice(path.length + 1).includes("/"))
          .map(snap)
          .filter((d) => filters.every(([f, op, v]) => {
            const x = d.data()[f];
            const num = (y) => (y && typeof y.toMillis === "function" ? y.toMillis() : y instanceof Date ? y.getTime() : y);
            if (op === "in") return Array.isArray(v) && v.includes(x);
            if (op === ">=") return x !== undefined && num(x) >= num(v);
            if (op === "<") return x !== undefined && num(x) < num(v);
            if (op === ">") return x !== undefined && num(x) > num(v);
            return x === v;
          }))
          .slice(0, max);
        return { docs, size: docs.length };
      },
    };
    return q;
  }
  let chain = Promise.resolve();
  const db = {
    collection: (name) => col(name),
    batch: () => {
      const ops = [];
      return {
        set: (r, d, o) => ops.push(() => r.set(d, o)),
        update: (r, d) => ops.push(() => applyUpdate(r.path, d)),
        delete: (r) => ops.push(() => r.delete()),
        commit: async () => { for (const op of ops) await op(); },
      };
    },
    // По одной, как в настоящей базе: вторая видит, что записала первая.
    runTransaction: (fn) => {
      const job = chain.then(() => fn({
        get: async (r) => r.get(),
        set: (r, d, o) => r.set(d, o),
        update: (r, d) => applyUpdate(r.path, d),
      }));
      chain = job.catch(() => {});
      return job;
    },
  };
  return { db, store };
}

const admin = {
  firestore: {
    Timestamp: { now: () => ({ toMillis: () => Date.now() }), fromMillis: (ms) => ({ toMillis: () => ms }) },
    FieldValue: { increment: (n) => ({ __inc: n }), arrayUnion: (...v) => ({ __union: v }), delete: () => ({ __del: true }) },
  },
};
class HttpError extends Error { constructor(status, msg) { super(msg); this.status = status; } }

module.exports = { fakeDb, admin, HttpError };

