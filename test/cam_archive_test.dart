// Запись камер в память устройства (SaaS): поддельная камера RTSP с паролем
// отдаёт настоящий H.264/H.265, касса пишет, стирает старое и отдаёт момент.
import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:hookah_pos/services/cam_archive/cam_archive.dart';
import 'package:hookah_pos/services/cam_archive/cam_store.dart';
import 'package:hookah_pos/services/cam_archive/mp4_mux.dart';
import 'package:hookah_pos/services/cam_archive/rtsp_pull.dart';

/// Части кадров из файла Annex B.
List<Uint8List> nalsOf(Uint8List b) {
  final at = <int>[];
  for (var i = 0; i + 2 < b.length; i++) {
    if (b[i] == 0 && b[i + 1] == 0 && b[i + 2] == 1) at.add(i + 3);
  }
  return [
    for (var k = 0; k < at.length; k++)
      () {
        var e = k + 1 < at.length ? at[k + 1] - 3 : b.length;
        while (e > at[k] && b[e - 1] == 0) {
          e--;
        }
        return Uint8List.sublistView(b, at[k], e);
      }()
  ];
}

/// Кадры → пакеты RTP: мелкие части склеены, крупные порезаны.
List<Uint8List> packetsOf(List<Uint8List> nals, {required bool hevc, int max = 900, int fps = 15}) {
  final out = <Uint8List>[];
  var seq = 65530, ts = 0xffffff00; // счётчики переходят через ноль
  void send(List<int> body, bool last) {
    final h = ByteData(12)
      ..setUint8(0, 0x80)
      ..setUint8(1, (last ? 0x80 : 0) | 96)
      ..setUint16(2, seq++ & 0xffff)
      ..setUint32(4, ts & 0xffffffff)
      ..setUint32(8, 7);
    out.add(Uint8List.fromList([...h.buffer.asUint8List(), ...body]));
  }

  int type(Uint8List n) => hevc ? (n[0] >> 1) & 0x3f : n[0] & 0x1f;
  final small = <Uint8List>[];
  bool isSlice(Uint8List n) => hevc ? type(n) < 32 : type(n) == 1 || type(n) == 5;
  for (var k = 0; k < nals.length; k++) {
    final n = nals[k];
    final slice = isSlice(n);
    // Кадр из нескольких частей: метка конца — только у последней.
    final more = k + 1 < nals.length && isSlice(nals[k + 1]) && nals[k + 1][hevc ? 2 : 1] & 0x80 == 0;
    if (!slice) {
      small.add(n);
      continue;
    }
    if (small.length > 1) {
      send([if (hevc) ...[48 << 1, 1] else 24, for (final s in small) ...[s.length >> 8, s.length & 255, ...s]], false);
    } else if (small.isNotEmpty) {
      send(small.first, false);
    }
    small.clear();
    if (n.length <= max) {
      send(n, !more);
    } else {
      final skip = hevc ? 2 : 1;
      for (var i = skip; i < n.length; i += max) {
        final e = i + max < n.length ? i + max : n.length;
        final s = i == skip ? 0x80 : 0, f = e == n.length ? 0x40 : 0;
        send([if (hevc) ...[(n[0] & 0x81) | (49 << 1), n[1], s | f | type(n)] else ...[(n[0] & 0xe0) | 28, s | f | type(n)], ...n.sublist(i, e)], e == n.length && !more);
      }
    }
    if (!more) ts += 90000 ~/ fps;
  }
  return out;
}

Future<ServerSocket> camera(List<Uint8List> packets, {required bool hevc, String? pass, int msPerPacket = 0, bool drop = false}) async {
  final srv = await ServerSocket.bind(InternetAddress.loopbackIPv4, 0);
  srv.listen((s) {
    var buf = '';
    s.done.then((_) {}, onError: (Object _) {});
    s.listen((d) async {
      buf += latin1.decode(d);
      while (buf.contains('\r\n\r\n')) {
        final q = buf.substring(0, buf.indexOf('\r\n\r\n'));
        buf = buf.substring(q.length + 4);
        final seq = RegExp(r'CSeq: (\d+)').firstMatch(q)![1];
        void say(int code, String head, [String body = '']) =>
            s.write('RTSP/1.0 $code X\r\nCSeq: $seq\r\n$head${body.isEmpty ? '' : 'Content-Length: ${body.length}\r\n'}\r\n$body');
        if (pass != null && !q.contains('username="cam"')) {
          say(401, 'WWW-Authenticate: Digest realm="r", nonce="n"\r\nWWW-Authenticate: Basic realm="r"\r\n');
        } else if (q.startsWith('DESCRIBE')) {
          say(200, 'Content-Base: rtsp://10.9.9.9:554/stream2/\r\n',
              'v=0\r\nm=audio 0 RTP/AVP 8\r\na=control:track2\r\nm=video 0 RTP/AVP 96\r\na=rtpmap:96 ${hevc ? 'H265' : 'H264'}/90000\r\na=control:track1\r\n');
        } else if (q.startsWith('SETUP')) {
          expect(q, contains('/stream2/track1 RTSP'));
          expect(q, isNot(contains('10.9.9.9')), reason: 'чужой адрес из ответа не берём');
          say(200, 'Session: 77;timeout=60\r\nTransport: RTP/AVP/TCP;unicast;interleaved=0-1\r\n');
        } else if (q.startsWith('PLAY')) {
          say(200, 'Session: 77\r\n');
          for (final p in packets) {
            s.add([0x24, 0, p.length >> 8, p.length & 255, ...p]);
            s.add([0x24, 1, 0, 4, 1, 2, 3, 4]); // служебный канал — мимо
            if (msPerPacket > 0) await Future<void>.delayed(Duration(milliseconds: msPerPacket));
          }
          // Сначала всё отдать: на Windows destroy() бросает недосланное.
          if (drop) await s.close();
        } else {
          say(200, '');
        }
      }
    }, onError: (Object _) {});
  });
  return srv;
}

Future<String> probe(File f) async {
  final r = await Process.run('ffprobe', ['-v', 'error', '-count_frames', '-select_streams', 'v', '-show_entries', 'stream=codec_name,width,height,nb_read_frames', '-of', 'csv=p=0', f.path]);
  return '${r.stdout}${r.stderr}'.trim();
}

void main() {
  final tools = (() {
    try {
      return Process.runSync('ffprobe', ['-version']).exitCode == 0;
    } catch (_) {
      return false;
    }
  })();

  for (final hevc in [false, true]) {
    final name = hevc ? 'H.265' : 'H.264';
    test('$name: камера с паролем → запись → момент в MP4', () async {
      final nals = nalsOf(File('test/fixtures/cam/clip.${hevc ? 'h265' : 'h264'}').readAsBytesSync());
      final packets = packetsOf(nals, hevc: hevc);
      final srv = await camera(packets, hevc: hevc, pass: 'x', drop: true);
      final dir = Directory.systemTemp.createTempSync('arc');
      final store = CamStore(dir);
      await store.open();
      var now = 1800000000000, frames = 0;
      final pull = RtspPull('rtsp://127.0.0.1:${srv.port}/stream2', 'cam', 'x');
      await expectLater(
          pull.run((f, v) {
            frames++;
            store.add('192.168.0.9', f, v.sets!, v.hevc, now += 67);
          }),
          throwsA(contains('закрыла')));
      expect(frames, 60, reason: 'все кадры, без потерь');
      // Момент из ещё не закрытого файла, начало — с ключевого кадра.
      final clip = await store.clip('192.168.0.9', 1800000000000 + 1500, 1800000000000 + 3000);
      expect(clip, isNotNull);
      if (tools) expect(await probe(clip!), matches(RegExp('^${hevc ? 'hevc' : 'h264'},640,360,(2|3)\\d,?\$')));
      expect(await store.clip('192.168.0.9', 1700000000000, 1700000060000), isNull);
      expect(await store.clip('192.168.0.8', 1800000000000, 1800000060000), isNull);
      // Питание пропало посреди записи: файл обрезан, всё до обрыва читается.
      await store.close();
      final f = dir.listSync(recursive: true).whereType<File>().single;
      f.writeAsBytesSync(f.readAsBytesSync().sublist(0, f.lengthSync() - 700));
      final again = CamStore(dir);
      await again.open();
      expect(again.cams, ['192.168.0.9'], reason: 'адрес камеры узнали из файла');
      final whole = await again.clip('192.168.0.9', 1800000000000, 1800000060000);
      if (tools) expect(await probe(whole!), matches(RegExp(',(5[5-9]),?\$')));
      await srv.close();
      dir.deleteSync(recursive: true);
    });
  }

  test('неверный пароль, чужой кодек, молчание — причина словами', () async {
    final srv = await ServerSocket.bind(InternetAddress.loopbackIPv4, 0);
    srv.listen((s) => s.listen((d) => s.write('RTSP/1.0 401 No\r\nCSeq: 1\r\nWWW-Authenticate: Digest realm="r", nonce="n"\r\n\r\n'), onError: (Object _) {}));
    await expectLater(RtspPull('rtsp://127.0.0.1:${srv.port}/a', 'cam', 'x').run((_, __) {}), throwsA(contains('логин или пароль')));
    await srv.close();
    await expectLater(RtspPull('rtsp://127.0.0.1:${srv.port}/a', '', '').run((_, __) {}), throwsA('камера не отвечает'));
    expect(RtspPull.parseSdp('m=video 0 RTP/AVP 26\r\na=rtpmap:26 JPEG/90000\r\n'), isNull);
    expect(RtspPull.parseSdp('v=0'), isNull);
    expect(RtspPull.trackUrl('rtsp://a/s', 'track1'), 'rtsp://a/s/track1');
    expect(RtspPull.trackUrl('rtsp://a/s/', 'rtsp://a/x'), 'rtsp://a/x');
  });

  test('потерянный пакет портит только свой кадр', () {
    final packets = packetsOf(nalsOf(File('test/fixtures/cam/clip.h264').readAsBytesSync()), hevc: false);
    final v = RtpVideo(hevc: false);
    var n = 0;
    for (var i = 0; i < packets.length; i++) {
      if (i == packets.length ~/ 2) continue;
      n += v.feed(packets[i]).length;
    }
    expect(n, inInclusiveRange(58, 59));
    for (final junk in [<int>[], [1, 2, 3], List.filled(12, 0x80), [0x90, 96, 0, 1, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 255, 255, 1]]) {
      expect(RtpVideo(hevc: false).feed(Uint8List.fromList(junk)), isEmpty);
      expect(RtpVideo(hevc: true).feed(Uint8List.fromList(junk)), isEmpty);
    }
  });

  group('место', () {
    late Directory dir;
    late CamStore store;
    final sets = [Uint8List.fromList([0x67, 66, 0, 30]), Uint8List.fromList([0x68, 1, 2])];
    const day = 86400000, t0 = 1800000000000;
    CamFrame frame(bool key, int size) => CamFrame([Uint8List(size)..[0] = key ? 0x65 : 0x41], 0, key);
    // Файл на 5 минут: по кадру в минуту.
    void segment(String cam, int from, {int kb = 100}) {
      for (var i = 0; i <= 5; i++) {
        store.add(cam, frame(i == 0, kb * 1024 ~/ 6), sets, false, from + i * 50000);
      }
      store.cut(cam);
    }

    setUp(() async {
      dir = Directory.systemTemp.createTempSync('arc');
      store = CamStore(dir);
      await store.open();
    });
    tearDown(() async {
      await store.close(); // Windows не стирает открытый файл
      dir.deleteSync(recursive: true);
    });
    int files() => dir.listSync(recursive: true).whereType<File>().length;

    test('старше срока — стирается, новое цело; у каждой камеры', () async {
      for (var d = 0; d < 8; d++) {
        segment('a', t0 + d * day);
        segment('b', t0 + d * day + 1000);
      }
      await store.clean(days: 5, maxBytes: 1 << 30, now: t0 + 7 * day + 600000);
      expect(files(), 10);
      expect(store.firstMs('a'), t0 + 3 * day);
      await store.clean(days: 3, maxBytes: 1 << 30, now: t0 + 7 * day + 600000);
      expect(files(), 6);
    });

    test('сверх предела — сначала самые старые', () async {
      for (var i = 0; i < 10; i++) {
        segment(i.isEven ? 'a' : 'b', t0 + i * 300000);
      }
      await store.clean(days: 5, maxBytes: 350 * 1024, now: t0 + day);
      expect(files(), 3);
      expect(store.usedBytes, lessThanOrEqualTo(350 * 1024));
      expect([store.firstMs('a'), store.firstMs('b')], [t0 + 8 * 300000, t0 + 7 * 300000]);
    });

    test('на устройстве кончается место — стираем, пока не освободится', () async {
      for (var i = 0; i < 10; i++) {
        segment('a', t0 + i * 300000);
      }
      const mb = 1 << 20;
      await store.clean(days: 5, maxBytes: 1 << 30, free: 1000 * mb - 250 * 1024, reserve: 1000 * mb, now: t0 + day);
      expect(files(), 7, reason: 'ровно столько, сколько не хватало');
      await store.clean(days: 5, maxBytes: 1 << 30, free: 0, reserve: 1000 * mb, now: t0 + day);
      expect(files(), 0);
      await store.clean(days: 5, maxBytes: 1 << 30, free: 0, reserve: 1000 * mb, now: t0 + day); // стирать нечего — не зависает
    });

    test('часы ушли назад, камеру перенастроили — новый файл, а не каша', () async {
      segment('a', t0);
      store.add('a', frame(true, 100), sets, false, t0 + 400000);
      store.add('a', frame(true, 100), sets, false, t0 + 390000);
      expect(files(), 3);
      store.add('a', frame(true, 100), [sets[0], Uint8List.fromList([0x68, 9])], false, t0 + 391000);
      expect(files(), 4);
      store.add('b', frame(false, 100), sets, false, t0);
      expect(store.cams, ['a'], reason: 'без ключевого кадра файл не начинаем');
    });
  });

  test('место кончается: стираем старое → останавливаемся → место появилось — пишем дальше', () async {
    SharedPreferences.setMockInitialValues({'zal_cam_archive': '{"on":true,"days":5,"gb":5}'});
    final nals = nalsOf(File('test/fixtures/cam/clip.h264').readAsBytesSync());
    final one = packetsOf(nals, hevc: false);
    final srv = await camera([for (var i = 0; i < 40; i++) ...one], hevc: false, msPerPacket: 1);
    final dir = Directory.systemTemp.createTempSync('arc');
    int? free = 40 << 30;
    CamArchive.folder = () async => dir;
    CamArchive.freeBytes = (_) async => free;
    CamArchive.sources = () async => {'127.0.0.1': 'rtsp://127.0.0.1:${srv.port}/stream2'};
    final a = CamArchive.instance;
    int used() => dir.listSync(recursive: true).whereType<File>().fold(0, (n, f) => n + f.lengthSync());
    Future<void> until(bool Function() ok) async {
      for (var i = 0; i < 100 && !ok(); i++) {
        await Future<void>.delayed(const Duration(milliseconds: 50));
      }
      expect(ok(), isTrue);
    }

    String note() => (a.status()!['cams'] as List).map((c) => (c as Map)['note']).join();
    // Вчерашняя запись уже лежит.
    final t0 = DateTime.now().millisecondsSinceEpoch;
    await a.start();
    final old = CamFrame([Uint8List(300000)..[0] = 0x65], 0, true);
    final sets = [Uint8List.fromList([0x67, 66, 0, 30]), Uint8List.fromList([0x68, 1, 2])];
    a.debugStore!.add('10.0.0.1', old, sets, false, t0 - 86400000);
    a.debugStore!.cut('10.0.0.1');
    await until(() => note().contains('пишется') && used() > 320000);
    // Мало места: старая запись стёрта, новая идёт.
    free = CamArchive.reserveBytes - 200000;
    await a.round();
    expect(a.debugStore!.cams, ['127.0.0.1']);
    expect(note(), 'пишется');
    // Места почти нет и стирать больше нечего: всё стёрто, запись стоит.
    free = CamArchive.stopBytes - 1;
    await a.round();
    expect(note(), anyOf('', 'мало места'));
    expect(a.status()!['full'], isTrue);
    expect(used(), 0);
    await Future<void>.delayed(const Duration(milliseconds: 300));
    expect(used(), 0, reason: 'ни байта больше');
    // Не удалось узнать место — не пишем, но и записанное не трогаем.
    free = 40 << 30;
    await a.round();
    await until(() => used() > 10000);
    free = null;
    await a.round();
    final kept = used();
    expect(kept, greaterThan(10000));
    await Future<void>.delayed(const Duration(milliseconds: 300));
    expect(used(), kept);
    // Момент отдаётся только с паролем; чужой адрес и мусор — 404/400.
    free = 40 << 30;
    await a.round();
    final st = a.status()!;
    Future<int> ask(String path) async {
      final c = HttpClient();
      final r = await (await c.get('127.0.0.1', st['port'] as int, path)).close();
      await r.drain<void>();
      c.close(force: true);
      return r.statusCode;
    }

    final now = DateTime.now().millisecondsSinceEpoch, k = Uri.encodeQueryComponent('${st['pass']}');
    expect(await ask('/clip?k=$k&cam=127.0.0.1&from=${now - 60000}&to=$now'), 200);
    expect(await ask('/clip?k=x&cam=127.0.0.1&from=${now - 60000}&to=$now'), 404);
    expect(await ask('/clip?k=$k&cam=../../etc&from=${now - 60000}&to=$now'), 404);
    expect(await ask('/clip?k=$k&cam=127.0.0.1&from=1&to=$now'), 400);
    expect(await ask('/'), 404);
    await a.stop();
    await CamArchive.wipe();
    expect(dir.existsSync(), isFalse);
    await srv.close();
  });

  test('свободное место: разные виды df', () {
    expect(CamArchive.parseDf('Filesystem     1K-blocks     Used Available Use% Mounted on\n/dev/block/dm-9 112000000 90000000  21000000  82% /data\n'), 21000000 * 1024);
    expect(CamArchive.parseDf('Filesystem 1K-blocks Used Available Use% Mounted on\n/very/long/name\n 100 90 10 90% /data'), 10 * 1024);
    expect(CamArchive.parseDf('df: нет'), isNull);
    expect(CamArchive.parseDf(''), isNull);
  });

  test('размер кадра H.265', () {
    final sps = nalsOf(File('test/fixtures/cam/clip.h265').readAsBytesSync()).firstWhere((n) => (n[0] >> 1) & 0x3f == 33);
    expect(Mp4Mux.hevcSize(sps), (w: 640, h: 360));
  });
}
