import 'dart:io';
import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:hookah_pos/services/cam_archive/mp4_mux.dart';
import 'package:hookah_pos/services/tapo/tapo_ts.dart';

// Запись Tapo: чиним поток, который плеер Android открывал «без картинки».
Uint8List _pkt(int pid, List<int> payload, {bool start = false, int cc = 0}) {
  final p = Uint8List(188)..fillRange(0, 188, 0xff);
  p[0] = 0x47;
  p[1] = (start ? 0x40 : 0) | ((pid >> 8) & 0x1f);
  p[2] = pid & 0xff;
  p[3] = 0x10 | (cc & 0x0f);
  p.setRange(4, 4 + payload.length, payload);
  return p;
}

List<int> _pts(int pts) => [
      0x21 | ((pts >> 29) & 0x0e), (pts >> 22) & 0xff, 0x01 | ((pts >> 14) & 0xfe), (pts >> 7) & 0xff, 0x01 | ((pts << 1) & 0xfe),
    ];

Uint8List _stream({required bool h265, required bool withPmt, int videoType = 0x06, bool garbage = false}) {
  final b = BytesBuilder();
  if (withPmt) {
    // PAT → PMT 0x20; PMT: видео 0x100 странного типа, аудио 0x101 (G.711, 0x90).
    b.add(_pkt(0, [0, 0x00, 0xb0, 13, 0, 1, 0xc1, 0, 0, 0, 1, 0xe0, 0x20, 0, 0, 0, 0], start: true));
    b.add(_pkt(0x20, [0, 0x02, 0xb0, 23, 0, 1, 0xc1, 0, 0, 0xe1, 0x00, 0xf0, 0, videoType, 0xe1, 0x00, 0xf0, 0, 0x90, 0xe1, 0x01, 0xf0, 0, 0, 0, 0, 0],
        start: true));
  }
  for (var i = 0; i < 20; i++) {
    final nal = h265
        ? (i % 10 == 0 ? [0, 0, 0, 1, 0x40, 0x01, 0, 0, 0, 1, 0x42, 0x01, 0, 0, 0, 1, 0x26, 0x01] : [0, 0, 0, 1, 0x02, 0x01])
        : (i % 10 == 0 ? [0, 0, 0, 1, 0x67, 0x42, 0, 0, 0, 1, 0x68, 0xce, 0, 0, 0, 1, 0x65, 0x88] : [0, 0, 0, 1, 0x41, 0x9a]);
    b.add(_pkt(0x100, [0, 0, 1, 0xe0, 0, 0, 0x80, 0x80, 5, ..._pts(90000 + i * 9000), ...nal], start: true, cc: i));
    b.add(_pkt(0x101, [0, 0, 1, 0xc0, 0, 0, 0x80, 0x80, 5, ..._pts(90000 + i * 9000)], start: true, cc: i));
    if (garbage && i == 5) b.add([1, 2, 3, 4, 5, 6, 7]);
  }
  return b.toBytes();
}

void main() {
  test('H.264 с чужим типом в оглавлении → чистый поток только с видео', () {
    final d = _stream(h265: false, withPmt: true);
    final r = TsDoctor.analyze(d);
    expect(r.codec, 'h264');
    expect(r.videoPid, 0x100);
    expect(r.pmt, isTrue);
    expect(r.pmtStreams[0x100], 0x06);
    expect(r.keyframes, 2);
    expect(r.seconds, closeTo(1.9, 0.01));
    final out = TsDoctor.rebuild(d, r)!;
    final fixed = TsDoctor.analyze(out);
    expect(fixed.pmtStreams, {0x100: 0x1b}, reason: 'один видеопоток стандартного типа');
    expect(fixed.codec, 'h264');
    expect(fixed.keyframes, 2);
    expect(out.length, 188 * (2 + 20));
    for (var i = 0; i < out.length; i += 188) {
      expect(out[i], 0x47);
    }
  });

  test('H.265 без оглавления и с мусором между пакетами', () {
    final d = _stream(h265: true, withPmt: false, garbage: true);
    final r = TsDoctor.analyze(d);
    expect(r.codec, 'h265');
    expect(r.pmt, isFalse);
    expect(r.skippedBytes, 7);
    final fixed = TsDoctor.analyze(TsDoctor.rebuild(d, r)!);
    expect(fixed.pmtStreams, {0x100: 0x24});
    expect(fixed.summary, contains('H.265'));
  });

  test('нет видео — чинить нечего, отчёт честный', () {
    final b = BytesBuilder();
    for (var i = 0; i < 5; i++) {
      b.add(_pkt(0x101, [0, 0, 1, 0xc0, 0, 0, 0x80, 0x80, 5, ..._pts(i * 9000)], start: true));
    }
    final r = TsDoctor.analyze(b.toBytes());
    expect(r.codec, isNull);
    expect(TsDoctor.rebuild(b.toBytes(), r), isNull);
    expect(r.summary, contains('видео не найдено'));
  });

  test('файл чинится в отдельном изоляте', () async {
    final dir = await Directory.systemTemp.createTemp('ts');
    addTearDown(() => dir.delete(recursive: true));
    final f = File('${dir.path}/moment_1.ts')..writeAsBytesSync(_stream(h265: false, withPmt: true));
    final r = await TsDoctor.repairFile(f);
    expect(r.fixed!.path, endsWith('moment_1_fixed.ts'));
    expect(TsDoctor.analyze(r.fixed!.readAsBytesSync()).pmtStreams, {0x100: 0x1b});
  });

  test('запись в MP4 для плеера кассы: кадры, размер, B-кадры (образец ffmpeg)', () async {
    final d = File('test/fixtures/tapo/h264_720p.ts').readAsBytesSync();
    final r = TsDoctor.analyze(d);
    final m = TsToMp4.convert(d, r)!;
    String at(int i) => String.fromCharCodes(m.sublist(i, i + 4));
    expect(at(4), 'ftyp');
    final s = String.fromCharCodes(m);
    for (final b in ['moov', 'avc1', 'avcC', 'stss', 'ctts', 'stco', 'mdat']) {
      expect(s.contains(b), isTrue, reason: b);
    }
    expect(Mp4Mux.spsSize(Uint8List.fromList([0x67, 0x42, 0xc0, 0x1e, 0xda, 0x02, 0x80, 0xbf, 0xe5, 0x84, 0x00])), isNotNull);
    // Число кадров в stsz = 75 (3 с × 25 к/с).
    final z = s.indexOf('stsz');
    final n = ByteData.sublistView(m, z + 12, z + 16).getUint32(0);
    expect(n, 75);
    // Файл рядом с записью — для плеера.
    final dir = await Directory.systemTemp.createTemp('mp4');
    final f = File('${dir.path}/moment_2.ts')..writeAsBytesSync(d);
    final rr = await TsDoctor.repairFile(f);
    expect(rr.mp4!.path, endsWith('moment_2.mp4'));
    await dir.delete(recursive: true);
  });
}
