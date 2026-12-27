import 'dart:async';

import 'package:flutter/foundation.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:url_launcher/url_launcher.dart';

import '../../build_info.dart';
import '../../models/employee.dart';
import '../../models/session_model.dart';
import '../../models/table_model.dart';
import '../../services/camera_app_launcher.dart';
import '../../services/camera_onvif.dart';
import '../../services/firestore_service.dart';
import '../../services/gateway_api.dart';
import '../../services/printers/lan_scan.dart';
import '../../services/router_upnp.dart';
import '../../theme/app_colors.dart';
import '../../utils/ask_date.dart';
import '../../utils/camera_links.dart';
import '../../utils/money.dart';
import '../../widgets/camera_float.dart';
import '../../widgets/camera_live_view.dart';

/// Камеры заведения (касса, только SaaS): Админ → «Настройки» → «Камеры».
///
/// Сверху — онлайн-просмотр: картинка идёт прямо с камеры, регистратора или
/// облака заведения (Ivideon, TRASSIR, своё), через серверы ZalPOS видео не
/// проходит и нигде не сохраняется (Zero-Video Footprint). Пилюли камер и
/// «Все 2×2», «LIVE», на весь экран, плашка открытого чека этой кассы или
/// стола, пауза, когда касса свёрнута.
///
/// Снизу — те же камеры, что в кабинете («Настройки» → «Видеоконтроль»): одна
/// база на сервере (vision.js). Добавить: найти в облаке по токену Ivideon или
/// логину TRASSIR, или вручную — регистратор по адресу и каналу / ссылки
/// облака. Первая камера сохраняется только с галочкой 152-ФЗ (сервер
/// записывает кто, когда и с какого адреса). Каждое изменение — в журнал.
class CamerasScreen extends StatefulWidget {
  final Employee employee;
  const CamerasScreen({super.key, required this.employee});

  /// Запрос к серверу (тесты подменяют).
  static Future<Map<String, dynamic>> Function(String path, Map<String, dynamic> body) gatewayPost =
      (path, body) => GatewayApi.post(path, body);

  /// «Найти в сети» — поиск камер в сети заведения (тесты подменяют).
  static Future<List<LanCamera>> Function() lanScan = () => scanLanCameras();

  /// Можно ли искать камеры в сети с этого устройства (тесты подменяют).
  static bool Function() scanSupported = () => !kIsWeb;

  /// Опрос камеры по ONVIF логином и паролем (тесты подменяют).
  static Future<OnvifInfo> Function(String host, String user, String password) onvif =
      (host, user, password) => onvifProbe(host, user: user, password: password);

  /// Открытые чеки для плашки под видео (тесты подменяют).
  static Stream<List<SessionModel>> Function() openChecks = () => FirestoreService().openChecksStream();

  /// Столы для привязки камеры (тесты подменяют).
  static Stream<List<TableModel>> Function() tables = () => FirestoreService().tablesStream();

  @override
  State<CamerasScreen> createState() => _CamerasScreenState();
}

class _Cam {
  String name, vendor, host, channel, template, provider, cameraId, liveUrl, remoteUrl, bindKind, bindId, bindName, status;
  _Cam({
    this.name = '',
    this.vendor = 'hikvision',
    this.host = '',
    this.channel = '1',
    this.template = '',
    this.provider = 'local',
    this.cameraId = '',
    this.liveUrl = '',
    this.remoteUrl = '',
    this.bindKind = '',
    this.bindId = '',
    this.bindName = '',
    this.status = '',
  });
  factory _Cam.from(Map m) {
    final b = m['bind'] is Map ? m['bind'] as Map : const {};
    return _Cam(
      name: (m['name'] ?? '').toString(),
      vendor: (m['vendor'] ?? 'hikvision').toString(),
      host: (m['host'] ?? '').toString(),
      channel: (m['channel'] ?? '1').toString(),
      template: (m['template'] ?? '').toString(),
      provider: (m['provider'] ?? 'local').toString(),
      cameraId: (m['cameraId'] ?? '').toString(),
      liveUrl: (m['liveUrl'] ?? '').toString(),
      remoteUrl: (m['remoteUrl'] ?? '').toString(),
      bindKind: (b['kind'] ?? '').toString(),
      bindId: (b['id'] ?? '').toString(),
      bindName: (b['name'] ?? '').toString(),
      status: (m['status'] ?? '').toString(),
    );
  }
  _Cam copy() => _Cam.from(toMap());
  bool get cloud => provider != 'local';
  Map<String, dynamic> toMap() => {
        'name': name.trim().isEmpty ? 'Камера' : name.trim(),
        'provider': provider,
        if (!cloud) 'vendor': vendor,
        if (!cloud && !cameraVendor(vendor).isTemplate && cleanCameraHost(host).isNotEmpty) 'host': cleanCameraHost(host),
        'channel': channel.trim().isEmpty ? '1' : channel.trim(),
        if (cameraVendor(vendor).isTemplate || cloud) 'template': template.trim(),
        if (cloud && cameraId.isNotEmpty) 'cameraId': cameraId,
        if (liveUrl.trim().isNotEmpty) 'liveUrl': withoutUserInfo(liveUrl.trim()),
        if (remoteUrl.trim().isNotEmpty) 'remoteUrl': withoutUserInfo(remoteUrl.trim()),
        if (bindKind.isNotEmpty) 'bind': {'kind': bindKind, 'id': bindId, 'name': bindName},
        if (status.isNotEmpty) 'status': status,
      };
  String get pattern => cloud ? template.trim().replaceAll('{camera}', Uri.encodeComponent(cameraId)) : cameraPattern(vendor: vendor, host: host, channel: channel, template: template);
  String? get problem {
    final l = liveUrl.trim();
    if (l.isNotEmpty) {
      final u = Uri.tryParse(l);
      final ok = u != null &&
          u.host.isNotEmpty &&
          u.userInfo.isEmpty &&
          (u.scheme == 'https' || u.scheme == 'rtsp' || u.scheme == 'rtsps' || (u.scheme == 'http' && isLanCameraHost(u.host)));
      if (!ok) return 'Ссылка просмотра: rtsp://…, https://… или http:// в сети заведения';
    }
    final r = remoteUrl.trim();
    if (r.isNotEmpty) {
      final u = Uri.tryParse(r);
      final ok = u != null && u.host.isNotEmpty && u.userInfo.isEmpty && (u.scheme == 'rtsp' || u.scheme == 'rtsps' || u.scheme == 'https');
      if (!ok) return 'Адрес снаружи: rtsp://адрес-роутера:порт/… (логин и пароль — в полях камеры)';
    }
    if (cloud) {
      final t = template.trim();
      if (t.isEmpty) return null;
      if (!RegExp(r'^(https|http|rtsp|rtsps)://[^\s@/]+', caseSensitive: false).hasMatch(t) || RegExp(r'''[\s@<>"']''').hasMatch(t)) {
        return 'Ссылка на архив начинается с https:// и без логина и пароля';
      }
      final bad = RegExp(r'\{[^}]*\}').allMatches(t).map((m) => m[0]!).where(
          (m) => !RegExp(r'^\{(camera|(start|end)(:(hik|dahua|compact|iso|unix|unixms|ru|date|time))?)\}$').hasMatch(m));
      return bad.isEmpty ? null : 'Непонятная метка ${bad.first}';
    }
    return cameraProblem(vendor: vendor, host: host, channel: channel, template: template);
  }

  VenueCamera get view => VenueCamera(name, pattern,
      provider: provider,
      liveUrl: withoutUserInfo(liveUrl.trim()),
      liveKind: liveKindOf(liveUrl.trim()),
      remoteUrl: withoutUserInfo(remoteUrl.trim()),
      vendor: cloud ? '' : vendor,
      bindKind: bindKind,
      bindId: bindId,
      bindName: bindName);

  /// Ссылку вставили с логином и паролем — пароль остаётся только на этом
  /// устройстве ([CameraSecrets]), в ссылке для сервера его нет. У адреса
  /// снаружи — тот же логин, что у камеры в сети.
  Future<void> keepSecretsOnDevice({String user = '', String password = ''}) async {
    var u = user, p = password;
    final pasted = splitCameraUrl(liveUrl).user.isNotEmpty || splitCameraUrl(remoteUrl).user.isNotEmpty;
    if (!pasted && u.isEmpty && remoteUrl.trim().isEmpty) return;
    for (final raw in [liveUrl, remoteUrl]) {
      final x = splitCameraUrl(raw);
      if (x.user.isNotEmpty) {
        u = x.user;
        p = x.password;
      }
    }
    liveUrl = splitCameraUrl(liveUrl).url;
    remoteUrl = splitCameraUrl(remoteUrl).url;
    if (u.isEmpty) {
      final known = await CameraSecrets.of(host.isNotEmpty ? host : liveUrl);
      if (known == null || (known['user'] ?? '').isEmpty) return;
      u = known['user']!;
      p = known['password'] ?? '';
    }
    for (final where in {cleanCameraHost(host), liveUrl, remoteUrl}) {
      if (where.trim().isEmpty) continue;
      final prev = await CameraSecrets.of(where);
      await CameraSecrets.save(where, user: u, password: p, rtsp: prev?['rtsp'] ?? '');
    }
  }

  String get subtitle {
    final parts = <String>[];
    if (cloud) {
      parts.add(const {'ivideon': 'Ivideon', 'trassir_cloud': 'TRASSIR', 'custom_cloud': 'Облако', 'webhook_only': 'Вебхук'}[provider] ?? provider);
    } else if (cameraVendor(vendor).timeOnly) {
      final v = cameraVendor(vendor);
      parts.add(v.id == 'timeonly' ? 'Только время события' : '${v.label.split(',').first} · только время');
      if (host.isNotEmpty) parts.add(host);
    } else if (cameraVendor(vendor).isTemplate) {
      parts.add('Свой шаблон ссылки');
    } else {
      parts.add('${cameraVendor(vendor).label.split(',').first} · $host · канал $channel');
    }
    if (bindKind == 'pos') parts.add('касса${bindName.isNotEmpty ? ' «$bindName»' : ''}');
    if (bindKind == 'table') parts.add('стол «$bindName»');
    if (liveUrl.isNotEmpty) parts.add('онлайн');
    if (remoteUrl.isNotEmpty) parts.add('снаружи');
    if (status == 'offline') parts.add('не в сети');
    return parts.join(' · ');
  }
}

const _providerLabels = {
  'local': 'Регистратор в заведении',
  'ivideon': 'Ivideon',
  'trassir_cloud': 'TRASSIR (сервер / Cloud)',
  'custom_cloud': 'Другое облако — ссылки',
  'webhook_only': 'Только события умных камер',
};

class _CamerasScreenState extends State<CamerasScreen> with WidgetsBindingObserver {
  List<_Cam>? _cams;
  String? _error;
  bool _saving = false;
  bool _legal = false; // галочка 152-ФЗ уже стоит у заведения
  bool _foreground = true;

  /// Открыта камера на весь экран: маленькие окна отключаются совсем
  /// (не пауза) — иначе к камере идут два подключения сразу, и через
  /// устройство заведения второе видео камера уже не отдаёт.
  bool _fullOpen = false;
  bool _legalOpen = false;
  int _tab = 0; // номер камеры с просмотром; -1 — «Все 2×2»
  bool _checkOpen = true;
  Map<String, dynamic> _cfg = const {};

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addObserver(this);
    _load();
  }

  @override
  void dispose() {
    WidgetsBinding.instance.removeObserver(this);
    super.dispose();
  }

  // Аналог Page Visibility API: касса свёрнута — поток с камеры не тянем.
  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    final fg = state == AppLifecycleState.resumed;
    if (fg != _foreground && mounted) setState(() => _foreground = fg);
  }

  void _apply(Map<String, dynamic> r) {
    _cfg = r;
    _cams = [for (final c in (r['cameras'] as List? ?? const [])) if (c is Map) _Cam.from(c)];
    _legal = r['legal'] is Map;
    final live = _liveCams;
    if (_tab >= live.length) _tab = live.isEmpty ? 0 : live.length - 1;
  }

  Future<void> _load() async {
    setState(() => _error = null);
    try {
      final r = await CamerasScreen.gatewayPost('vision', {'action': 'get'});
      if (mounted) setState(() => _apply(r));
      if (mounted && !_autoScanned) {
        _autoScanned = true;
        unawaited(_findAll(auto: true));
      }
    } on GatewayException catch (e) {
      if (mounted) setState(() => _error = e.message);
    } catch (e) {
      if (mounted) setState(() => _error = 'Не загрузилось: $e');
    }
  }

  bool _autoScanned = false;
  bool _scanning = false;
  String? _scanMsg;
  List<LanCamera> _pending = const []; // найдены, но пароль не подошёл

  /// Все камеры в сети заведения — сами: касса ищет камеры, пробует
  /// логин и пароль уже подключённых камер (ONVIF) и добавляет новые.
  /// Не подошёл пароль — плашка «Найдено ещё N камер» спросит его один раз.
  Future<void> _findAll({bool auto = false, String? user, String? pass}) async {
    final cams = _cams;
    if (cams == null || _scanning || !CamerasScreen.scanSupported()) return;
    setState(() {
      _scanning = true;
      _scanMsg = auto ? null : 'Ищем камеры в сети заведения…';
    });
    try {
      List<LanCamera> found;
      try {
        found = await CamerasScreen.lanScan();
      } catch (_) {
        found = const [];
      }
      if (!mounted) return;
      String hostOf(String s) => cleanCameraHost(Uri.tryParse(s)?.host.isNotEmpty == true ? Uri.parse(s).host : s).split(':').first;
      final known = <String>{
        for (final c in cams) ...[hostOf(c.host), hostOf(c.liveUrl), hostOf(c.remoteUrl)]
      }..remove('');
      final fresh = [for (final f in found) if (!known.contains(f.host.split(':').first)) f];
      if (fresh.isEmpty) {
        final hint = found.isEmpty && !auto ? cameraNotFoundHint(await localNetworkInfo()) : '';
        if (!mounted) return;
        setState(() {
          _pending = const [];
          _scanMsg = auto ? null : (found.isEmpty ? 'Камеры в сети не найдены. $hint' : 'Все камеры заведения уже подключены (${found.length}).');
        });
        return;
      }
      // Логины и пароли: введённый сейчас и уже подключённых камер.
      final creds = <(String, String)>[
        if (user != null && user.isNotEmpty) (user, pass ?? ''),
      ];
      for (final h in known) {
        final c = await CameraSecrets.of(h);
        final u = c?['user'] ?? '';
        if (u.isNotEmpty && !creds.any((x) => x.$1 == u && x.$2 == (c?['password'] ?? ''))) creds.add((u, c?['password'] ?? ''));
      }
      final added = <_Cam>[];
      final left = <LanCamera>[];
      var n = cams.length;
      for (final f in fresh) {
        OnvifInfo? info;
        (String, String)? ok;
        for (final cr in creds) {
          for (final h in onvifCandidates([f])) {
            try {
              info = await CamerasScreen.onvif(h, cr.$1, cr.$2);
              ok = cr;
              break;
            } catch (_) {}
          }
          if (info != null) break;
        }
        if (info == null || ok == null) {
          left.add(f);
          continue;
        }
        await CameraSecrets.save(info.host, user: ok.$1, password: ok.$2, rtsp: info.rtspUrl);
        n++;
        final v = info.vendorId;
        added.add(_Cam(
          name: info.title.isNotEmpty ? '${info.title} ($n)' : 'Камера $n',
          // Марка — по ответу самой камеры. Порт 2020 открыт не только у Tapo:
          // настоящая Tapo называет себя «TP-Link», остальное — просто ONVIF.
          vendor: v.isNotEmpty && kCameraVendors.any((x) => x.id == v)
              ? v
              : (f.vendor == null || f.vendor == 'tapo' ? 'onvif' : f.vendor!),
          host: f.host.split(':').first,
          liveUrl: info.rtspUrl,
        ));
      }
      if (!mounted) return;
      if (added.isNotEmpty) {
        if (!_legal) {
          // Первая камера — только с отметкой о законе: добавить через «＋ Камера».
          left.addAll(fresh.where((f) => !left.contains(f)));
        } else {
          await _save([...cams, ...added], 'Добавлено камер: ${added.length}');
        }
      }
      if (!mounted) return;
      setState(() {
        _pending = left;
        _scanMsg = left.isEmpty
            ? (added.isEmpty ? null : 'Подключены все камеры заведения: добавлено ${added.length}.')
            : null;
      });
    } finally {
      if (mounted) setState(() => _scanning = false);
    }
  }

  /// Пароль для найденных камер, к которым не подошёл известный.
  Future<void> _askPending() async {
    final u = TextEditingController(text: 'admin');
    final p = TextEditingController();
    final go = await showDialog<bool>(
      context: context,
      builder: (ctx) => AlertDialog(
        scrollable: true,
        title: Text('Найдено ещё камер: ${_pending.length}'),
        content: Column(mainAxisSize: MainAxisSize.min, children: [
          const Text('Логин и пароль камеры (у Tapo — «Учётная запись камеры» в приложении Tapo, не почта). '
              'Пароль останется только на этом устройстве.'),
          const SizedBox(height: 8),
          TextField(key: const ValueKey('cam-all-user'), controller: u, decoration: const InputDecoration(labelText: 'Логин камеры')),
          TextField(key: const ValueKey('cam-all-pass'), controller: p, obscureText: true, decoration: const InputDecoration(labelText: 'Пароль камеры')),
        ]),
        actions: [
          TextButton(onPressed: () => Navigator.pop(ctx, false), child: const Text('Отмена')),
          FilledButton(onPressed: () => Navigator.pop(ctx, true), child: const Text('Подключить')),
        ],
      ),
    );
    if (go == true && mounted) await _findAll(user: u.text.trim(), pass: p.text);
  }

  Widget _scanCard() {
    final muted = TextStyle(color: AppColors.textMuted, fontSize: 13);
    if (_pending.isEmpty && _scanMsg == null && !_scanning) {
      return Align(
        alignment: Alignment.centerLeft,
        child: TextButton.icon(
          key: const ValueKey('cam-find-all'),
          onPressed: _saving ? null : () => _findAll(),
          icon: const Icon(Icons.travel_explore, size: 18),
          label: const Text('Найти все камеры заведения'),
        ),
      );
    }
    return Card(
      margin: const EdgeInsets.only(bottom: 10),
      child: Padding(
        padding: const EdgeInsets.all(14),
        child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
          if (_scanning)
            Row(children: [
              const SizedBox(width: 16, height: 16, child: CircularProgressIndicator(strokeWidth: 2)),
              const SizedBox(width: 10),
              Expanded(child: Text(_scanMsg ?? 'Проверяем камеры в сети заведения…', style: muted)),
            ])
          else if (_pending.isNotEmpty) ...[
            Text('В сети заведения найдено ещё камер: ${_pending.length}',
                key: const ValueKey('cam-pending'), style: const TextStyle(fontWeight: FontWeight.w600)),
            const SizedBox(height: 4),
            Text(_pending.map((f) => '${f.host} · ${f.label}').join('\n'), style: muted),
            const SizedBox(height: 8),
            FilledButton.icon(
              key: const ValueKey('cam-pending-connect'),
              onPressed: _saving ? null : _askPending,
              icon: const Icon(Icons.link),
              label: const Text('Подключить их'),
            ),
          ] else if (_scanMsg != null)
            Text(_scanMsg!, key: const ValueKey('cam-scan-msg'), style: muted),
        ]),
      ),
    );
  }

  Future<bool> _save(List<_Cam> next, String done, {bool legalAccepted = false}) async {
    setState(() => _saving = true);
    try {
      final r = await CamerasScreen.gatewayPost('vision', {
        'action': 'saveCameras',
        'employeeName': widget.employee.name,
        if (legalAccepted) 'legalAccepted': true,
        'cameras': [for (final c in next) c.toMap()],
      });
      if (!mounted) return true;
      setState(() => _apply(r));
      ScaffoldMessenger.of(context).showSnackBar(SnackBar(content: Text(done)));
      return true;
    } on GatewayException catch (e) {
      if (mounted) ScaffoldMessenger.of(context).showSnackBar(SnackBar(content: Text(e.message)));
      return false;
    } finally {
      if (mounted) setState(() => _saving = false);
    }
  }

  List<_Cam> get _liveCams => [for (final c in _cams ?? const <_Cam>[]) if (c.liveUrl.isNotEmpty || c.remoteUrl.isNotEmpty) c];

  Future<void> _edit([int? index]) async {
    final cams = _cams ?? [];
    final cam = index == null ? _Cam(name: 'Камера ${cams.length + 1}') : cams[index].copy();
    final res = await showModalBottomSheet<_SheetResult>(
      context: context,
      isScrollControlled: true,
      useSafeArea: true,
      builder: (ctx) => _CameraSheet(cam: cam, isNew: index == null, needLegal: !_legal, cfg: _cfg),
    );
    if (res == null) return;
    final next = [...cams];
    if (res.found.isNotEmpty) {
      for (final f in res.found) {
        if (!next.any((c) => c.provider == f.provider && c.cameraId == f.cameraId)) next.add(f);
      }
    } else if (index == null) {
      next.add(cam);
    } else {
      next[index] = cam;
    }
    await _save(next, res.found.isNotEmpty ? 'Камер добавлено: ${res.found.length}' : index == null ? 'Камера добавлена' : 'Камера сохранена',
        legalAccepted: res.legal);
  }

  Future<void> _bind(int index) async {
    final cams = _cams ?? [];
    final pick = await showModalBottomSheet<(String, String, String)>(
      context: context,
      useSafeArea: true,
      isScrollControlled: true,
      builder: (ctx) => _BindSheet(current: cams[index]),
    );
    if (pick == null) return;
    final c = cams[index].copy()
      ..bindKind = pick.$1
      ..bindId = pick.$2
      ..bindName = pick.$3;
    await _save([...cams]..[index] = c, pick.$1.isEmpty ? 'Привязка снята' : 'Камера привязана');
  }

  Future<void> _remove(int index) async {
    final cams = _cams ?? [];
    final yes = await showDialog<bool>(
      context: context,
      builder: (ctx) => AlertDialog(
        title: Text('Убрать «${cams[index].name}»?'),
        content: const Text('Просмотр и кнопка записи с этой камеры пропадут. Изменение запишется в журнал действий.'),
        actions: [
          TextButton(onPressed: () => Navigator.pop(ctx, false), child: const Text('Отмена')),
          FilledButton(onPressed: () => Navigator.pop(ctx, true), child: const Text('Убрать')),
        ],
      ),
    );
    if (yes != true) return;
    await _save([...cams]..removeAt(index), 'Камера убрана');
  }

  Future<void> _test() async {
    try {
      final r = await CamerasScreen.gatewayPost('vision', {'action': 'test'});
      // Тестовое событие проходит весь путь: запись, ссылка −7 с, тревога.
      Map<String, dynamic>? ev;
      try {
        final t = await CamerasScreen.gatewayPost('vision', {'action': 'testEvent'});
        ev = t['event'] is Map ? Map<String, dynamic>.from(t['event'] as Map) : null;
      } catch (_) {}
      if (!mounted) return;
      final links = (ev?['video_deep_links'] as List? ?? const []).whereType<Map>().toList();
      final cloud = r['cloud'] is Map ? r['cloud'] as Map : null;
      final last = (r['lastInboundAt'] as num?)?.toInt() ?? 0;
      final lines = <String>[
        'Камер в списке: ${r['cameras'] ?? 0}',
        if (cloud != null)
          cloud['ok'] == true
              ? 'Облако отвечает: камер ${cloud['count']}, в сети ${cloud['online']}'
              : 'Облако не ответило: ${cloud['error']}',
        if (r['inbound'] == true)
          last > 0 ? 'Последнее событие камеры: ${_dt(DateTime.fromMillisecondsSinceEpoch(last))}' : 'События от камер ещё не приходили',
        if (ev != null)
          links.isNotEmpty
              ? 'Тестовое событие записано: «${links.first['camera']}», запись с ${links.first['local_time']} (за 7 с)'
              : 'Тестовое событие записано — оно в кабинете: «Команда» → «Антифрод и видеоконтроль»',
      ];
      await showDialog<void>(
        context: context,
        builder: (ctx) => AlertDialog(
          title: const Text('Проверка связи'),
          content: Text(lines.join('\n')),
          actions: [FilledButton(onPressed: () => Navigator.pop(ctx), child: const Text('Понятно'))],
        ),
      );
    } on GatewayException catch (e) {
      if (mounted) ScaffoldMessenger.of(context).showSnackBar(SnackBar(content: Text(e.message)));
    }
  }

  Future<void> _sign() async {
    final url = '$kSaasGatewayUrl/vision/sign';
    final ok = await launchUrl(Uri.parse(url), mode: LaunchMode.externalApplication).catchError((Object _) => false);
    if (!ok && mounted) {
      await Clipboard.setData(ClipboardData(text: url));
      if (mounted) ScaffoldMessenger.of(context).showSnackBar(const SnackBar(content: Text('Ссылка на табличку скопирована — откройте её в браузере')));
    }
  }

  Future<void> _fullscreen(_Cam c) async {
    setState(() => _fullOpen = true);
    await Navigator.of(context).push(MaterialPageRoute<void>(
      fullscreenDialog: true,
      builder: (ctx) => Scaffold(
        backgroundColor: Colors.black,
        appBar: AppBar(backgroundColor: Colors.black, foregroundColor: Colors.white, title: Text(c.name)),
        body: SafeArea(child: Padding(padding: const EdgeInsets.all(8), child: _AfterRelease(camera: c.view))),
      ),
    ));
    if (mounted) setState(() => _fullOpen = false);
  }

  /// Плашка открытого чека этой кассы или стола поверх видео.
  Widget _checkPlaque(_Cam c) {
    if (c.bindKind != 'pos' && c.bindKind != 'table') return const SizedBox.shrink();
    return StreamBuilder<List<SessionModel>>(
      stream: CamerasScreen.openChecks(),
      builder: (context, snap) {
        var list = snap.data ?? const <SessionModel>[];
        if (c.bindKind == 'table') list = [for (final s in list) if (s.tableId == c.bindId) s];
        if (list.isEmpty) return const SizedBox.shrink();
        final sum = list.fold<double>(0, (a, s) => a + s.totalWithDiscount);
        final items = list.fold<int>(0, (a, s) => a + s.orderItems.fold<int>(0, (b, i) => b + i.qty));
        return GestureDetector(
          onTap: () => setState(() => _checkOpen = !_checkOpen),
          child: Container(
            color: Colors.black.withValues(alpha: .62),
            padding: const EdgeInsets.fromLTRB(12, 8, 12, 8),
            child: Row(children: [
              Icon(Icons.receipt_long, color: AppColors.brass, size: 18),
              const SizedBox(width: 8),
              Expanded(
                child: Text(
                  _checkOpen
                      ? (c.bindKind == 'table'
                          ? 'Открытый чек · ${c.bindName} · $items поз. · ${rub(sum)}'
                          : 'Открытых чеков: ${list.length} · ${rub(sum)}')
                      : 'Чек',
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                  style: const TextStyle(color: Colors.white, fontSize: 13, fontWeight: FontWeight.w600),
                ),
              ),
              Icon(_checkOpen ? Icons.expand_more : Icons.expand_less, color: Colors.white70, size: 18),
            ]),
          ),
        );
      },
    );
  }

  Widget _player(BuildContext context) {
    final live = _liveCams;
    if (live.isEmpty) return const SizedBox.shrink();
    if (_fullOpen) {
      return const AspectRatio(aspectRatio: 16 / 9, child: ColoredBox(color: Colors.black));
    }
    final active = _foreground && (TickerMode.valuesOf(context).enabled);
    final pills = <Widget>[
      for (var i = 0; i < live.length; i++)
        _Pill(label: live[i].name, selected: _tab == i, onTap: () => setState(() => _tab = i)),
      if (live.length >= 2) _Pill(label: 'Все 2×2', selected: _tab == -1, onTap: () => setState(() => _tab = -1)),
    ];
    Widget view;
    if (_tab == -1) {
      final four = live.take(4).toList();
      view = GridView.count(
        crossAxisCount: 2,
        shrinkWrap: true,
        physics: const NeverScrollableScrollPhysics(),
        mainAxisSpacing: 6,
        crossAxisSpacing: 6,
        childAspectRatio: 16 / 9,
        children: [for (final c in four) CameraLiveView(camera: c.view, active: active, compact: true, onFullscreen: () => _fullscreen(c))],
      );
    } else {
      final c = live[_tab.clamp(0, live.length - 1)];
      view = AspectRatio(
        aspectRatio: 16 / 9,
        child: CameraLiveView(camera: c.view, active: active, onFullscreen: () => _fullscreen(c), overlay: _checkPlaque(c)),
      );
    }
    return Column(crossAxisAlignment: CrossAxisAlignment.stretch, children: [
      view,
      const SizedBox(height: 8),
      SizedBox(
        height: 40,
        child: ListView.separated(
          scrollDirection: Axis.horizontal,
          itemCount: pills.length,
          separatorBuilder: (_, __) => const SizedBox(width: 6),
          itemBuilder: (_, i) => pills[i],
        ),
      ),
      const SizedBox(height: 14),
    ]);
  }

  Widget _legalCard() {
    final muted = TextStyle(color: AppColors.textMuted, fontSize: 13, height: 1.4);
    return Card(
      margin: const EdgeInsets.only(bottom: 12),
      child: Padding(
        padding: const EdgeInsets.fromLTRB(14, 6, 6, 10),
        child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
          InkWell(
            onTap: () => setState(() => _legalOpen = !_legalOpen),
            child: ConstrainedBox(
              constraints: const BoxConstraints(minHeight: 48),
              child: Row(children: [
                Icon(Icons.gavel_outlined, color: AppColors.brass, size: 20),
                const SizedBox(width: 10),
                const Expanded(child: Text('152-ФЗ: кто отвечает за съёмку', style: TextStyle(fontWeight: FontWeight.w600))),
                Icon(_legalOpen ? Icons.expand_less : Icons.expand_more, color: AppColors.textMuted),
                const SizedBox(width: 6),
              ]),
            ),
          ),
          if (_legalOpen) ...[
            Padding(
              padding: const EdgeInsets.only(right: 8),
              child: Text(
                  'ZalPOS не записывает и не хранит видео — съёмку ведёт заведение. Если в кадр попадают лица гостей '
                  'или сотрудников, заведение — оператор персональных данных: табличка «Ведётся видеонаблюдение», '
                  'ознакомление сотрудников под подпись (ст. 74 ТК РФ) и видеонаблюдение в своём уведомлении в '
                  'Роскомнадзор. Камера строго сверху на руки и денежный ящик, без лиц — уведомление не нужно.\n\n'
                  'Отдельное заявление о трансграничной передаче не нужно, если облако российское (Ivideon, TRASSIR, '
                  'Ростелеком, Camdrive) или регистратор в заведении, распознавание лиц выключено, а тревоги со '
                  'ссылками на видео идут в ZalPOS, MAX или на российскую почту. В Telegram уходят только сводки без видео.',
                  style: muted),
            ),
            const SizedBox(height: 8),
            Text(_legal ? 'Галочка 152-ФЗ отмечена.' : 'При добавлении первой камеры нужно отметить галочку.',
                style: TextStyle(color: _legal ? AppColors.success : AppColors.warning, fontSize: 13)),
          ],
          const SizedBox(height: 6),
          Wrap(spacing: 8, runSpacing: 6, children: [
            OutlinedButton.icon(
              style: OutlinedButton.styleFrom(minimumSize: const Size(0, 44)),
              onPressed: _sign,
              icon: const Icon(Icons.download_outlined, size: 18),
              label: const Text('Табличка для кассы'),
            ),
            OutlinedButton.icon(
              style: OutlinedButton.styleFrom(minimumSize: const Size(0, 44)),
              onPressed: () => launchUrl(Uri.parse('https://zalpos.ru/guide/videokontrol-kassy-i-rkn/'), mode: LaunchMode.externalApplication)
                  .catchError((Object _) => false),
              icon: const Icon(Icons.menu_book_outlined, size: 18),
              label: const Text('Как подать уведомление в РКН'),
            ),
          ]),
        ]),
      ),
    );
  }

  /// Запись за выбранный день и время: из памяти устройства заведения, с
  /// карты камеры или с регистратора — откуда получится.
  Future<void> _past(VenueCamera cam) async {
    final now = DateTime.now();
    final day = await askDay(
        context: context, initialDate: now, firstDate: now.subtract(const Duration(days: 30)), lastDate: now, helpText: 'За какой день');
    if (day == null || !mounted) return;
    final t = await showTimePicker(context: context, initialTime: TimeOfDay.fromDateTime(now), helpText: 'Во сколько');
    if (t == null || !mounted) return;
    final at = DateTime(day.year, day.month, day.day, t.hour, t.minute);
    if (at.isAfter(now)) {
      ScaffoldMessenger.of(context).showSnackBar(const SnackBar(content: Text('Это время ещё не наступило')));
      return;
    }
    CameraFloat.show(context, cam, at: at);
  }

  @override
  Widget build(BuildContext context) {
    final muted = TextStyle(color: AppColors.textMuted, fontSize: 13.5, height: 1.4);
    final cams = _cams;
    return Scaffold(
      appBar: AppBar(title: const Text('Камеры'), actions: [
        if (cams != null && cams.isNotEmpty)
          IconButton(tooltip: 'Проверить связь', onPressed: _test, icon: const Icon(Icons.network_check)),
      ]),
      floatingActionButton: cams == null || cams.length >= 32
          ? null
          : FloatingActionButton.extended(
              onPressed: _saving ? null : () => _edit(),
              icon: const Icon(Icons.add),
              label: const Text('Камера'),
            ),
      body: SafeArea(
        top: false,
        child: Center(
          child: ConstrainedBox(
            constraints: const BoxConstraints(maxWidth: 820),
            child: cams == null
                ? Center(
                    child: _error == null
                        ? const CircularProgressIndicator()
                        : Padding(
                            padding: const EdgeInsets.all(24),
                            child: Column(mainAxisSize: MainAxisSize.min, children: [
                              Text(_error!, textAlign: TextAlign.center),
                              const SizedBox(height: 12),
                              OutlinedButton(onPressed: _load, child: const Text('Повторить')),
                            ]),
                          ),
                  )
                : ListView(
                    padding: const EdgeInsets.fromLTRB(16, 12, 16, 96),
                    children: [
                      _player(context),
                      _legalCard(),
                      _scanCard(),
                      if (cams.isEmpty)
                        Card(
                          child: Padding(
                            padding: const EdgeInsets.all(16),
                            child: Text(
                                'Камер пока нет. Нажмите «＋ Камера»: найдите камеры в Ivideon или TRASSIR по токену или '
                                'добавьте регистратор по адресу. Ссылка онлайн-просмотра покажет видео прямо здесь.',
                                style: muted),
                          ),
                        ),
                      for (var i = 0; i < cams.length; i++)
                        Card(
                          margin: const EdgeInsets.only(bottom: 10),
                          child: Padding(
                            padding: const EdgeInsets.fromLTRB(4, 6, 4, 6),
                            child: Row(children: [
                              Expanded(
                                child: InkWell(
                                  onTap: _saving ? null : () => _edit(i),
                                  child: Padding(
                                    padding: const EdgeInsets.fromLTRB(10, 6, 4, 6),
                                    child: Row(children: [
                                      CircleAvatar(
                                        backgroundColor: AppColors.brass.withValues(alpha: .16),
                                        child: Icon(cams[i].cloud ? Icons.cloud_outlined : Icons.videocam_outlined, color: AppColors.brass),
                                      ),
                                      const SizedBox(width: 12),
                                      Expanded(
                                        child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
                                          Text(cams[i].name, maxLines: 1, overflow: TextOverflow.ellipsis, style: const TextStyle(fontWeight: FontWeight.w600)),
                                          const SizedBox(height: 2),
                                          Text(cams[i].subtitle, maxLines: 2, overflow: TextOverflow.ellipsis, style: muted.copyWith(fontSize: 12.5)),
                                        ]),
                                      ),
                                    ]),
                                  ),
                                ),
                              ),
                              PopupMenuButton<String>(
                                tooltip: 'Действия',
                                enabled: !_saving,
                                onSelected: (v) {
                                  if (v == 'watch') CameraFloat.show(context, cams[i].view);
                                  if (v == 'past') _past(cams[i].view);
                                  if (v == 'edit') _edit(i);
                                  if (v == 'bind') _bind(i);
                                  if (v == 'test') _test();
                                  if (v == 'remove') _remove(i);
                                  if (v == 'app') {
                                    final a = cameraOfficialApp(cams[i].vendor);
                                    if (a != null) openCameraApp(a);
                                  }
                                },
                                itemBuilder: (_) => [
                                  if (cams[i].view.hasLive) const PopupMenuItem(value: 'watch', child: Text('Смотреть в окне')),
                                  if (cams[i].view.hasLive) const PopupMenuItem(value: 'past', child: Text('Посмотреть запись')),
                                  if (cameraOfficialApp(cams[i].vendor) != null)
                                    PopupMenuItem(value: 'app', child: Text('Открыть в приложении ${cameraOfficialApp(cams[i].vendor)!.name}')),
                                  const PopupMenuItem(value: 'edit', child: Text('Изменить')),
                                  const PopupMenuItem(value: 'bind', child: Text('Привязать к кассе или столу')),
                                  const PopupMenuItem(value: 'test', child: Text('Проверить связь')),
                                  const PopupMenuItem(value: 'remove', child: Text('Убрать')),
                                ],
                              ),
                            ]),
                          ),
                        ),
                      if (_saving) const Padding(padding: EdgeInsets.only(top: 8), child: LinearProgressIndicator()),
                    ],
                  ),
          ),
        ),
      ),
    );
  }
}

String _dt(DateTime t) {
  String two(int v) => v.toString().padLeft(2, '0');
  return '${two(t.day)}.${two(t.month)} ${two(t.hour)}:${two(t.minute)}';
}

class _Pill extends StatelessWidget {
  final String label;
  final bool selected;
  final VoidCallback onTap;
  const _Pill({required this.label, required this.selected, required this.onTap});

  @override
  Widget build(BuildContext context) => Material(
        color: selected ? AppColors.brass : AppColors.surface,
        shape: StadiumBorder(side: BorderSide(color: selected ? AppColors.brass : AppColors.border)),
        child: InkWell(
          customBorder: const StadiumBorder(),
          onTap: onTap,
          child: ConstrainedBox(
            constraints: const BoxConstraints(minHeight: 40, maxWidth: 180),
            child: Padding(
              padding: const EdgeInsets.symmetric(horizontal: 14),
              child: Center(
                widthFactor: 1,
                child: Text(label,
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                    style: TextStyle(
                        fontSize: 13, fontWeight: FontWeight.w600, color: selected ? const Color(0xFF1A1A1A) : AppColors.textPrimary)),
              ),
            ),
          ),
        ),
      );
}

/// Привязка камеры: касса (кассовая зона), стол или без привязки.
class _BindSheet extends StatelessWidget {
  final _Cam current;
  const _BindSheet({required this.current});

  @override
  Widget build(BuildContext context) => StreamBuilder<List<TableModel>>(
        stream: CamerasScreen.tables(),
        builder: (context, snap) {
          final tables = snap.data ?? const <TableModel>[];
          return ListView(shrinkWrap: true, padding: const EdgeInsets.fromLTRB(8, 12, 8, 16), children: [
            Padding(
              padding: const EdgeInsets.fromLTRB(12, 0, 12, 8),
              child: Text('Привязка «${current.name}»', style: Theme.of(context).textTheme.titleMedium),
            ),
            ListTile(
              leading: const Icon(Icons.point_of_sale),
              title: const Text('Касса (денежный ящик)'),
              subtitle: const Text('События ящика и чеки кассы'),
              selected: current.bindKind == 'pos',
              onTap: () => Navigator.pop(context, ('pos', 'kassa', 'Касса')),
            ),
            ListTile(
              leading: const Icon(Icons.link_off),
              title: const Text('Без привязки'),
              selected: current.bindKind.isEmpty,
              onTap: () => Navigator.pop(context, ('', '', '')),
            ),
            if (tables.isNotEmpty) const Divider(),
            for (final t in tables)
              ListTile(
                leading: const Icon(Icons.table_bar_outlined),
                title: Text(t.name, maxLines: 1, overflow: TextOverflow.ellipsis),
                selected: current.bindKind == 'table' && current.bindId == t.id,
                onTap: () => Navigator.pop(context, ('table', t.id, t.name)),
              ),
          ]);
        },
      );
}

class _SheetResult {
  final bool legal;
  final List<_Cam> found;
  const _SheetResult({this.legal = false, this.found = const []});
}

/// Окно камеры: найти в облаке (Ivideon / TRASSIR) или вручную; галочка
/// 152-ФЗ для первой камеры — без неё «Сохранить» не нажимается.
class _CameraSheet extends StatefulWidget {
  final _Cam cam;
  final bool isNew;
  final bool needLegal;
  final Map<String, dynamic> cfg;
  const _CameraSheet({required this.cam, required this.isNew, required this.needLegal, required this.cfg});

  @override
  State<_CameraSheet> createState() => _CameraSheetState();
}

class _CameraSheetState extends State<_CameraSheet> {
  String? _problem;
  bool _legal = false;
  bool _auto = false;
  String _cloud = 'ivideon';
  final _token = TextEditingController();
  final _address = TextEditingController();
  final _login = TextEditingController();
  final _hostCtrl = TextEditingController();
  // Логин и пароль камеры (ONVIF): только в памяти этого устройства.
  final _camUser = TextEditingController();
  final _camPass = TextEditingController();
  bool _showPass = false;
  bool _onvifOpen = false; // блок «логин и пароль» раскрыт
  bool _remoteOpen = false; // поле «Адрес снаружи» раскрыто
  bool _upnpBusy = false;
  String? _upnpMsg;

  /// «Адрес снаружи» сам: роутер открывает порт камеры (UPnP), внешний
  /// адрес — у нашего STUN. Видео пойдёт от роутера прямо на кассу.
  Future<void> _autoRemote() async {
    final c = widget.cam;
    final lan = c.liveUrl.trim().isNotEmpty
        ? c.liveUrl.trim()
        : (cleanCameraHost(c.host).isEmpty ? '' : 'rtsp://${cleanCameraHost(c.host)}:554/stream1');
    setState(() {
      _remoteOpen = true;
      _upnpBusy = true;
      _upnpMsg = 'Просим роутер заведения открыть камеру наружу…';
    });
    try {
      final url = await RouterUpnp.exposeCamera(splitCameraUrl(lan).url);
      c.remoteUrl = url;
      _rev++;
      _upnpMsg = 'Готово: $url. Нажмите «Сохранить». У камеры должен быть надёжный пароль.';
    } catch (e) {
      _upnpMsg = e is String ? e : 'Не получилось: $e';
    }
    if (mounted) setState(() => _upnpBusy = false);
  }
  bool _probing = false;
  OnvifInfo? _onvif;
  String? _onvifMsg;
  bool _onvifBad = false;
  int _rev = 0; // поля с initialValue перерисовываются после «Подключить»
  bool _busy = false;
  bool _scanning = false;
  List<_Cam> _found = const [];
  final Set<int> _picked = {};

  _Cam get c => widget.cam;
  bool get _canSave => !widget.needLegal || _legal;

  @override
  void initState() {
    super.initState();
    _auto = widget.isNew;
    _address.text = (widget.cfg['trassirAddress'] ?? '').toString();
    _login.text = (widget.cfg['trassirLogin'] ?? '').toString();
    _hostCtrl.text = c.host;
    if (c.host.trim().isNotEmpty) {
      CameraSecrets.of(c.host).then((v) {
        if (!mounted || v == null) return;
        setState(() {
          _camUser.text = v['user'] ?? '';
          _camPass.text = v['password'] ?? '';
          _onvifOpen = true;
        });
      });
    }
  }

  /// «Подключить камеру»: касса спрашивает камеру по ONVIF логином и
  /// паролем — марка, модель, видео и снимок подставляются сами. Логин и
  /// пароль остаются на этом устройстве, на сервер уходит только адрес и
  /// ссылка на снимок без пароля.
  Future<void> _connect() async {
    final host = _hostCtrl.text.trim();
    final user = _camUser.text.trim();
    final pass = _camPass.text;
    // Почта вместо логина — это аккаунт приложения (Tapo, Ezviz…), а камера
    // по сети пускает только по своей «учётной записи камеры».
    final mailHint = user.contains('@')
        ? 'Похоже, это почта от аккаунта приложения. Камера по сети пускает по своей '
            'учётной записи: в приложении Tapo — камера → «Расширенные настройки» → '
            '«Учётная запись камеры» (свой логин и пароль, не почта).'
        : null;
    if (user.isEmpty) {
      setState(() => _say('Впишите логин камеры (у многих камер — admin)', bad: true));
      return;
    }
    setState(() {
      _probing = true;
      _problem = null;
      _onvif = null;
      _say(host.isEmpty ? 'Адрес не указан — ищем камеру в сети заведения, до 15 секунд…' : 'Спрашиваем камеру…');
    });
    try {
      var hosts = [host];
      if (host.isEmpty) {
        List<LanCamera> found;
        try {
          found = await CamerasScreen.lanScan();
        } catch (_) {
          found = const [];
        }
        if (!mounted) return;
        if (found.isEmpty) {
          final hint = cameraNotFoundHint(await localNetworkInfo());
          if (mounted) setState(() => _say('Камера в сети не найдена. $hint', bad: true));
          return;
        }
        hosts = onvifCandidates(found);
        setState(() => _say('Нашли в сети: ${found.length}. Пробуем логин и пароль…'));
      }
      OnvifInfo? info;
      OnvifException? last;
      for (final h in hosts) {
        try {
          info = await CamerasScreen.onvif(h, user, pass);
          break;
        } on OnvifException catch (e) {
          last = e;
          // Неверный пароль у найденной камеры — дальше не перебираем.
          if (e.message.startsWith('Неверный')) break;
        } catch (e) {
          last = OnvifException('Камера не ответила: $e');
        }
      }
      if (info == null) {
        final why = last?.message ??
            'Камера не ответила по ONVIF. Включите ONVIF в приложении камеры или укажите адрес вручную.';
        if (mounted) setState(() => _say([why, if (mailHint != null) mailHint].join('\n\n'), bad: true));
        return;
      }
      final got = info;
      await CameraSecrets.save(got.host, user: user, password: pass, rtsp: got.rtspUrl);
      if (!mounted) return;
      setState(() {
        _onvif = got;
        _onvifMsg = null;
        _rev++;
        final v = got.vendorId;
        if (v.isNotEmpty && kCameraVendors.any((x) => x.id == v)) c.vendor = v;
        // Адрес — без порта ONVIF: ссылки на архив строятся по своим портам.
        if (!host.contains(':')) c.host = got.host.split(':').first;
        _hostCtrl.text = c.host;
        if (got.title.isNotEmpty && (c.name.trim().isEmpty || RegExp(r'^Камера \d+$').hasMatch(c.name.trim()))) c.name = got.title;
        // Видео (RTSP) касса теперь играет сама — оно лучше снимков.
        if (c.liveUrl.trim().isEmpty || liveKindOf(c.liveUrl.trim()) == 'jpeg') {
          c.liveUrl = got.rtspUrl.isNotEmpty ? got.rtspUrl : got.snapshotUrl;
        }
        if (c.channel.trim().isEmpty) c.channel = '1';
      });
    } finally {
      if (mounted) setState(() => _probing = false);
    }
  }

  /// Сообщение подключения — прямо под кнопкой «Подключить камеру».
  void _say(String text, {bool bad = false}) {
    _onvifMsg = text;
    _onvifBad = bad;
  }

  Future<void> _openRtsp(String rtsp) async {
    final url = withUserInfo(rtsp, _camUser.text.trim(), _camPass.text);
    final ok = await launchUrl(Uri.parse(url), mode: LaunchMode.externalApplication).catchError((Object _) => false);
    if (!ok && mounted) {
      ScaffoldMessenger.of(context).showSnackBar(
          const SnackBar(content: Text('Нет программы для видео — поставьте VLC из магазина приложений')));
    }
  }

  Widget _onvifBox() {
    final i = _onvif;
    if (!_onvifOpen) {
      return Padding(
        padding: const EdgeInsets.only(top: 10),
        child: OutlinedButton.icon(
          key: const ValueKey('cam-onvif-open'),
          style: OutlinedButton.styleFrom(minimumSize: const Size.fromHeight(48), alignment: Alignment.centerLeft),
          onPressed: () => setState(() => _onvifOpen = true),
          icon: Icon(Icons.key_outlined, color: AppColors.brass),
          label: const Text('Подключить по логину и паролю — всё подставится само',
              maxLines: 2, overflow: TextOverflow.ellipsis),
        ),
      );
    }
    return Container(
      margin: const EdgeInsets.only(top: 12),
      padding: const EdgeInsets.fromLTRB(14, 12, 14, 12),
      decoration: BoxDecoration(
        color: AppColors.surface,
        borderRadius: BorderRadius.circular(14),
        border: Border.all(color: AppColors.border),
      ),
      child: Column(crossAxisAlignment: CrossAxisAlignment.stretch, children: [
        Row(children: [
          Icon(Icons.key_outlined, size: 18, color: AppColors.brass),
          const SizedBox(width: 8),
          const Expanded(child: Text('Подключить по логину и паролю', style: TextStyle(fontWeight: FontWeight.w700))),
        ]),
        const SizedBox(height: 4),
        Text('Касса сама узнает марку, модель, видео и снимок камеры (ONVIF). '
            'Логин и пароль хранятся только на этом устройстве и на сервер ZalPOS не уходят.',
            style: TextStyle(fontSize: 12.5, color: AppColors.textMuted, height: 1.35)),
        const SizedBox(height: 8),
        TextField(
          key: const ValueKey('cam-user'),
          controller: _camUser,
          autocorrect: false,
          enableSuggestions: false,
          decoration: const InputDecoration(
            labelText: 'Логин камеры',
            hintText: 'admin',
            helperText: 'Не почта от приложения, а логин самой камеры',
          ),
        ),
        const SizedBox(height: 8),
        TextField(
          key: const ValueKey('cam-pass'),
          controller: _camPass,
          obscureText: !_showPass,
          autocorrect: false,
          enableSuggestions: false,
          decoration: InputDecoration(
            labelText: 'Пароль камеры',
            helperText: 'Tapo: приложение Tapo → камера → «Расширенные настройки» → «Учётная запись камеры»',
            helperMaxLines: 3,
            suffixIcon: IconButton(
              tooltip: _showPass ? 'Скрыть' : 'Показать',
              onPressed: () => setState(() => _showPass = !_showPass),
              icon: Icon(_showPass ? Icons.visibility_off_outlined : Icons.visibility_outlined),
            ),
          ),
        ),
        const SizedBox(height: 10),
        FilledButton.tonalIcon(
          key: const ValueKey('cam-connect'),
          style: FilledButton.styleFrom(minimumSize: const Size.fromHeight(48)),
          onPressed: _probing ? null : _connect,
          icon: _probing
              ? const SizedBox(width: 18, height: 18, child: CircularProgressIndicator(strokeWidth: 2))
              : const Icon(Icons.link),
          label: Text(_probing ? 'Подключаем…' : 'Подключить камеру'),
        ),
        if (_onvifMsg != null) ...[
          const SizedBox(height: 10),
          Row(crossAxisAlignment: CrossAxisAlignment.start, children: [
            Icon(_onvifBad ? Icons.error_outline : Icons.hourglass_top,
                size: 18, color: _onvifBad ? AppColors.danger : AppColors.brass),
            const SizedBox(width: 8),
            Expanded(
              child: Text(_onvifMsg!,
                  key: const ValueKey('cam-onvif-msg'),
                  style: TextStyle(fontSize: 13, height: 1.35, color: _onvifBad ? AppColors.danger : null)),
            ),
          ]),
        ],
        if (i != null) ...[
          const SizedBox(height: 10),
          Row(crossAxisAlignment: CrossAxisAlignment.start, children: [
            Icon(Icons.check_circle, size: 18, color: AppColors.success),
            const SizedBox(width: 8),
            Expanded(
              child: Text(
                [
                  'Подключено: ${i.title.isEmpty ? 'камера' : i.title}',
                  if (i.firmware.isNotEmpty) 'прошивка ${i.firmware}',
                  i.rtspUrl.isNotEmpty ? 'видео найдено' : 'видео не найдено — посмотрите в приложении камеры',
                  i.snapshotUrl.isNotEmpty ? 'снимок для просмотра в кассе подставлен' : 'снимков камера не отдаёт — смотрите видео в VLC',
                ].join(' · '),
                key: const ValueKey('cam-onvif-result'),
                style: const TextStyle(fontSize: 13, height: 1.35),
              ),
            ),
          ]),
          if (i.rtspUrl.isNotEmpty) ...[
            const SizedBox(height: 8),
            OutlinedButton.icon(
              style: OutlinedButton.styleFrom(minimumSize: const Size.fromHeight(44)),
              onPressed: () => _openRtsp(i.rtspUrl),
              icon: const Icon(Icons.play_circle_outline),
              label: const Text('Открыть видео в VLC'),
            ),
            const SizedBox(height: 8),
            FilledButton.icon(
              key: const ValueKey('cam-watch-here'),
              style: FilledButton.styleFrom(minimumSize: const Size.fromHeight(44)),
              onPressed: () => CameraFloat.show(context,
                  VenueCamera(c.name.trim().isEmpty ? 'Камера' : c.name.trim(), '', liveUrl: i.rtspUrl, liveKind: 'rtsp', remoteUrl: withoutUserInfo(c.remoteUrl.trim()), vendor: c.vendor)),
              icon: const Icon(Icons.picture_in_picture_alt_outlined),
              label: const Text('Смотреть в окне кассы'),
            ),
          ],
        ],
      ]),
    );
  }

  @override
  void dispose() {
    _token.dispose();
    _address.dispose();
    _login.dispose();
    _hostCtrl.dispose();
    _camUser.dispose();
    _camPass.dispose();
    super.dispose();
  }

  /// «Найти в сети»: камеры и регистраторы в Wi-Fi/LAN кассы — как у
  /// чекового принтера. Выбор подставляет адрес и марку (по портам).
  Future<void> _findLan() async {
    setState(() {
      _scanning = true;
      _problem = 'Ищем камеры и регистраторы в сети заведения — до 15 секунд…';
    });
    List<LanCamera> found;
    try {
      found = await CamerasScreen.lanScan();
    } catch (_) {
      found = const [];
    }
    if (!mounted) return;
    setState(() {
      _scanning = false;
      _problem = null;
    });
    if (found.isEmpty) {
      final hint = cameraNotFoundHint(await localNetworkInfo());
      if (!mounted) return;
      await showDialog<void>(
        context: context,
        builder: (ctx) => AlertDialog(
          title: const Text('Камеры не найдены'),
          content: Text(hint),
          actions: [FilledButton(onPressed: () => Navigator.pop(ctx), child: const Text('Понятно'))],
        ),
      );
      return;
    }
    final chosen = await showModalBottomSheet<LanCamera>(
      context: context,
      useSafeArea: true, isScrollControlled: true,
      builder: (ctx) => SafeArea(
        child: ListView(
          shrinkWrap: true,
          children: [
            ListTile(title: Text('Найдено в сети: ${found.length}'), subtitle: const Text('Выберите камеру или регистратор')),
            for (final f in found)
              ListTile(
                leading: const Icon(Icons.videocam_outlined),
                title: Text(f.host),
                subtitle: Text(f.label),
                onTap: () => Navigator.of(ctx).pop(f),
              ),
          ],
        ),
      ),
    );
    if (chosen == null || !mounted) return;
    setState(() {
      c.host = chosen.host;
      _hostCtrl.text = chosen.host;
      final g = chosen.vendor;
      // Марку меняем, только если найденное другого семейства (LTV и
      // Hikvision — одно), иначе выбор человека остаётся.
      if (g != null && (cameraVendor(c.vendor).family != cameraVendor(g).family || cameraVendor(g).timeOnly)) c.vendor = g;
      if (c.channel.trim().isEmpty) c.channel = '1';
      _problem = null;
    });
  }

  Future<void> _discover() async {
    setState(() {
      _busy = true;
      _problem = null;
      _found = const [];
      _picked.clear();
    });
    try {
      final r = await CamerasScreen.gatewayPost('vision', {
        'action': 'discover',
        'provider': _cloud,
        if (_token.text.trim().isNotEmpty) 'apiKey': _token.text.trim(),
        if (_cloud == 'trassir_cloud') 'trassirAddress': _address.text.trim(),
        if (_cloud == 'trassir_cloud') 'trassirLogin': _login.text.trim(),
      });
      final list = [
        for (final f in (r['cameras'] as List? ?? const []))
          if (f is Map)
            _Cam(
              name: (f['name'] ?? 'Камера').toString(),
              provider: _cloud,
              cameraId: (f['cameraId'] ?? '').toString(),
              status: (f['status'] ?? '').toString(),
              vendor: 'template',
            ),
      ];
      if (!mounted) return;
      setState(() {
        _found = list;
        _picked.addAll(List.generate(list.length, (i) => i));
        if (list.isEmpty) _problem = 'Камер не нашлось — проверьте токен или добавьте вручную';
      });
    } on GatewayException catch (e) {
      if (mounted) setState(() => _problem = e.message);
    } finally {
      if (mounted) setState(() => _busy = false);
    }
  }

  Future<void> _saveSheet() async {
    await c.keepSecretsOnDevice(user: _camUser.text.trim(), password: _camPass.text);
    if (!mounted) return;
    setState(() => _rev++);
    final p = c.problem;
    if (p != null) {
      setState(() => _problem = p);
      return;
    }
    Navigator.pop(context, _SheetResult(legal: _legal));
  }

  Future<void> _check() async {
    await c.keepSecretsOnDevice(user: _camUser.text.trim(), password: _camPass.text);
    if (!mounted) return;
    final p = c.problem;
    setState(() => _problem = p);
    if (p != null) return;
    final url = cameraRecordUrl(c.pattern, DateTime.now().subtract(const Duration(minutes: 5)));
    if (url.isEmpty) {
      ScaffoldMessenger.of(context).showSnackBar(const SnackBar(content: Text('У этой камеры только время — запись ищут в программе регистратора или облака')));
      return;
    }
    await showDialog<void>(
      context: context,
      builder: (ctx) => AlertDialog(
        title: Text('Запись 5 минут назад (−${CameraPreroll.current.inSeconds} с)'),
        content: SelectableText(url, style: const TextStyle(fontSize: 13)),
        actions: [
          TextButton(
            onPressed: () {
              Clipboard.setData(ClipboardData(text: url));
              Navigator.pop(ctx);
            },
            child: const Text('Скопировать'),
          ),
          FilledButton(
            onPressed: () async {
              Navigator.pop(ctx);
              final ok = await launchUrl(Uri.parse(url), mode: LaunchMode.externalApplication).catchError((Object _) => false);
              if (!ok && mounted) {
                ScaffoldMessenger.of(context).showSnackBar(
                    const SnackBar(content: Text('Нет программы для такой ссылки — поставьте VLC или приложение регистратора')));
              }
            },
            child: const Text('Открыть'),
          ),
        ],
      ),
    );
  }

  Widget _legalBox() => Padding(
        padding: const EdgeInsets.only(top: 14),
        child: Material(
          color: AppColors.warning.withValues(alpha: .10),
          shape: RoundedRectangleBorder(
            borderRadius: BorderRadius.circular(12),
            side: BorderSide(color: AppColors.warning.withValues(alpha: .45)),
          ),
          clipBehavior: Clip.antiAlias,
          child: Padding(
            padding: const EdgeInsets.fromLTRB(4, 4, 10, 8),
            child: CheckboxListTile(
          value: _legal,
          contentPadding: EdgeInsets.zero,
          controlAffinity: ListTileControlAffinity.leading,
          onChanged: (v) => setState(() => _legal = v ?? false),
          title: const Text(
              'Съёмку ведёт наше заведение. Если в кадр попадают лица, мы размещаем табличку, знакомим сотрудников '
              'под подпись и указываем видеонаблюдение в уведомлении в Роскомнадзор (152-ФЗ). ZalPOS видео не хранит.',
              style: TextStyle(fontSize: 13, height: 1.35)),
            ),
          ),
        ),
      );

  @override
  Widget build(BuildContext context) {
    final cloudManual = c.provider != 'local';
    final vend = cameraVendor(c.vendor);
    final needsHost = !cloudManual && vend.needsHost;
    // Адрес в сети: обязателен, если из него собирается ссылка; у марок
    // «только время» — по желанию (найти камеру, подсказка), у шаблона — нет.
    final showHost = !cloudManual && !vend.isTemplate;
    return Padding(
      padding: EdgeInsets.only(bottom: MediaQuery.viewInsetsOf(context).bottom),
      child: ListView(
        shrinkWrap: true,
        padding: const EdgeInsets.fromLTRB(20, 16, 20, 20),
        children: [
          Text(widget.isNew ? 'Новая камера' : 'Камера', style: Theme.of(context).textTheme.titleLarge),
          if (widget.isNew) ...[
            const SizedBox(height: 10),
            SegmentedButton<bool>(
              segments: const [
                ButtonSegment(value: true, label: Text('Найти в облаке')),
                ButtonSegment(value: false, label: Text('Вручную')),
              ],
              selected: {_auto},
              onSelectionChanged: (s) => setState(() {
                _auto = s.first;
                _problem = null;
              }),
            ),
          ],
          const SizedBox(height: 12),
          if (widget.isNew && _auto) ...[
            DropdownButtonFormField<String>(
              initialValue: _cloud,
              isExpanded: true,
              decoration: const InputDecoration(labelText: 'Облако'),
              items: const [
                DropdownMenuItem(value: 'ivideon', child: Text('Ivideon — по токену')),
                DropdownMenuItem(value: 'trassir_cloud', child: Text('TRASSIR — адрес сервера и логин')),
              ],
              onChanged: (v) => setState(() => _cloud = v ?? 'ivideon'),
            ),
            if (_cloud == 'trassir_cloud') ...[
              const SizedBox(height: 8),
              TextField(
                controller: _address,
                keyboardType: TextInputType.url,
                decoration: const InputDecoration(labelText: 'Адрес сервера TRASSIR', hintText: 'https://trassir.example.ru:8080'),
              ),
              const SizedBox(height: 8),
              TextField(controller: _login, decoration: const InputDecoration(labelText: 'Логин пользователя TRASSIR')),
            ],
            const SizedBox(height: 8),
            TextField(
              controller: _token,
              obscureText: true,
              decoration: InputDecoration(
                labelText: _cloud == 'ivideon' ? 'Токен Ivideon' : 'Пароль пользователя TRASSIR',
                helperText: 'Хранится на сервере зашифрованным, на экран — только ****',
                helperMaxLines: 2,
              ),
            ),
            const SizedBox(height: 10),
            FilledButton.tonalIcon(
              style: FilledButton.styleFrom(minimumSize: const Size.fromHeight(48)),
              onPressed: _busy ? null : _discover,
              icon: _busy ? const SizedBox(width: 18, height: 18, child: CircularProgressIndicator(strokeWidth: 2)) : const Icon(Icons.search),
              label: const Text('Найти камеры автоматически'),
            ),
            for (var i = 0; i < _found.length; i++)
              CheckboxListTile(
                value: _picked.contains(i),
                contentPadding: EdgeInsets.zero,
                onChanged: (v) => setState(() => v == true ? _picked.add(i) : _picked.remove(i)),
                title: Text(_found[i].name, maxLines: 1, overflow: TextOverflow.ellipsis),
                subtitle: Text(_found[i].status == 'online' ? 'в сети' : _found[i].status == 'offline' ? 'не в сети' : 'состояние неизвестно'),
              ),
          ] else ...[
            TextFormField(
              key: ValueKey('name-$_rev'),
              initialValue: c.name,
              maxLength: 40,
              textCapitalization: TextCapitalization.sentences,
              decoration: const InputDecoration(labelText: 'Название', hintText: 'Касса 1, Бар, Зал'),
              onChanged: (v) => c.name = v,
            ),
            DropdownButtonFormField<String>(
              initialValue: _providerLabels.containsKey(c.provider) ? c.provider : 'local',
              isExpanded: true,
              decoration: const InputDecoration(labelText: 'Где запись'),
              items: [for (final e in _providerLabels.entries) DropdownMenuItem(value: e.key, child: Text(e.value, overflow: TextOverflow.ellipsis))],
              onChanged: (v) => setState(() {
                c.provider = v ?? 'local';
                _problem = null;
              }),
            ),
            if (!cloudManual) ...[
              const SizedBox(height: 8),
              DropdownButtonFormField<String>(
                key: ValueKey('vendor-${c.vendor}'),
                initialValue: cameraVendor(c.vendor).id,
                isExpanded: true,
                decoration: const InputDecoration(labelText: 'Марка регистратора'),
                items: [for (final v in kCameraVendors) DropdownMenuItem(value: v.id, child: Text(v.label, overflow: TextOverflow.ellipsis))],
                onChanged: (v) => setState(() {
                  c.vendor = v ?? 'hikvision';
                  _problem = null;
                }),
              ),
            ],
            if (!cloudManual && vend.timeOnly) ...[
              const SizedBox(height: 6),
              Text(
                'Ссылки на архив у этой марки нет: касса покажет точное время события, '
                'запись смотрят в: ${vend.app.isEmpty ? 'программе камеры' : vend.app}.',
                style: Theme.of(context).textTheme.bodySmall,
              ),
            ],
            if (showHost) ...[
              const SizedBox(height: 8),
              TextFormField(
                controller: _hostCtrl,
                keyboardType: TextInputType.url,
                decoration: InputDecoration(
                  labelText: needsHost ? 'Адрес регистратора в сети заведения' : 'Адрес камеры в сети (необязательно)',
                  hintText: '192.168.1.64',
                  helperText: 'Только адрес, порт можно через двоеточие. Значок справа — найти в сети',
                  helperMaxLines: 2,
                  suffixIcon: IconButton(
                    key: const ValueKey('cam-find-lan'),
                    tooltip: 'Найти в сети',
                    onPressed: _scanning ? null : _findLan,
                    icon: _scanning
                        ? const SizedBox(width: 18, height: 18, child: CircularProgressIndicator(strokeWidth: 2))
                        : const Icon(Icons.wifi_find),
                  ),
                ),
                onChanged: (v) => c.host = v,
              ),
              if (needsHost) const SizedBox(height: 8),
              if (needsHost) TextFormField(
                key: ValueKey('channel-$_rev'),
                initialValue: c.channel,
                decoration: const InputDecoration(labelText: 'Канал (номер камеры в регистраторе)', hintText: '1'),
                onChanged: (v) => c.channel = v,
              ),
            ],
            if (showHost && kSaasMode) _onvifBox(),
            if (c.vendor == 'template' || cloudManual) ...[
              const SizedBox(height: 8),
              TextFormField(
                initialValue: c.template,
                maxLines: 3,
                minLines: 1,
                keyboardType: TextInputType.url,
                decoration: InputDecoration(
                  labelText: cloudManual ? 'Ссылка на архив (необязательно)' : 'Шаблон ссылки на запись',
                  hintText: cloudManual ? 'https://облако/archive/{camera}?from={start:unixms}' : 'rtsp://192.168.1.10/playback?start={start:iso}',
                  helperText: 'Время: {start:формат}, {end:формат} — hik, dahua, compact, iso, unix, unixms, ru, date, time'
                      '${cloudManual ? '; {camera} — номер камеры в облаке' : ''}',
                  helperMaxLines: 3,
                ),
                onChanged: (v) => c.template = v,
              ),
            ],
            const SizedBox(height: 8),
            TextFormField(
              key: ValueKey('live-$_rev'),
              initialValue: c.liveUrl,
              keyboardType: TextInputType.url,
              decoration: const InputDecoration(
                labelText: 'Ссылка онлайн-просмотра (необязательно)',
                hintText: 'rtsp://192.168.0.154:554/stream1',
                helperText: 'rtsp:// и MJPEG касса покажет сама, HLS и страницу облака — плеер облака. '
                    'Логин и пароль из ссылки останутся только на этом устройстве. Видео идёт мимо ZalPOS.',
                helperMaxLines: 4,
              ),
              onChanged: (v) => c.liveUrl = v,
            ),
            if (!c.cloud && !_remoteOpen && c.remoteUrl.trim().isEmpty)
              Align(
                alignment: Alignment.centerLeft,
                child: TextButton.icon(
                  key: const ValueKey('cam-remote-open'),
                  onPressed: _autoRemote,
                  icon: const Icon(Icons.public, size: 18),
                  label: const Text('Смотреть с мобильной связи или другого Wi-Fi'),
                ),
              ),
            if (!c.cloud && (_remoteOpen || c.remoteUrl.trim().isNotEmpty)) ...[
              const SizedBox(height: 8),
              TextFormField(
                key: ValueKey('remote-$_rev'),
                initialValue: c.remoteUrl,
                keyboardType: TextInputType.url,
                decoration: const InputDecoration(
                  labelText: 'Адрес снаружи — смотреть не из Wi-Fi заведения (необязательно)',
                  hintText: 'rtsp://moe-kafe.keenetic.pro:5554/stream1',
                  helperText: 'Чтобы смотреть камеру с мобильной связи или другого Wi-Fi: на роутере заведения '
                      'пробросьте порт RTSP камеры наружу (или включите KeenDNS/DDNS, VPN роутера) и впишите адрес сюда. '
                      'Касса сама выберет: в сети заведения — адрес в сети, снаружи — этот. Видео идёт от роутера прямо на кассу.',
                  helperMaxLines: 6,
                ),
                onChanged: (v) => c.remoteUrl = v,
              ),
              const SizedBox(height: 6),
              Row(children: [
                TextButton.icon(
                  key: const ValueKey('cam-remote-auto'),
                  onPressed: _upnpBusy ? null : _autoRemote,
                  icon: _upnpBusy
                      ? const SizedBox(width: 16, height: 16, child: CircularProgressIndicator(strokeWidth: 2))
                      : const Icon(Icons.auto_fix_high, size: 18),
                  label: const Text('Подставить сам'),
                ),
              ]),
              if (_upnpMsg != null)
                Text(_upnpMsg!, key: const ValueKey('cam-remote-msg'), style: TextStyle(color: AppColors.textMuted, fontSize: 13)),
            ],
          ],
          if (widget.needLegal) _legalBox(),
          if (_problem != null)
            Padding(
              padding: const EdgeInsets.only(top: 10),
              child: Text(_problem!, style: TextStyle(color: AppColors.danger)),
            ),
          const SizedBox(height: 16),
          Row(children: [
            if (!(widget.isNew && _auto)) ...[
              Expanded(
                child: OutlinedButton.icon(
                  style: OutlinedButton.styleFrom(minimumSize: const Size.fromHeight(48)),
                  onPressed: _check,
                  icon: const Icon(Icons.play_circle_outline),
                  label: const Text('Проверить ссылку', maxLines: 1, overflow: TextOverflow.ellipsis),
                ),
              ),
              const SizedBox(width: 10),
            ],
            Expanded(
              child: FilledButton(
                style: FilledButton.styleFrom(minimumSize: const Size.fromHeight(48)),
                onPressed: !_canSave || (widget.isNew && _auto && _picked.isEmpty)
                    ? null
                    : () {
                        if (widget.isNew && _auto) {
                          Navigator.pop(context, _SheetResult(legal: _legal, found: [for (final i in _picked) _found[i]]));
                          return;
                        }
                        _saveSheet();
                      },
                child: Text(widget.isNew && _auto ? 'Добавить выбранные' : 'Сохранить', maxLines: 1, overflow: TextOverflow.ellipsis),
              ),
            ),
          ]),
        ],
      ),
    );
  }
}

/// Полноэкранное видео запускается через секунду: маленькое окно успевает
/// закрыть своё подключение к камере.
class _AfterRelease extends StatefulWidget {
  final VenueCamera camera;
  const _AfterRelease({required this.camera});

  @override
  State<_AfterRelease> createState() => _AfterReleaseState();
}

class _AfterReleaseState extends State<_AfterRelease> {
  bool _go = false;
  Timer? _t;

  @override
  void initState() {
    super.initState();
    _t = Timer(const Duration(milliseconds: 1200), () {
      if (mounted) setState(() => _go = true);
    });
  }

  @override
  void dispose() {
    _t?.cancel();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) => _go
      ? CameraLiveView(camera: widget.camera)
      : const Center(child: CircularProgressIndicator(color: Colors.white54));
}
