import 'dart:async';
import 'dart:convert';
import 'dart:io' show Socket;
import 'dart:math';
import 'dart:typed_data';

import 'package:archive/archive.dart';
import 'package:cloud_firestore/cloud_firestore.dart';
import 'package:flutter/foundation.dart';
import 'package:http/http.dart' as http;

import '../build_info.dart';
import '../data/app_db.dart';
import '../utils/bank_http.dart';
import '../utils/human_error.dart';
import 'app_scope.dart';
import 'device_name.dart';
import 'egais_service.dart';
import 'payment_terminal_service.dart';
import 'print_hub.dart' show PrintHub;
import 'scales/scale.dart';
import 'signals/relay_client.dart' show relayHost;
import 'signals/signal_hub.dart';
import 'signals/signal_settings.dart';
import 'terminal/phone_terminal.dart';

/// Оборудование заведения для айфона. Страница в браузере не достучится ни до
/// УТМ ЕГАИС, ни до весов, ни до терминала, ни до банка — просьбу выполняет
/// касса заведения на Android или Windows, к которой это подключено.
///
/// Просьба — `deviceJobs/{id}`: `{status: new|sending|done|error, kind, …}`.
/// Кассы делят их транзакцией. Просьба живёт [ttl]: касса, включённая через
/// час, старое списание в ЕГАИС или оплату уже не проведёт. Свои адреса и
/// ключи касса берёт из своих настроек, а не из просьбы.
class DeviceHub {
  DeviceHub._();

  static const collection = 'deviceJobs';
  static const ttl = Duration(seconds: 60);

  /// Сколько ждать, пока просьбу возьмёт касса.
  static Duration takeFor = const Duration(seconds: 12);

  /// Телефон с приложением банка: «Принять» на нём нажимает человек.
  static Duration phoneFor = const Duration(seconds: 55);

  static bool get remote => debugRemote ?? kIsWeb;
  @visibleForTesting
  static bool? debugRemote;

  static CollectionReference<Map<String, dynamic>> get _col => AppScope.col(collection);

  // ------------------------------------------------------------ айфон

  /// Попросить кассу заведения. [nobody] — что сказать, если никто не взялся.
  /// [keep] — ответ не стирать (оплата: айфон мог закрыться раньше ответа).
  static Future<Map<String, dynamic>> ask(
    Map<String, dynamic> job, {
    required String nobody,
    Duration work = const Duration(seconds: 45),
    bool keep = false,
    Duration? take,
    Future<void>? abort,
    Future<void> Function(String id)? onSent,
  }) async {
    final ref = _col.doc();
    if (onSent != null) await onSent(ref.id);
    try {
      // Транзакцией, а не записью: без связи запись ушла бы позже сама.
      await AppDb.instance.runTransaction<void>((tx) async {
        tx.set(ref, {...job, 'status': 'new', 'createdAt': PrintHub.nowMs()});
      });
    } catch (e) {
      throw DeviceHubException('Нет связи с сервером: ${humanError(e, lower: true)}');
    }
    Future<Map<String, dynamic>?> until(Set<String> states, Duration time) async {
      try {
        return (await ref.snapshots().firstWhere((s) => states.contains(s.data()?['status'])).timeout(time)).data();
      } catch (_) {
        return null;
      }
    }

    final taken = until(const {'sending', 'done', 'error'}, take ?? takeFor);
    var d = await (abort == null ? taken : Future.any([taken, abort.then((_) => null)]));
    if (d == null && await _withdraw(ref)) throw DeviceHubException(nobody);
    if (d == null || d['status'] == 'sending') d = await until(const {'done', 'error'}, work);
    if (d == null) {
      throw DeviceHubException('Касса заведения взяла задание, но ответа нет. Проверьте на ней, выполнено ли оно', unsure: true);
    }
    if (!keep) unawaited(ref.delete().catchError((Object _) {}));
    if (d['status'] == 'error') throw DeviceHubException('${d['error'] ?? 'касса заведения не справилась'}', unsure: d['unsure'] == true);
    return Map<String, dynamic>.from(d['result'] as Map? ?? const {});
  }

  /// Никто не взял — забираем просьбу. false — её как раз взяли.
  static Future<bool> _withdraw(DocumentReference<Map<String, dynamic>> ref) async {
    for (var i = 0; i < 3; i++) {
      try {
        return await AppDb.instance.runTransaction<bool>((tx) async {
          final d = (await tx.get(ref)).data();
          if (d != null && d['status'] != 'new') return false;
          if (d != null) tx.delete(ref);
          return true;
        });
      } catch (_) {
        await Future<void>.delayed(const Duration(seconds: 1));
      }
    }
    return true; // связи нет: через [ttl] просьба сгорит сама
  }

  static Future<Map<String, dynamic>?> look(String id) async {
    try {
      return (await _col.doc(id).get(const GetOptions(source: Source.server))).data();
    } catch (_) {
      return null;
    }
  }

  static Duration ageOf(Object? at) => Duration(milliseconds: PrintHub.nowMs() - ((at as num?)?.toInt() ?? 0));

  static Future<void> forget(String id) => _col.doc(id).delete().catchError((Object _) {});

  /// Вес с весов, которые подключены к кассе заведения.
  static Future<ScaleReading> weigh() async {
    final r = await ask({'kind': 'scale'},
        nobody: 'Касса с весами не ответила. Проверьте, что она включена и весы на ней настроены, или впишите вес сами',
        work: const Duration(seconds: 20));
    return ScaleReading(((r['g'] as num?) ?? 0) / 1000, r['stable'] == true);
  }

  /// Включить реле (звонок, лампа) на событие: заказ с айфона, «Готово».
  static Future<void> ring(String event, {required String table, required String text}) async {
    try {
      await ask({'kind': 'relay', 'event': event, 'table': table, 'text': text}, nobody: 'касса заведения не ответила');
    } catch (e) {
      debugPrint('реле: $e');
    }
  }

  // ------------------------------------------------------------ касса заведения

  static final String _me = List.generate(10, (_) => Random.secure().nextInt(36).toRadixString(36)).join();
  static StreamSubscription<QuerySnapshot<Map<String, dynamic>>>? _sub;
  static Timer? _timer;
  static final Set<String> _busy = {};
  static final List<Future<void>> _now = [];

  static void start() {
    if (!kSaasMode || remote || _sub != null) return;
    unawaited(ScalePrefs.load());
    unawaited(PhoneTerminalService.load());
    _sub = _col.where('status', isEqualTo: 'new').snapshots().listen((s) {
      for (final d in s.docs) {
        if (!_can(d.data()) || !_busy.add(d.id)) continue;
        final f = _handle(d.reference, d.data()).catchError((Object _) {}).whenComplete(() => _busy.remove(d.id));
        _now.add(f);
        unawaited(f.whenComplete(() => _now.remove(f)));
      }
    }, onError: (_) {});
    _timer = Timer.periodic(const Duration(hours: 1), (_) => unawaited(_sweep()));
  }

  static Future<void> stop() async {
    await _sub?.cancel();
    _sub = null;
    _timer?.cancel();
    _timer = null;
  }

  @visibleForTesting
  static Future<void> idle() => Future.wait([..._now]);

  static bool _fresh(Map<String, dynamic> d) =>
      PrintHub.nowMs() - ((d['createdAt'] as num?)?.toInt() ?? 0) < ttl.inMilliseconds;

  /// Подключено ли к этой кассе то, о чём просят.
  static bool _can(Map<String, dynamic> d) {
    if (!_fresh(d)) return false;
    final t = paymentTerminalService;
    return switch (d['kind']) {
      'utm' => activeEgaisService != null && utmPathOk('${d['method']}', '${d['path']}'),
      'sbp' => t is TinkoffSbpQrTerminalService && sbpPathOk('${d['path']}'),
      'scale' => ScalePrefs.configured,
      'relay' => signalSettings.relaysFor('${d['event']}').isNotEmpty,
      'pay' when t is PhoneTerminalService => t.isAvailable && PhoneTerminalService.here && PhoneTerminalService.canOpen,
      'pay' => (t is SberUposTerminalService || t is CliTerminalService || t is NetworkTerminalService) && t.isAvailable,
      _ => false,
    };
  }

  /// Что можно спросить у УТМ: список, документ, сведения о ключе, отправка.
  @visibleForTesting
  static bool utmPathOk(String method, String path) => switch (method) {
        'GET' => RegExp(r'^/(opt/out(/[A-Za-z0-9_]+/\d+|/[A-Za-z0-9_]+)?|api/info/list|diagnosis)$').hasMatch(path),
        'POST' => RegExp(r'^/opt/in/(WayBillAct_v4|TransferToShop|ActWriteOffShop_v2|QueryRests(Shop)?_v2|QueryRestBCode|QueryFormF[12])$').hasMatch(path),
        _ => false,
      };

  @visibleForTesting
  static bool sbpPathOk(String path) => RegExp(r'^/v2/(Init|GetQr|GetState|Cancel)$').hasMatch(path);

  static Future<bool> _claim(DocumentReference<Map<String, dynamic>> ref) async {
    try {
      return await AppDb.instance.runTransaction<bool>((tx) async {
        final d = (await tx.get(ref)).data();
        if (d == null || d['status'] != 'new' || !_fresh(d)) return false;
        tx.update(ref, {'status': 'sending', 'claimBy': _me, 'claimAt': PrintHub.nowMs()});
        return true;
      });
    } catch (_) {
      return false;
    }
  }

  static Future<void> _handle(DocumentReference<Map<String, dynamic>> ref, Map<String, dynamic> d) async {
    // Телефон официанта вне заведения УТМ и весов не видит — пусть возьмёт
    // касса, которая видит: сначала проверяем, потом забираем просьбу.
    ScaleReading? weight;
    if (d['kind'] == 'utm' && !await activeEgaisService!.reachable()) return;
    if (d['kind'] == 'relay' && !await _seesRelay('${d['event']}')) return;
    if (d['kind'] == 'pay' && paymentTerminalService is NetworkTerminalService && !await (paymentTerminalService as NetworkTerminalService).reach()) return;
    if (d['kind'] == 'scale') {
      try {
        weight = await _steady();
      } catch (_) {
        return;
      }
    }
    if (d['kind'] == 'pay' && paymentTerminalService is PhoneTerminalService && !await PhoneTerminalService.offer(ref, d)) return;
    if (!await _claim(ref)) return;
    Map<String, dynamic> out;
    try {
      final result = switch (d['kind']) {
        'scale' => {'g': (weight!.kg * 1000).round(), 'stable': weight.stable},
        'pay' => await _pay(d),
        'relay' => await _ring(d),
        _ => await _http(d),
      };
      out = {'status': 'done', 'result': result};
    } catch (e) {
      // Документ уже ушёл в УТМ, а ответа нет — принят ли он, неизвестно.
      final lost = d['kind'] == 'utm' && d['method'] == 'POST' && e is! DeviceHubException;
      out = {'status': 'error', 'error': e is DeviceHubException ? e.message : humanError(e, lower: true), if (lost) 'unsure': true};
    }
    await ref.update({...out, 'by': await DeviceName.label(), 'doneAt': PrintHub.nowMs()});
  }

  /// Вес, когда груз успокоился (до 8 секунд).
  static Future<ScaleReading> _steady() async {
    var r = await readScale();
    for (var i = 0; i < 12 && !r.stable; i++) {
      await Future<void>.delayed(const Duration(milliseconds: 600));
      r = await readScale();
    }
    return r;
  }

  static Future<bool> _seesRelay(String event) async {
    final host = relayHost(signalSettings.relaysFor(event).first.address).split(':');
    try {
      final port = host.length > 1 ? int.tryParse(host[1]) ?? 80 : 80;
      (await Socket.connect(host.first, port, timeout: const Duration(seconds: 2))).destroy();
      return true;
    } catch (_) {
      return false;
    }
  }

  static Future<Map<String, dynamic>> _ring(Map<String, dynamic> d) async {
    await SignalHub.instance.pulseHere('${d['event']}', table: '${d['table'] ?? ''}', text: '${d['text'] ?? ''}');
    return const {};
  }

  static Future<Map<String, dynamic>> _pay(Map<String, dynamic> d) async {
    final kop = (d['kop'] as num?)?.toInt() ?? 0;
    if (kop <= 0) throw DeviceHubException('Пустая сумма');
    final t = paymentTerminalService;
    final r = t is PhoneTerminalService ? await t.accept(kop / 100) : await t.pay(kop / 100);
    return {
      'ok': r.success,
      if (r.errorMessage != null) 'error': r.errorMessage,
      if (r.operationId != null) 'op': r.operationId,
      if (r.maskedCardNumber != null) 'card': r.maskedCardNumber,
      if (r.bank != null) 'bank': r.bank,
    };
  }

  static Future<Map<String, dynamic>> _http(Map<String, dynamic> d) async {
    final utm = d['kind'] == 'utm';
    final e = activeEgaisService;
    final uri = Uri.parse(utm ? 'http://${e!.utmHost}:${e.utmPort}${d['path']}' : 'https://securepay.tinkoff.ru${d['path']}');
    final req = http.Request('${d['method']}', uri);
    if (d['type'] is String) req.headers['content-type'] = d['type'] as String;
    if (d['body'] is String) req.bodyBytes = unpack(d['body'] as String);
    final client = utm ? http.Client() : bankHttpClient();
    try {
      final resp = await http.Response.fromStream(await client.send(req).timeout(const Duration(seconds: 30)));
      final body = pack(resp.bodyBytes);
      if (body.length > 900000) throw DeviceHubException('Документ слишком большой для айфона — откройте его на кассе');
      return {'code': resp.statusCode, 'body': body};
    } finally {
      client.close();
    }
  }

  /// Документы УТМ — большие XML: сжатыми они помещаются в запись базы.
  static String pack(List<int> bytes) => base64Encode(GZipEncoder().encode(bytes));
  static Uint8List unpack(String s) => Uint8List.fromList(GZipDecoder().decodeBytes(base64Decode(s)));

  /// Ответ об оплате ждёт сутки, остальное — час.
  static Future<void> _sweep() async {
    try {
      final now = PrintHub.nowMs();
      for (final d in (await _col.where('createdAt', isLessThan: now - const Duration(hours: 1).inMilliseconds).limit(200).get()).docs) {
        final old = now - ((d.data()['createdAt'] as num?)?.toInt() ?? 0);
        if (d.data()['kind'] == 'pay' && old < const Duration(hours: 24).inMilliseconds) continue;
        await d.reference.delete();
      }
    } catch (_) {}
  }
}

class DeviceHubException implements Exception {
  final String message;

  /// Касса задание взяла, но чем кончилось — неизвестно.
  final bool unsure;
  DeviceHubException(this.message, {this.unsure = false});
  @override
  String toString() => message;
}

/// HTTP-запросы айфона к УТМ (`utm`) или банку (`sbp`) руками кассы заведения.
class HubHttpClient extends http.BaseClient {
  HubHttpClient(this.kind);
  final String kind;

  @override
  Future<http.StreamedResponse> send(http.BaseRequest request) async {
    final body = await request.finalize().toBytes();
    final r = await DeviceHub.ask({
      'kind': kind,
      'method': request.method,
      'path': request.url.path,
      if (request.headers['content-type'] != null) 'type': request.headers['content-type'],
      if (body.isNotEmpty) 'body': DeviceHub.pack(body),
    },
        nobody: kind == 'utm'
            ? 'Касса, которая видит УТМ, не ответила. Включите кассу на Android или Windows в сети заведения'
            : 'Касса заведения не ответила. Включите кассу на Android или Windows');
    return http.StreamedResponse(Stream.value(DeviceHub.unpack('${r['body']}')), (r['code'] as num).toInt(), request: request);
  }
}
