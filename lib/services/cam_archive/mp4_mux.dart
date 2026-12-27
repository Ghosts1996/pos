import 'dart:math';
import 'dart:typed_data';

/// Кадр для MP4: части кадра с длиной впереди (4 байта), время — 90 кГц.
typedef Mp4Sample = ({Uint8List data, int pts, int dts, bool key});

/// Кадры камеры (H.264 или H.265) → обычный MP4, без перекодирования.
class Mp4Mux {
  Mp4Mux._();

  /// [sets] — служебные наборы: H.264 — SPS, PPS; H.265 — VPS, SPS, PPS.
  /// null — нет ключевого кадра или кадров меньше двух.
  static Uint8List? build(List<Mp4Sample> samples, List<Uint8List> sets, {required bool hevc}) {
    final first = samples.indexWhere((s) => s.key);
    if (first < 0) return null;
    final s = samples.sublist(first);
    if (s.length < 2) return null;
    final size = (hevc ? hevcSize(sets[1]) : spsSize(sets[0])) ?? (w: 1920, h: 1080);
    // 3. Времена (90 кГц): длительность кадра = разница DTS.
    final base = s.first.dts;
    final durs = <int>[];
    for (var i = 0; i < s.length; i++) {
      var dd = i + 1 < s.length ? s[i + 1].dts - s[i].dts : (durs.isEmpty ? 3000 : durs.last);
      if (dd <= 0 || dd > 90000 * 5) dd = durs.isEmpty ? 3000 : durs.last;
      durs.add(dd);
    }
    final total = durs.fold<int>(0, (a, b) => a + b);
    final ctts = [for (final x in s) max(0, x.pts - x.dts)];
    final needCtts = ctts.any((v) => v != 0);
    // 4. Коробки MP4.
    Uint8List box(String type, List<List<int>> parts) {
      final len = 8 + parts.fold<int>(0, (a, p) => a + p.length);
      final b = BytesBuilder(copy: false)..add(_u32(len))..add(type.codeUnits);
      for (final p in parts) {
        b.add(p);
      }
      return b.takeBytes();
    }

    Uint8List full(String type, int v, int f, List<List<int>> parts) => box(type, [
          [v, (f >> 16) & 0xff, (f >> 8) & 0xff, f & 0xff],
          ...parts
        ]);
    const matrix = [0, 1, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 1, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0x40, 0, 0, 0];
    final durMs = total * 1000 ~/ 90000;
    final mvhd = full('mvhd', 0, 0, [
      _u32(0), _u32(0), _u32(1000), _u32(durMs), _u32(0x00010000), [1, 0], List.filled(10, 0), matrix, List.filled(24, 0), _u32(2)
    ]);
    final tkhd = full('tkhd', 0, 3, [
      _u32(0), _u32(0), _u32(1), _u32(0), _u32(durMs), List.filled(8, 0), [0, 0, 0, 0], [0, 0, 0, 0], matrix,
      _u32(size.w << 16), _u32(size.h << 16)
    ]);
    final mdhd = full('mdhd', 0, 0, [_u32(0), _u32(0), _u32(90000), _u32(total), [0x55, 0xc4, 0, 0]]);
    final hdlr = full('hdlr', 0, 0, [_u32(0), 'vide'.codeUnits, List.filled(12, 0), 'VideoHandler'.codeUnits, [0]]);
    final conf = hevc ? box('hvcC', [_hvcC(sets)]) : box('avcC', [
      [1, sets[0][1], sets[0][2], sets[0][3], 0xff, 0xe1], _u16(sets[0].length), sets[0], [1], _u16(sets[1].length), sets[1]
    ]);
    final entry = box(hevc ? 'hvc1' : 'avc1', [
      List.filled(6, 0), _u16(1), List.filled(16, 0), _u16(size.w), _u16(size.h), _u32(0x00480000), _u32(0x00480000),
      _u32(0), _u16(1), List.filled(32, 0), _u16(0x18), [0xff, 0xff], conf
    ]);
    final stsd = full('stsd', 0, 0, [_u32(1), entry]);
    // stts — подряд одинаковые длительности одной записью.
    final sttsE = <List<int>>[];
    for (var i = 0; i < durs.length;) {
      var j = i;
      while (j < durs.length && durs[j] == durs[i]) {
        j++;
      }
      sttsE.add([..._u32(j - i), ..._u32(durs[i])]);
      i = j;
    }
    final stts = full('stts', 0, 0, [_u32(sttsE.length), ...sttsE]);
    final keys = [for (var i = 0; i < s.length; i++) if (s[i].key) i + 1];
    final stss = full('stss', 0, 0, [_u32(keys.length), for (final k in keys) _u32(k)]);
    final cttsBox = needCtts ? full('ctts', 0, 0, [_u32(s.length), for (final c in ctts) [..._u32(1), ..._u32(c)]]) : null;
    final stsc = full('stsc', 0, 0, [_u32(1), _u32(1), _u32(s.length), _u32(1)]);
    final stsz = full('stsz', 0, 0, [_u32(0), _u32(s.length), for (final x in s) _u32(x.data.length)]);
    Uint8List moov(int off) {
      final stco = full('stco', 0, 0, [_u32(1), _u32(off)]);
      final stbl = box('stbl', [stsd, stts, stss, if (cttsBox != null) cttsBox, stsc, stsz, stco]);
      final dinf = box('dinf', [full('dref', 0, 0, [_u32(1), full('url ', 0, 1, [])])]);
      final minf = box('minf', [full('vmhd', 0, 1, [List.filled(8, 0)]), dinf, stbl]);
      final mdia = box('mdia', [mdhd, hdlr, minf]);
      return box('moov', [mvhd, box('trak', [tkhd, mdia])]);
    }

    final ftyp = box('ftyp', ['isom'.codeUnits, _u32(512), 'isomiso2avc1mp41'.codeUnits]);
    final mdatLen = 8 + s.fold<int>(0, (a, x) => a + x.data.length);
    final moovLen = moov(0).length;
    final out = BytesBuilder(copy: false)
      ..add(ftyp)
      ..add(moov(ftyp.length + moovLen + 8))
      ..add(_u32(mdatLen))
      ..add('mdat'.codeUnits);
    for (final x in s) {
      out.add(x.data);
    }
    if (base < 0) return null;
    return out.takeBytes();
  }

  static List<int> _u32(int v) => [(v >> 24) & 0xff, (v >> 16) & 0xff, (v >> 8) & 0xff, v & 0xff];
  static List<int> _u16(int v) => [(v >> 8) & 0xff, v & 0xff];

  /// Служебные данные без вставленных байтов 03.
  static Uint8List _plain(Uint8List nal, int from) {
    final rb = BytesBuilder();
    for (var i = from; i < nal.length; i++) {
      if (i >= from + 2 && nal[i] == 3 && nal[i - 1] == 0 && nal[i - 2] == 0) continue;
      rb.addByte(nal[i]);
    }
    return rb.takeBytes();
  }

  static List<int> _hvcC(List<Uint8List> sets) {
    final p = _plain(sets[1], 2); // [0] — подслои, дальше 12 байт профиля
    final layers = ((p[0] >> 1) & 7) + 1;
    return [
      1, ...p.sublist(1, 13), 0xf0, 0x00, 0xfc, 0xfd, 0xf8, 0xf8, 0, 0, (layers << 3) | ((p[0] & 1) << 2) | 3, 3,
      for (final (i, t) in const [32, 33, 34].indexed) ...[0x80 | t, 0, 1, ..._u16(sets[i].length), ...sets[i]],
    ];
  }

  /// Размер кадра из SPS (H.265).
  static ({int w, int h})? hevcSize(Uint8List sps) {
    try {
      final b = _Bits(_plain(sps, 2));
      b.u(4);
      final sub = b.u(3);
      b.u(1);
      b.skip(96); // профиль, совместимость, уровень
      if (sub > 0) {
        final has = [for (var i = 0; i < sub; i++) (b.u(1), b.u(1))];
        if (sub < 8) b.skip((8 - sub) * 2);
        for (final (p, l) in has) {
          if (p == 1) b.skip(88);
          if (l == 1) b.skip(8);
        }
      }
      b.ue();
      final chroma = b.ue();
      if (chroma == 3) b.u(1);
      var w = b.ue(), h = b.ue();
      if (b.u(1) == 1) {
        final cx = chroma == 1 || chroma == 2 ? 2 : 1, cy = chroma == 1 ? 2 : 1;
        w -= (b.ue() + b.ue()) * cx;
        h -= (b.ue() + b.ue()) * cy;
      }
      return w > 0 && h > 0 ? (w: w, h: h) : null;
    } catch (_) {
      return null;
    }
  }

  /// Размер кадра из SPS (H.264).
  static ({int w, int h})? spsSize(Uint8List sps) {
    try {
      final rb = <int>[];
      for (var i = 1; i < sps.length; i++) {
        if (i >= 3 && sps[i] == 3 && sps[i - 1] == 0 && sps[i - 2] == 0) continue;
        rb.add(sps[i]);
      }
      var bit = 0;
      int u(int n) {
        var v = 0;
        for (var k = 0; k < n; k++) {
          v = (v << 1) | ((rb[bit >> 3] >> (7 - (bit & 7))) & 1);
          bit++;
        }
        return v;
      }

      int ue() {
        var z = 0;
        while (u(1) == 0) {
          z++;
          if (z > 31) throw 'sps';
        }
        return (1 << z) - 1 + u(z);
      }

      int se() {
        final v = ue();
        return v.isOdd ? (v + 1) ~/ 2 : -(v ~/ 2);
      }

      final profile = u(8);
      u(16);
      ue();
      var chroma = 1;
      if (const [100, 110, 122, 244, 44, 83, 86, 118, 128, 138, 139, 134, 135].contains(profile)) {
        chroma = ue();
        if (chroma == 3) u(1);
        ue();
        ue();
        u(1);
        if (u(1) == 1) {
          for (var i = 0; i < (chroma == 3 ? 12 : 8); i++) {
            if (u(1) == 1) {
              var last = 8, next = 8;
              for (var j = 0; j < (i < 6 ? 16 : 64); j++) {
                if (next != 0) next = (last + se() + 256) % 256;
                last = next == 0 ? last : next;
              }
            }
          }
        }
      }
      ue();
      final poc = ue();
      if (poc == 0) {
        ue();
      } else if (poc == 1) {
        u(1);
        se();
        se();
        final n = ue();
        for (var i = 0; i < n; i++) {
          se();
        }
      }
      ue();
      u(1);
      final wm = ue(), hm = ue();
      final fmo = u(1);
      if (fmo == 0) u(1);
      u(1);
      var cl = 0, cr = 0, ct = 0, cb = 0;
      if (u(1) == 1) {
        cl = ue();
        cr = ue();
        ct = ue();
        cb = ue();
      }
      final sw = chroma == 1 || chroma == 2 ? 2 : 1, sh = chroma == 1 ? 2 : 1;
      final cx = chroma == 0 ? 1 : sw, cy = (chroma == 0 ? 1 : sh) * (2 - fmo);
      final w = (wm + 1) * 16 - (cl + cr) * cx;
      final h = (2 - fmo) * (hm + 1) * 16 - (ct + cb) * cy;
      return w > 0 && h > 0 ? (w: w, h: h) : null;
    } catch (_) {
      return null;
    }
  }
}

class _Bits {
  final Uint8List b;
  int at = 0;
  _Bits(this.b);
  void skip(int n) => at += n;
  int u(int n) {
    var v = 0;
    for (var k = 0; k < n; k++, at++) {
      v = (v << 1) | ((b[at >> 3] >> (7 - (at & 7))) & 1);
    }
    return v;
  }

  int ue() {
    var z = 0;
    while (u(1) == 0) {
      if (++z > 31) throw 'sps';
    }
    return (1 << z) - 1 + u(z);
  }
}
