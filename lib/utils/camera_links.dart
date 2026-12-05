/// Камеры заведения (SaaS): ссылка на запись момента события по шаблону.
///
/// Шаблон хранит сервер (saas-gateway/antifraud.js, документ meta/cameras):
/// метки `{start:формат}` и `{end:формат}`; запись — с минуты до события и
/// две минуты после. Форматы те же, что на сервере (время — местное, как
/// часы кассы и регистратора в заведении): hik 20261204T202900Z, dahua
/// 2026_12_04_20_29_00, compact 20261204T202900, iso 2026-12-04T20:29:00,
/// unix (секунды UTC), ru 04.12.2026 20:29:00 (в адресе — закодировано),
/// date 2026-12-04, time 20:29:00. Пустой шаблон — «только время».
library;

class VenueCamera {
  final String name;
  final String pattern;
  const VenueCamera(this.name, this.pattern);

  bool get hasLink => pattern.isNotEmpty;

  static List<VenueCamera> fromDoc(Map<String, dynamic>? data) {
    final raw = data?['cameras'];
    if (raw is! List) return const [];
    return [
      for (final c in raw)
        if (c is Map && (c['name'] ?? '').toString().isNotEmpty)
          VenueCamera(c['name'].toString(), (c['pattern'] ?? '').toString()),
    ];
  }
}

String _two(int v) => v.toString().padLeft(2, '0');

/// Время в формате метки шаблона.
String cameraTime(DateTime t, String fmt) {
  final l = t.toLocal();
  final y = l.year.toString().padLeft(4, '0');
  final m = _two(l.month), d = _two(l.day), h = _two(l.hour), mi = _two(l.minute), s = _two(l.second);
  switch (fmt) {
    case 'unix':
      return (t.toUtc().millisecondsSinceEpoch ~/ 1000).toString();
    case 'dahua':
      return '${y}_${m}_${d}_${h}_${mi}_$s';
    case 'hik':
      return '$y$m${d}T$h$mi${s}Z';
    case 'iso':
      return '$y-$m-${d}T$h:$mi:$s';
    case 'ru':
      return Uri.encodeComponent('$d.$m.$y $h:$mi:$s');
    case 'date':
      return '$y-$m-$d';
    case 'time':
      return '$h:$mi:$s';
    default:
      return '$y$m${d}T$h$mi$s';
  }
}

const _formats = {'hik', 'dahua', 'compact', 'iso', 'unix', 'ru', 'date', 'time'};

/// Ссылка на запись события в [at]. Пусто — у камеры только время.
String cameraRecordUrl(String pattern, DateTime at) {
  if (pattern.isEmpty) return '';
  return pattern.replaceAllMapped(RegExp(r'\{(start|end)(?::([a-z]+))?\}'), (m) {
    final t = m[1] == 'start' ? at.subtract(const Duration(minutes: 1)) : at.add(const Duration(minutes: 2));
    final fmt = m[2] ?? 'compact';
    return cameraTime(t, _formats.contains(fmt) ? fmt : 'compact');
  });
}

/// Марки регистраторов — те же, что на сервере (saas-gateway/antifraud.js
/// CAMERA_VENDORS): шаблон ссылки собирается из адреса и канала.
class CameraVendor {
  final String id;
  final String label;
  final int port;
  final String pattern;
  const CameraVendor(this.id, this.label, this.port, this.pattern);
}

const kCameraVendors = <CameraVendor>[
  CameraVendor('hikvision', 'Hikvision, HiWatch, Ezviz и совместимые', 554,
      'rtsp://{host}/Streaming/tracks/{channel}01?starttime={start:hik}&endtime={end:hik}'),
  CameraVendor('dahua', 'Dahua, RVi, Imou, Amcrest, Lorex и совместимые', 554,
      'rtsp://{host}/cam/playback?channel={channel}&subtype=0&starttime={start:dahua}&endtime={end:dahua}'),
  CameraVendor('uniview', 'Uniview (UNV) и совместимые', 554, 'rtsp://{host}/c{channel}/b{start:unix}/e{end:unix}/replay/'),
  CameraVendor('macroscop', 'Macroscop (сервер видеонаблюдения)', 8080,
      'http://{host}/mobile?channelid={channel}&mode=archive&starttime={start:ru}&isForward=true'),
  CameraVendor('template', 'Другая марка — свой шаблон ссылки', 0, ''),
  CameraVendor('timeonly', 'Без ссылки — показывать только время', 0, ''),
];

CameraVendor cameraVendor(String id) => kCameraVendors.firstWhere((v) => v.id == id, orElse: () => kCameraVendors.first);

/// Адрес регистратора без схемы, логина/пароля и пути: «admin:1@192.168.1.64/x» → «192.168.1.64».
String cleanCameraHost(String raw) => raw
    .trim()
    .replaceFirst(RegExp(r'^[a-z]+://', caseSensitive: false), '')
    .replaceFirst(RegExp(r'^[^@]*@'), '')
    .replaceFirst(RegExp(r'/.*$'), '');

/// Шаблон ссылки камеры — как patternOf на сервере. '' — только время.
String cameraPattern({required String vendor, String host = '', String channel = '1', String template = ''}) {
  if (vendor == 'timeonly') return '';
  if (vendor == 'template') return template.trim();
  final v = cameraVendor(vendor);
  final h = cleanCameraHost(host);
  final withPort = h.contains(':') || v.port == 0 ? h : '$h:${v.port}';
  return v.pattern.replaceFirst('{host}', withPort).replaceFirst('{channel}', Uri.encodeComponent(channel.trim().isEmpty ? '1' : channel.trim()));
}

/// Что не так с камерой (как cleanCameras на сервере); null — всё хорошо.
String? cameraProblem({required String vendor, String host = '', String channel = '1', String template = ''}) {
  if (vendor == 'template') {
    final t = template.trim();
    if (!RegExp(r'^(rtsp|rtsps|http|https)://[^\s@/]+', caseSensitive: false).hasMatch(t) || RegExp(r'''[\s@<>"']''').hasMatch(t)) {
      return 'Шаблон начинается с rtsp://, http:// или https:// и без логина и пароля';
    }
    final bad = RegExp(r'\{[^}]*\}').allMatches(t).map((m) => m[0]!).where(
        (m) => !RegExp(r'^\{(start|end)(:(hik|dahua|compact|iso|unix|ru|date|time))?\}$').hasMatch(m));
    if (bad.isNotEmpty) return 'Непонятная метка ${bad.first} — можно {start:формат} и {end:формат}';
    return null;
  }
  if (vendor == 'timeonly') return null;
  final h = cleanCameraHost(host);
  if (h.isEmpty || !RegExp(r'^[A-Za-z0-9.-]{1,253}(:\d{1,5})?$').hasMatch(h)) return 'Впишите адрес регистратора, например 192.168.1.64';
  if (!RegExp(r'^[A-Za-z0-9{}-]{1,64}$').hasMatch(channel.trim().isEmpty ? '1' : channel.trim())) return 'Канал — число или код канала';
  return null;
}
