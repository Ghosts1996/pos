"use strict";
/**
 * Убирает временную папку теста. Сервер в том же процессе мог в этот миг
 * дописывать файл (копия входов, база) — тогда rmSync говорит «папка не
 * пуста»: ждём и убираем ещё раз. На проверки теста это не влияет.
 */
const fs = require("fs");

module.exports = function rmTmp(dir) {
  for (let i = 0; ; i++) {
    try {
      return fs.rmSync(dir, { recursive: true, force: true });
    } catch (e) {
      if (i >= 40 || !["ENOTEMPTY", "EBUSY", "EPERM"].includes(e.code)) throw e;
      Atomics.wait(new Int32Array(new SharedArrayBuffer(4)), 0, 0, 50);
    }
  }
};
