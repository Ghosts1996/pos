"use strict";
const assert = require("assert");
const dgram = require("dgram");
const { bindingResponse, startStun } = require("./stun");

(async () => {
  const req = Buffer.alloc(20);
  req.writeUInt16BE(1, 0);
  req.writeUInt32BE(0x2112a442, 4);
  for (let i = 8; i < 20; i++) req[i] = i;
  const res = bindingResponse(req, { address: "203.0.113.7", port: 50123, family: "IPv4" });
  assert.equal(res.readUInt16BE(0), 0x0101);
  assert.equal(res.readUInt16BE(26) ^ 0x2112, 50123);
  const ip = (res.readUInt32BE(28) ^ 0x2112a442) >>> 0;
  assert.equal([ip >>> 24, (ip >> 16) & 255, (ip >> 8) & 255, ip & 255].join("."), "203.0.113.7");
  assert.equal(bindingResponse(Buffer.from("мусор"), { address: "1.2.3.4", port: 1 }), null);
  // Настоящий UDP-сокет.
  const srv = startStun(0);
  await new Promise((r) => srv.once("listening", r));
  const c = dgram.createSocket("udp4");
  const got = await new Promise((resolve, reject) => {
    c.on("message", resolve);
    c.send(req, srv.address().port, "127.0.0.1");
    setTimeout(() => reject(new Error("STUN не ответил")), 2000);
  });
  assert.equal(got.readUInt16BE(0), 0x0101);
  c.close(); srv.close();
  console.log("stun: ok");
})().catch((e) => { console.error(e); process.exit(1); });
