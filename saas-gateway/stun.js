"use strict";
// Свой STUN-сервер (RFC 5389, только Binding): кассе он сообщает её внешний
// адрес, чтобы две кассы заведения соединились напрямую (камера через кассу).
// Видео через сервер не идёт — только этот короткий ответ «твой адрес такой».
const dgram = require("dgram");

const MAGIC = 0x2112a442;

function bindingResponse(msg, rinfo) {
  if (msg.length < 20 || msg.readUInt16BE(0) !== 0x0001 || msg.readUInt32BE(4) !== MAGIC) return null;
  const tid = msg.subarray(8, 20);
  const v6 = rinfo.family === "IPv6" || rinfo.family === 6;
  if (v6) return null; // кассам хватает IPv4
  const attr = Buffer.alloc(12);
  attr.writeUInt16BE(0x0020, 0); // XOR-MAPPED-ADDRESS
  attr.writeUInt16BE(8, 2);
  attr.writeUInt8(0, 4);
  attr.writeUInt8(0x01, 5);
  attr.writeUInt16BE(rinfo.port ^ (MAGIC >>> 16), 6);
  const ip = rinfo.address.replace(/^::ffff:/, "").split(".").map(Number);
  if (ip.length !== 4 || ip.some((n) => !(n >= 0 && n <= 255))) return null;
  attr.writeUInt32BE(((((ip[0] << 24) | (ip[1] << 16) | (ip[2] << 8) | ip[3]) ^ MAGIC) >>> 0), 8);
  const head = Buffer.alloc(20);
  head.writeUInt16BE(0x0101, 0);
  head.writeUInt16BE(attr.length, 2);
  head.writeUInt32BE(MAGIC, 4);
  tid.copy(head, 8);
  return Buffer.concat([head, attr]);
}

function startStun(port = 3478, log = () => {}) {
  const sock = dgram.createSocket("udp4");
  let count = 0;
  let windowAt = Date.now();
  sock.on("message", (msg, rinfo) => {
    if (Date.now() - windowAt > 1000) { windowAt = Date.now(); count = 0; }
    if (++count > 2000) return; // защита от потока
    const res = bindingResponse(msg, rinfo);
    if (res) sock.send(res, rinfo.port, rinfo.address);
  });
  sock.on("error", (e) => { log(`STUN: ${e.message}`); try { sock.close(); } catch {} });
  sock.bind(port);
  return sock;
}

module.exports = { bindingResponse, startStun };
