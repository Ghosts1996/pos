/// Камеры заведения (SaaS): ссылка на запись момента события по шаблону.
///
/// Шаблон хранит сервер (saas-gateway/antifraud.js, документ meta/cameras):
/// метки `{start:формат}` и `{end:формат}`; запись — с 7 секунд до события
/// (преролл, как в Vision AI на сервере) и две минуты после. Форматы те же, что на сервере (время — местное, как
/// часы кассы и регистратора в заведении): hik 20261204T202900Z, dahua
/// 2026_12_04_20_29_00, compact 20261204T202900, iso 2026-12-04T20:29:00,
/// unix (секунды UTC), unixms (миллисекунды UTC — облака), ru 04.12.2026
/// 20:29:00 (в адресе — закодировано),
/// date 2026-12-04, time 20:29:00. Пустой шаблон — «только время».
library;

/// Преролл «Смотреть момент»: запись с 7 секунд до события.
const kCameraPreroll = Duration(seconds: 7);
const kCameraAfter = Duration(minutes: 2);

class VenueCamera {
  final String name;
  final String pattern;

  /// Провайдер (Vision AI): local, ivideon, trassir_cloud, custom_cloud, webhook_only.
  final String provider;

  /// Онлайн-просмотр прямо из облака/регистратора заведения (видео через
  /// наш сервер не идёт): mjpeg/jpeg показывает касса, hls/embed — плеер облака.
  final String liveUrl;
  final String liveKind;

  /// Привязка: pos (касса), table (стол [bindId]), zone.
  final String bindKind;
  final String bindId;
  final String bindName;

  const VenueCamera(this.name, this.pattern,
      {this.provider = 'local', this.liveUrl = '', this.liveKind = '', this.bindKind = '', this.bindId = '', this.bindName = ''});

  bool get hasLink => pattern.isNotEmpty;
  bool get hasLive => liveUrl.isNotEmpty;

  static List<VenueCamera> fromDoc(Map<String, dynamic>? data) {
    final raw = data?['cameras'];
    if (raw is! List) return const [];
    return [
      for (final c in raw)
        if (c is Map && (c['name'] ?? '').toString().isNotEmpty) VenueCamera.fromMap(Map<String, dynamic>.from(c)),
    ];
  }

  factory VenueCamera.fromMap(Map<String, dynamic> c) {
    final b = c['bind'] is Map ? Map<String, dynamic>.from(c['bind'] as Map) : const <String, dynamic>{};
    final live = (c['liveUrl'] ?? '').toString();
    return VenueCamera(
      (c['name'] ?? 'Камера').toString(),
      (c['pattern'] ?? '').toString(),
      provider: (c['provider'] ?? 'local').toString(),
      liveUrl: live,
      liveKind: (c['liveKind'] ?? '').toString().isNotEmpty ? c['liveKind'].toString() : liveKindOf(live),
      bindKind: (b['kind'] ?? '').toString(),
      bindId: (b['id'] ?? '').toString(),
      bindName: (b['name'] ?? '').toString(),
    );
  }
}

/// Вид ссылки онлайн-просмотра — как liveKindOf на сервере (vision.js).
String liveKindOf(String url) {
  final u = url.toLowerCase();
  if (u.isEmpty) return '';
  if (RegExp(r'\.m3u8(\?|$)').hasMatch(u)) return 'hls';
  if (RegExp(r'mjpe?g|video\.cgi|faststream|action=stream|/stream(\?|$)').hasMatch(u)) return 'mjpeg';
  if (RegExp(r'\.(jpe?g)(\?|$)|snapshot|picture|image\.cgi|still').hasMatch(u)) return 'jpeg';
  return 'embed';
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
    case 'unixms':
      return t.toUtc().millisecondsSinceEpoch.toString();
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

const _formats = {'hik', 'dahua', 'compact', 'iso', 'unix', 'unixms', 'ru', 'date', 'time'};

/// Ссылка на запись события в [at]. Пусто — у камеры только время.
String cameraRecordUrl(String pattern, DateTime at) {
  if (pattern.isEmpty) return '';
  return pattern.replaceAllMapped(RegExp(r'\{(start|end)(?::([a-z]+))?\}'), (m) {
    final t = m[1] == 'start' ? at.subtract(kCameraPreroll) : at.add(kCameraAfter);
    final fmt = m[2] ?? 'compact';
    return cameraTime(t, _formats.contains(fmt) ? fmt : 'compact');
  });
}

/// Марки камер и регистраторов — те же, что на сервере (saas-gateway/antifraud.js
/// CAMERA_BRANDS): у марки есть семейство (family) — hikvision, dahua,
/// uniview, macroscop собирают ссылку на запись из адреса и канала;
/// template — свой шаблон; timeonly — ссылки на архив нет, касса показывает
/// время и где смотреть запись ([app]).
class CameraVendor {
  final String id;
  final String label;
  final String family;
  final int port;
  final String pattern;
  final String app;
  const CameraVendor(this.id, this.label, this.family, this.port, this.pattern, {this.app = ''});

  bool get timeOnly => family == 'timeonly';
  bool get isTemplate => family == 'template';

  /// Ссылка собирается из адреса и канала.
  bool get needsHost => !timeOnly && !isTemplate;
}

const kCameraVendors = <CameraVendor>[
  CameraVendor('hikvision', 'Hikvision, HiWatch, HiLook, Ezviz (регистратор)', 'hikvision', 554, 'rtsp://{host}/Streaming/tracks/{channel}01?starttime={start:hik}&endtime={end:hik}'),
  CameraVendor('dahua', 'Dahua, Imou, Amcrest, Lorex, EZ-IP, KBVision (регистратор)', 'dahua', 554, 'rtsp://{host}/cam/playback?channel={channel}&subtype=0&starttime={start:dahua}&endtime={end:dahua}'),
  CameraVendor('uniview', 'Uniview (UNV) и совместимые', 'uniview', 554, 'rtsp://{host}/c{channel}/b{start:unix}/e{end:unix}/replay/'),
  CameraVendor('macroscop', 'Macroscop (сервер видеонаблюдения)', 'macroscop', 8080, 'http://{host}/mobile?channelid={channel}&mode=archive&starttime={start:ru}&isForward=true'),
  CameraVendor('rvi', 'RVi (регистратор на Dahua)', 'dahua', 554, 'rtsp://{host}/cam/playback?channel={channel}&subtype=0&starttime={start:dahua}&endtime={end:dahua}'),
  CameraVendor('ltv', 'LTV (регистратор на Hikvision)', 'hikvision', 554, 'rtsp://{host}/Streaming/tracks/{channel}01?starttime={start:hik}&endtime={end:hik}'),
  CameraVendor('annke', 'Annke (регистратор на Hikvision)', 'hikvision', 554, 'rtsp://{host}/Streaming/tracks/{channel}01?starttime={start:hik}&endtime={end:hik}'),
  CameraVendor('xiaomi', 'Xiaomi, Mi, Yi, Imilab', 'timeonly', 0, '', app: 'приложение Mi Home (Xiaomi Home)'),
  CameraVendor('aqara', 'Aqara', 'timeonly', 0, '', app: 'приложение Aqara Home'),
  CameraVendor('tapo', 'TP-Link Tapo', 'timeonly', 0, '', app: 'приложение Tapo'),
  CameraVendor('vigi', 'TP-Link VIGI', 'timeonly', 0, '', app: 'приложение или регистратор VIGI'),
  CameraVendor('reolink', 'Reolink', 'timeonly', 0, '', app: 'приложение Reolink'),
  CameraVendor('ezviz-cloud', 'Ezviz (облако, без регистратора)', 'timeonly', 0, '', app: 'приложение EZVIZ'),
  CameraVendor('imou-cloud', 'Imou (облако, без регистратора)', 'timeonly', 0, '', app: 'приложение Imou Life'),
  CameraVendor('xmeye', 'XMeye, iCSee, NetSurveillance (Falcon Eye, Satvision и др.)', 'timeonly', 0, '', app: 'приложение XMEye или iCSee'),
  CameraVendor('polyvision', 'Polyvision', 'timeonly', 0, '', app: 'программа регистратора Polyvision'),
  CameraVendor('optimus', 'Optimus', 'timeonly', 0, '', app: 'программа регистратора Optimus'),
  CameraVendor('novicam', 'Novicam', 'timeonly', 0, '', app: 'приложение или регистратор Novicam'),
  CameraVendor('tantos', 'Tantos', 'timeonly', 0, '', app: 'программа регистратора Tantos'),
  CameraVendor('space', 'Space Technology', 'timeonly', 0, '', app: 'программа регистратора'),
  CameraVendor('beward', 'Beward', 'timeonly', 0, '', app: 'программа Beward'),
  CameraVendor('tiandy', 'Tiandy', 'timeonly', 0, '', app: 'приложение или регистратор Tiandy'),
  CameraVendor('hanwha', 'Hanwha Vision (Wisenet, Samsung)', 'timeonly', 0, '', app: 'программа Wisenet'),
  CameraVendor('axis', 'Axis', 'timeonly', 0, '', app: 'программа видеонаблюдения'),
  CameraVendor('bosch', 'Bosch', 'timeonly', 0, '', app: 'программа видеонаблюдения'),
  CameraVendor('milesight', 'Milesight', 'timeonly', 0, '', app: 'регистратор или программа Milesight'),
  CameraVendor('vivotek', 'Vivotek', 'timeonly', 0, '', app: 'программа видеонаблюдения'),
  CameraVendor('trassir-local', 'TRASSIR (свой сервер в заведении)', 'timeonly', 0, '', app: 'клиент TRASSIR'),
  CameraVendor('devline', 'Линия (DevLine)', 'timeonly', 0, '', app: 'программа «Линия»'),
  CameraVendor('axxon', 'Axxon / «Интеллект»', 'timeonly', 0, '', app: 'клиент Axxon'),
  CameraVendor('domination', 'Domination', 'timeonly', 0, '', app: 'клиент Domination'),
  CameraVendor('rt-cloud', 'Облако провайдера (Ростелеком, МТС, Билайн и др.)', 'timeonly', 0, '', app: 'личный кабинет провайдера'),
  CameraVendor('eufy', 'Eufy, Arlo, Ring и другие облачные камеры', 'timeonly', 0, '', app: 'приложение камеры'),
  CameraVendor('onvif', 'Любая камера с ONVIF', 'timeonly', 0, '', app: 'программа регистратора'),
  CameraVendor('template', 'Другая марка — свой шаблон ссылки', 'template', 0, ''),
  CameraVendor('timeonly', 'Любая другая — показывать только время', 'timeonly', 0, '', app: 'программа регистратора или приложение камеры'),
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
  final v = cameraVendor(vendor);
  if (v.timeOnly) return '';
  if (v.isTemplate) return template.trim();
  final h = cleanCameraHost(host);
  final withPort = h.contains(':') || v.port == 0 ? h : '$h:${v.port}';
  return v.pattern.replaceFirst('{host}', withPort).replaceFirst('{channel}', Uri.encodeComponent(channel.trim().isEmpty ? '1' : channel.trim()));
}

/// Что не так с камерой (как cleanCameras на сервере); null — всё хорошо.
String? cameraProblem({required String vendor, String host = '', String channel = '1', String template = ''}) {
  final v = cameraVendor(vendor);
  if (v.isTemplate) {
    final t = template.trim();
    if (!RegExp(r'^(rtsp|rtsps|http|https)://[^\s@/]+', caseSensitive: false).hasMatch(t) || RegExp(r'''[\s@<>"']''').hasMatch(t)) {
      return 'Шаблон начинается с rtsp://, http:// или https:// и без логина и пароля';
    }
    final bad = RegExp(r'\{[^}]*\}').allMatches(t).map((m) => m[0]!).where(
        (m) => !RegExp(r'^\{(start|end)(:(hik|dahua|compact|iso|unix|unixms|ru|date|time))?\}$').hasMatch(m));
    if (bad.isNotEmpty) return 'Непонятная метка ${bad.first} — можно {start:формат} и {end:формат}';
    return null;
  }
  if (v.timeOnly) return null;
  final h = cleanCameraHost(host);
  if (h.isEmpty || !RegExp(r'^[A-Za-z0-9.-]{1,253}(:\d{1,5})?$').hasMatch(h)) return 'Впишите адрес регистратора, например 192.168.1.64';
  if (!RegExp(r'^[A-Za-z0-9{}-]{1,64}$').hasMatch(channel.trim().isEmpty ? '1' : channel.trim())) return 'Канал — число или код канала';
  return null;
}
