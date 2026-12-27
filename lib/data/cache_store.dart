import 'dart:convert';
import 'dart:io';
import 'dart:math';
import 'dart:typed_data';

import 'package:flutter/foundation.dart';

import 'engine_disk.dart';

/// Документ из памяти на диске: путь, данные (null — документа нет, и это
/// известно), версия, когда видели (секунды).
typedef CacheEntry = (String path, Map<String, Object?>? data, int ver, int seenAt);

/// Память кассы на диске: основа (cache.base) и журнал изменений (cache.log).
///
/// Раньше при любом изменении касса раз в три секунды собирала и записывала
/// всю память одним файлом. У заведения с историей за месяц это 8–20 МБ: на
/// слабом моноблоке экран замирал на полсекунды-секунду, а диск изнашивался
/// гигабайтами в час. Теперь в журнал дописываются только изменившиеся
/// документы, а сливает его с основой отдельный поток.
///
/// Строка файла: `["путь",данные,версия,когда]` — документ, `["путь"]` —
/// документ забыт; последняя строка о документе главная. Читаем по порядку:
/// основа → cache.log.1 (журнал, который сливают) → cache.log. Прерванное
/// слияние можно повторить: те же строки дают тот же итог.
class CacheStore implements EngineDisk {
  CacheStore(this.dir, {this.minLogBytes = 1 << 20});

  final Directory dir;

  /// С какого размера журнал сливают с основой (и не меньше половины её
  /// размера — иначе большую основу переписывали бы слишком часто).
  final int minLogBytes;

  int _logBytes = 0;
  int _baseBytes = 0;
  bool _merging = false;
  Future<void> _chain = Future.value();

  String get _path => dir.path;

  /// Всё, что запомнили. Разбор — в отдельном потоке.
  @override
  Future<List<CacheEntry>> load() async {
    if (!const [_base, _oldLog, _log, _legacy].any((n) => File('$_path/$n').existsSync())) return const [];
    final entries = await compute(_loadAll, _path);
    _baseBytes = _sizeOf('$_path/$_base');
    _logBytes = _sizeOf('$_path/$_log') + _sizeOf('$_path/$_oldLog');
    return entries;
  }

  static int _sizeOf(String path) {
    final s = FileStat.statSync(path);
    return s.type == FileSystemEntityType.file ? s.size : 0;
  }

  /// Строка журнала: документ, как он сейчас, или «забыт» (entry == null).
  /// Не записалось (в данных то, чего не бывает в JSON) — тоже «забыт»:
  /// устаревшая строка хуже отсутствующей.
  static String line(String path, CacheEntry? entry) {
    if (entry != null) {
      try {
        return jsonEncode([path, entry.$2, entry.$3, entry.$4]);
      } catch (e) {
        debugPrint('local-db: документ не сохранён: $e');
      }
    }
    return jsonEncode([path]);
  }

  /// Дописать строки в журнал. Записи идут по очереди; вернулись — на диске.
  @override
  Future<void> append(Iterable<String> lines) {
    // Перевод строки и в начале: если прошлую запись оборвало выключение
    // питания, её обрывок не склеится с новой строкой.
    final bytes = utf8.encode('\n${lines.join('\n')}\n');
    return _queue(() async {
      await dir.create(recursive: true);
      await File('$_path/$_log').writeAsBytes(bytes, mode: FileMode.append, flush: true);
      _logBytes += bytes.length;
    });
  }

  Future<void> _queue(Future<void> Function() job) {
    final next = _chain.then((_) => job());
    _chain = next.catchError((_) {});
    return next;
  }

  bool get mergeDue => !_merging && _logBytes > max(minLogBytes, _baseBytes ~/ 2);

  /// Журнал вырос — слить с основой. Пока идёт слияние, новые изменения
  /// пишутся в новый журнал.
  @override
  Future<void> mergeIfDue() async {
    if (!mergeDue) return;
    _merging = true;
    try {
      await _queue(() async {
        // Остался от прерванного слияния — сначала закончим с ним.
        if (await File('$_path/$_oldLog').exists()) return;
        await File('$_path/$_log').rename('$_path/$_oldLog');
        _logBytes = 0;
      });
      _baseBytes = await compute(_merge, _path);
      _logBytes = _sizeOf('$_path/$_log');
    } catch (e) {
      debugPrint('local-db: журнал памяти не слит (повторим): $e');
    } finally {
      _merging = false;
    }
  }

  @override
  Future<String?> readText(String name) async {
    final f = File('$_path/$name');
    return await f.exists() ? await f.readAsString() : null;
  }

  /// Через временный файл.
  @override
  Future<void> writeText(String name, String content) async {
    await dir.create(recursive: true);
    final tmp = File('$_path/$name.tmp');
    await tmp.writeAsString(content, flush: true);
    // Windows: антивирус или поиск на миг держат прежний файл — повторяем.
    for (var i = 1;; i++) {
      try {
        await tmp.rename('$_path/$name');
        break;
      } on FileSystemException {
        if (i >= 6 || !tmp.existsSync()) rethrow;
        await Future<void>.delayed(Duration(milliseconds: 25 * i));
      }
    }
  }

  @override
  Future<void> setAside(String name, String to) => File('$_path/$name').rename('$_path/$to');
}

const _base = 'cache.base';
const _log = 'cache.log';
const _oldLog = 'cache.log.1';
const _legacy = 'cache.json'; // память одним файлом — до 24.12.2026

// ------------------------------------------------------ в отдельном потоке

typedef _Span = (int layer, int start, int end);

List<Uint8List> _readLayers(String dir, List<String> names) => [
      for (final n in names)
        File('$dir/$n').existsSync() ? File('$dir/$n').readAsBytesSync() : Uint8List(0),
    ];

/// Последняя строка о каждом документе. Строки журналов проверяем целиком:
/// хвост мог оборваться вместе с питанием; основа записана сразу вся.
Map<String, _Span> _lastLines(List<Uint8List> layers) {
  final last = <String, _Span>{};
  for (var n = 0; n < layers.length; n++) {
    final b = layers[n];
    for (var i = 0; i < b.length;) {
      var e = i;
      while (e < b.length && b[e] != 0x0A) {
        e++;
      }
      final (start, end) = (i, e);
      i = e + 1;
      if (end - start < 4 || b[start] != 0x5B || b[start + 1] != 0x22 || b[end - 1] != 0x5D) continue;
      var q = start + 2;
      while (q < end && b[q] != 0x22) {
        q += b[q] == 0x5C ? 2 : 1; // \" внутри пути
      }
      if (q >= end - 1) continue;
      if (n > 0 && _decode(b, start, end) == null) continue;
      final path = utf8.decode(Uint8List.sublistView(b, start + 2, q), allowMalformed: true);
      last.remove(path); // порядок — по последнему изменению
      if (b[q + 1] == 0x2C) last[path] = (n, start, end);
    }
  }
  return last;
}

/// Строка → запись; не разобралась — null, «забыт» — запись без версии (-1).
CacheEntry? _decode(Uint8List b, int start, int end) {
  try {
    final l = jsonDecode(utf8.decode(Uint8List.sublistView(b, start, end))) as List;
    if (l.length == 1) return (l[0] as String, null, -1, 0);
    return (l[0] as String, l[1] as Map<String, Object?>?, (l[2] as num).toInt(), (l[3] as num?)?.toInt() ?? 0);
  } catch (_) {
    return null;
  }
}

List<CacheEntry> _loadAll(String dir) {
  final layers = _readLayers(dir, const [_base, _oldLog, _log]);
  final out = <String, CacheEntry>{};
  for (final (n, start, end) in _lastLines(layers).values) {
    final e = _decode(layers[n], start, end);
    if (e != null) out[e.$1] = e;
  }
  final legacy = File('$dir/$_legacy');
  if (legacy.existsSync()) {
    try {
      final docs = (jsonDecode(legacy.readAsStringSync()) as Map)['docs'] as Map;
      docs.forEach((p, v) {
        final l = v as List;
        final e = (p as String, l[0] as Map<String, Object?>?, (l[1] as num).toInt(), (l[2] as num?)?.toInt() ?? 0);
        final cur = out[p];
        // Есть и новый вид: касса ненадолго возвращалась на прежнюю версию.
        if (cur == null || e.$3 >= cur.$3) out[p] = e;
      });
    } catch (_) {/* файл не разобрать — память соберётся заново с сервера */}
    try {
      _writeBase(dir, out.values.map((e) => utf8.encode(CacheStore.line(e.$1, e))));
      for (final n in const [_oldLog, _log, _legacy]) {
        final f = File('$dir/$n');
        if (f.existsSync()) f.deleteSync();
      }
    } catch (_) {/* диск полон или занят — переведём в следующий раз */}
  }
  return out.values.toList();
}

/// Основа + закрытый журнал → новая основа. Возвращает её размер.
int _merge(String dir) {
  final layers = _readLayers(dir, const [_base, _oldLog]);
  final size = _writeBase(dir, _lastLines(layers).values.map((s) => Uint8List.sublistView(layers[s.$1], s.$2, s.$3)));
  final old = File('$dir/$_oldLog');
  if (old.existsSync()) old.deleteSync();
  return size;
}

int _writeBase(String dir, Iterable<List<int>> lines) {
  final tmp = File('$dir/$_base.tmp');
  final out = tmp.openSync(mode: FileMode.write);
  var size = 0;
  try {
    final buf = BytesBuilder(copy: false);
    for (final l in lines) {
      buf
        ..add(l)
        ..addByte(0x0A);
      if (buf.length > 1 << 20) {
        size += buf.length;
        out.writeFromSync(buf.takeBytes());
      }
    }
    size += buf.length;
    out
      ..writeFromSync(buf.takeBytes())
      ..flushSync();
  } finally {
    out.closeSync();
  }
  tmp.renameSync('$dir/$_base');
  return size;
}
