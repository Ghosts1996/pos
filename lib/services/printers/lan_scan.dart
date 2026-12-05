import 'dart:async';
import 'dart:io';

/// «Найти в сети»: ищет чековые принтеры в локальной сети — устройства, у
/// которых открыт порт 9100 (RAW/JetDirect, им печатают почти все сетевые
/// чековые принтеры). Перебираются адреса своих подсетей /24 (до 4 штук),
/// по 64 соединения разом, так что поиск занимает пару секунд.
Future<List<String>> scanLanPrinters({
  int port = 9100,
  Duration timeout = const Duration(milliseconds: 450),
  List<String>? hosts,
  int parallel = 64,
}) async {
  final targets = hosts ?? await _subnetHosts();
  final found = <String>[];
  var next = 0;
  Future<void> worker() async {
    while (next < targets.length) {
      final host = targets[next++];
      try {
        final s = await Socket.connect(host, port, timeout: timeout);
        s.destroy();
        found.add(host);
      } catch (_) {}
    }
  }

  await Future.wait([for (var i = 0; i < parallel && i < targets.length; i++) worker()]);
  found.sort(_byAddress);
  return found;
}

int _byAddress(String a, String b) {
  final pa = a.split('.').map((e) => int.tryParse(e) ?? 0).toList();
  final pb = b.split('.').map((e) => int.tryParse(e) ?? 0).toList();
  for (var i = 0; i < pa.length && i < pb.length; i++) {
    if (pa[i] != pb[i]) return pa[i] - pb[i];
  }
  return pa.length - pb.length;
}

/// Частный адрес локальной сети (10.x, 172.16–31.x, 192.168.x).
bool isPrivateLan(String ip) {
  final p = ip.split('.').map((e) => int.tryParse(e) ?? -1).toList();
  if (p.length != 4) return false;
  return p[0] == 10 || (p[0] == 172 && p[1] >= 16 && p[1] <= 31) || (p[0] == 192 && p[1] == 168);
}

/// Интерфейс VPN (tun, ppp, WireGuard, IPsec): его адреса не локальная сеть
/// заведения, а сам VPN часто не пускает телефон к принтеру в той же Wi-Fi.
bool isVpnInterface(String name) => RegExp(r'^(tun|ppp|wg|ipsec|utun|tap)|vpn', caseSensitive: false).hasMatch(name);

/// Адреса этого устройства в локальной сети и включён ли VPN — для
/// подсказки, когда принтер не нашёлся.
Future<({List<String> own, bool vpn})> localNetworkInfo() async {
  final own = <String>[];
  var vpn = false;
  try {
    for (final ni in await NetworkInterface.list(type: InternetAddressType.IPv4)) {
      if (isVpnInterface(ni.name)) {
        vpn = true;
        continue;
      }
      for (final a in ni.addresses) {
        if (isPrivateLan(a.address)) own.add(a.address);
      }
    }
  } catch (_) {}
  return (own: own, vpn: vpn);
}

/// Подсказка, если принтер не нашёлся: адрес устройства, каким должен быть
/// адрес принтера, и про VPN.
String lanNotFoundHint(({List<String> own, bool vpn}) net) {
  final b = StringBuffer('Принтеры в сети не найдены. ');
  if (net.own.isEmpty) {
    b.write('Это устройство не подключено к Wi-Fi или сети заведения — подключите его к тому же роутеру, что и принтер. ');
  } else {
    final ip = net.own.first;
    final p = ip.split('.');
    b.write('Адрес этого устройства: $ip — у принтера адрес должен начинаться так же: ${p[0]}.${p[1]}.${p[2]}.… '
        'Узнайте адрес принтера: выключите его, зажмите FEED и включите — напечатается страница с IP. '
        'Если первые три числа другие (например, 192.168.123.100), принтеру нужно сменить адрес или подключить его по USB. ');
  }
  if (net.vpn) b.write('На устройстве включён VPN — выключите его на время поиска: он часто не пускает к принтеру в той же сети. ');
  return b.toString().trim();
}

Future<List<String>> _subnetHosts() async {
  final net = await localNetworkInfo();
  final own = net.own.toSet();
  final subnets = <String>{
    for (final a in own) a.split('.').take(3).join('.'),
  };
  return [
    for (final s in subnets.take(4))
      for (var i = 1; i < 255; i++)
        if (!own.contains('$s.$i')) '$s.$i',
  ];
}

/// Камера или регистратор, найденные в сети заведения.
class LanCamera {
  final String host;
  final Set<int> ports;

  /// Марка по открытым портам (id из kCameraVendors) или null — неизвестно.
  final String? vendor;
  const LanCamera(this.host, this.ports, this.vendor);

  /// Подпись в списке найденного.
  String get label => switch (vendor) {
        'hikvision' => 'Похоже на Hikvision / HiWatch',
        'dahua' => 'Похоже на Dahua / Imou / RVi',
        'xmeye' => 'Похоже на XMeye / iCSee',
        'tapo' => 'Похоже на TP-Link Tapo',
        'reolink' => 'Похоже на Reolink',
        _ => 'Камера или регистратор (RTSP / ONVIF)',
      };
}

/// Порты, по которым узнаём камеры: RTSP 554 — почти у всех; служебные порты
/// марок — Hikvision 8000, Dahua 37777, XMeye 34567, Tapo 2020 (ONVIF),
/// Reolink 9000; ONVIF у многих китайских камер — 8899.
const kCameraProbePorts = <int, String>{
  554: 'rtsp',
  8000: 'hikvision',
  37777: 'dahua',
  34567: 'xmeye',
  2020: 'tapo',
  9000: 'reolink',
  8899: 'onvif',
};

/// Марка по открытым портам ([roles] — порт → роль, как в
/// [kCameraProbePorts]). Порт 9000 слишком распространён: Reolink — только
/// вместе с RTSP.
String? guessCameraVendor(Set<int> ports, {Map<int, String> roles = kCameraProbePorts}) {
  final open = {for (final p in ports) roles[p]};
  if (open.contains('hikvision')) return 'hikvision';
  if (open.contains('dahua')) return 'dahua';
  if (open.contains('xmeye')) return 'xmeye';
  if (open.contains('tapo')) return 'tapo';
  if (open.contains('reolink') && open.contains('rtsp')) return 'reolink';
  return null;
}

/// Похоже ли на камеру: открыт хотя бы один «камерный» порт (9000 — только с
/// RTSP: этот порт держат и другие устройства).
bool looksLikeCamera(Set<int> ports, {Map<int, String> roles = kCameraProbePorts}) {
  final open = {for (final p in ports) roles[p]};
  return open.any((r) => r != null && r != 'reolink') || (open.contains('reolink') && open.contains('rtsp'));
}

/// «Найти в сети» у камер: перебирает свои подсети /24 и проверяет порты
/// [ports] (по умолчанию [kCameraProbePorts]; тест передаёт свои).
Future<List<LanCamera>> scanLanCameras({
  List<String>? hosts,
  Map<int, String> ports = kCameraProbePorts,
  // Камеры на Wi-Fi 2,4 ГГц (Tapo, Xiaomi) отвечают медленнее принтеров.
  Duration timeout = const Duration(milliseconds: 900),
  int parallel = 96,
}) async {
  final targets = hosts ?? await _subnetHosts();
  final jobs = [for (final h in targets) for (final p in ports.keys) (h, p)];
  final open = <String, Set<int>>{};
  var next = 0;
  Future<void> worker() async {
    while (next < jobs.length) {
      final (host, port) = jobs[next++];
      try {
        final s = await Socket.connect(host, port, timeout: timeout);
        s.destroy();
        (open[host] ??= <int>{}).add(port);
      } catch (_) {}
    }
  }

  await Future.wait([for (var i = 0; i < parallel && i < jobs.length; i++) worker()]);
  final hostsFound = open.keys.where((h) => looksLikeCamera(open[h]!, roles: ports)).toList()..sort(_byAddress);
  return [for (final h in hostsFound) LanCamera(h, open[h]!, guessCameraVendor(open[h]!, roles: ports))];
}

/// Подсказка, если камеры не нашлись.
String cameraNotFoundHint(({List<String> own, bool vpn}) net) {
  final b = StringBuffer('Камеры и регистраторы в сети не найдены. ');
  if (net.own.isEmpty) {
    b.write('Эта касса не подключена к Wi-Fi или сети заведения — подключите её к тому же роутеру, что и регистратор. ');
  } else {
    final p = net.own.first.split('.');
    b.write('Адрес этой кассы: ${net.own.first} — у регистратора адрес должен начинаться так же: ${p[0]}.${p[1]}.${p[2]}.… '
        'Адрес регистратора виден в его меню на мониторе: «Настройки» → «Сеть». '
        'Если регистратор в другой сети или камеры только в облаке — впишите адрес вручную или выберите облако. '
        'Камеры Xiaomi, Aqara и другие облачные часто не видны в сети — выберите их марку: касса будет показывать точное время события. ');
  }
  if (net.vpn) b.write('На кассе включён VPN — выключите его на время поиска. ');
  return b.toString().trim();
}

/// В каком порядке спрашивать найденные камеры логином и паролем (ONVIF):
/// сначала Tapo и всё, где открыт порт ONVIF (2020, 8899, 8000), потом
/// остальные; не больше 6, чтобы «Подключить» не тянулось минутами.
List<String> onvifCandidates(List<LanCamera> found) {
  int score(LanCamera c) {
    var s = 0;
    if (c.vendor == 'tapo') s += 4;
    if (c.ports.contains(2020) || c.ports.contains(8899)) s += 3;
    if (c.ports.contains(8000)) s += 2;
    if (c.ports.contains(554)) s += 1;
    return s;
  }

  final list = [...found]..sort((a, b) => score(b).compareTo(score(a)));
  return [for (final c in list.take(6)) c.host];
}
