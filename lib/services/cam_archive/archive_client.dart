import 'dart:async';
import 'dart:io';

import '../app_scope.dart';
import '../cam_relay.dart';

/// Устройство заведения, которое пишет камеры в свою память.
class CamRecorder {
  final String id, device, ip, pass;
  final int port, days, gb, used, skew;
  final int? free, perDay;
  final bool full;
  final DateTime at;
  final List<({String host, int from, int to, String note})> cams;
  CamRecorder._(this.id, Map<String, dynamic> d)
      : device = '${d['device'] ?? 'Устройство'}',
        ip = '${d['ip'] ?? ''}',
        pass = '${d['pass'] ?? ''}',
        port = _n(d['port']),
        days = _n(d['days']),
        gb = _n(d['gb']),
        used = _n(d['used']),
        skew = _n(d['skew']),
        free = d['free'] == null ? null : _n(d['free']),
        perDay = d['perDay'] == null ? null : _n(d['perDay']),
        full = d['full'] == true,
        at = DateTime.fromMillisecondsSinceEpoch(_n(d['at'])),
        cams = [
          for (final c in d['cams'] is List ? d['cams'] as List : const [])
            if (c is Map) (host: '${c['host'] ?? ''}', from: _n(c['from']), to: _n(c['to']), note: '${c['note'] ?? ''}')
        ];

  static int _n(Object? v) => v is num && v.isFinite ? v.toInt() : 0;

  /// На сколько дней хватит отведённого места; null — рано судить.
  double? get fits => (perDay ?? 0) <= 0 ? null : (gb << 30) / perDay!;
}

class ArchiveClient {
  ArchiveClient._();

  /// Тесты подменяют.
  static Future<List<CamRecorder>> Function() recorders = () async {
    final q = await AppScope.col('camLinks').where('status', isEqualTo: 'rec').get().timeout(const Duration(seconds: 10));
    return [for (final d in q.docs) CamRecorder._(d.id, d.data())]..sort((a, b) => b.at.compareTo(a.at));
  };
  static CamRecorder parse(String id, Map<String, dynamic> d) => CamRecorder._(id, d);

  /// Кто мог записать момент [at] камеры [host].
  static List<CamRecorder> who(List<CamRecorder> all, String host, DateTime at) {
    final t = at.millisecondsSinceEpoch;
    return [
      for (final r in all)
        if (r.port > 0 &&
            r.pass.isNotEmpty &&
            r.cams.any((c) =>
                c.host == host && c.from > 0 && c.from + r.skew <= t + 5000 && c.to + r.skew >= t - 2 * 60000))
          r
    ];
  }

  /// Скачать отрезок записи во временный файл. null — в памяти устройств
  /// заведения этого момента нет; строка-исключение — есть, но не достать.
  static Future<File?> fetch(String host, DateTime at,
      {Duration before = const Duration(seconds: 10),
      Duration after = const Duration(seconds: 50),
      void Function(String)? onStatus}) async {
    final list = who(await recorders(), host, at);
    Object? why;
    for (final r in list) {
      final t = at.millisecondsSinceEpoch - r.skew;
      try {
        onStatus?.call('Берём запись: ${r.device}…');
        var to = (ip: r.ip, port: r.port);
        if (r.ip.isEmpty || !await CamRelay.canReach(r.ip, r.port)) {
          if (r.ip.isEmpty) throw 'Устройство с записью не в Wi-Fi заведения';
          onStatus?.call('Соединяемся с устройством в заведении…');
          to = (ip: '127.0.0.1', port: (await CamRelay.instance.ports(r.ip, [r.port])).first);
        }
        final f = await _get(
            Uri(scheme: 'http', host: to.ip, port: to.port, path: '/clip', queryParameters: {
              'k': r.pass,
              'cam': host,
              'from': '${t - before.inMilliseconds}',
              'to': '${t + after.inMilliseconds}',
            }),
            onStatus);
        if (f != null) return f;
      } catch (e) {
        why = e is String ? e : 'Запись не докачалась — нажмите «Повторить»';
      }
    }
    if (why != null) throw why;
    return null;
  }

  static Future<File?> _get(Uri u, void Function(String)? onStatus) async {
    final c = HttpClient()..connectionTimeout = const Duration(seconds: 8);
    // Прошлые записи этой кассы — убрать, чтобы не копились.
    try {
      for (final f in Directory.systemTemp.listSync().whereType<File>()) {
        if (f.path.contains('zal_moment_') && DateTime.now().difference(f.lastModifiedSync()).inMinutes > 60) f.deleteSync();
      }
    } catch (_) {}
    try {
      final r = await (await c.getUrl(u)).close().timeout(const Duration(seconds: 30));
      if (r.statusCode == 404) return null;
      if (r.statusCode != 200) throw 'Устройство занято — нажмите «Повторить»';
      final f = File('${Directory.systemTemp.path}/zal_moment_${DateTime.now().microsecondsSinceEpoch}.mp4');
      final out = f.openWrite();
      var n = 0, said = 0;
      final all = r.contentLength;
      try {
        await for (final b in r.timeout(const Duration(seconds: 20))) {
          out.add(b);
          n += b.length;
          if (all > 0 && n * 100 ~/ all >= said + 5) {
            said = n * 100 ~/ all;
            onStatus?.call('Скачиваем запись, $said %');
          }
        }
      } finally {
        await out.close();
      }
      if (all > 0 && n < all) {
        await f.delete();
        throw 'Связь оборвалась — нажмите «Повторить»';
      }
      return f;
    } finally {
      c.close(force: true);
    }
  }
}
