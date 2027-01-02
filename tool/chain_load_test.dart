// ignore_for_file: invalid_use_of_visible_for_testing_member
// «Пятница» у сети: V точек, в каждой S сотрудников со своим телефоном — все
// разом начинают смену, открывают столы, дописывают чужие счета, пробивают
// чеки и закрывают их с двух касс одновременно, возвращают, закрывают смену.
// Потом деньги, чеки, склад и зарплата сверяются с отдельным расчётом по
// тому, что на самом деле нажимали. Запуск — bash tool/chain_load.sh.
@Timeout(Duration(minutes: 20))
library;

import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:isolate';
import 'dart:math';

import 'package:cloud_firestore/cloud_firestore.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:hookah_pos/data/app_db.dart';
import 'package:hookah_pos/data/local_engine.dart';
import 'package:hookah_pos/data/local_firestore.dart';
import 'package:hookah_pos/models/discount_card.dart';
import 'package:hookah_pos/models/employee.dart';
import 'package:hookah_pos/models/fiscal_receipt.dart';
import 'package:hookah_pos/models/menu_models.dart';
import 'package:hookah_pos/models/session_model.dart';
import 'package:hookah_pos/models/table_model.dart';
import 'package:hookah_pos/services/app_scope.dart';
import 'package:hookah_pos/services/bill_receipt.dart';
import 'package:hookah_pos/services/fiscal_queue.dart';
import 'package:hookah_pos/services/firestore_service.dart';
import 'package:hookah_pos/services/kassa_service.dart';
import 'package:hookah_pos/services/payroll_calculator.dart';
import 'package:hookah_pos/services/payroll_sales.dart';
import 'package:hookah_pos/services/receipt_lines.dart';
import 'package:http/http.dart' as http;
import 'package:shared_preferences/shared_preferences.dart';

final _port = int.parse(Platform.environment['STAND_PORT'] ?? '8141');
final _api = 'http://127.0.0.1:$_port', _ctl = 'http://127.0.0.1:${_port + 1}';
final _rounds = int.parse(Platform.environment['ROUNDS'] ?? '6');
final _seed = int.parse(Platform.environment['SEED'] ?? '1');

Future<Map<String, dynamic>> _post(String url, Object body, {String? token}) async {
  final r = await http.post(Uri.parse(url),
      headers: {'Content-Type': 'application/json', if (token != null) 'Authorization': 'Bearer $token'}, body: jsonEncode(body));
  if (r.statusCode >= 400) throw StateError('$url ${r.statusCode}: ${r.body}');
  return jsonDecode(r.body) as Map<String, dynamic>;
}

class _Auth implements EngineAuth {
  @override
  final String uid;
  final String _token;
  _Auth(this.uid, this._token);
  @override
  Future<String?> token({bool force = false}) async => _token;
  @override
  Stream<String> get uidChanges => const Stream.empty();
}

/// Телефон в Wi‑Fi: до сервера 20–80 мс, изредка ответ теряется.
class _Net extends http.BaseClient {
  final _in = http.Client();
  final Random _r;
  _Net(this._r);
  @override
  Future<http.StreamedResponse> send(http.BaseRequest q) async {
    await Future<void>.delayed(Duration(milliseconds: 20 + _r.nextInt(60)));
    final a = await _in.send(q);
    if (q.url.path.endsWith('/commit') && _r.nextInt(60) == 0) {
      unawaited(a.stream.drain<void>());
      throw const SocketException('ответ потерялся');
    }
    return a;
  }
}

class _Kassa extends NoKassaService {
  final String t;
  _Kassa(this.t);
  @override
  bool get isAvailable => true;
  @override
  Future<FiscalReceiptResult> sendReceipt(FiscalReceipt r) async {
    try {
      final a = await _post('$_ctl/receipt', {'t': t, 'r': r.toJson()});
      return FiscalReceiptResult.success(fiscalDocumentNumber: '${a['fd']}');
    } catch (_) {
      return const FiscalReceiptResult.unreachable('касса не ответила');
    }
  }
}

// ---------------------------------------------------------------- устройство

Future<void> _device((SendPort, int, int, int) arg) async {
  final (out, v, i, staff) = arg;
  final inbox = ReceivePort();
  final waiting = <String, Completer<void>>{};
  final t = 'load$v', me = 'e$i', rnd = Random(_seed * 1000 + v * 100 + i);
  final role = i == 0 ? 'admin' : i <= staff ~/ 2 ? 'waiter' : i <= staff ~/ 2 + 3 ? 'bar' : i <= staff ~/ 2 + 6 ? 'hookah' : 'kitchen';
  void tell(String kind, [Object? data]) => out.send({'v': v, 'i': i, 'kind': kind, 'data': data});
  Completer<void> wait(String key) => waiting.putIfAbsent(key, Completer.new);
  Future<void> signal(String key) => wait(key).future;

  late FirestoreService fs;
  late LocalEngine engine;
  late Employee employee;
  late List<MenuItem> menu;
  final errors = <String>[];
  final seen = <String>{};
  var open = <SessionModel>[];

  Future<void> safe(String what, Future<void> Function() f) async {
    try {
      await f();
    } catch (e, st) {
      errors.add('$what: $e${e is StateError ? '\n$st'.split('\n').take(4).join('\n') : ''}');
    }
  }

  /// Счёт с сервера; ответ потерялся — спрашиваем ещё раз.
  Future<SessionModel> fresh(String id) async {
    for (var k = 0;; k++) {
      try {
        return SessionModel.fromDoc(await AppScope.col('sessions').doc(id).get(const GetOptions(source: Source.server)));
      } on FirebaseException {
        if (k > 20) rethrow;
        await Future<void>.delayed(const Duration(milliseconds: 300));
      }
    }
  }

  Future<bool> press(String id, int no) async {
    for (var go = 0; go < 12; go++) {
      final s = await fresh(id);
      if (s.status != 'active') return false;
      final total = s.totalWithDiscount;
      // Каждый седьмой счёт кассы закрывают по-разному: у одной карта, у другой наличные.
      final comp = no % 9 == 8, cash = comp ? 0.0 : no % 7 == 3 ? (role == 'admin' ? total : 0.0) : comp ? 0.0 : no % 3 == 0 ? total : no % 3 == 1 ? 0.0 : (total / 3).floorToDouble();
      if (!comp) {
        final parts = [buildCheck(s, menuOf: (x) => menu.where((m) => m.id == x).firstOrNull, money: CheckMoney(cash: cash, card: total - cash))];
        final bill = BillReceipt.of(s.billReceipt);
        if (bill == null) {
          final (b, r) = await BillReceipt.issue(s, parts, number: 1, by: me);
          if (r != null && r.unreachable) await Future<void>.delayed(const Duration(milliseconds: 200));
          if (r == null || b == null || !r.success) continue;
        } else if (bill.unsure) {
          await BillReceipt.send(s, bill, by: me);
          continue;
        } else if (BillReceipt.changes(bill, parts).isNotEmpty) {
          await BillReceipt.cancel(s, bill, open: true);
          continue;
        }
      }
      try {
        final ok = await fs.closeSessionWithPayment(id, s.tableId,
            cash: cash, card: comp ? 0 : total - cash, comp: comp ? total : 0, expectedTotal: total, orderItems: s.orderItems, employeeName: me);
        if (!ok || comp) return ok;
        final parts = [buildCheck(s, menuOf: (x) => menu.where((m) => m.id == x).firstOrNull, money: CheckMoney(cash: cash, card: total - cash))];
        for (final due in BillReceipt.settle(BillReceipt.of((await fresh(id)).billReceipt), parts)) {
          final r = await FiscalQueue.send(due);
          if (r.queued) await FiscalQueue.flush();
        }
        return ok;
      } catch (_) {
        // Пока платили, в счёт дописали — кассир видит новую сумму и жмёт снова.
      }
    }
    errors.add('оплата $id не прошла за 12 нажатий');
    return false;
  }

  /// Оплата как на экране оплаты: чек до денег, потом закрытие счёта. Её
  /// жмут с двух касс сразу; кто опоздал — видит «счёт уже закрыт».
  Future<bool> pay(String id, int no) async {
    for (var k = 0;; k++) {
      try {
        return await press(id, no);
      } on FirebaseException {
        // Связь моргнула — на экране «Повторить».
        if (k > 5) rethrow;
        await Future<void>.delayed(const Duration(milliseconds: 400));
      }
    }
  }

  /// Возврат чека: продукты на склад или в потери, как решит администратор.
  Future<void> giveBack(String id, int n) async {
    if (!await fs.refundSession(id, employeeName: me, employeeId: me)) return;
    n.isEven ? await fs.restockRefundedSession(id, employeeName: me) : await fs.writeOffRefundedSession(id, employeeName: me);
  }

  /// Бармен, мастер и кухня живут по экрану: увидели счёт — работают.
  void react(List<SessionModel> list) {
    open = list;
    for (final s in list) {
      final k = s.id.codeUnits.fold<int>(0, (a, b) => a + b);
      if (role == 'bar' && i == staff ~/ 2 + 1 + k % 3 && s.orderItems.isNotEmpty && seen.add(s.id)) {
        tell('seen', {'sid': s.id, 'at': DateTime.now().millisecondsSinceEpoch});
        unawaited(safe('бар', () async {
          final m = menu.firstWhere((m) => m.id == 'm${6 + k % 4}');
          await fs.addOrderItem(s.id, m, qty: 1 + k % 2, employeeId: me);
          await engine.waitForPendingWrites();
          tell('added', {'sid': s.id});
        }));
      }
      if (role == 'kitchen') {
        final lines = {for (final l in s.orderItems) if (l.pending > 0) l.lineId};
        if (lines.isNotEmpty && seen.add('${s.id}${lines.join()}')) unawaited(safe('кухня', () => fs.markItemsReady(s.id, lines)));
      }
    }
  }

  Future<void> round(int n) async {
    final table = TableModel(id: 't${(i * 3 + n) % 30}', name: 'Стол ${(i * 3 + n) % 30 + 1}', x: 0.1, y: 0.1);
    String id;
    try {
      id = await fs.openSession(table: table, employeeName: 'Сотрудник $i', employeeId: me, guests: 1 + rnd.nextInt(4));
    } on TableFullException {
      return tell('full');
    }
    final no = v * 1000 + i * 50 + n;
    // Быстрые нажатия подряд: касса не ждёт сеть.
    final taps = Stopwatch()..start();
    final adds = <Future<void>>[];
    for (var k = 0; k < 4 + rnd.nextInt(3); k++) {
      final pick = [0, 1, 2, 3, 4, 5, 6, 8, 10, 11][rnd.nextInt(10)];
      final m = menu.firstWhere((m) => m.id == 'm$pick');
      adds.add(fs.addOrderItem(id, m, qty: 1 + rnd.nextInt(2), employeeId: me));
    }
    await Future.wait(adds);
    tell('tap', taps.elapsedMilliseconds / adds.length);
    await engine.waitForPendingWrites();
    tell('sent', {'sid': id, 'at': DateTime.now().millisecondsSinceEpoch});
    if (n % 4 == 1) await fs.applyDiscountCard(id, DiscountCard(id: 'd10', cardNumber: '10', guestName: '', discountPercent: 10));
    await signal('added:$id').timeout(const Duration(seconds: 60), onTimeout: () => errors.add('бармен не увидел счёт $id за минуту'));
    await fs.releaseDrafts(id);
    // Оплату жмут сразу двое: официант у себя и администратор у кассы.
    tell('pay', {'sid': id, 'no': no});
    final w = Stopwatch()..start();
    var mine = false;
    try {
      mine = await pay(id, no);
    } on CheckClosed {
      tell('beaten');
    }
    await signal('paid:$id').timeout(const Duration(seconds: 90), onTimeout: () => errors.add('вторая касса не ответила по $id'));
    tell('closed', {'sid': id, 'mine': mine, 'ms': w.elapsedMilliseconds});
    if (n % 5 >= 3) {
      tell('refund', {'sid': id, 'n': n});
      await safe('возврат', () => giveBack(id, n));
    }
  }

  inbox.listen((msg) async {
    final m = msg as Map;
    final id = '${m['sid'] ?? ''}';
    switch (m['cmd']) {
      case 'added' || 'paid':
        final c = wait('${m['cmd']}:$id');
        if (!c.isCompleted) c.complete();
      case 'pay':
        if (role == 'bar' && m['no'] % 6 == 0 && i == staff ~/ 2 + 1) {
          // Ещё бокал ровно в тот миг, когда счёт оплачивают.
          unawaited(safe('бокал', () => fs.addOrderItem(id, menu.firstWhere((x) => x.id == 'm7'), employeeId: me)));
        }
        if (role != 'admin') return;
        var ok = false;
        await safe('оплата у кассы', () async {
          try {
            ok = await pay(id, m['no'] as int);
          } on CheckClosed {
            tell('beaten'); // «Чек уже закрыт» на экране, денег не взяли
          }
        });
        tell('paid', {'sid': id, 'mine': ok});
      case 'refund':
        await safe('возврат у кассы', () => giveBack(id, m['n'] as int));
      case 'shift':
        // Каждый нажал дважды, а смену заведения открывают трое разом.
        await Future.wait([
          safe('смена', () => fs.clockIn(employee)),
          safe('смена ещё раз', () => fs.clockIn(employee)),
          if (i < 3) safe('смена точки', () => fs.openShiftIfNeeded('Сотрудник $i', employeeId: me)),
        ]);
        tell('done');
      case 'work':
        if (role == 'waiter') {
          for (var n = 0; n < _rounds; n++) {
            await safe('круг $n', () => round(n));
          }
        }
        await engine.waitForPendingWrites();
        tell('done');
      case 'flush':
        await engine.waitForPendingWrites();
        tell('done');
      case 'leave':
        final mine = (await fs.openStaffShiftsOnce()).where((s) => s.employeeId == me).toList();
        await Future.wait([for (final s in mine) safe('уход', () => fs.clockOut(s.id, me))]);
        tell('done', mine.length);
      case 'z':
        if (i < 3) {
          final st = (await AppScope.col('meta').doc('shiftState').get(const GetOptions(source: Source.server))).data();
          final sid = '${st?['openShiftId'] ?? ''}';
          if (sid.isNotEmpty) await fs.closeShift(sid, 'Сотрудник $i', employeeId: me).catchError((Object _) {});
        }
        tell('done');
      case 'payroll':
        // Ровно то, что делает экран «Зарплата».
        final from = DateTime.now().subtract(const Duration(days: 2)), to = DateTime.now().add(const Duration(days: 1));
        final shifts = await fs.closedStaffShiftsInRange(from, to);
        final sessions = await fs.closedSessionsInRange(from, to);
        final people = await fs.employeesOnce();
        final sales = PayrollSales.attribute(sessions: sessions, periodEnd: to, employees: people, shifts: [...shifts, ...await fs.openStaffShiftsOnce()]);
        tell('done', {
          for (final e in people)
            e.id: () {
              final r = PayrollCalculator.calculate(employee: e, closedShifts: shifts.where((s) => s.employeeId == e.id).toList(), credits: sales.of(e.id), periodEnd: to);
              return {'total': r.total, 'check': r.checkPay, 'bar': r.barPay, 'hookah': r.hookahPay, 'hours': r.hourlyPay + r.overtimePay + r.shiftPay};
            }(),
        });
      case 'bye':
        tell('done', errors);
        engine.dispose();
        inbox.close();
    }
  });

  try {
    SharedPreferences.setMockInitialValues({});
    FieldValueRecorder.install();
    final a = await _post('$_api/auth/anonymous', {});
    final uid = '${a['localId'] ?? a['uid']}', token = '${a['idToken']}';
    const ts = {'__op': 'serverTimestamp'};
    Future<void> set(String path, Map<String, Object?> data) => _post('$_api/db/commit', {'writes': [{'op': 'set', 'path': path, 'data': data}]}, token: token);
    await set('tenants/$t/devices/$uid', {
      'inviteCode': 'LOAD000$v', 'deviceName': 'Телефон $i', 'deviceType': 'pos', 'platform': 'android', 'userId': uid,
      'createdAt': ts, 'lastSeenAt': ts, 'status': 'active', //
    });
    await set('tenantMembers/${t}_$uid', {'tenantId': t, 'userId': uid, 'role': 'employee', 'status': 'active', 'createdAt': ts});
    engine = LocalEngine(baseUrl: _api, storageDir: Directory.systemTemp.createTempSync('load'), client: _Net(rnd), auth: _Auth(uid, token))..start();
    AppDb.debugUse(LocalFirestore(engine), engine: engine);
    AppScope.enterTenant(t, chainId: 'loadnet');
    fs = FirestoreService();
    // «Чек уже закрыли на другой кассе» — касса так и говорит кассиру.
    engine.lastRejected.addListener(() {
      final text = engine.lastRejected.value;
      if (text == null) return;
      tell('late', text);
      scheduleMicrotask(() => engine.lastRejected.value = null);
    });
    kassaService = _Kassa(t);
    menu = await fs.menuItemsStream().firstWhere((l) => l.length == 12).timeout(const Duration(seconds: 60));
    employee = (await fs.employeesOnce()).firstWhere((e) => e.id == me);
    // То, на что подписана открытая касса.
    fs.tablesStream().listen((_) {});
    fs.employeesStream().listen((_) {});
    fs.categoriesStream().listen((_) {});
    fs.openStaffShiftsStream().listen((_) {});
    fs.openChecksStream().listen(react);
    tell('port', inbox.sendPort);
  } catch (e) {
    tell('fail', '$e');
  }
  // Ссылка, чтобы список открытых счетов не считался лишним.
  if (open.length > 1e9) print(open);
}

// ---------------------------------------------------------------- сверка

double _r2(num v) => (v * 100).roundToDouble() / 100;
String _pct(List<num> a) {
  if (a.isEmpty) return '—';
  final s = [...a]..sort();
  num at(double q) => s[min(s.length - 1, (s.length * q).floor())];
  return 'обычно ${at(.5).round()}, 95 из 100 до ${at(.95).round()}, худшее ${s.last.round()} мс';
}

void main() {
  test('сеть: все точки и все сотрудники разом', () async {
    final info = jsonDecode((await http.get(Uri.parse('$_ctl/info'))).body) as Map;
    final venues = info['V'] as int, staff = info['S'] as int;
    final inbox = ReceivePort();
    final ports = <(int, int), SendPort>{};
    final dones = <(int, int), Completer<Object?>>{};
    final tap = <num>[], travel = <num>[], paying = <num>[];
    final sentAt = <String, int>{}, seenAt = <String, int>{};
    final closedBy = <String, int>{};
    var full = 0;
    final late_ = <String>[];
    final ready = Completer<void>();
    void send(int v, int i, Map<String, Object?> m) => ports[(v, i)]!.send(m);
    inbox.listen((msg) {
      final m = msg as Map;
      final v = m['v'] as int, i = m['i'] as int, d = m['data'];
      switch (m['kind']) {
        case 'port':
          ports[(v, i)] = d as SendPort;
          if (ports.length == venues * staff) ready.complete();
        case 'fail':
          if (!ready.isCompleted) ready.completeError('касса $v/$i не подключилась: $d');
        case 'done':
          dones.remove((v, i))?.complete(d);
        case 'tap':
          tap.add(d as num);
        case 'late':
          late_.add('$d');
        case 'full':
          full++;
        case 'sent' || 'seen':
          final at = m['kind'] == 'sent' ? sentAt : seenAt;
          at['$v/${d['sid']}'] = d['at'] as int;
        case 'added':
          for (var w = 1; w <= staff ~/ 2; w++) {
            send(v, w, {'cmd': 'added', 'sid': d['sid']});
          }
        case 'pay':
          send(v, 0, {'cmd': 'pay', ...d as Map<String, Object?>});
          send(v, staff ~/ 2 + 1, {'cmd': 'pay', ...d});
        case 'refund':
          send(v, 0, {'cmd': 'refund', ...d as Map<String, Object?>});
        case 'paid':
          if (d['mine'] == true) closedBy['$v/${d['sid']}'] = (closedBy['$v/${d['sid']}'] ?? 0) + 1;
          for (var w = 1; w <= staff ~/ 2; w++) {
            send(v, w, {'cmd': 'paid', 'sid': d['sid']});
          }
        case 'closed':
          if (d['mine'] == true) closedBy['$v/${d['sid']}'] = (closedBy['$v/${d['sid']}'] ?? 0) + 1;
          paying.add(d['ms'] as num);
      }
    });
    Future<List<Object?>> all(String cmd, {bool Function(int i)? only}) {
      final f = <Future<Object?>>[];
      for (var v = 0; v < venues; v++) {
        for (var i = 0; i < staff; i++) {
          if (only != null && !only(i)) continue;
          f.add((dones[(v, i)] = Completer<Object?>()).future);
          send(v, i, {'cmd': cmd});
        }
      }
      return Future.wait(f);
    }

    final clock = Stopwatch()..start();
    for (var v = 0; v < venues; v++) {
      for (var i = 0; i < staff; i++) {
        await Isolate.spawn(_device, (inbox.sendPort, v, i, staff));
      }
    }
    await ready.future.timeout(const Duration(minutes: 3));
    print('подключились ${ports.length} устройств за ${clock.elapsed.inSeconds} с');
    await all('shift');
    for (var v = 0; v < venues; v++) {
      await _post('$_ctl/age', {'t': 'load$v'});
    }
    await _post('$_ctl/mark', {});
    await all('work');
    await all('flush');
    final stats = await _post('$_ctl/stats', {});
    final left = await all('leave');
    await all('z');
    final pays = await all('payroll', only: (i) => i == 0);
    final errors = [for (final e in await all('bye')) ...(e as List).cast<String>()];

    final bad = <String>[], twice = <String>[];
    var checks = 0, receipts = 0, again = 0, sum = 0.0, wages = 0.0;
    for (var v = 0; v < venues; v++) {
      final t = 'load$v';
      final d = jsonDecode((await http.get(Uri.parse('$_ctl/dump?t=$t'))).body) as Map;
      List<Map<String, dynamic>> rows(String c) => (d[c] as List).cast<Map<String, dynamic>>();
      void no(String s) => bad.add('$t: $s');

      // Личные смены: одна на человека, смена точки — одна, Z-отчёт — один.
      final shifts = rows('staffShifts');
      if (shifts.length != staff) no('личных смен ${shifts.length} вместо $staff');
      if (shifts.any((s) => s['status'] != 'closed')) no('есть незакрытые личные смены');
      final venueShifts = rows('shifts');
      if (venueShifts.length != 1) no('смен точки ${venueShifts.length} вместо одной');

      // Счета: оплачен целиком, закрыт одной кассой, чек ровно один.
      final sold = <int, int>{};
      final pool = <String, double>{};
      final want = <String, Map<String, double>>{for (var i = 0; i < staff; i++) 'e$i': {'check': 0, 'bar': 0, 'hookah': 0}};
      var day = 0.0, back = 0.0, given = 0.0, givenBack = 0.0;
      final rc = <String, List<Map<String, dynamic>>>{};
      for (final r in rows('receipts')) {
        rc.putIfAbsent('${r['receiptId']}'.split('-b').first, () => []).add(r);
      }
      for (final s in rows('sessions')) {
        final id = '${s['id']}';
        checks++;
        if (s['status'] != 'closed') {
          no('счёт $id остался ${s['status']}');
          continue;
        }
        final by = closedBy['$v/$id'] ?? 0;
        if (by != 1) twice.add('$t/$id $by');
        final disc = (s['discountPercent'] as num? ?? 0) / 100;
        var total = 0.0, hookah = 0.0;
        final paid = (s['paymentCash'] as num) + (s['paymentCard'] as num), comp = s['paymentComp'] as num? ?? 0;
        for (final l in (s['orderItems'] as List).cast<Map<String, dynamic>>()) {
          final n = int.parse('${l['menuItemId']}'.substring(1)), q = l['qty'] as int;
          if ((l['price'] as num) != 190 + 37 * n + 0.5 * (n % 2)) no('чужая цена у ${l['name']}');
          final a = q * (l['price'] as num) * (n >= 10 ? 1 : 1 - disc);
          total += a;
          if (n >= 10) hookah += a;
          if (s['refunded'] != true || s['refundRestocked'] != true) sold[n] = (sold[n] ?? 0) + q;
          if (comp > 0 || s['refunded'] == true || n < 6) continue;
          // Бар: 7 % тому бармену, кто добавил; остальное — поровну на бар.
          if (n < 10) {
            var rest = q;
            for (final e in ((l['by'] as Map?) ?? const {}).entries) {
              final who = int.parse('${e.key}'.substring(1)), own = e.value as int;
              if (who > staff ~/ 2 && who <= staff ~/ 2 + 3) {
                want['e$who']!['bar'] = want['e$who']!['bar']! + a * own / q * 0.07;
                rest -= own;
              }
            }
            pool['bar'] = (pool['bar'] ?? 0) + a * rest / q;
          } else {
            pool['hookah'] = (pool['hookah'] ?? 0) + a;
          }
        }
        if ((paid + comp - total).abs() > 0.011) no('счёт $id: позиций на ${_r2(total)}, оплачено ${_r2(paid + comp)}');
        if (hookah < 0) no('минус');
        final mine = rc.remove(id) ?? const [];
        var net = 0.0, live = 0, cashNet = 0.0;
        for (final r in mine) {
          final x = (r['payments'] as List).fold<double>(0, (a, p) => a + ((p as Map)['amount'] as num));
          final minus = r['refund'] == true;
          net += minus ? -x : x;
          for (final p in (r['payments'] as List).cast<Map>()) {
            if (p['type'] == 'cash') cashNet += (p['amount'] as num) * (minus ? -1 : 1);
          }
          live += minus ? -1 : 1;
        }
        receipts += mine.length;
        if (mine.length > 1) {
          again++;
          if (again < 4) print('переделан чек $id:\n${mine.map(jsonEncode).join('\n')}');
        }
        if (live != (comp > 0 ? 0 : 1)) no('счёт $id: действующих чеков $live из ${mine.length}');
        if ((net - paid).abs() > 0.011) no('счёт $id: в чеках ${_r2(net)}, оплачено ${_r2(paid)}');
        if ((cashNet - (s['paymentCash'] as num)).abs() > 0.011) no('счёт $id: наличными в чеках ${_r2(cashNet)}, в счёте ${s['paymentCash']}');
        day += paid;
        given += comp;
        if (s['refunded'] == true) givenBack += comp;
        if (s['refunded'] == true) {
          back += paid;
        } else if (comp == 0) {
          final e = want['${s['employeeId']}']!;
          e['check'] = e['check']! + paid * 0.05;
        }
      }
      for (final k in rc.keys) {
        no('чек без счёта: $k');
      }
      sum += day;

      // Склад: списано ровно проданное, журнал сходится с остатком.
      for (final p in rows('inventoryItems')) {
        final n = int.parse('${p['id']}'.substring(1));
        var used = (sold[n] ?? 0) * (10.0 + n);
        if (n == 0) used += sold.entries.where((e) => e.key != 0).fold<int>(0, (a, e) => a + e.value) * 3;
        final q = p['quantity'] as num;
        if ((q - (1e6 - used)).abs() > 1e-6) no('${p['name']}: остаток $q, должен быть ${1e6 - used}');
        final log = rows('inventoryMovements').where((m) => (m['itemId'] ?? m['inventoryItemId']) == p['id']).fold<double>(0, (a, m) => a + (m['delta'] as num));
        if ((log + used).abs() > 1e-6) no('${p['name']}: по журналу $log, продано $used');
      }
      if (rows('tables').any((x) => (x['activeSessionIds'] as List).isNotEmpty || x['status'] != 'free')) no('остались занятые столы');

      // Z-отчёт: выручка = оплачено − возвраты.
      final z = venueShifts.isEmpty ? null : venueShifts.first['z'] as Map?;
      if (z == null) {
        no('нет Z-отчёта');
      } else {
        final got = (z['salesTotal'] as num) - (z['refundsTotal'] as num) - (given - givenBack);
        if ((got - (day - back)).abs() > 0.02) no('Z-отчёт $got, а по счетам ${_r2(day - back)}');
      }

      // Зарплата: проценты и часы — отдельным расчётом.
      for (final k in ['bar', 'hookah']) {
        final from = staff ~/ 2 + (k == 'bar' ? 1 : 4);
        for (var i = from; i < from + 3; i++) {
          want['e$i']![k] = want['e$i']![k]! + (pool[k] ?? 0) / 3 * (k == 'bar' ? 0.07 : 0.10);
        }
      }
      final got = pays[v] as Map;
      for (var i = 0; i < staff; i++) {
        final w = want['e$i']!, g = got['e$i'] as Map?, sh = shifts.where((s) => s['employeeId'] == 'e$i' && s['endedAt'] != null).firstOrNull;
        if (g == null || sh == null) {
          no('зарплата e$i: ${g == null ? 'расчёта нет' : 'нет личной смены'}');
          continue;
        }
        final h = (((sh['endedAt'] as Map)['ms'] as num) - ((sh['startedAt'] as Map)['ms'] as num)) ~/ 1000 / 3600;
        final rate = 200 + 10 * v, over = max(0.0, h - 8);
        final hours = i > staff ~/ 2 + 6 ? 3000 + over * 300 : (h - over) * rate + over * rate * 1.5;
        for (final (k, x) in [('check', w['check']!), ('bar', w['bar']!), ('hookah', w['hookah']!), ('hours', hours)]) {
          if (((g[k] as num) - x).abs() > 0.02) no('зарплата e$i, $k: ${_r2(g[k] as num)}, должно быть ${_r2(x)}');
        }
        wages += g['total'] as num;
      }
    }
    // Ответ сервера потерялся — касса считает счёт закрытым и узнаёт правду
    // следом; об этом кассир видит сообщение. Молча так быть не должно.
    final told = late_.where((x) => x.contains('другой кассе')).length;
    print('узнали позже, что счёт закрыла другая касса: $told');
    if (twice.length > told) bad.add('двое закрыли один счёт и не узнали об этом: $twice, сообщений $told');
    for (final e in sentAt.entries) {
      final s = seenAt[e.key];
      if (s != null) travel.add(max(0, s - e.value));
    }
    print('счетов $checks, чеков онлайн-кассы $receipts (переделывали $again), выручка ${_r2(sum)} ₽, зарплата ${_r2(wages)} ₽, стол занят — $full раз');
    print('нажатие на блюдо: ${_pct(tap)}');
    print('счёт виден на другом телефоне: ${_pct(travel)}');
    print('оплата (вместе с онлайн-кассой): ${_pct(paying)}');
    print(const JsonEncoder.withIndent(' ').convert(stats));
    print('смен закрыто: ${left.length}; сообщений об ошибках: ${errors.length}');
    for (final e in errors.take(12)) {
      print('  $e');
    }
    for (final b in bad.take(40)) {
      print('НЕ СОШЛОСЬ $b');
    }
    expect(bad, isEmpty);
    expect(errors, isEmpty);
  });
}
