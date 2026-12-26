import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:math';

import 'package:flutter/foundation.dart' show debugPrint;

import '../../utils/camera_links.dart';
import '../cam_relay.dart';
import 'tapo_client.dart';
import 'tapo_media.dart';

/// Готовый отрезок записи момента.
class TapoClip {
  final File file;

  /// Начало отрезка — местное время кассы.
  final DateTime start;
  final double seconds;

  /// Размер файла и способ, которым камера отдала запись (для подсказок).
  final int bytes;
  final String method;
  const TapoClip(this.file, this.start, this.seconds, {this.bytes = 0, this.method = 'download'});
}

/// Запись момента события с карты памяти камеры Tapo (только SaaS).
///
/// Порядок, как у приложения Tapo: вход → часы камеры (поправка к часам
/// кассы) → есть ли запись на это время → скачивание отрезка «за 7 секунд
/// до события … минута после» по порту 8800 → файл MPEG-TS в кэше кассы.
/// Не удалось — понятная причина ([TapoException]); окно камеры тогда
/// показывает эфир и время события, как раньше. Видео через серверы ZalPOS
/// не идёт и хранится только во временной папке этого устройства.
class TapoRecording {
  TapoRecording._();

  /// Тесты: свой порт управления, порт записи, http вместо https, папка.
  static int controlPort = 443;
  static int mediaPort = 8800;
  static String scheme = 'https';
  static Directory? cacheDir;

  /// Камеры нет в этой сети (касса дома, на мобильной связи): те же два порта
  /// через устройство в заведении. Тесты подменяют.
  static Future<List<int>> Function(String host, List<int> ports) viaVenue =
      (host, ports) => CamRelay.instance.ports(host, ports);

  static Future<TapoClip> fetch({
    required String host,
    required String password,
    required DateTime at,
    required DateTime now,
    Duration? before,
    Duration after = const Duration(seconds: 60),
    void Function(String status)? onStatus,
    String? method,
  }) async {
    var control = controlPort, record = mediaPort;
    if (!await CamRelay.canReach(host, control)) {
      onStatus?.call('Касса не в сети камеры — берём запись через устройство в заведении…');
      try {
        final p = await viaVenue(host, [control, record]);
        host = '127.0.0.1';
        (control, record) = (p[0], p[1]);
      } catch (e) {
        debugPrint('tapo: через заведение не вышло: $e');
        throw const TapoException('Запись лежит в камере, а эта касса сейчас не в сети заведения. Включите на моноблоке '
            'или планшете, который всегда там: Админ → «Раздача с этого устройства» → «Раздавать камеры»');
      }
    }
    final client = scheme == 'https' && control == 443
        ? TapoClient.forCamera(host, password)
        : TapoClient(host, password, port: control, scheme: scheme);
    onStatus?.call('Входим в камеру…');
    final corr = await client.timeCorrection(now);
    final nowCam = now.millisecondsSinceEpoch ~/ 1000 - corr;
    final evCam = at.millisecondsSinceEpoch ~/ 1000 - corr;
    var start = evCam - (before ?? CameraPreroll.current).inSeconds;
    var end = evCam + after.inSeconds;
    // Последние секунды камера ещё дописывает на карту.
    if (end > nowCam - 20) end = nowCam - 20;
    if (end - start < 5) {
      throw const TapoException('Запись этого момента ещё пишется на карту — откройте через минуту');
    }

    onStatus?.call('Ищем запись на карте памяти…');
    try {
      final day = DateTime.fromMillisecondsSinceEpoch(evCam * 1000);
      final ymd = '${day.year}${day.month.toString().padLeft(2, '0')}${day.day.toString().padLeft(2, '0')}';
      final segs = await client.recordingsOfDay(ymd);
      final hit = segs.where((s) => s.end > start && s.start < end).toList();
      if (segs.isNotEmpty && hit.isEmpty) {
        throw const TapoException('На карте памяти нет записи на это время: камера пишет только при движении или запись была выключена');
      }
      if (hit.isNotEmpty) {
        start = max(start, hit.first.start);
        end = min(end, hit.last.end);
      }
    } on TapoException catch (e) {
      // Поиск не главное: без него всё равно пробуем скачать отрезок.
      if (e.message.startsWith('На карте памяти нет записи на это время')) rethrow;
      if (e.code == -52409 || e.code == -71114 || e.code == -1104 || e.code == -64324) rethrow;
    }

    final userId = await client.userId();
    final file = await _newFile();
    final want = (end - start).toDouble();
    final methods = method == null ? const ['download', 'playback'] : [method];
    for (final method in methods) {
      onStatus?.call('Скачиваем запись из камеры…');
      final media = TapoMediaSession(host, password, port: record);
      try {
        await media.start();
        final params = method == 'download'
            ? {
                'download': {
                  'client_id': userId,
                  'channels': [0],
                  'media_type': 0,
                  'start_time': '$start',
                  'end_time': '$end',
                  'player_id': _uuid(),
                },
                'method': 'get',
              }
            : {
                'playback': {
                  'client_id': userId,
                  'channels': [0, 1],
                  'scale': '1/1',
                  'start_time': '$start',
                  'end_time': '$end',
                  'event_type': [1, 2],
                },
                'method': 'get',
              };
        await media.request(params);
        final sink = file.openWrite();
        final clock = TsClock();
        var bytes = 0;
        var refused = false;
        final wall = Stopwatch()..start();
        try {
          while (true) {
            if (wall.elapsed > Duration(seconds: method == 'download' ? 120 : want.ceil() + 40)) break;
            final ch = await media.next();
            if (ch.type.startsWith('video/mp2t')) {
              sink.add(ch.data);
              bytes += ch.data.length;
              clock.feed(ch.data);
              // Обычно камера сама пишет «finished»; это — страховка, если не написала.
              if (bytes > 120 << 20) break;
              if (bytes > 256 << 10 && clock.seconds >= want + (method == 'download' ? 10 : 2)) break;
              continue;
            }
            if (!ch.type.startsWith('application/json')) continue;
            final j = _json(ch.data);
            final p = j['params'] is Map ? j['params'] as Map : const {};
            final code = int.tryParse('${p['error_code'] ?? ''}');
            if (j['type'] == 'response' && code != null && code != 0) {
              if (const [-52405, -52407, -52417, -52435].contains(code)) {
                throw TapoException(tapoErrorText(code), code: code);
              }
              refused = true;
              break;
            }
            if (j['type'] == 'notification' && p['event_type'] == 'stream_status' && p['status'] == 'finished') break;
          }
        } on TapoException catch (e) {
          // Камера замолчала, но что-то уже пришло — показываем то, что есть.
          if (bytes == 0 || e.code != null) rethrow;
        } finally {
          await sink.close();
        }
        if (refused && methods.length > 1 && method == 'download') continue; // старая прошивка — по-старому
        if (refused) throw const TapoException('Камера не отдала запись этим способом');
        // Почти пустой файл — пробуем второй способ, если он есть.
        if (bytes < 32 << 10 && methods.length > 1 && method == 'download') continue;
        if (bytes == 0) throw const TapoException('Камера не прислала видео за это время');
        onStatus?.call('Готово');
        final startLocal = DateTime.fromMillisecondsSinceEpoch((start + corr) * 1000);
        return TapoClip(file, startLocal, clock.seconds > 0 ? clock.seconds : want, bytes: bytes, method: method);
      } finally {
        await media.close();
      }
    }
    throw const TapoException('Камера не отдала запись — обновите её прошивку в приложении Tapo');
  }

  static Map<String, dynamic> _json(List<int> data) {
    try {
      final j = jsonDecode(utf8.decode(data, allowMalformed: true));
      return j is Map ? Map<String, dynamic>.from(j) : const {};
    } catch (_) {
      return const {};
    }
  }

  static String _uuid() {
    final r = Random.secure();
    String h(int n) => List.generate(n, (_) => r.nextInt(16).toRadixString(16)).join();
    return '${h(8)}-${h(4)}-4${h(3)}-${(8 + r.nextInt(4)).toRadixString(16)}${h(3)}-${h(12)}';
  }

  /// Файл в кэше кассы; старые записи (кроме двух последних) удаляются.
  static Future<File> _newFile() async {
    final dir = Directory('${(cacheDir ?? Directory.systemTemp).path}/zal_cam');
    await dir.create(recursive: true);
    try {
      final old = dir.listSync().whereType<File>().where((f) => f.path.endsWith('.ts')).toList()
        ..sort((a, b) => b.statSync().modified.compareTo(a.statSync().modified));
      for (final f in old.skip(2)) {
        f.deleteSync();
      }
    } catch (_) {}
    return File('${dir.path}/moment_${DateTime.now().millisecondsSinceEpoch}.ts');
  }
}
