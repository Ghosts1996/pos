import 'dart:async';
import 'dart:convert';
import 'dart:js_interop';

import 'package:flutter/foundation.dart';
import 'package:web/web.dart' as web;

import 'cache_store.dart' show CacheEntry;
import 'engine_disk.dart';

EngineDisk? openWebDisk() => WebDisk();

/// Память веб-кассы — IndexedDB: у каждого документа своя запись, поэтому
/// сливать журнал не нужно. Записи ждут диска (durability: strict): айфон
/// закрывает свёрнутое приложение без предупреждения.
class WebDisk implements EngineDisk {
  WebDisk([this.name = 'zal_data']);
  final String name;

  static const _docs = 'docs', _files = 'files';

  Future<web.IDBDatabase>? _db;

  Future<web.IDBDatabase> _open() => _db ??= () async {
        final done = Completer<web.IDBDatabase>();
        final req = web.window.indexedDB.open(name, 1);
        req.onupgradeneeded = ((web.Event _) {
          final db = req.result as web.IDBDatabase;
          for (final s in const [_docs, _files]) {
            if (!db.objectStoreNames.contains(s)) db.createObjectStore(s);
          }
        }).toJS;
        req.onsuccess = ((web.Event _) => done.complete(req.result as web.IDBDatabase)).toJS;
        req.onerror = ((web.Event _) => done.completeError(StateError('IndexedDB: ${req.error?.message}'))).toJS;
        final db = await done.future.timeout(const Duration(seconds: 15));
        // Айфон обрывает связь с базой у свёрнутого приложения.
        db.onclose = ((web.Event _) => _db = null).toJS;
        return db;
      }();

  /// Одна транзакция. Связь с базой оборвалась (айфон после сна) — открываем
  /// её заново и повторяем один раз.
  Future<T> _tx<T>(String store, String mode, T Function(web.IDBObjectStore) job) async {
    for (var again = false;; again = true) {
      try {
        final db = await _open();
        final done = Completer<void>();
        final tx = db.transaction(store.toJS, mode, web.IDBTransactionOptions(durability: 'strict'));
        void fail(String what) {
          if (!done.isCompleted) done.completeError(StateError('IndexedDB: $what ${tx.error?.message ?? ''}'));
        }

        tx.oncomplete = ((web.Event _) {
          if (!done.isCompleted) done.complete();
        }).toJS;
        tx.onerror = ((web.Event _) => fail('ошибка')).toJS;
        tx.onabort = ((web.Event _) => fail('отменено')).toJS;
        final out = job(tx.objectStore(store));
        await done.future.timeout(const Duration(seconds: 20));
        return out;
      } catch (e) {
        _db = null;
        if (again) rethrow;
        debugPrint('local-db: память браузера не ответила, повторяем: $e');
      }
    }
  }

  @override
  Future<List<CacheEntry>> load() async {
    final req = await _tx(_docs, 'readonly', (s) => s.getAll());
    final out = <CacheEntry>[];
    for (final v in (req.result as JSArray).toDart) {
      try {
        final l = jsonDecode((v as JSString).toDart) as List;
        if (l.length < 4) continue;
        out.add((l[0] as String, l[1] as Map<String, Object?>?, (l[2] as num).toInt(), (l[3] as num).toInt()));
      } catch (_) {/* одна испорченная запись не мешает остальным */}
    }
    return out;
  }

  /// Строка — `["путь",…]`; из одного пути — документ забыт.
  static (String path, bool forget) _head(String line) {
    var q = 2;
    while (line.codeUnitAt(q) != 0x22) {
      q += line.codeUnitAt(q) == 0x5C ? 2 : 1; // \" внутри пути
    }
    return (jsonDecode(line.substring(1, q + 1)) as String, line.codeUnitAt(q + 1) == 0x5D);
  }

  @override
  Future<void> append(Iterable<String> lines) async {
    final batch = [for (final line in lines) (_head(line), line)];
    await _tx(_docs, 'readwrite', (s) {
      for (final ((path, forget), line) in batch) {
        if (forget) {
          s.delete(path.toJS);
        } else {
          s.put(line.toJS, path.toJS);
        }
      }
    });
  }

  @override
  Future<void> mergeIfDue() async {}

  @override
  Future<String?> readText(String name) async {
    final req = await _tx(_files, 'readonly', (s) => s.get(name.toJS));
    final v = req.result;
    return v.typeofEquals('string') ? (v as JSString).toDart : null;
  }

  @override
  Future<void> writeText(String name, String content) =>
      _tx(_files, 'readwrite', (s) => s.put(content.toJS, name.toJS));

  @override
  Future<void> setAside(String name, String to) async {
    final text = await readText(name);
    if (text == null) return;
    await _tx(_files, 'readwrite', (s) {
      s.put(text.toJS, to.toJS);
      s.delete(name.toJS);
    });
  }
}
