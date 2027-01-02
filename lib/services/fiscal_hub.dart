import 'dart:async';
import 'dart:math';

import 'package:cloud_firestore/cloud_firestore.dart';
import 'package:flutter/foundation.dart';

import '../build_info.dart';
import '../data/app_db.dart';
import '../models/fiscal_receipt.dart';
import '../utils/human_error.dart';
import '../utils/z_report.dart';
import 'app_scope.dart';
import 'chestny_znak_api_service.dart';
import 'device_name.dart';
import 'evotor/evotor.dart';
import 'fiscal_failed.dart';
import 'fiscal_queue.dart';
import 'guest_receipt.dart';
import 'kassa_service.dart';
import 'people_directory.dart';
import 'piot_service.dart';
import 'print_hub.dart' show PrintHub;

/// Кассовые чеки с айфона (54-ФЗ). Браузер не может обратиться ни к
/// регистратору в зале, ни к облачной кассе, поэтому веб-касса кладёт чек в
/// `fiscalJobs`, а пробивает его касса заведения на Android или Windows.
///
/// Задание: `{status: new|sending|done|error, receipt, createdAt, …}`; номер
/// документа — номер чека, поэтому повтор не создаёт второй чек. Кассы делят
/// задания транзакцией. Не достучалась до ККТ — возвращает задание, его
/// возьмёт другая. Никого нет — чек ждёт: пробьётся, как только касса
/// заведения окажется на связи.
///
/// Почта и телефон покупателя в базу не пишутся — они в справочнике людей
/// (запись `session/fiscal_<номер>`) и стираются вместе с заданием.
class FiscalHub {
  FiscalHub._();

  static const collection = 'fiscalJobs';

  /// Касса взяла чек и пропала — через это время его возьмёт другая. Номер
  /// чека тот же: ККТ отличит повтор.
  static const claimTtl = Duration(minutes: 3);
  static const keepDone = Duration(days: 3);

  /// Сколько айфон ждёт ответа, прежде чем отпустить кассира.
  static Duration waitFor = const Duration(seconds: 25);

  /// Чеки этого устройства пробивает другая касса.
  static bool get remote => debugRemote ?? kIsWeb;
  @visibleForTesting
  static bool? debugRemote;

  static CollectionReference<Map<String, dynamic>> get _col => AppScope.col(collection);
  static String _doc(String receiptId) => receiptId.replaceAll(RegExp(r'[^A-Za-z0-9_-]'), '_');

  // ------------------------------------------------------------ айфон

  static Future<FiscalReceiptResult> send(FiscalReceipt receipt) async {
    final id = _doc(receipt.receiptId);
    final ref = _col.doc(id);
    final json = {...receipt.toJson()};
    final contact = '${json.remove('buyerContact') ?? ''}'.trim();
    Object? state;
    try {
      final was = (await ref.get().timeout(const Duration(seconds: 5))).data();
      state = was?['status'];
      if (state == 'done') return _result(was!);
    } catch (_) {/* нет связи — задание уйдёт из очереди */}
    if (contact.isNotEmpty) {
      final mail = contact.contains('@');
      await People.instance
          .put('session', 'fiscal_$id', email: mail ? contact : null, phone: mail ? null : contact, confirm: true)
          .timeout(const Duration(seconds: 6))
          .catchError((Object _) => People.instance.put('session', 'fiscal_$id', email: mail ? contact : null, phone: mail ? null : contact));
    }
    // Чек уже ждёт или пробивается — второго задания не кладём.
    if (state != 'new' && state != 'sending') {
      try {
        await ref.set({
          'status': 'new',
          'receipt': json,
          if (contact.isNotEmpty) 'hasContact': true,
          'createdAt': PrintHub.nowMs(),
        });
      } on FirebaseException catch (e) {
        // Пока не было связи, касса заведения его уже взяла (правила не дают
        // вернуть такой чек в «новые») — ждём её ответа.
        if (e.code != 'permission-denied') rethrow;
      }
    }
    final d = await _wait(ref);
    if (d == null) {
      // Дальше касса заведения справится без нас; об отказе скажет сама.
      unawaited(ref.update({'late': true}).catchError((Object _) {}));
      return const FiscalReceiptResult.queued();
    }
    unawaited(d['status'] == 'done' ? _noContact(id, d) : _forget(id, d));
    return _result(d);
  }

  static Future<Map<String, dynamic>?> _wait(DocumentReference<Map<String, dynamic>> ref, [Duration? time]) async {
    try {
      final s = await ref.snapshots().firstWhere((s) => const ['done', 'error'].contains(s.data()?['status'])).timeout(time ?? waitFor);
      return s.data();
    } catch (_) {
      return null;
    }
  }

  static FiscalReceiptResult _result(Map<String, dynamic> d) {
    if (d['status'] != 'done') return FiscalReceiptResult.failure('${d['error'] ?? 'касса отклонила чек'}');
    final r = Map<String, dynamic>.from(d['result'] as Map? ?? const {});
    return FiscalReceiptResult.success(
      fiscalDocumentNumber: r['fd'] as String?,
      fiscalSign: r['fp'] as String?,
      fnNumber: r['fn'] as String?,
      receiptUrl: r['url'] as String?,
      fiscalTime: r['t'] as String?,
      pending: r['pending'] == true,
    );
  }

  /// Пробитый чек остаётся на [keepDone]: айфон закрыли раньше, чем он
  /// запомнил ответ, — повтор вернёт тот же документ, а не второй чек.
  /// Почта и телефон покупателя стираются сразу.
  static Future<void> _noContact(String id, Map<String, dynamic> d) async {
    if (d['hasContact'] == true) await People.instance.erase('session', 'fiscal_$id').catchError((Object _) {});
  }

  static Future<void> _forget(String id, Map<String, dynamic> d) async {
    try {
      await _col.doc(id).delete();
      if (d['hasContact'] == true) await People.instance.erase('session', 'fiscal_$id');
    } catch (_) {}
  }

  /// Проверить код маркировки в «Честном ЗНАКе»: ТС ПИоТ стоит в сети
  /// заведения, со страницы к нему не достучаться — спрашивает касса.
  static Future<ChestnyZnakCodeCheck?> checkCode(String code) async {
    final ref = _col.doc('cz_${PrintHub.nowMs()}_$_me');
    try {
      await ref.set({'status': 'new', 'cz': code, 'createdAt': PrintHub.nowMs()}).timeout(const Duration(seconds: 6));
      final d = await _wait(ref, const Duration(seconds: 12));
      if (d == null || d['status'] != 'done') {
        throw ChestnyZnakApiException('${d?['error'] ?? 'касса заведения с Android или Windows не ответила'}');
      }
      final r = d['czResult'];
      if (r is! Map) return null; // проверка в заведении не подключена
      return ChestnyZnakCodeCheck(
        code: code,
        valid: r['valid'] == true,
        alreadyRetired: r['retired'] == true,
        errorMessage: r['error'] as String?,
        raw: const {},
        reqId: '${r['reqId'] ?? ''}',
        reqTimestamp: '${r['reqAt'] ?? ''}',
        offline: r['offline'] == true,
      );
    } on TimeoutException {
      throw ChestnyZnakApiException('нет связи');
    } finally {
      unawaited(ref.delete().catchError((Object _) {}));
    }
  }

  static Future<void> _checkCode(DocumentReference<Map<String, dynamic>> ref, String raw) async {
    try {
      final piot = activePiot, api = activeChestnyZnakApi;
      final list = piot != null ? await piot.checkCodes([raw]) : api != null ? await api.checkCodes([raw]) : const <ChestnyZnakCodeCheck>[];
      final r = list.isEmpty ? null : list.first;
      await ref.update({
        'status': 'done',
        'doneAt': PrintHub.nowMs(),
        if (r != null)
          'czResult': {
            'valid': r.valid,
            'retired': r.alreadyRetired,
            if (r.errorMessage != null) 'error': r.errorMessage,
            'reqId': r.reqId,
            'reqAt': r.reqTimestamp,
            'offline': r.offline,
          },
      });
    } catch (e) {
      await ref.update({'status': 'error', 'error': humanError(e, lower: true), 'doneAt': PrintHub.nowMs()}).catchError((Object _) {});
    }
  }

  /// Закрыть смену ККТ в зале (Z-отчёт) руками кассы заведения.
  static Future<ZFiscal> closeShift(String uuid, {ZFiscal? was}) async {
    final ref = _col.doc(_doc(uuid));
    const silent = ZFiscal(ok: false, error: 'касса заведения не ответила — снимите Z-отчёт на ней');
    try {
      await ref.set({'status': 'new', 'z': uuid, if (was != null) 'was': was.toMap(), 'createdAt': PrintHub.nowMs()}).timeout(const Duration(seconds: 8));
      final d = await _wait(ref, waitFor * 2);
      // Никто не взял — не закрываем смену через час без спроса.
      if (d == null) {
        if ((await ref.get()).data()?['status'] == 'new') await ref.delete();
        return silent;
      }
      unawaited(ref.delete().catchError((Object _) {}));
      if (d['status'] != 'done') return ZFiscal(ok: false, error: '${d['error'] ?? ''}');
      return ZFiscal.fromMap(Map<String, dynamic>.from(d['zResult'] as Map));
    } catch (_) {
      return silent;
    }
  }

  static StreamSubscription<QuerySnapshot<Map<String, dynamic>>>? _waiting;

  /// Айфон: сколько чеков ещё ждут кассу — в общую плашку «Чеки ждут».
  static void watchPending() {
    if (_waiting != null) return;
    _waiting = _col.where('status', whereIn: const ['new', 'sending']).snapshots().listen(
        (s) => FiscalQueue.pending.value = s.docs.where((d) => d.data()['receipt'] != null).length,
        onError: (_) {});
  }

  // ------------------------------------------------------------ касса заведения

  static final String _me = List.generate(10, (_) => Random.secure().nextInt(36).toRadixString(36)).join();
  static StreamSubscription<QuerySnapshot<Map<String, dynamic>>>? _sub;
  static Timer? _timer;
  static final Map<String, DateTime> _far = {}; // до ККТ отсюда не достучались
  static Set<String> _open = {}, _codes = {};
  static Future<void> _chain = Future.value();
  static final Set<String> _busy = {};

  static void start() {
    if (!kSaasMode || remote || _sub != null) return;
    _sub = _col.where('status', whereIn: const ['new', 'sending']).snapshots().listen((s) {
      _open = {for (final d in s.docs) d.id};
      _codes = {for (final d in s.docs) if (d.data()['cz'] is String) d.id};
      _pump();
    }, onError: (_) {});
    var ticks = 0;
    _timer = Timer.periodic(const Duration(seconds: 30), (_) {
      _pump();
      if (++ticks % 120 == 5) unawaited(_sweep());
    });
  }

  static Future<void> stop() async {
    await _sub?.cancel();
    _sub = null;
    _timer?.cancel();
    _timer = null;
    _open = {};
    _far.clear();
  }

  @visibleForTesting
  static Future<void> idle() => _chain;

  static void _pump() {
    for (final id in _open) {
      // Коды проверяет любая касса, где подключена проверка; чеки — где ККТ.
      if (!(_codes.contains(id) ? activePiot != null || activeChestnyZnakApi != null : kassaService.isAvailable)) continue;
      final far = _far[id];
      if (far != null && DateTime.now().difference(far) < const Duration(minutes: 1)) continue;
      if (!_busy.add(id)) continue;
      _chain = _chain.then((_) => _handle(id)).catchError((Object _) {}).whenComplete(() => _busy.remove(id));
    }
  }

  /// Взял ли эту запись я: другая касса могла успеть раньше.
  static Future<Map<String, dynamic>?> _claim(DocumentReference<Map<String, dynamic>> ref) async {
    try {
      return await AppDb.instance.runTransaction<Map<String, dynamic>?>((tx) async {
        final d = (await tx.get(ref)).data();
        final now = PrintHub.nowMs();
        final taken = d?['status'] == 'sending' && now - ((d!['claimAt'] as num?)?.toInt() ?? 0) < claimTtl.inMilliseconds;
        if (d == null || taken || !const ['new', 'sending'].contains(d['status'])) return null;
        tx.update(ref, {'status': 'sending', 'claimBy': _me, 'claimAt': now});
        return d;
      });
    } catch (_) {
      return null; // нет связи — в следующий раз
    }
  }

  static Future<void> _handle(String id) async {
    // Эвотор — касса внутри терминала: планшет рядом чек не пробьёт.
    if (!_codes.contains(id) && kassaService is EvotorKassaService && !await Evotor.isEvotor()) return;
    final ref = _col.doc(id);
    final d = await _claim(ref);
    if (d == null) return;
    if (d['cz'] is String) return _checkCode(ref, d['cz'] as String);
    if (d['z'] is String) {
      final z = await closeLocalKkts(d['z'] as String, was: d['was'] is Map ? ZFiscal.fromMap(Map<String, dynamic>.from(d['was'] as Map)) : null);
      await ref.update(z == null
          ? {'status': 'error', 'error': 'у этой кассы нет ККТ в зале'}
          : {'status': 'done', 'zResult': z.toMap(), 'doneAt': PrintHub.nowMs()});
      return;
    }
    final json = Map<String, dynamic>.from(d['receipt'] as Map? ?? const {});
    if (d['hasContact'] == true) json['buyerContact'] = await _contact(id);
    final receipt = FiscalReceipt.fromJson(json);
    // Продажа ещё ждёт кассу — её возврат пробьём после неё.
    final sale = receipt.saleId.isEmpty ? null : (await _col.doc(_doc(receipt.saleId)).get()).data();
    final res = const ['new', 'sending'].contains(sale?['status']) || !await FiscalQueue.clearWay(receipt)
        ? const FiscalReceiptResult.unreachable('чек продажи ещё не пробит')
        : await FiscalQueue.sendSafe(kassaFor(receipt), receipt);
    if (res.unreachable) {
      _far[id] = DateTime.now();
      await ref.update({'status': 'new', 'claimBy': FieldValue.delete(), 'claimAt': FieldValue.delete()});
      return;
    }
    if (res.success) await GuestReceipt.saveFiscal(receipt, res);
    await ref.update({
      'status': res.success ? 'done' : 'error',
      if (!res.success) 'error': res.errorMessage ?? 'касса отклонила чек',
      if (res.success)
        'result': {
          if (res.fiscalDocumentNumber != null) 'fd': res.fiscalDocumentNumber,
          if (res.fiscalSign != null) 'fp': res.fiscalSign,
          if (res.fnNumber != null) 'fn': res.fnNumber,
          if (res.receiptUrl != null) 'url': res.receiptUrl,
          if (res.fiscalTime != null) 't': res.fiscalTime,
          if (res.pending) 'pending': true,
        },
      'by': await DeviceName.label(),
      'doneAt': PrintHub.nowMs(),
    });
    // Айфон ответа уже не ждёт: отказ покажет эта касса, запись убирает она.
    if ((await ref.get()).data()?['late'] == true) {
      if (!res.success) await FiscalFailed.fromQueue(receipt, res.errorMessage ?? 'касса отклонила чек');
      await (res.success ? _noContact(id, d) : _forget(id, d));
    }
  }

  static Future<String> _contact(String id) async {
    for (var i = 0; i < 4; i++) {
      await People.instance.ensure([PdRef('session', 'fiscal_$id')]).catchError((Object _) {});
      final e = People.instance.entry('session', 'fiscal_$id');
      if (e != null && e.email.isNotEmpty) return e.email;
      if (e != null && e.phone.isNotEmpty) return '+${e.phone}';
      await Future<void>.delayed(const Duration(seconds: 2));
    }
    return '';
  }

  static Future<void> _sweep() async {
    try {
      final old = await _col.where('status', whereIn: const ['done', 'error']).get();
      for (final d in old.docs) {
        final at = (d.data()['doneAt'] as num?)?.toInt() ?? 0;
        if (PrintHub.nowMs() - at > keepDone.inMilliseconds) await _forget(d.id, d.data());
      }
    } catch (_) {}
  }
}
