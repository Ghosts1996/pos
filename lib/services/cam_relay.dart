import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:math';
import 'dart:typed_data';

import 'package:crypto/crypto.dart';
import 'package:flutter/foundation.dart' show ValueNotifier, visibleForTesting;
import 'package:flutter_webrtc/flutter_webrtc.dart';
import 'package:shared_preferences/shared_preferences.dart';

import 'app_scope.dart';
import 'printers/lan_scan.dart' show isPrivateLan;
import '../data/server_clock.dart';
import 'camera_onvif.dart';
import 'device_name.dart';
import 'hole_punch.dart';
import 'router_upnp.dart';

/// Камера через кассу заведения (только SaaS).
///
/// Касса в Wi-Fi заведения, которая видит камеру, передаёт её поток другой
/// кассе или телефону заведения — дома, на мобильной связи, где угодно.
/// Кассы знакомятся через нашу базу (`tenants/{t}/camLinks`: только описание
/// соединения, без видео и паролей), видео идёт между ними напрямую
/// (зашифрованный канал, как у видеозвонков). Наш сервер видео не видит.
///
/// Внутри канала — просто TCP: смотрящая касса открывает у себя
/// `rtsp://127.0.0.1:<порт>/…`, каждое соединение плеера уходит в канал,
/// а касса заведения соединяется с камерой и гонит байты обратно.
/// Логин и пароль камеры касса заведения передаёт внутри канала.
class CamRelay {
  CamRelay._();
  static final CamRelay instance = CamRelay._();

  static const iceServers = [
    {'urls': 'stun:pii.zalpos.ru:3478'},
    {'urls': 'stun:stun.sipnet.ru:3478'},
  ];

  /// «Раздавать камеры» — держать процессор и Wi-Fi, пока
  /// экран заблокирован (память устройства).
  static const holdKey = 'zal_cam_relay_hold';
  static Future<bool> holdOn() async {
    try {
      return (await SharedPreferences.getInstance()).getBool(holdKey) ?? false;
    } catch (_) {
      return false;
    }
  }

  static Future<void> setHold(bool on) async {
    try {
      await (await SharedPreferences.getInstance()).setBool(holdKey, on);
    } catch (_) {}
    unawaited(instance._heartbeat());
  }

  /// Сколько ждёт запасное устройство (без «передаёт камеры»).
  static Duration holdDelay = const Duration(milliseconds: 2500);

  /// Сколько служба ждёт ответа от окна кассы на том же устройстве.
  static Duration serviceDelay = const Duration(milliseconds: 4000);

  static const _open = 1, _data = 2, _close = 3, _creds = 4;

  // ---------------------------------------------------------------- кадры
  /// Кадр канала: тип (1 байт), номер соединения (4 байта), данные.
  static Uint8List frame(int type, int id, [List<int> body = const []]) {
    final b = Uint8List(5 + body.length);
    b[0] = type;
    ByteData.sublistView(b).setUint32(1, id);
    b.setRange(5, b.length, body);
    return b;
  }

  static ({int type, int id, Uint8List body})? unframe(Uint8List b) {
    if (b.length < 5) return null;
    return (type: b[0], id: ByteData.sublistView(b).getUint32(1), body: Uint8List.sublistView(b, 5));
  }

  // ------------------------------------------------- касса в заведении
  StreamSubscription? _sub;
  String? _servingTenant;
  Timer? _tick;
  final _busy = <String>{};
  int _ticks = 0;

  /// Раздаёт не окно кассы, а её фоновая служба (свой изолят). Окно система
  /// выгружает, его смахивают — раздача тогда молча пропадала, а плашка
  /// «Касса на связи» оставалась. Служба — запасная: пока окно живо, просьбы
  /// берёт оно, она отвечает чуть позже и под своим номером.
  bool _service = false;
  bool _windowAlive = true;
  Future<String> _claimId() async => _service ? '${await myId()}_s' : await myId();

  /// Постоянный номер этого устройства как передатчика камер.
  static String? _myId;
  static Future<String> myId() async {
    if (_myId != null) return _myId!;
    try {
      final p = await SharedPreferences.getInstance();
      var id = p.getString('zal_cam_relay_id');
      if (id == null || id.isEmpty) {
        id =
            'd${Random.secure().nextInt(1 << 30).toRadixString(36)}${DateTime.now().millisecondsSinceEpoch.toRadixString(36)}';
        await p.setString('zal_cam_relay_id', id);
      }
      return _myId = id;
    } catch (_) {
      return _myId = 'd${Random().nextInt(1 << 30)}';
    }
  }

  /// Тесты подменяют: как назвать устройство в списке передатчиков.
  static Future<String> Function() deviceLabel = () async {
    final ip = await ownLanIp();
    return '${await DeviceName.label()}${ip.isEmpty ? '' : ' · $ip'}';
  };

  /// Адрес этого устройства в сети заведения или ''. На мобильной связи
  /// бывает свой частный адрес — сеть Wi-Fi важнее.
  static Future<String> ownLanIp() async {
    try {
      final all = [
        for (final i in await NetworkInterface.list(type: InternetAddressType.IPv4))
          for (final a in i.addresses)
            if (!a.isLoopback && isPrivateLan(a.address)) (net: i.name.toLowerCase(), ip: a.address)
      ];
      int rank(({String net, String ip}) x) =>
          RegExp(r'^(wlan|wl|eth|en|wi-?fi|ethernet|беспровод)').hasMatch(x.net) ? 0 : RegExp(r'rmnet|ccmni|tun|ppp|vpn|wg').hasMatch(x.net) ? 2 : 1;
      all.sort((a, b) => rank(a) - rank(b));
      return all.isEmpty || rank(all.first) == 2 ? '' : all.first.ip;
    } catch (_) {
      return '';
    }
  }

  /// «Сейчас» по часам сервера (если касса с ним уже сверилась), иначе по
  /// часам устройства: часы телефонов заведения часто расходятся на минуты.
  static int nowMs() => (ServerClock.now() ?? DateTime.now()).millisecondsSinceEpoch;

  /// Включить ответы на просьбы других касс (вызывается после входа).
  void start({bool service = false}) {
    _service = service;
    _tick ??= Timer.periodic(const Duration(seconds: 10), (_) => _ensure());
    _ensure();
  }

  void _ensure() {
    _ticks++;
    final t = AppScope.tenantId;
    if (t != _servingTenant || _sub == null) {
      _sub?.cancel();
      _sub = null;
      _servingTenant = t;
      if (t == null) return;
      _sub = AppScope.col('camLinks').where('status', isEqualTo: 'offer').snapshots().listen(_onOffers, onError: (_) {
        _sub = null;
      }, onDone: () {
        _sub = null;
      });
    }
    if (t == null) return;
    // Поток данных на заблокированном телефоне может тихо оборваться —
    // раз в 10 с спрашиваем просьбы сами.
    unawaited(
        AppScope.col('camLinks').where('status', isEqualTo: 'offer').get().then(_onOffers).catchError((Object _) {}));
    // Раз в минуту — «я на связи»: смотрящая касса покажет, какие
    // устройства передают камеры и когда были на связи.
    if (_ticks % 6 == 1) unawaited(_heartbeat());
  }

  void _onOffers(dynamic q) {
    for (final d in q.docs) {
      final id = d.id as String;
      if (_busy.contains(id) || _mine.contains(id)) continue;
      unawaited(_serve(id, Map<String, dynamic>.from(d.data() as Map)));
    }
  }

  Future<void> _heartbeat() async {
    try {
      final id = await myId();
      if (_service) {
        // Окно кассы само на связи — не мешаем его отметке.
        final cur = (await AppScope.col('camLinks').doc('relay_$id').get()).data();
        final at = (cur?['at'] as num?)?.toInt() ?? 0;
        _windowAlive = cur != null && cur['by'] != 'service' && nowMs() - at < 100000;
      }
      // Адрес — заранее: к первой просьбе роутер уже найден.
      if (await holdOn()) unawaited(RouterUpnp.gateway());
      if (_service && _windowAlive) return;
      await AppScope.col('camLinks').doc('relay_$id').set({
        'status': 'relay',
        if (_service) 'by': 'service',
        'device': await deviceLabel(),
        'hold': await holdOn(),
        'at': nowMs(),
        if (_lastText.isNotEmpty) 'last': _lastText,
        if (_lastText.isNotEmpty) 'lastAt': _lastAt,
        if (_lastFor.isNotEmpty) 'lastFor': _lastFor,
      });
    } catch (_) {}
  }

  /// Устройства-передатчики заведения: подпись и когда были на связи.
  /// [forOffers] — просьбы этой кассы: тогда «что сделало» берём только
  /// про них (а не про чужую или давнюю просьбу).
  static Future<List<({String device, bool hold, DateTime at, String last})>> relays(
      {Set<String> forOffers = const {}}) async {
    try {
      final q = await AppScope.col('camLinks').where('status', isEqualTo: 'relay').get();
      final mine = 'relay_${await myId()}';
      // Окно кассы и её служба — одно устройство: оставляем живую отметку.
      final best = <String, Map<String, dynamic>>{};
      for (final d in q.docs) {
        final id = d.id.endsWith('_s') ? d.id.substring(0, d.id.length - 2) : d.id;
        final was = best[id];
        if (was == null || ((d.data()['at'] as num?) ?? 0) > ((was['at'] as num?) ?? 0)) best[id] = d.data();
      }
      final out = [
        for (final MapEntry(key: id, value: d) in best.entries)
          (
            device: '${d['device'] ?? 'Устройство'}${id == mine ? ' (это устройство)' : ''}',
            hold: d['hold'] == true,
            at: DateTime.fromMillisecondsSinceEpoch((d['at'] as num?)?.toInt() ?? 0),
            last: forOffers.isEmpty
                ? _lastNote(d)
                : (forOffers.contains('${d['lastFor'] ?? ''}') ? '${d['last'] ?? ''}' : ''),
          )
      ]..sort((a, b) => b.at.compareTo(a.at));
      return out;
    } catch (_) {
      return const [];
    }
  }

  static String _lastNote(Map<String, dynamic> d) {
    final at = (d['lastAt'] as num?)?.toInt() ?? 0;
    final text = '${d['last'] ?? ''}';
    // Только свежее — про просьбу, которую сейчас и ждали.
    if (text.isEmpty || nowMs() - at > 3 * 60000) return '';
    return text;
  }

  /// Подсказка, почему ни одно устройство не ответило.
  static String relaysHint(List<({String device, bool hold, DateTime at, String last})> list, DateTime now,
      {String camHost = ''}) {
    if (list.isEmpty) {
      return 'В заведении ещё нет ни одного устройства-передатчика. На кассе в Wi-Fi заведения откройте '
          'Админ → «Раздача с этого устройства» и включите «Раздавать камеры».';
    }
    String ago(DateTime at) {
      final m = now.difference(at).inMinutes;
      if (m < 2) return 'на связи сейчас';
      if (m < 60) return 'был на связи $m мин назад';
      final h = m ~/ 60;
      return h < 24 ? 'был на связи $h ч назад' : 'давно не был на связи';
    }

    final lines = [
      for (final r in list.take(4))
        '• ${r.device}${r.hold ? ' (передатчик)' : ''} — ${ago(r.at)}'
            '${r.last.isNotEmpty ? ': ${r.last}' : (now.difference(r.at).inMinutes < 2 ? ': просьбу не увидело (данные до него не дошли — откройте на нём кассу)' : '')}'
    ];
    final alive = list.any((r) => now.difference(r.at).inMinutes < 2);
    // Передатчики на связи, но все в другой сети, чем камера (два роутера,
    // гостевой Wi-Fi) — до камеры они не достают.
    final camNet = subnetOf(camHost);
    final aliveNets = {
      for (final r in list)
        if (now.difference(r.at).inMinutes < 2) subnetOf(r.device)
    }..remove('');
    if (alive && camNet.isNotEmpty && aliveNets.isNotEmpty && !aliveNets.contains(camNet)) {
      return [
        'Устройство заведения на связи, но оно в другой сети (${aliveNets.map((n) => '$n.x').join(', ')}), а камера — в $camNet.x ($camHost). '
            'Подключите устройство, которое раздаёт камеры, к тому Wi-Fi, где камера (обычно основной роутер, не гостевая сеть), '
            'или включите «Раздавать камеры» (Админ → «Раздача с этого устройства») на устройстве, которое видит камеру.',
        ...lines,
      ].join('\n');
    }
    return [
      alive
          ? 'Устройство в заведении на связи, но камеру не видит — проверьте, что камера включена и в том же Wi-Fi.'
          : 'Устройства заведения сейчас не на связи: устройство уснуло или касса на нём закрыта. Откройте на нём кассу, '
              'поставьте на зарядку и разрешите работу без ограничений батареи.',
      ...lines,
    ].join('\n');
  }

  /// Сеть /24 частного адреса в тексте («192.168.0.154» → «192.168.0»), иначе ''.
  static String subnetOf(String text) {
    final m = RegExp(r'\b(192\.168|10\.\d{1,3}|172\.\d{1,3})\.(\d{1,3})\.\d{1,3}\b').firstMatch(text);
    return m == null ? '' : '${m.group(1)}.${m.group(2)}';
  }

  /// Видит ли эта касса камеру (TCP до адреса за 1,5 с).
  static Future<bool> Function(String host, int port) canReach = (host, port) async {
    // Камера на Wi-Fi 2,4 ГГц иногда отвечает не сразу — вторая попытка дольше.
    for (final ms in const [1500, 3500]) {
      try {
        final s = await Socket.connect(host, port, timeout: Duration(milliseconds: ms));
        s.destroy();
        return true;
      } catch (_) {}
    }
    return false;
  };

  /// Что этот передатчик сделал с последней просьбой — видно смотрящей
  /// кассе в тексте ошибки (без этого причину не узнать).
  String _lastText = '';
  String _lastFor = '';
  int _lastAt = 0;
  Future<void> _note(String text, String offerId) async {
    _lastText = text;
    _lastFor = offerId;
    _lastAt = nowMs();
    try {
      await AppScope.col('camLinks').doc('relay_${await myId()}').update({
        'last': text,
        'lastAt': _lastAt,
        'lastFor': offerId,
      });
    } catch (_) {}
  }

  Future<void> _serve(String id, Map<String, dynamic> d) async {
    final host = '${d['host'] ?? ''}';
    final port = (d['port'] as num?)?.toInt() ?? 554;
    final at = (d['createdAt'] as num?)?.toInt() ?? 0;
    // Только камеры сети заведения: наружу по чужой просьбе не ходим.
    if (!isPrivateLan(host)) return;
    // Время просьбы — по часам сервера (у обеих касс), поэтому разница в
    // часах телефонов не мешает. Давняя просьба — касса, которая её
    // оставила, закрылась: молча пропускаем (и убираем совсем старые).
    final age = nowMs() - at;
    if (age > 3 * 60000) {
      if (age > 15 * 60000) unawaited(AppScope.col('camLinks').doc(id).delete().catchError((Object _) {}));
      return;
    }
    final me = await _claimId();
    if ((d['exclude'] is List) && (d['exclude'] as List).contains(me)) return;
    _busy.add(id);
    try {
      if (_service) {
        // Окно кассы на этом же телефоне живо — ответит оно.
        if (_windowAlive) await Future.delayed(serviceDelay);
        if ((await AppScope.col('camLinks').doc(id).get()).data()?['status'] != 'offer') return;
      }
      if (!await canReach(host, port)) {
        unawaited(_note('просьбу видело, но камеру $host:$port не достаёт из своей сети', id));
        return;
      }
      unawaited(_note('просьбу видело, камеру $host:$port видит — соединяется', id));
      final ref = AppScope.col('camLinks').doc(id);
      // Устройства с включённым «передаёт камеры» отвечают первыми,
      // остальные — запасные, если передатчик молчит.
      if (!await holdOn()) {
        await Future.delayed(holdDelay);
        final cur = (await ref.get()).data();
        if (cur == null || cur['status'] != 'offer') return;
      }
      // Кто первым взял просьбу — тот и отвечает.
      try {
        await ref.update({'status': 'taken', 'relay': me});
      } catch (_) {
        return;
      }
      final again = (await ref.get()).data();
      if (again == null || again['relay'] != me) return;
      unawaited(_note('взяло просьбу, готовит соединение', id));
      final pc = await createPeerConnection({'iceServers': iceServers}).timeout(const Duration(seconds: 15),
          onTimeout: () => throw 'соединение не создалось за 15 с (телефон спит или экономит батарею)');
      final sockets = <int, Socket>{};
      pc.onDataChannel = (ch) => _relayChannel(ch, host, port, sockets, pc);
      await pc.setRemoteDescription(RTCSessionDescription('${d['offer']}', 'offer'));
      final answer = await pc.createAnswer();
      await pc.setLocalDescription(answer);
      // Обычной дороги в прошлый раз не нашлось — ищем её вдвоём.
      final peer = NatInfo.from(d['punch']);
      final punchF = peer == null ? Future<HolePunch?>.value() : HolePunch.prepare();
      final way = await _OpenWay.of(await _gathered(pc), const Duration(seconds: 6));
      final punch = await punchF;
      await ref.update({'status': 'answered', 'answer': way.sdp, if (punch != null) 'punch': punch.me.toMap()});
      if (punch != null) {
        _punches[pc] = punch;
        unawaited(_viaPunch(pc, punch, peer!, id, '${d['offer']}'));
      }
      unawaited(_note('ответило на просьбу — камера $host:$port', id));
      // Никто не подключился за минуту — закрываем.
      Timer(const Duration(seconds: 60), () {
        if (sockets.isEmpty && pc.connectionState != RTCPeerConnectionState.RTCPeerConnectionStateConnected) {
          pc.close();
          way.close();
          _punches.remove(pc)?.close();
        }
      });
      _ways[pc] = way;
    } catch (e) {
      // Просьба другой кассы не должна мешать работе этой.
      unawaited(_note('ошибка при ответе: ${'$e'.split('\n').first}', id));
    } finally {
      Timer(const Duration(minutes: 2), () => _busy.remove(id));
    }
  }

  @visibleForTesting
  void debugRelay(RTCDataChannel ch, String host, int port, RTCPeerConnection pc) => _relayChannel(ch, host, port, {}, pc);

  void _relayChannel(RTCDataChannel ch, String host, int port, Map<int, Socket> sockets, RTCPeerConnection pc) {
    // Сколько байт ещё не ушло в сеть. Спрашиваем сами: на Windows канал о
    // своей очереди не сообщает, и касса раньше считала её пустой.
    var queued = 0, asking = false;
    var fed = 0, was = 0; // положили в очередь с прошлого замера и сколько в ней было
    double? speed; // сколько байт в секунду канал правда пропускает
    final clock = Stopwatch()..start();
    void send(Uint8List b) {
      queued += b.length;
      fed += b.length;
      try {
        ch.send(RTCDataChannelMessage.fromBinary(b));
      } catch (_) {}
    }

    final meter = Timer.periodic(const Duration(milliseconds: 150), (_) async {
      if (asking || queued == 0) return;
      asking = true;
      try {
        queued = await ch.getBufferedAmount();
      } catch (_) {
        queued = ch.bufferedAmount ?? 0;
      }
      final sec = clock.elapsedMilliseconds / 1000;
      clock.reset();
      // Скорость видна, только когда очередь не пустеет: иначе канал простаивал.
      if (was > 0 && queued > 0 && sec > 0) {
        final now = max(0, was + fed - queued) / sec;
        speed = speed == null ? now : speed! * 0.8 + now * 0.2;
      }
      was = queued;
      fed = 0;
      asking = false;
    });

    var gone = false;
    void shut() {
      if (gone) return;
      gone = true;
      meter.cancel();
      for (final s in sockets.values.toList()) {
        s.destroy();
      }
      sockets.clear();
      pc.close();
      _ways.remove(pc)?.close();
      _punches.remove(pc)?.close();
    }

    // Зритель ушёл из сети, не попрощавшись: канал сам не закрывается, и касса
    // тянула бы видео с камеры в никуда, занимая у камеры место для других.
    final watch = LinkWatch(shut);
    pc.onConnectionState = watch.state;

    // Пароль камеры остаётся на этой кассе: она сама входит в камеру
    // (RtspCamProxy), смотрящей кассе пароль не нужен.
    Map<String, String>? creds;
    Map<String, String>? viewerCreds;
    final proxies = <int, RtspCamProxy>{};
    // Плеер шлёт первый запрос сразу, а с камерой ещё соединяемся: раньше он
    // терялся, и плеер ждал ответа вечно («на связи, но видео не пошло»).
    final early = <int, BytesBuilder>{};
    void toCamera(int id, Uint8List body) {
      final s = sockets[id];
      if (s == null) {
        final b = early[id];
        if (b != null && b.length < 1 << 20) b.add(body);
        return;
      }
      final out = proxies[id]?.fromClient(body) ?? body;
      if (out.isNotEmpty) s.add(out);
    }

    ch.onDataChannelState = (s) async {
      if (s == RTCDataChannelState.RTCDataChannelOpen) {
        creds = await CameraSecrets.of(host);
        send(frame(_creds, 0, utf8.encode(jsonEncode({'user': '', 'pass': '', 'proxy': 1}))));
      } else if (s == RTCDataChannelState.RTCDataChannelClosed) {
        watch.stop();
        shut();
      }
    };
    ch.onMessage = (m) async {
      if (!m.isBinary) return;
      final f = unframe(m.binary);
      if (f == null) return;
      if (f.type == _creds) {
        // Пароль от смотрящей кассы — только если своего нет, только в памяти.
        try {
          final j = jsonDecode(utf8.decode(f.body)) as Map;
          final u = '${j['user'] ?? ''}';
          if (u.isNotEmpty) viewerCreds = {'user': u, 'password': '${j['pass'] ?? ''}'};
        } catch (_) {}
      } else if (f.type == _open) {
        early[f.id] = BytesBuilder();
        try {
          creds ??= await CameraSecrets.of(host);
          if ((creds?['user'] ?? '').isEmpty && viewerCreds != null) creds = viewerCreds;
          final s = await Socket.connect(host, port, timeout: const Duration(seconds: 5));
          if (gone || !early.containsKey(f.id)) return s.destroy(); // плеер уже ушёл
          sockets[f.id] = s;
          final trim = LiveTrim();
          final px = proxies[f.id] = RtspCamProxy(host, port, creds?['user'] ?? '', creds?['password'] ?? '');
          late StreamSubscription sub;
          sub = s.listen((chunk) async {
            final r = px.fromCamera(chunk);
            if (r.toCamera.isNotEmpty) s.add(r.toCamera);
            final out = trim.feed(r.toClient, queued, speed: speed);
            for (var i = 0; i < out.length; i += 16000) {
              send(frame(_data, f.id, out.sublist(i, min(i + 16000, out.length))));
            }
            // Канал не успевает — ждём, чтобы не копить память.
            if (queued > 4 << 20) {
              sub.pause();
              while (!gone && queued > 1 << 20) {
                await Future.delayed(const Duration(milliseconds: 40));
              }
              sub.resume();
            }
          }, onDone: () {
            sockets.remove(f.id);
            proxies.remove(f.id);
            send(frame(_close, f.id));
          }, onError: (_) {
            sockets.remove(f.id);
            proxies.remove(f.id);
            send(frame(_close, f.id));
          });
          final waited = early.remove(f.id)!.takeBytes();
          if (waited.isNotEmpty) toCamera(f.id, waited);
        } catch (_) {
          early.remove(f.id);
          send(frame(_close, f.id, utf8.encode('connect')));
        }
      } else if (f.type == _data) {
        toCamera(f.id, f.body);
      } else if (f.type == _close) {
        early.remove(f.id);
        proxies.remove(f.id);
        sockets.remove(f.id)?.destroy();
      }
    };
  }

  // ------------------------------------------------- смотрящая касса
  final _mine = <String>{};
  final _tunnels = <String, _Tunnel>{};
  final _ways = <RTCPeerConnection, _OpenWay>{};
  final _punches = <RTCPeerConnection, HolePunch>{};

  /// Найти прямую дорогу через строгую сеть и отдать её соединению [pc].
  /// [remote] — описание другой стороны: из него нужна только её метка.
  static Future<bool> _viaPunch(RTCPeerConnection pc, HolePunch punch, NatInfo peer, String token, String remote) async {
    try {
      final port = await punch.find(peer, token);
      if (port == null) return false;
      final d = await pc.getLocalDescription();
      final own = lanCandidate(d?.sdp ?? '', '');
      if (own == null) return false;
      final mid = RegExp(r'^a=mid:(\S+)', multiLine: true).firstMatch(remote)?.group(1) ?? '0';
      final ufrag = RegExp(r'^a=ice-ufrag:(\S+)', multiLine: true).firstMatch(remote)?.group(1) ?? '';
      await pc.addCandidate(RTCIceCandidate(
          'candidate:77 1 udp 2122260223 ${own.host} $port typ host generation 0${ufrag.isEmpty ? '' : ' ufrag $ufrag'}', mid, 0));
      return true;
    } catch (_) {
      return false;
    }
  }

  /// Что сейчас происходит с соединением — под крутилкой: видно, на каком
  /// шаге застряло.
  final ValueNotifier<String> step = ValueNotifier('');

  /// Что последнее случилось в канале (для текста ошибки).
  String? noteFor(String url) {
    final u = Uri.tryParse(url);
    if (u == null) return null;
    final port = u.hasPort ? u.port : (u.scheme == 'rtsp' ? 554 : 80);
    return _tunnels['${u.host}:$port']?.lastNote;
  }

  /// Сети, откуда прямая дорога не нашлась, а через открытый вход — вышло.
  final Set<String> _byDoor = {};

  /// Своя сеть: телефон ушёл с мобильной связи в Wi-Fi — дорога уже другая.
  static Future<String> _whereAmI() async {
    try {
      return ([for (final i in await NetworkInterface.list(type: InternetAddressType.IPv4)) for (final a in i.addresses) subnetOf(a.address)]
            ..sort())
          .join(',');
    } catch (_) {
      return '';
    }
  }

  /// Ссылка `rtsp://логин:пароль@127.0.0.1:<порт>/…` на камеру [url] через
  /// кассу заведения. Не вышло — исключение с понятным текстом.
  Future<String> tunnel(String url) async {
    final u = Uri.parse(url);
    final port = u.hasPort ? u.port : (u.scheme == 'rtsp' ? 554 : 80);
    final key = '${u.host}:$port';
    final old = _tunnels[key];
    final from = await _whereAmI();
    // Телефон перешёл из Wi-Fi в мобильную сеть — прежний канал уже мёртв, хотя
    // сам об этом ещё не знает.
    if (old != null && old.alive && old.from == from) return old.local(u);
    _tunnels.remove(key)?.close();
    if (AppScope.tenantId == null) throw 'Нет входа в заведение';
    // Не вышло через одно устройство — пробуем другое (до трёх).
    final exclude = <String>[];
    final asked = <String>{};
    Object? last;
    Object? direct;
    // Прямая дорога не нашлась — то же устройство ещё раз, но теперь и этот
    // телефон просит свой роутер открыть вход.
    // Помогло в прошлый раз из этой же сети — с этого и начинаем.
    var openWay = _byDoor.contains(from);
    for (var attempt = 0; attempt < 4; attempt++) {
      final t = _Tunnel()..from = from;
      try {
        await t.open(u.host, port, _mine, exclude, asked, openWay);
        _tunnels[key] = t;
        openWay ? _byDoor.add(from) : _byDoor.remove(from);
        return t.local(u);
      } catch (e) {
        t.close();
        last = direct ?? e;
        if (t.noWay) last = direct = e;
        if (t.noAnswer) {
          if (attempt == 0) {
            final hint = relaysHint(await relays(forOffers: asked), DateTime.fromMillisecondsSinceEpoch(nowMs()),
                camHost: u.host);
            throw 'Ни одно устройство заведения сейчас не передаёт эту камеру.\n$hint';
          }
          break;
        }
        if (t.relayId == null) break;
        if (t.noWay && !openWay) {
          openWay = true;
          continue;
        }
        exclude.add(t.relayId!);
        // Других устройств на связи нет — не заставляем ждать зря.
        final now = DateTime.fromMillisecondsSinceEpoch(nowMs());
        if ((await relays()).where((r) => now.difference(r.at).inMinutes < 3).length <= exclude.length) break;
      }
    }
    if (direct != null) throw '$direct';
    // Что сделали устройства заведения с просьбой — по скриншоту видна причина.
    final hint =
        relaysHint(await relays(forOffers: asked), DateTime.fromMillisecondsSinceEpoch(nowMs()), camHost: u.host);
    throw '${last ?? 'Не удалось соединиться с кассой заведения'}\n$hint';
  }

  /// Порты камеры [host], проброшенные через устройство в заведении: номера на
  /// этом телефоне в том же порядке. Нужны записи с карты памяти — у неё, в
  /// отличие от эфира, два порта: управление и скачивание.
  Future<List<int>> ports(String host, List<int> list) async =>
      [for (final u in await Future.wait([for (final p in list) tunnel('tcp://$host:$p')])) Uri.parse(u).port];

  /// Свой адрес и порт в сети роутера [router] из описания соединения.
  static ({String host, int port})? lanCandidate(String sdp, String router) {
    ({String host, int port})? any;
    for (final m in RegExp(r'a=candidate:\S+ 1 udp \d+ ([\d.]+) (\d+) typ host', caseSensitive: false).allMatches(sdp)) {
      final c = (host: m.group(1)!, port: int.parse(m.group(2)!));
      if (!isPrivateLan(c.host)) continue;
      if (subnetOf(c.host) == subnetOf(router)) return c;
      any ??= c;
    }
    return any;
  }

  /// Дописать в описание ещё один вход — [ip]:[port], открытый роутером.
  static String withCandidate(String sdp, String ip, int port, String lanIp, int lanPort) {
    final nl = sdp.contains('\r\n') ? '\r\n' : '\n';
    final lines = sdp.split(nl);
    // Рядом со своим адресом: в описании бывает несколько частей, и вход,
    // дописанный не в ту, другая сторона не попробует.
    final at = lines.indexWhere((l) => l.startsWith('a=candidate:') && l.contains(' $lanIp $lanPort typ host'));
    if (at < 0) return sdp;
    lines.insert(at + 1, 'a=candidate:9${ip.hashCode & 0xffffff} 1 udp 1677729535 $ip $port typ srflx raddr $lanIp rport $lanPort generation 0');
    return lines.join(nl);
  }

  static Future<String> _gathered(RTCPeerConnection pc) async {
    final done = Completer<void>();
    pc.onIceGatheringState = (s) {
      if (s == RTCIceGatheringState.RTCIceGatheringStateComplete && !done.isCompleted) done.complete();
    };
    await done.future.timeout(const Duration(seconds: 4), onTimeout: () {});
    final d = await pc.getLocalDescription();
    return d?.sdp ?? '';
  }
}

class _Tunnel {
  RTCPeerConnection? _pc;
  RTCDataChannel? _ch;
  ServerSocket? _server;
  final _socks = <int, Socket>{};
  final _rw = <int, RtspRewriter>{};
  var _next = 1;
  String _user = '', _pass = '';
  bool alive = false;

  /// Сеть этого телефона, из которой канал построен.
  String from = '';
  LinkWatch? _watch;
  bool noAnswer = false;

  /// Устройство ответило, но напрямую до него не достучаться.
  bool noWay = false;
  _OpenWay? _way;
  HolePunch? _punch;
  String? relayId;
  String? lastNote;

  String local(Uri cam) {
    final auth = _user.isEmpty ? '' : '${Uri.encodeComponent(_user)}:${Uri.encodeComponent(_pass)}@';
    final q = cam.hasQuery ? '?${cam.query}' : '';
    return '${cam.scheme}://${auth}127.0.0.1:${_server!.port}${cam.path}$q';
  }

  Future<void> open(String host, int port, Set<String> mine,
      [List<String> exclude = const [], Set<String>? asked, bool openWay = false]) async {
    final step = CamRelay.instance.step;
    step.value = openWay ? 'Ищем другую дорогу до заведения…' : 'Зовём устройство в заведении…';
    final pc = _pc = await createPeerConnection({'iceServers': CamRelay.iceServers});
    final ch = _ch = await pc.createDataChannel('cam', RTCDataChannelInit()..binaryType = 'binary');
    final opened = Completer<void>();
    final creds = Completer<void>();
    ch.onDataChannelState = (s) {
      if (s == RTCDataChannelState.RTCDataChannelOpen && !opened.isCompleted) opened.complete();
      if (s == RTCDataChannelState.RTCDataChannelClosed) close();
    };
    ch.onMessage = (m) {
      if (!m.isBinary) return;
      final f = CamRelay.unframe(m.binary);
      if (f == null) return;
      if (f.type == CamRelay._creds) {
        try {
          final j = jsonDecode(utf8.decode(f.body)) as Map;
          _user = '${j['user'] ?? ''}';
          _pass = '${j['pass'] ?? ''}';
        } catch (_) {}
        if (!creds.isCompleted) creds.complete();
      } else if (f.type == CamRelay._data) {
        final s = _socks[f.id];
        if (s == null) return;
        final rw = _rw[f.id];
        final out = rw?.feed(f.body) ?? f.body;
        if (rw != null && rw.firstStatus != null && !rw.firstStatus!.contains(' 200')) {
          lastNote = 'камера ответила «${rw.firstStatus}»';
        }
        if (out.isNotEmpty) s.add(out);
      } else if (f.type == CamRelay._close) {
        if (utf8.decode(f.body, allowMalformed: true) == 'connect') {
          lastNote = 'касса заведения не смогла открыть камеру по адресу $host:$port';
        }
        final rw = _rw.remove(f.id);
        if (rw != null) {
          if (rw.firstStatus != null) {
            lastNote = 'камера ответила «${rw.firstStatus}», получено ${(rw.bytes / 1024).toStringAsFixed(0)} КБ';
          } else if (rw.bytes == 0 && lastNote == null) {
            lastNote = 'камера ничего не ответила';
          }
        }
        _socks.remove(f.id)?.destroy();
      }
    };
    // Только данные: звук и видео звонка не нужны, лишние порты — тоже.
    final offer = await pc.createOffer({
      'mandatory': {'OfferToReceiveAudio': false, 'OfferToReceiveVideo': false},
      'optional': [],
    });
    await pc.setLocalDescription(offer);
    var sdp = await CamRelay._gathered(pc);
    if (openWay) {
      final both = await Future.wait([_OpenWay.of(sdp, const Duration(seconds: 5)), HolePunch.prepare()]);
      sdp = (_way = both[0] as _OpenWay).sdp;
      _punch = both[1] as HolePunch?;
    }
    final ref = AppScope.col('camLinks').doc();
    mine.add(ref.id);
    asked?.add(ref.id);
    await ref.set({
      'status': 'offer',
      'host': host,
      'port': port,
      'offer': sdp,
      'createdAt': CamRelay.nowMs(),
      if (exclude.isNotEmpty) 'exclude': exclude,
      if (_punch != null) 'punch': _punch!.me.toMap(),
    });
    try {
      String? answer;
      NatInfo? peer;
      // Спящий телефон-передатчик видит просьбу при опросе (раз в 10 с),
      // потом проверяет камеру и собирает ответ — это бывает дольше 30 с.
      // Раз устройство просьбу взяло — ждём его ответа ещё до 45 с.
      // Одно устройство уже пробовали — второе, если оно есть, ответит быстрее.
      var until = DateTime.now().add(Duration(seconds: exclude.isEmpty ? 30 : 14));
      var extended = false;
      final asks = DateTime.now();
      while (answer == null && DateTime.now().isBefore(until)) {
        await Future.delayed(const Duration(milliseconds: 800));
        final d = (await ref.get()).data();
        if (d?['relay'] == null && DateTime.now().difference(asks) > const Duration(seconds: 8)) {
          // Все, кто на связи, уже сказали «камеру не вижу» — ждать нечего.
          final list = await CamRelay.relays(forOffers: {ref.id});
          final now = DateTime.fromMillisecondsSinceEpoch(CamRelay.nowMs());
          final awake = list.where((r) => now.difference(r.at).inSeconds < 100);
          if (awake.isNotEmpty && awake.every((r) => r.last.contains('не достаёт'))) break;
        }
        if (d?['relay'] != null) {
          step.value = 'Устройство в заведении ответило, соединяемся…';
          relayId = '${d?['relay']}';
          if (!extended) {
            extended = true;
            final later = DateTime.now().add(const Duration(seconds: 45));
            if (later.isAfter(until)) until = later;
          }
        }
        if (d?['status'] == 'answered') {
          answer = '${d?['answer'] ?? ''}';
          peer = NatInfo.from(d?['punch']);
        }
      }
      if (answer == null) {
        noAnswer = relayId == null;
        throw 'Устройство в заведении взяло просьбу, но не ответило — пробуем другое.';
      }
      await pc.setRemoteDescription(RTCSessionDescription(answer, 'answer'));
      final punch = _punch;
      final search = punch == null || peer == null ? null : CamRelay._viaPunch(pc, punch, peer, ref.id, answer);
      final failed = Completer<bool>();
      pc.onIceConnectionState = (s) {
        // Ищем дорогу сами — «не нашёл» от WebRTC ещё не конец.
        if (search == null && s == RTCIceConnectionState.RTCIceConnectionStateFailed && !failed.isCompleted) {
          failed.complete(false);
        }
      };
      // Обе сети от одного роутера: либо он пускает сразу, либо не пустит.
      final sameRouter = punch != null && peer != null && punch.me.ip == peer.ip;
      final ok = await Future.any([opened.future.then((_) => true), failed.future])
          .timeout(Duration(seconds: sameRouter ? 10 : search != null ? 26 : openWay ? 20 : 9), onTimeout: () => false);
      if (!ok) {
        noWay = true;
        if (sameRouter) {
          throw 'Обе сети от одного роутера, но он закрыл их друг от друга.';
        }
        throw 'Не удалось соединиться с устройством в заведении напрямую — сеть (часто мобильный оператор) не пропускает прямое соединение. Попробуйте другой Wi-Fi.';
      }
      // Пароль шлют только старые версии кассы и сразу — долго не ждём.
      await creds.future.timeout(const Duration(milliseconds: 600), onTimeout: () {});
      // У передатчика может не быть пароля камеры (его вводили на этой
      // кассе) — отдаём его по зашифрованному каналу напрямую передатчику,
      // только в память; наш сервер его не видит.
      final mineCreds = await CameraSecrets.of(host);
      if ((mineCreds?['user'] ?? '').isNotEmpty) {
        _send(CamRelay.frame(CamRelay._creds, 0,
            utf8.encode(jsonEncode({'user': mineCreds!['user'], 'pass': mineCreds['password'] ?? ''}))));
      }
    } finally {
      unawaited(ref.delete().catchError((Object _) {}));
    }
    final server = _server = await ServerSocket.bind(InternetAddress.loopbackIPv4, 0);
    server.listen((s) {
      final id = _next++;
      _socks[id] = s;
      // Камера пишет в ответах свой адрес в сети заведения (Content-Base,
      // a=control) — плеер пошёл бы по нему мимо канала. Подменяем на наш.
      _rw[id] = RtspRewriter(host, port, server.port);
      _send(CamRelay.frame(CamRelay._open, id));
      s.listen((chunk) {
        for (var i = 0; i < chunk.length; i += 16000) {
          _send(CamRelay.frame(CamRelay._data, id, chunk.sublist(i, min(i + 16000, chunk.length))));
        }
      }, onDone: () {
        _socks.remove(id);
        _rw.remove(id);
        _send(CamRelay.frame(CamRelay._close, id));
      }, onError: (_) {
        _socks.remove(id);
        _send(CamRelay.frame(CamRelay._close, id));
      });
    });
    alive = true;
    // Сеть пропала или сменилась: закрываемся сами, чтобы плеер узнал сразу и
    // соединился заново, а не показывал застывший кадр.
    _watch = LinkWatch(close);
    pc.onConnectionState = _watch!.state;
  }

  void _send(Uint8List b) {
    try {
      _ch?.send(RTCDataChannelMessage.fromBinary(b));
    } catch (_) {}
  }

  void close() {
    alive = false;
    _watch?.stop();
    for (final s in _socks.values.toList()) {
      s.destroy();
    }
    _socks.clear();
    _server?.close();
    _server = null;
    _way?.close();
    _way = null;
    _punch?.close();
    _punch = null;
    _ch?.close();
    _pc?.close();
    _ch = null;
    _pc = null;
  }
}

/// Следит за прямым соединением: оборвалось — ждём [patience], не вернулось —
/// зовём [onDead] один раз. Моргнувший Wi-Fi соединение не рвёт.
class LinkWatch {
  LinkWatch(this.onDead, {this.patience = const Duration(seconds: 7)});
  final void Function() onDead;
  final Duration patience;
  Timer? _t;
  bool _done = false;

  void state(RTCPeerConnectionState s) {
    if (_done) return;
    switch (s) {
      case RTCPeerConnectionState.RTCPeerConnectionStateConnected:
        _t?.cancel();
        _t = null;
      case RTCPeerConnectionState.RTCPeerConnectionStateDisconnected:
        _t ??= Timer(patience, _dead);
      case RTCPeerConnectionState.RTCPeerConnectionStateFailed || RTCPeerConnectionState.RTCPeerConnectionStateClosed:
        _dead();
      default:
    }
  }

  void _dead() {
    if (_done) return;
    stop();
    onDead();
  }

  void stop() {
    _done = true;
    _t?.cancel();
  }
}

/// Вход с улицы для прямого соединения: просим роутер (UPnP, как звонки и
/// приставки) на время просмотра открыть порт к этому соединению и дописываем
/// его в описание. Без этого два строгих роутера друг друга не находят, а
/// видео через сервер ZalPOS мы не пускаем. Роутер не умеет — всё как было.
class _OpenWay {
  final String sdp;
  final UpnpGateway? _gw;
  final int _port;
  _OpenWay(this.sdp, [this._gw, this._port = 0]);

  static Future<_OpenWay> of(String sdp, Duration limit) async {
    try {
      return await _ask(sdp).timeout(limit);
    } catch (_) {
      return _OpenWay(sdp);
    }
  }

  static Future<_OpenWay> _ask(String sdp) async {
    final gw = await RouterUpnp.gateway();
    if (gw == null) return _OpenWay(sdp);
    final own = CamRelay.lanCandidate(sdp, gw.control.host);
    if (own == null) return _OpenWay(sdp);
    final ip = await gw.externalIp();
    if (ip == null || RouterUpnp.isPrivateIp(ip)) return _OpenWay(sdp);
    final port = await gw.map(own.host, own.port, protocol: 'UDP', name: 'ZalPOS video', lease: 3600);
    return _OpenWay(CamRelay.withCandidate(sdp, ip, port, own.host, own.port), gw, port);
  }

  void close() {
    final gw = _gw;
    if (gw != null) unawaited(gw.unmap(_port, 'UDP').catchError((Object _) {}));
  }
}

/// Подмена адреса камеры в ответах RTSP, идущих через канал: камера пишет
/// `rtsp://192.168.0.154:554/…` (Content-Base, a=control в SDP), плеер
/// по этому адресу пошёл бы мимо канала и не нашёл камеру. Перемешанные
/// с ответами двоичные кадры видео (`$`, канал, длина) проходят как есть.
/// Поток не RTSP (снимки по http) — пропускается без изменений.
class RtspRewriter {
  final String host;
  final int port, localPort;
  RtspRewriter(this.host, this.port, this.localPort);

  final _buf = BytesBuilder(copy: false);
  Uint8List _pending = Uint8List(0);
  bool? _rtsp;

  /// Для разбора сбоев: первая строка ответа камеры, не «200 OK» — первая
  /// ошибка; сколько байт пришло.
  String? firstStatus;
  int bytes = 0;

  Uint8List feed(List<int> chunk) {
    bytes += chunk.length;
    if (_rtsp == false) return Uint8List.fromList(chunk);
    _pending = _pending.isEmpty
        ? Uint8List.fromList(chunk)
        : (BytesBuilder(copy: false)
              ..add(_pending)
              ..add(chunk))
            .takeBytes();
    if (_rtsp == null) {
      if (_pending.length < 5) return Uint8List(0);
      _rtsp = _pending[0] == 0x24 || latin1.decode(_pending.sublist(0, 5)) == 'RTSP/';
      if (_rtsp == false) {
        final all = _pending;
        _pending = Uint8List(0);
        return all;
      }
    }
    var i = 0;
    while (i < _pending.length) {
      if (_pending[i] == 0x24) {
        if (_pending.length - i < 4) break;
        final len = (_pending[i + 2] << 8) | _pending[i + 3];
        if (_pending.length - i < 4 + len) break;
        _buf.add(Uint8List.sublistView(_pending, i, i + 4 + len));
        i += 4 + len;
        continue;
      }
      final end = _headEnd(_pending, i);
      if (end < 0) {
        if (_pending.length - i > 65536) {
          // Не похоже на RTSP — дальше без подмены.
          _rtsp = false;
          _buf.add(Uint8List.sublistView(_pending, i));
          i = _pending.length;
        }
        break;
      }
      final head = latin1.decode(Uint8List.sublistView(_pending, i, end));
      final line = head.split('\r\n').first;
      if (line.startsWith('RTSP/') && (firstStatus == null || firstStatus!.contains(' 200'))) firstStatus = line.trim();
      final m = RegExp(r'^content-length:\s*(\d+)', caseSensitive: false, multiLine: true).firstMatch(head);
      final blen = m == null ? 0 : int.parse(m.group(1)!);
      if (_pending.length - end < blen) break;
      var body = utf8.decode(Uint8List.sublistView(_pending, end, end + blen), allowMalformed: true);
      body = fix(body);
      final bodyBytes = utf8.encode(body);
      var h = fix(head);
      if (m != null) {
        h = h.replaceFirst(RegExp(r'^content-length:\s*\d+', caseSensitive: false, multiLine: true),
            'Content-Length: ${bodyBytes.length}');
      }
      _buf.add(latin1.encode(h));
      _buf.add(bodyBytes);
      i = end + blen;
    }
    _pending = i >= _pending.length ? Uint8List(0) : Uint8List.fromList(Uint8List.sublistView(_pending, i));
    return _buf.takeBytes();
  }

  /// Адрес камеры → `127.0.0.1:<наш порт>` (с портом и без, с логином и без).
  String fix(String t) {
    final h = RegExp.escape(host);
    final local = '127.0.0.1:$localPort';
    return t.replaceAllMapped(RegExp('(rtsps?://)([^/@\\s"]*@)?$h(:$port)?(?=[/\\s";]|\$)', caseSensitive: false),
        (m) => '${m[1]}${m[2] ?? ''}$local');
  }

  static int _headEnd(Uint8List b, int from) {
    for (var k = from; k + 3 < b.length; k++) {
      if (b[k] == 13 && b[k + 1] == 10 && b[k + 2] == 13 && b[k + 3] == 10) return k + 4;
    }
    return -1;
  }
}

/// Прямой эфир по медленной сети (мобильная связь, слабый Wi-Fi). Канал не
/// успевает за камерой — раньше видео копилось в очереди, и картинка отставала
/// от зала на минуты. Теперь лишние кадры пропускаем до следующего целого
/// (ключевого) кадра, а номера и время пакетов сшиваем: плеер не замирает и не
/// ждёт пропущенное. Не RTSP (запись с карты) и незнакомое видео не трогаем.
class LiveTrim {
  LiveTrim({int? high, this.low = 24 << 10}) : high = high ?? limit;

  /// Больше этого в очереди канала не держим (стенд меняет, чтобы сравнить).
  static int limit = 160 << 10;

  /// Сколько байт в очереди канала — пора пропускать, и когда можно дальше.
  final int high, low;

  /// На столько секунд эфир может отстать: дальше пропускаем.
  static const maxLag = 3.0;

  Uint8List _rest = Uint8List(0);
  bool? _rtsp;
  bool _skip = false;
  late int _high = high, _low = low;
  final _tracks = <int, _Track>{};

  /// Сколько секунд эфира пропустили и сколько раз — для проверки.
  double skipped = 0;
  int jumps = 0;

  /// [queued] — байт в очереди канала, [speed] — сколько он пропускает в секунду.
  Uint8List feed(Uint8List chunk, int queued, {double? speed}) {
    if (_rtsp == false || chunk.isEmpty) return chunk;
    _high = speed == null ? high : min(high, max(high ~/ 8, (speed * maxLag).round()));
    _low = min(low, _high ~/ 4);
    _rest = RtspCamProxy._join(_rest, chunk);
    final out = BytesBuilder(copy: false);
    var i = 0;
    while (i < _rest.length) {
      if (_rest[i] == 0x24) {
        if (_rest.length - i < 4) break;
        final end = i + 4 + ((_rest[i + 2] << 8) | _rest[i + 3]);
        if (_rest.length < end) break;
        final p = _packet(Uint8List.sublistView(_rest, i, end), queued + out.length);
        if (p != null) out.add(p);
        i = end;
        continue;
      }
      if (_rtsp == null) {
        if (_rest.length - i < 5) break;
        _rtsp = latin1.decode(Uint8List.sublistView(_rest, i, i + 5)) == 'RTSP/';
      }
      final head = _rtsp! ? RtspRewriter._headEnd(_rest, i) : -1;
      if (head < 0) {
        if (_rtsp! && _rest.length - i <= 65536) break;
        _rtsp = false;
        out.add(Uint8List.sublistView(_rest, i));
        i = _rest.length;
        break;
      }
      final text = latin1.decode(Uint8List.sublistView(_rest, i, head));
      final body = int.tryParse(RegExp(r'^content-length:\s*(\d+)', caseSensitive: false, multiLine: true).firstMatch(text)?.group(1) ?? '') ?? 0;
      if (_rest.length - head < body) break;
      if (body > 0) _sdp(latin1.decode(Uint8List.sublistView(_rest, head, head + body)));
      out.add(Uint8List.sublistView(_rest, i, head + body));
      i = head + body;
    }
    _rest = i >= _rest.length ? Uint8List(0) : Uint8List.fromList(Uint8List.sublistView(_rest, i));
    return out.takeBytes();
  }

  void _sdp(String text) {
    for (final m in RegExp(r'a=rtpmap:(\d+)\s+([\w.-]+)/(\d+)').allMatches(text)) {
      _tracks[int.parse(m[1]!)] = _Track(m[2]!.toUpperCase(), int.parse(m[3]!));
    }
  }

  Uint8List? _packet(Uint8List p, int queued) {
    // RTP: 4 байта обёртки, заголовок от 12 байт, версия 2. RTCP (72–76 в поле типа) — как есть.
    if (p.length < 17 || p[4] >> 6 != 2) return p;
    final t = _tracks[p[5] & 127];
    if (t == null || !_tracks.values.any((x) => x.video)) return p;
    final stamp = (p[8] << 24) | (p[9] << 16) | (p[10] << 8) | p[11];
    if (!_skip && queued > _high) {
      _skip = true;
      jumps++;
    }
    if (_skip) {
      if (!(t.video && queued <= _low && t.startsWhole(p))) {
        t.lost++;
        return null;
      }
      _skip = false;
      // Время идёт дальше без дыры: все дорожки сдвигаем на пропущенное.
      final gone = t.last == null ? 0.0 : max(0, ((stamp - t.shift - t.last!) & 0xffffffff).toSigned(32) - t.step) / t.clock;
      skipped += gone;
      for (final x in _tracks.values) {
        x.shift += (gone * x.clock).round();
      }
    }
    final now = (stamp - t.shift) & 0xffffffff;
    if (t.last != null && now != t.last) {
      final d = ((now - t.last!) & 0xffffffff).toSigned(32);
      if (d > 0 && d < t.clock) t.step = d;
    }
    t.last = now;
    if (t.lost == 0 && t.shift == 0) return p;
    final seq = (((p[6] << 8) | p[7]) - t.lost) & 0xffff;
    return Uint8List.fromList(p)
      ..[6] = seq >> 8
      ..[7] = seq & 255
      ..[8] = now >> 24 & 255
      ..[9] = now >> 16 & 255
      ..[10] = now >> 8 & 255
      ..[11] = now & 255;
  }
}

/// Дорожка потока: кодек, отсчётов в секунду, что уже пропустили.
class _Track {
  _Track(this.codec, this.clock);
  final String codec;
  final int clock;
  int lost = 0, shift = 0, step = 0;
  int? last;
  bool get video => codec == 'H264' || codec == 'H265' || codec == 'HEVC';

  /// С этого пакета картинка собирается целиком: параметры или начало ключевого кадра.
  bool startsWhole(Uint8List p) {
    var at = 4 + 12 + (p[4] & 15) * 4;
    if (p[4] & 16 != 0 && at + 4 <= p.length) at += 4 + ((p[at + 2] << 8) | p[at + 3]) * 4;
    if (at + 3 >= p.length) return false;
    if (codec == 'H264') {
      final n = p[at] & 31;
      if (n == 28) return p[at + 1] & 128 != 0 && const {5, 7, 8}.contains(p[at + 1] & 31);
      if (n == 24) return const {5, 7, 8}.contains(p[at + 3] & 31);
      return const {5, 7, 8}.contains(n);
    }
    bool key(int n) => n >= 16 && n <= 21 || n >= 32 && n <= 34;
    final n = p[at] >> 1 & 63;
    if (n == 49) return p[at + 2] & 128 != 0 && key(p[at + 2] & 63);
    if (n == 48) return at + 4 < p.length && key(p[at + 4] >> 1 & 63);
    return key(n);
  }
}

/// Касса заведения сама входит в камеру за смотрящую кассу: в запросах
/// плеера адрес `127.0.0.1:<порт>` меняется на настоящий адрес камеры,
/// чужой Authorization убирается, а на «401» камеры касса повторяет
/// запрос со своим логином и паролем (Digest или Basic). Пароль камеры
/// никуда не передаётся. Кадры `$` и поток не-RTSP идут как есть.
class RtspCamProxy {
  final String host, user, password;
  final int port;
  RtspCamProxy(this.host, this.port, this.user, this.password);

  Uint8List _cin = Uint8List(0), _cam = Uint8List(0);
  bool? _rtsp;
  String? _challenge;
  int _nc = 0;
  final _reqs = <String, ({String head, Uint8List body, bool retried})>{};

  static final _methods =
      RegExp(r'^(OPTIONS|DESCRIBE|SETUP|PLAY|PAUSE|TEARDOWN|GET_PARAMETER|SET_PARAMETER|ANNOUNCE|RECORD) ');

  Uint8List fromClient(List<int> chunk) {
    if (_rtsp == false) return Uint8List.fromList(chunk);
    _cin = _join(_cin, chunk);
    if (_rtsp == null) {
      if (_cin.length < 8 && !_cin.contains(0x20)) return Uint8List(0);
      _rtsp = _cin[0] == 0x24 ||
          _methods.hasMatch(latin1.decode(_cin.sublist(0, min(_cin.length, 16)), allowInvalid: true));
      if (_rtsp == false) {
        final all = _cin;
        _cin = Uint8List(0);
        return all;
      }
    }
    final out = BytesBuilder(copy: false);
    var i = 0;
    while (i < _cin.length) {
      if (_cin[i] == 0x24) {
        if (_cin.length - i < 4) break;
        final len = (_cin[i + 2] << 8) | _cin[i + 3];
        if (_cin.length - i < 4 + len) break;
        out.add(Uint8List.sublistView(_cin, i, i + 4 + len));
        i += 4 + len;
        continue;
      }
      final end = RtspRewriter._headEnd(_cin, i);
      if (end < 0) break;
      final head = latin1.decode(Uint8List.sublistView(_cin, i, end));
      final blen = int.tryParse(
              RegExp(r'^content-length:\s*(\d+)', caseSensitive: false, multiLine: true).firstMatch(head)?.group(1) ??
                  '') ??
          0;
      if (_cin.length - end < blen) break;
      final body = Uint8List.fromList(Uint8List.sublistView(_cin, end, end + blen));
      final clean = cleanRequest(head);
      final cseq = RegExp(r'^cseq:\s*(\S+)', caseSensitive: false, multiLine: true).firstMatch(clean)?.group(1) ?? '';
      _reqs[cseq] = (head: clean, body: body, retried: false);
      if (_reqs.length > 32) _reqs.remove(_reqs.keys.first);
      out.add(latin1.encode(_withAuth(clean)));
      out.add(body);
      i = end + blen;
    }
    _cin = i >= _cin.length ? Uint8List(0) : Uint8List.fromList(Uint8List.sublistView(_cin, i));
    return out.takeBytes();
  }

  ({Uint8List toClient, Uint8List toCamera}) fromCamera(List<int> chunk) {
    if (_rtsp != true || user.isEmpty) return (toClient: Uint8List.fromList(chunk), toCamera: Uint8List(0));
    _cam = _join(_cam, chunk);
    final toClient = BytesBuilder(copy: false), toCamera = BytesBuilder(copy: false);
    var i = 0;
    while (i < _cam.length) {
      if (_cam[i] == 0x24) {
        if (_cam.length - i < 4) break;
        final len = (_cam[i + 2] << 8) | _cam[i + 3];
        if (_cam.length - i < 4 + len) break;
        toClient.add(Uint8List.sublistView(_cam, i, i + 4 + len));
        i += 4 + len;
        continue;
      }
      final end = RtspRewriter._headEnd(_cam, i);
      if (end < 0) {
        if (_cam.length - i > 65536) {
          toClient.add(Uint8List.sublistView(_cam, i));
          i = _cam.length;
        }
        break;
      }
      final head = latin1.decode(Uint8List.sublistView(_cam, i, end));
      final blen = int.tryParse(
              RegExp(r'^content-length:\s*(\d+)', caseSensitive: false, multiLine: true).firstMatch(head)?.group(1) ??
                  '') ??
          0;
      if (_cam.length - end < blen) break;
      final cseq = RegExp(r'^cseq:\s*(\S+)', caseSensitive: false, multiLine: true).firstMatch(head)?.group(1) ?? '';
      final req = _reqs[cseq];
      if (head.startsWith('RTSP/1.0 401') && req != null && !req.retried) {
        final ch = RegExp(r'^www-authenticate:\s*(.+)$', caseSensitive: false, multiLine: true)
            .allMatches(head)
            .map((m) => m.group(1)!.trim())
            .toList();
        if (ch.isNotEmpty) {
          _challenge = ch.firstWhere((c) => c.toLowerCase().startsWith('digest'), orElse: () => ch.first);
          _nc = 0;
          _reqs[cseq] = (head: req.head, body: req.body, retried: true);
          toCamera.add(latin1.encode(_withAuth(req.head)));
          toCamera.add(req.body);
          i = end + blen;
          continue;
        }
      }
      toClient.add(Uint8List.sublistView(_cam, i, end + blen));
      i = end + blen;
    }
    _cam = i >= _cam.length ? Uint8List(0) : Uint8List.fromList(Uint8List.sublistView(_cam, i));
    return (toClient: toClient.takeBytes(), toCamera: toCamera.takeBytes());
  }

  /// Адрес плеера → настоящий адрес камеры, без чужого Authorization.
  String cleanRequest(String head) {
    var h = head.replaceAllMapped(
        RegExp(r'(rtsps?://)([^/@\s]*@)?127\.0\.0\.1(:\d+)?', caseSensitive: false), (m) => '${m[1]}$host:$port');
    h = h.replaceAll(RegExp(r'^authorization:[^\r\n]*\r\n', caseSensitive: false, multiLine: true), '');
    return h;
  }

  String _withAuth(String head) {
    final c = _challenge;
    if (c == null || user.isEmpty) return head;
    final line = head.split('\r\n').first.split(' ');
    if (line.length < 2) return head;
    final auth = rtspAuthorization(c, line[0], line[1], user, password, ++_nc);
    if (auth == null) return head;
    return '${head.substring(0, head.length - 2)}Authorization: $auth\r\n\r\n';
  }

  static Uint8List _join(Uint8List a, List<int> b) => a.isEmpty
      ? Uint8List.fromList(b)
      : (BytesBuilder(copy: false)
            ..add(a)
            ..add(b))
          .takeBytes();
}

/// Authorization для RTSP (uri — как в строке запроса, RFC 2326/2617).
String? rtspAuthorization(String challenge, String method, String uri, String user, String password, int nc) {
  final h = challenge.trim();
  if (h.toLowerCase().startsWith('basic')) return 'Basic ${base64.encode(utf8.encode('$user:$password'))}';
  if (!h.toLowerCase().startsWith('digest')) return null;
  final p = <String, String>{};
  for (final m in RegExp(r'(\w+)=("([^"]*)"|[^,\s]+)').allMatches(h.substring(6))) {
    p[m[1]!.toLowerCase()] = m[3] ?? m[2]!;
  }
  String md5s(String s) => md5.convert(utf8.encode(s)).toString();
  final realm = p['realm'] ?? '', nonce = p['nonce'] ?? '';
  final ha1 = md5s('$user:$realm:$password');
  final ha2 = md5s('$method:$uri');
  final auth = (p['qop'] ?? '').split(',').map((s) => s.trim()).contains('auth');
  final ncs = nc.toRadixString(16).padLeft(8, '0');
  final cn = md5s('$nc${DateTime.now().microsecondsSinceEpoch}').substring(0, 16);
  final resp = auth ? md5s('$ha1:$nonce:$ncs:$cn:auth:$ha2') : md5s('$ha1:$nonce:$ha2');
  return 'Digest username="$user", realm="$realm", nonce="$nonce", uri="$uri", response="$resp"'
      '${auth ? ', qop=auth, nc=$ncs, cnonce="$cn"' : ''}'
      '${p['opaque'] != null ? ', opaque="${p['opaque']}"' : ''}';
}

/// Что ответила камера на прямой запрос RTSP с этого устройства.
enum RtspCheck { unreachable, needAuth, badAuth, ok, failed }

/// Проверка камеры перед показом: отвечает ли она отсюда и пускает ли
/// с логином и паролем этого устройства (DESCRIBE, как плеер).
/// Тесты подменяют.
Future<({RtspCheck result, String status})> Function(String url, String user, String password) rtspCheck =
    _rtspCheck;

Future<({RtspCheck result, String status})> _rtspCheck(String url, String user, String password) async {
  final u = Uri.tryParse(url);
  if (u == null || u.host.isEmpty) return (result: RtspCheck.failed, status: '');
  final port = u.hasPort ? u.port : 554;
  final bare = withoutUserInfo(url);
  Socket? s;
  try {
    // Камера на Wi-Fi 2,4 ГГц иногда отвечает не сразу — вторая попытка дольше.
    for (final ms in const [1500, 3500]) {
      try {
        s = await Socket.connect(u.host, port, timeout: Duration(milliseconds: ms));
        break;
      } catch (_) {}
    }
    if (s == null) return (result: RtspCheck.unreachable, status: '');
    final buf = BytesBuilder(copy: false);
    final lines = StreamController<String>();
    final sub = s.listen((d) {
      buf.add(d);
      final text = latin1.decode(buf.toBytes(), allowInvalid: true);
      final end = text.indexOf('\r\n\r\n');
      if (end >= 0) {
        lines.add(text.substring(0, end));
        buf.clear();
      }
    }, onError: (Object _) {}, onDone: () => lines.close(), cancelOnError: true);
    final it = StreamIterator(lines.stream);
    Future<String?> ask(int cseq, String auth) async {
      s!.add(latin1.encode('DESCRIBE $bare RTSP/1.0\r\nCSeq: $cseq\r\nAccept: application/sdp\r\n'
          'User-Agent: ZalPOS\r\n${auth.isEmpty ? '' : 'Authorization: $auth\r\n'}\r\n'));
      final ok = await it.moveNext().timeout(const Duration(seconds: 6), onTimeout: () => false);
      return ok ? it.current : null;
    }

    var head = await ask(1, '');
    if (head == null) {
      await sub.cancel();
      return (result: RtspCheck.failed, status: 'камера не ответила на запрос видео');
    }
    var status = head.split('\r\n').first.trim();
    if (status.contains(' 401')) {
      if (user.isEmpty) {
        await sub.cancel();
        return (result: RtspCheck.needAuth, status: status);
      }
      final challenge = RegExp(r'^WWW-Authenticate:\s*(.+)$', multiLine: true, caseSensitive: false)
          .allMatches(head)
          .map((m) => m[1]!.trim())
          .firstWhere((c) => c.toLowerCase().startsWith('digest'),
              orElse: () => RegExp(r'^WWW-Authenticate:\s*(.+)$', multiLine: true, caseSensitive: false)
                      .firstMatch(head!)?[1]
                      ?.trim() ??
                  '');
      final auth = rtspAuthorization(challenge, 'DESCRIBE', bare, user, password, 1) ?? '';
      head = auth.isEmpty ? null : await ask(2, auth);
      await sub.cancel();
      if (head == null) return (result: RtspCheck.badAuth, status: status);
      status = head.split('\r\n').first.trim();
      if (status.contains(' 401') || status.contains(' 403')) return (result: RtspCheck.badAuth, status: status);
    } else {
      await sub.cancel();
    }
    if (status.contains(' 200')) return (result: RtspCheck.ok, status: status);
    return (result: RtspCheck.failed, status: status);
  } catch (e) {
    return (result: RtspCheck.failed, status: '$e'.split('\n').first);
  } finally {
    s?.destroy();
  }
}
