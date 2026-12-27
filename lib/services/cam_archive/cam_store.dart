import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:isolate';
import 'dart:typed_data';

import 'mp4_mux.dart';
import 'rtsp_pull.dart';

/// Записи камер на диске: `<папка>/<камера>/<начало, мс>.zcam`, по пять минут.
///
/// Файл — строка-заголовок (кодек и служебные наборы), дальше кадры: длина,
/// ключевой ли, время по часам устройства, время камеры, части кадра.
/// Питание пропало посреди записи — теряется только последний кадр.
class CamStore {
  final Directory root;
  CamStore(this.root);

  static const segmentMs = 5 * 60000;

  final _files = <String, List<_Seg>>{}; // камера → по времени
  final _open = <String, _Writer>{};
  final _names = <String, String>{}; // папка → адрес камеры

  static String keyOf(String host) => host.replaceAll(RegExp(r'[^A-Za-z0-9_-]'), '_');

  Iterable<String> get cams => {
        for (final e in _files.entries)
          if (e.value.isNotEmpty) e.key,
        ..._open.keys
      };
  int get usedBytes =>
      _files.values.expand((l) => l).fold(0, (a, s) => a + s.bytes) + _open.values.fold(0, (a, w) => a + w.bytes);

  int get closedBytes => _files.values.expand((l) => l).fold(0, (a, s) => a + s.bytes);

  int? firstMs(String host) => _files[host]?.firstOrNull?.from ?? _open[host]?.from;
  int? lastMs(String host) => _open[host]?.to ?? _files[host]?.lastOrNull?.to;

  /// Сколько занимают сутки записи — по тому, что уже записано (null — рано судить).
  int? bytesPerDay() {
    var bytes = 0.0;
    for (final l in _files.values) {
      final ms = l.fold<int>(0, (a, s) => a + (s.to - s.from));
      if (ms < 10 * 60000) continue;
      bytes += l.fold<int>(0, (a, s) => a + s.bytes) / ms * 86400000;
    }
    return bytes == 0 ? null : bytes.round();
  }

  Future<void> open() async {
    await root.create(recursive: true);
    await for (final d in root.list()) {
      if (d is! Directory) continue;
      final name = d.uri.pathSegments.where((x) => x.isNotEmpty).last;
      final list = <_Seg>[];
      String? host;
      await for (final f in d.list()) {
        if (f is! File || !f.path.endsWith('.zcam')) continue;
        final from = int.tryParse(f.uri.pathSegments.last.split('.').first);
        final size = await f.length();
        if (from == null || size < 64) {
          await f.delete().then((_) {}, onError: (Object _) {});
          continue;
        }
        final m = (await f.lastModified()).millisecondsSinceEpoch;
        list.add(_Seg(f.path, from, m > from && m - from < 2 * segmentMs ? m : from + segmentMs, size));
        host ??= await _hostOf(f);
      }
      if (list.isEmpty) continue;
      list.sort((a, b) => a.from - b.from);
      _names[name] = host ?? name;
      _files[host ?? name] = list;
    }
  }

  static Future<String?> _hostOf(File f) async {
    try {
      final raf = await f.open();
      try {
        final b = await raf.read(4096);
        final end = b.indexOf(10);
        return end < 0 ? null : (jsonDecode(utf8.decode(b.sublist(0, end))) as Map)['cam'] as String?;
      } finally {
        await raf.close();
      }
    } catch (_) {
      return null;
    }
  }

  void add(String host, CamFrame f, List<Uint8List> sets, bool hevc, int now) {
    var w = _open[host];
    if (w != null && (now < w.to || (f.key && (now - w.from >= segmentMs || !w.same(sets))))) {
      cut(host); // пора новый файл, сменились настройки камеры или часы ушли назад
      w = null;
    }
    if (w == null) {
      if (!f.key) return; // начинать можно только с ключевого кадра
      final dir = Directory('${root.path}/${keyOf(host)}')..createSync(recursive: true);
      w = _open[host] = _Writer(File('${dir.path}/$now.zcam'), host, now, sets, hevc);
    }
    w.add(f, now);
  }

  /// Закрыть текущий файл камеры.
  void cut(String host) {
    final w = _open.remove(host);
    if (w == null) return;
    w.close();
    final l = _files.putIfAbsent(host, () => []);
    l.add(_Seg(w.file.path, w.from, w.to, w.bytes));
    l.sort((a, b) => a.from - b.from);
  }

  Future<void> close() async {
    for (final h in _open.keys.toList()) {
      cut(h);
    }
  }

  /// Стереть старое: дольше [days] суток, сверх [maxBytes] и всё, что мешает
  /// оставить устройству [reserve] свободного места.
  Future<void> clean({required int days, required int maxBytes, int? free, int reserve = 0, int? now}) async {
    final old = (now ?? DateTime.now().millisecondsSinceEpoch) - days * 86400000;
    var used = usedBytes;
    var room = free;
    while (true) {
      _Seg? first;
      String cam = '';
      _files.forEach((h, l) {
        if (l.isNotEmpty && (first == null || l.first.from < first!.from)) {
          first = l.first;
          cam = h;
        }
      });
      final s = first;
      if (s == null) return;
      final tight = room != null && room < reserve;
      if (s.to >= old && used <= maxBytes && !tight) return;
      _files[cam]!.removeAt(0);
      try {
        await File(s.path).delete();
      } catch (_) {
        // Уже нет — и хорошо; занят — сотрём после перезапуска.
      }
      used -= s.bytes;
      if (room != null) room += s.bytes;
    }
  }

  /// Отрезок записи камеры в MP4 (во временной папке) или null — записи нет.
  Future<File?> clip(String host, int from, int to) async {
    for (final w in _open.values) {
      w.flush();
    }
    final paths = [
      for (final s in _files[host] ?? const <_Seg>[])
        if (s.to >= from && s.from <= to) s.path,
      if (_open[host] case final w? when w.from <= to) w.file.path,
    ];
    if (paths.isEmpty) return null;
    final out = '${Directory.systemTemp.path}/zal_clip_${DateTime.now().microsecondsSinceEpoch}.mp4';
    final ok = await Isolate.run(() {
      final d = clipBytes(paths, from, to);
      if (d == null) return false;
      File(out).writeAsBytesSync(d, flush: true);
      return true;
    });
    return ok ? File(out) : null;
  }

  /// Кадры из файлов [paths] с ближайшего ключевого до [from] и до [to].
  static Uint8List? clipBytes(List<String> paths, int from, int to) {
    final all = <({int wall, Mp4Sample s})>[];
    List<Uint8List>? sets;
    var hevc = false;
    for (final p in paths) {
      final Uint8List d;
      try {
        d = File(p).readAsBytesSync();
      } catch (_) {
        continue;
      }
      final end = d.indexOf(10);
      if (end < 0) continue;
      final Map head;
      try {
        head = jsonDecode(utf8.decode(d.sublist(0, end))) as Map;
      } catch (_) {
        continue;
      }
      final own = [for (final x in head['sets'] as List) base64.decode('$x')];
      // Камеру перенастроили посреди отрезка — берём часть с одним видом кадров.
      if (sets != null && !_Writer.equal(sets, own)) {
        if (all.isNotEmpty && all.last.wall >= from) break;
        all.clear();
      }
      sets = own;
      hevc = head['hevc'] == true;
      final bd = ByteData.sublistView(d);
      int? wall0, rtp0, prev;
      for (var i = end + 1; i + 17 <= d.length;) {
        final n = bd.getUint32(i);
        if (n > d.length - i - 17) break; // питание пропало на этом кадре
        final wall = bd.getUint32(i + 5) * 0x100000000 + bd.getUint32(i + 9), rtp = bd.getUint32(i + 13);
        // Ровный ход — по часам камеры; прыгнули — заново от часов кассы.
        if (rtp0 == null || ((rtp - prev!) & 0xffffffff) > 90000 * 10) {
          wall0 = wall;
          rtp0 = rtp;
        }
        prev = rtp;
        final t = wall0! * 90 + ((rtp - rtp0) & 0xffffffff);
        all.add((wall: wall, s: (data: Uint8List.sublistView(d, i + 17, i + 17 + n), pts: t, dts: t, key: d[i + 4] == 1)));
        i += 17 + n;
      }
    }
    if (sets == null) return null;
    var a = all.lastIndexWhere((x) => x.s.key && x.wall <= from);
    if (a < 0) a = all.indexWhere((x) => x.s.key);
    if (a < 0 || all[a].wall > to) return null;
    final part = [for (final x in all.skip(a)) if (x.wall <= to) x.s];
    return Mp4Mux.build(part, sets, hevc: hevc);
  }
}

class _Seg {
  final String path;
  final int from, to, bytes;
  _Seg(this.path, this.from, this.to, this.bytes);
}

class _Writer {
  final File file;
  final int from;
  final List<Uint8List> sets;
  final RandomAccessFile _raf;
  int to, bytes = 0;
  final _buf = BytesBuilder(copy: false);
  int _flushed = 0;

  _Writer(this.file, String host, this.from, this.sets, bool hevc)
      : to = from,
        _raf = file.openSync(mode: FileMode.write) {
    final h = utf8.encode('${jsonEncode({'v': 1, 'cam': host, 'hevc': hevc, 'sets': [for (final s in sets) base64.encode(s)]})}\n');
    _buf.add(h);
    bytes = h.length;
  }

  static bool equal(List<Uint8List> a, List<Uint8List> b) {
    if (a.length != b.length) return false;
    for (var i = 0; i < a.length; i++) {
      if (a[i].length != b[i].length) return false;
      for (var k = 0; k < a[i].length; k++) {
        if (a[i][k] != b[i][k]) return false;
      }
    }
    return true;
  }

  bool same(List<Uint8List> x) => equal(sets, x);

  void add(CamFrame f, int now) {
    final n = f.nals.fold<int>(0, (a, x) => a + 4 + x.length);
    final h = Uint8List(17);
    ByteData.sublistView(h)
      ..setUint32(0, n)
      ..setUint8(4, f.key ? 1 : 0)
      ..setUint32(5, now ~/ 0x100000000)
      ..setUint32(9, now % 0x100000000)
      ..setUint32(13, f.rtp);
    _buf.add(h);
    for (final x in f.nals) {
      _buf.add([(x.length >> 24) & 255, (x.length >> 16) & 255, (x.length >> 8) & 255, x.length & 255]);
      _buf.add(x);
    }
    bytes += 17 + n;
    to = now;
    if (_buf.length > 256 << 10 || now - _flushed > 3000) {
      flush();
      _flushed = now;
    }
  }

  void flush() {
    if (_buf.isEmpty) return;
    try {
      _raf.writeFromSync(_buf.takeBytes());
    } catch (_) {
      _buf.clear(); // диск полон: копить в памяти нельзя
      rethrow;
    }
  }

  void close() {
    try {
      flush();
    } catch (_) {}
    try {
      _raf.closeSync();
    } catch (_) {}
  }
}
