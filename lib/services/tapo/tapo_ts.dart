import 'dart:io';
import 'dart:isolate';
import 'dart:typed_data';

import '../cam_archive/mp4_mux.dart';

/// Что внутри записи MPEG-TS (для подсказки и починки).
class TsReport {
  int packets = 0;
  int skippedBytes = 0;
  bool pat = false;
  int? pmtPid;
  bool pmt = false;

  /// Потоки из оглавления (PMT): номер → тип потока.
  final Map<int, int> pmtStreams = {};
  int? pcrPid;

  /// Номер видеопотока и кодек по самим кадрам (h264 / h265).
  int? videoPid;
  String? codec;
  int keyframes = 0;
  int? firstPts, lastPts;
  double get seconds => firstPts == null || lastPts == null ? 0 : (lastPts! - firstPts!).abs() / 90000.0;

  /// Коротко — для окна камеры.
  String get summary {
    final parts = <String>[
      codec == null ? 'видео не найдено' : 'видео ${codec!.toUpperCase().replaceAll('H26', 'H.26')}',
      if (seconds > 0) '${seconds.round()} с',
      'ключевых кадров $keyframes',
      pmt ? 'оглавление есть' : 'без оглавления',
      if (pmtStreams.isNotEmpty)
        'потоки ${pmtStreams.entries.map((e) => '${e.key}:0x${e.value.toRadixString(16)}').join(' ')}',
      if (skippedBytes > 0) 'мусор ${skippedBytes ~/ 1024} КБ',
    ];
    return parts.join(' · ');
  }
}

/// Запись с карты Tapo — сырой MPEG-TS камеры (H.264/H.265 + аудио G.711,
/// у некоторых прошивок — нестандартное оглавление). Плеер Android (ExoPlayer)
/// такой поток иногда открывает «без картинки». [TsDoctor] находит видео по
/// самим кадрам и собирает чистый поток: свои PAT/PMT с одним видеопотоком
/// правильного типа, только целые пакеты, без аудио.
class TsDoctor {
  TsDoctor._();

  static const _pmtOut = 0x1000;

  /// Разбор и починка файла в отдельном изоляте (запись — десятки МБ).
  /// Возвращает отчёт и починенный файл (null — чинить нечего или не из чего).
  static Future<({TsReport report, File? fixed, File? mp4})> repairFile(File file) async {
    final path = file.path;
    return Isolate.run(() {
      final data = File(path).readAsBytesSync();
      final r = analyze(data);
      final stem = path.replaceFirst(RegExp(r'\.ts$'), '');
      File? mp4;
      try {
        final m = TsToMp4.convert(data, r);
        if (m != null) mp4 = File('$stem.mp4')..writeAsBytesSync(m, flush: true);
      } catch (_) {}
      final out = rebuild(data, r);
      if (out == null) return (report: r, fixed: null, mp4: mp4);
      final f = File('${stem}_fixed.ts')..writeAsBytesSync(out, flush: true);
      return (report: r, fixed: f, mp4: mp4);
    });
  }

  /// Пакеты по 188 байт с синхробайтом 0x47 (сбитые места пропускаются).
  static Iterable<int> _packets(Uint8List d, TsReport? r) sync* {
    // Следующее место с двумя синхробайтами подряд через 188 (или конец).
    int nextSync(int from) {
      var j = from;
      while (j + 188 < d.length && !(d[j] == 0x47 && d[j + 188] == 0x47)) {
        j++;
      }
      return j + 188 < d.length ? j : -1;
    }

    var i = 0;
    while (i + 188 <= d.length) {
      if (d[i] == 0x47 && (i + 188 >= d.length || d[i + 188] == 0x47)) {
        yield i;
        i += 188;
        continue;
      }
      final j = nextSync(i + 1);
      if (d[i] == 0x47 && (j < 0 || j >= i + 188)) {
        // Целый пакет, за ним мусор: пакет берём, мусор пропускаем.
        yield i;
        if (j < 0) {
          r?.skippedBytes += d.length - i - 188;
          return;
        }
        r?.skippedBytes += j - i - 188;
        i = j;
        continue;
      }
      if (j < 0) {
        r?.skippedBytes += d.length - i;
        return;
      }
      r?.skippedBytes += j - i;
      i = j;
    }
    if (i < d.length) r?.skippedBytes += d.length - i;
  }

  static int _pid(Uint8List d, int p) => ((d[p + 1] & 0x1f) << 8) | d[p + 2];

  /// Начало полезных данных пакета или -1.
  static int _payload(Uint8List d, int p) {
    final afc = (d[p + 3] >> 4) & 3;
    if (afc == 0 || afc == 2) return -1;
    var o = p + 4;
    if (afc == 3) o += 1 + d[p + 4];
    return o < p + 188 ? o : -1;
  }

  static TsReport analyze(Uint8List d) {
    final r = TsReport();
    final pesVideo = <int, int>{}; // pid → число PES видео (stream_id E0–EF)
    final codecVotes = <int, Map<String, int>>{};
    for (final p in _packets(d, r)) {
      r.packets++;
      final pid = _pid(d, p);
      final pusi = (d[p + 1] & 0x40) != 0;
      final o = _payload(d, p);
      if (o < 0) continue;
      if (pid == 0 && pusi && !r.pat) {
        // PAT: первый program_number ≠ 0 → PID таблицы PMT.
        final s = o + 1 + d[o];
        if (s + 12 <= p + 188 && d[s] == 0x00) {
          final len = ((d[s + 1] & 0x0f) << 8) | d[s + 2];
          for (var k = s + 8; k + 4 <= s + 3 + len - 4 && k + 4 <= p + 188; k += 4) {
            final prog = (d[k] << 8) | d[k + 1];
            if (prog != 0) {
              r.pmtPid = ((d[k + 2] & 0x1f) << 8) | d[k + 3];
              break;
            }
          }
          r.pat = true;
        }
        continue;
      }
      if (r.pmtPid != null && pid == r.pmtPid && pusi && !r.pmt) {
        final s = o + 1 + d[o];
        if (s + 12 <= p + 188 && d[s] == 0x02) {
          final len = ((d[s + 1] & 0x0f) << 8) | d[s + 2];
          r.pcrPid = ((d[s + 8] & 0x1f) << 8) | d[s + 9];
          final infoLen = ((d[s + 10] & 0x0f) << 8) | d[s + 11];
          var k = s + 12 + infoLen;
          final end = s + 3 + len - 4;
          while (k + 5 <= end && k + 5 <= p + 188) {
            final type = d[k];
            final epid = ((d[k + 1] & 0x1f) << 8) | d[k + 2];
            final esLen = ((d[k + 3] & 0x0f) << 8) | d[k + 4];
            r.pmtStreams[epid] = type;
            k += 5 + esLen;
          }
          r.pmt = true;
        }
        continue;
      }
      // PES видео: 00 00 01 E0–EF.
      if (pusi && o + 9 <= p + 188 && d[o] == 0 && d[o + 1] == 0 && d[o + 2] == 1) {
        final sid = d[o + 3];
        if (sid >= 0xe0 && sid <= 0xef) {
          pesVideo[pid] = (pesVideo[pid] ?? 0) + 1;
          if ((d[o + 7] & 0x80) != 0 && o + 14 <= p + 188) {
            final b = o + 9;
            final pts = ((d[b] & 0x0e) << 29) | (d[b + 1] << 22) | ((d[b + 2] & 0xfe) << 14) | (d[b + 3] << 7) | (d[b + 4] >> 1);
            if ((r.videoPid ?? pid) == pid) {
              r.firstPts ??= pts;
              r.lastPts = pts;
            }
          }
          final h = o + 9 + d[o + 8];
          _nals(d, h, p + 188, codecVotes.putIfAbsent(pid, () => {}), (key) {
            if ((r.videoPid ?? pid) == pid && key) r.keyframes++;
          });
          r.videoPid ??= pid;
        }
      }
    }
    if (pesVideo.isNotEmpty) {
      r.videoPid = (pesVideo.entries.toList()..sort((a, b) => b.value.compareTo(a.value))).first.key;
      final v = codecVotes[r.videoPid] ?? const {};
      final h265 = v['h265'] ?? 0, h264 = v['h264'] ?? 0;
      r.codec = h265 > h264 ? 'h265' : (h264 > 0 ? 'h264' : (r.pmtStreams[r.videoPid] == 0x24 ? 'h265' : 'h264'));
    }
    return r;
  }

  /// Разбор NAL в начале кадра: голосуем за кодек и считаем ключевые кадры.
  static void _nals(Uint8List d, int from, int to, Map<String, int> votes, void Function(bool key) onFrame) {
    var key = false;
    for (var i = from; i + 4 < to; i++) {
      if (d[i] != 0 || d[i + 1] != 0 || d[i + 2] != 1) continue;
      final b = d[i + 3];
      final b2 = d[i + 4];
      // H.265: forbidden 0, тип (b>>1)&0x3f, второй байт — layer/tid (обычно 0x01).
      final t5 = (b >> 1) & 0x3f;
      if ((b & 0x80) == 0 && b2 == 0x01 && (t5 == 32 || t5 == 33 || t5 == 34 || t5 == 19 || t5 == 20 || t5 == 1)) {
        votes['h265'] = (votes['h265'] ?? 0) + 1;
        if (t5 == 19 || t5 == 20) key = true;
      }
      final t4 = b & 0x1f;
      if ((b & 0x80) == 0 && (t4 == 7 || t4 == 8 || t4 == 5 || t4 == 9) && !(b2 == 0x01 && (t5 == 32 || t5 == 33))) {
        votes['h264'] = (votes['h264'] ?? 0) + 1;
        if (t4 == 5) key = true;
      }
      i += 3;
    }
    onFrame(key);
  }

  /// Чистый поток: новые PAT/PMT (один видеопоток нужного типа), дальше —
  /// только пакеты видео и часов (PCR). Видео не нашли — null.
  static Uint8List? rebuild(Uint8List d, TsReport r) {
    final vpid = r.videoPid;
    if (vpid == null || r.codec == null) return null;
    final type = r.codec == 'h265' ? 0x24 : 0x1b;
    final pcr = (r.pcrPid != null && r.pcrPid != 0x1fff) ? r.pcrPid! : vpid;
    final out = BytesBuilder(copy: false);
    final pat = _patPacket();
    final pmt = _pmtPacket(vpid, type, pcr);
    var cc = 0;
    void tables() {
      pat[3] = 0x10 | (cc & 0x0f);
      pmt[3] = 0x10 | (cc & 0x0f);
      cc++;
      out.add(Uint8List.fromList(pat));
      out.add(Uint8List.fromList(pmt));
    }

    tables();
    var n = 0;
    for (final p in _packets(d, null)) {
      final pid = _pid(d, p);
      if (pid != vpid && pid != pcr) continue;
      out.add(Uint8List.sublistView(d, p, p + 188));
      if (++n % 400 == 0) tables();
    }
    return n == 0 ? null : out.toBytes();
  }

  static Uint8List _section(List<int> body) {
    final crc = _crc32(body);
    return Uint8List.fromList([...body, (crc >> 24) & 0xff, (crc >> 16) & 0xff, (crc >> 8) & 0xff, crc & 0xff]);
  }

  static Uint8List _packet(int pid, Uint8List section) {
    final p = Uint8List(188)..fillRange(0, 188, 0xff);
    p[0] = 0x47;
    p[1] = 0x40 | ((pid >> 8) & 0x1f);
    p[2] = pid & 0xff;
    p[3] = 0x10;
    p[4] = 0; // pointer_field
    p.setRange(5, 5 + section.length, section);
    return p;
  }

  static Uint8List _patPacket() {
    final body = [
      0x00, 0xb0, 13, 0x00, 0x01, 0xc1, 0x00, 0x00, //
      0x00, 0x01, 0xe0 | (_pmtOut >> 8), _pmtOut & 0xff,
    ];
    return _packet(0, _section(body));
  }

  static Uint8List _pmtPacket(int vpid, int type, int pcr) {
    final body = [
      0x02, 0xb0, 18, 0x00, 0x01, 0xc1, 0x00, 0x00, //
      0xe0 | (pcr >> 8), pcr & 0xff, 0xf0, 0x00,
      type, 0xe0 | (vpid >> 8), vpid & 0xff, 0xf0, 0x00,
    ];
    return _packet(_pmtOut, _section(body));
  }

  static int _crc32(List<int> data) {
    var crc = 0xffffffff;
    for (final b in data) {
      crc ^= b << 24;
      for (var i = 0; i < 8; i++) {
        crc = (crc & 0x80000000) != 0 ? ((crc << 1) ^ 0x04c11db7) & 0xffffffff : (crc << 1) & 0xffffffff;
      }
    }
    return crc;
  }
}

/// Запись камеры (MPEG-TS, H.264) → обычный MP4 — его встроенный плеер
/// кассы открывает надёжно (MPEG-TS с камер у части телефонов играет
/// «без картинки»). Только перекладка кадров, без перекодирования.
class TsToMp4 {
  TsToMp4._();

  /// MP4 или null (не H.264 / нет ключевого кадра / нет SPS).
  static Uint8List? convert(Uint8List d, TsReport r) {
    final vpid = r.videoPid;
    if (vpid == null || r.codec != 'h264') return null;
    // 1. PES видеопотока.
    final pes = <BytesBuilder>[];
    for (final p in TsDoctor._packets(d, null)) {
      if (TsDoctor._pid(d, p) != vpid) continue;
      final o = TsDoctor._payload(d, p);
      if (o < 0) continue;
      if ((d[p + 1] & 0x40) != 0) pes.add(BytesBuilder(copy: false));
      if (pes.isEmpty) continue;
      pes.last.add(Uint8List.sublistView(d, o, p + 188));
    }
    // 2. Кадры: PTS/DTS и NAL.
    Uint8List? sps, pps;
    final samples = <({Uint8List data, int pts, int dts, bool key})>[];
    int? lastPts;
    for (final b in pes) {
      final x = b.takeBytes();
      if (x.length < 9 || x[0] != 0 || x[1] != 0 || x[2] != 1) continue;
      final flags = x[7] >> 6;
      final hl = x[8];
      if (9 + hl > x.length) continue;
      int ts(int i) => ((x[i] & 0x0e) << 29) | (x[i + 1] << 22) | ((x[i + 2] & 0xfe) << 14) | (x[i + 3] << 7) | (x[i + 4] >> 1);
      final pts = (flags & 2) != 0 && hl >= 5 ? ts(9) : (lastPts ?? 0) + 3000;
      final dts = flags == 3 && hl >= 10 ? ts(14) : pts;
      lastPts = pts;
      final out = BytesBuilder(copy: false);
      var key = false;
      for (final n in _nals(Uint8List.sublistView(x, 9 + hl))) {
        if (n.isEmpty) continue;
        final t = n[0] & 0x1f;
        if (t == 7) {
          sps ??= Uint8List.fromList(n);
          continue;
        }
        if (t == 8) {
          pps ??= Uint8List.fromList(n);
          continue;
        }
        if (t == 9) continue;
        if (t == 5) key = true;
        out.add([(n.length >> 24) & 0xff, (n.length >> 16) & 0xff, (n.length >> 8) & 0xff, n.length & 0xff]);
        out.add(n);
      }
      if (out.isEmpty) continue;
      samples.add((data: out.takeBytes(), pts: pts, dts: dts, key: key));
    }
    if (sps == null || pps == null) return null;
    return Mp4Mux.build(samples, [sps, pps], hevc: false);
  }

  /// NAL из потока Annex B (00 00 01 / 00 00 00 01).
  static Iterable<Uint8List> _nals(Uint8List b) sync* {
    var i = 0, start = -1;
    while (i + 2 < b.length) {
      if (b[i] == 0 && b[i + 1] == 0 && b[i + 2] == 1) {
        if (start >= 0) {
          var end = i;
          while (end > start && b[end - 1] == 0) {
            end--;
          }
          yield Uint8List.sublistView(b, start, end);
        }
        i += 3;
        start = i;
        continue;
      }
      i++;
    }
    if (start >= 0 && start < b.length) yield Uint8List.sublistView(b, start);
  }
}
