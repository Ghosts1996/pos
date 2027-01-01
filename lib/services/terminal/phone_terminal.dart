import 'dart:async';
import 'dart:convert';

import 'package:cloud_firestore/cloud_firestore.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:url_launcher/url_launcher.dart';

import '../../models/terminal_bank.dart';
import '../../theme/app_colors.dart';
import '../../utils/money.dart';
import '../app_lock.dart';
import '../camera_app_launcher.dart' show launchInstalledApp;
import '../demo_gate.dart' show appNavigatorKey;
import '../device_hub.dart';
import '../device_name.dart';
import '../notification_service.dart';
import '../payment_terminal_service.dart';

/// Приложение банка, которое превращает телефон в терминал: гость
/// прикладывает карту прямо к телефону.
class PhoneTerminalApp {
  final String id, name, androidPackage, bankId;
  const PhoneTerminalApp(this.id, this.name, this.androidPackage, this.bankId);

  static const otherId = 'other';

  /// Названия и пакеты — со страниц приложений в RuStore.
  static const all = <PhoneTerminalApp>[
    PhoneTerminalApp('tbank', 'Pay to phone', 'ru.tinkoff.posterminal', 'tbank'),
    PhoneTerminalApp('vtb', 'ВТБ SoftPos', 'ru.m4bank.softpos.vtbpos', 'vtb'),
    PhoneTerminalApp('alfa', 'AlfaPOS', 'ru.m4bank.softpos.alfaru', 'alfa'),
    PhoneTerminalApp('raif', 'Райффайзен Мобильный Эквайринг', 'ru.m4bank.softpos.raiffeisen', 'raif'),
    PhoneTerminalApp('psb', 'ПСБ Бизнес Пэй', 'ru.psbank.msb.softpos', 'psb'),
    PhoneTerminalApp('rshb', 'РСХБ-SoftPOS', 'ru.m4bank.softpos.rshb', 'rshb'),
    PhoneTerminalApp('rsb', 'РСБ Softpos', 'ru.m4bank.rsbmpos', 'rsb'),
    PhoneTerminalApp('modul', 'ModulPay', 'ru.modulbank.modulpay', 'modul'),
    PhoneTerminalApp('2can', '2can SoftPOS', 'com.tap2go.softpos', ''),
    PhoneTerminalApp('joinpay', 'JoinPAY SoftPOS', 'com.mst.retail', ''),
  ];

  static PhoneTerminalApp? byId(String id) => all.where((a) => a.id == id).firstOrNull;

  /// Кнопка в настройках: банк понятнее названия приложения.
  String get chip => bankId.isEmpty ? name : '${TerminalBank.label(bankId)}: $name';

  /// Банк для чека и отчёта; у приложений без банка — их название.
  String get bank => bankId.isEmpty ? name : TerminalBank.label(bankId);

  /// Из настроек заведения. Другое приложение — название и ссылка из RuStore.
  static PhoneTerminalApp? fromSettings(Map<String, dynamic> d) {
    final id = '${d['terminalPhoneApp'] ?? ''}';
    if (id != otherId) return byId(id);
    final name = '${d['terminalPhoneName'] ?? ''}'.trim();
    return name.isEmpty ? null : PhoneTerminalApp(otherId, name, packageOf('${d['terminalPhoneLink'] ?? ''}') ?? '', '');
  }

  /// Пакет из ссылки магазина (RuStore, Google Play) или вписанный как есть.
  static String? packageOf(String text) {
    final s = text.trim();
    final m = RegExp(r'(?:/app/|[?&]id=)([A-Za-z][\w.]+)').firstMatch(s);
    final pkg = m?.group(1) ?? s;
    return RegExp(r'^[A-Za-z]\w*(\.[A-Za-z]\w*)+$').hasMatch(pkg) && pkg.length <= 120 ? pkg : null;
  }
}

/// Терминал в телефоне. Банки не открывают чужим программам обмен с этими
/// приложениями (описание выдают партнёрам по запросу), поэтому честно:
/// касса открывает приложение и держит сумму на виду, набирает её кассир, и
/// он же отвечает, прошла ли оплата. С кассы без такого приложения сумма
/// уходит на телефон, который принимает карты ([DeviceHub]).
class PhoneTerminalService implements PaymentTerminalService {
  final PhoneTerminalApp? app;
  const PhoneTerminalService(this.app);

  @override
  bool get isAvailable => app != null;

  static const _prefMode = 'zal_phone_terminal';
  static const _prefOpen = 'zal_phone_pay';
  static const _noteId = 771204;

  /// `here` — карты принимает этот телефон, `far` — другой, пусто — не решали.
  static String mode = '';
  static bool get here => mode == 'here';

  static Future<void> load() async => mode = (await SharedPreferences.getInstance()).getString(_prefMode) ?? '';
  static Future<void> setMode(String v) async {
    mode = v;
    await (await SharedPreferences.getInstance()).setString(_prefMode, v);
  }

  /// Может ли это устройство открыть приложение банка.
  static bool get canOpen => debugCanOpen ?? (!kIsWeb && defaultTargetPlatform == TargetPlatform.android);
  @visibleForTesting
  static bool? debugCanOpen;

  @override
  Future<TerminalPaymentResult> pay(double amount, {BuildContext? context}) async {
    final a = app;
    if (a == null) return const TerminalPaymentResult.failure('не выбрано приложение банка в настройках терминала');
    if (context == null) return const TerminalPaymentResult.failure('откройте экран оплаты');
    await load();
    if (!context.mounted) return const TerminalPaymentResult.failure('экран оплаты закрыт');
    final before = await _unanswered(a, (amount * 100).round(), context);
    if (before != null) return before;
    var far = !canOpen || mode == 'far', byHand = false;
    while (true) {
      if (!context.mounted) return const TerminalPaymentResult.failure('экран оплаты закрыт');
      if (!far) {
        final got = await _ask(context, a, amount, byHand: byHand, keep: true);
        if (got != _Answer.far) return _result(a, got);
        far = true;
        continue;
      }
      final r = await HubTerminalService(phoneApp: a.name).pay(amount, context: context);
      if (r.success && canOpen && !here) await setMode('far');
      if (r.errorMessage != HubTerminalService.nobodyPhone || !context.mounted) return r;
      final next = await _nobody(context, a);
      if (next == null) return const TerminalPaymentResult.failure('отменено сотрудником');
      if (!next) {
        far = false;
        byHand = true;
      }
    }
  }

  static TerminalPaymentResult _result(PhoneTerminalApp a, _Answer? got) => got == _Answer.paid
      ? TerminalPaymentResult.success(bank: a.bank)
      : TerminalPaymentResult.failure(got == _Answer.declined ? 'оплата в приложении ${a.name} не прошла' : 'отменено сотрудником');

  static Future<_Answer?> _ask(BuildContext context, PhoneTerminalApp a, double amount, {bool byHand = false, bool keep = false, bool other = true}) async {
    final got = await showDialog<_Answer>(
      context: context,
      barrierDismissible: false,
      builder: (_) => _PhonePayDialog(app: a, amount: amount, byHand: byHand || a.androidPackage.isEmpty || !canOpen, keep: keep, other: other),
    );
    unawaited(NotificationService.instance.cancel(_noteId).catchError((Object _) {}));
    if (keep) await (await SharedPreferences.getInstance()).remove(_prefOpen);
    return got;
  }

  /// Телефон с приложением не ответил: true — ещё раз, false — наберём сами.
  static Future<bool?> _nobody(BuildContext context, PhoneTerminalApp a) => showDialog<bool>(
        context: context,
        barrierDismissible: false,
        builder: (ctx) => AlertDialog(
          scrollable: true,
          title: const Text('Телефон не ответил'),
          content: Text('Откройте кассу на телефоне, где стоит ${a.name}. В «Интеграциях», раздел «Терминал оплаты», '
              'на нём должно быть включено «Этот телефон принимает карты». Деньги не списаны.'),
          actions: [
            TextButton(onPressed: () => Navigator.pop(ctx), child: const Text('Отмена')),
            TextButton(onPressed: () => Navigator.pop(ctx, false), child: const Text('Набрать сумму самому')),
            FilledButton(onPressed: () => Navigator.pop(ctx, true), child: const Text('Ещё раз')),
          ],
        ),
      );

  /// Кассу закрыли, пока гость прикладывал карту: прежде чем брать второй
  /// раз, спрашиваем, чем кончилось.
  static Future<TerminalPaymentResult?> _unanswered(PhoneTerminalApp a, int kop, BuildContext context) async {
    final p = await SharedPreferences.getInstance();
    final raw = p.getString(_prefOpen);
    if (raw == null) return null;
    final m = jsonDecode(raw) as Map<String, dynamic>;
    final was = (m['kop'] as num).toInt();
    final old = DateTime.now().millisecondsSinceEpoch - (m['at'] as num).toInt() > const Duration(hours: 12).inMilliseconds;
    if (old || !context.mounted) {
      if (old) await p.remove(_prefOpen);
      return null;
    }
    final got = await showDialog<String>(
      context: context,
      barrierDismissible: false,
      builder: (ctx) => AlertDialog(
        scrollable: true,
        title: Text('Прошла ли оплата ${rub(was / 100)}?'),
        content: Text('Прошлый раз кассу закрыли раньше, чем вы ответили. Посмотрите последнюю оплату в приложении ${a.name}.'),
        actions: [
          TextButton(onPressed: () => Navigator.pop(ctx, 'no'), child: const Text('Не прошла')),
          TextButton(onPressed: () => Navigator.pop(ctx, 'other'), child: const Text('Прошла, за другой счёт')),
          if (was == kop) FilledButton(onPressed: () => Navigator.pop(ctx, 'mine'), child: const Text('Прошла, за этот счёт')),
        ],
      ),
    );
    if (got == null) return const TerminalPaymentResult.failure('отменено сотрудником');
    await p.remove(_prefOpen);
    return got == 'mine' ? TerminalPaymentResult.success(bank: a.bank) : null;
  }

  // ------------------------------------------------ просьба другой кассы

  static bool get _ready => debugReady ?? (AppLock.instance.employee != null && AppLock.instance.locked.value == null);
  @visibleForTesting
  static bool? debugReady;

  static BuildContext? get _ctx => appNavigatorKey.currentState?.overlay?.context;

  /// Другая касса просит принять карту. true — здесь нажали «Принять».
  static Future<bool> offer(DocumentReference<Map<String, dynamic>> ref, Map<String, dynamic> d) async {
    final kop = (d['kop'] as num?)?.toInt() ?? 0;
    final left = DeviceHub.ttl - DeviceHub.ageOf(d['createdAt']);
    if (kop <= 0 || left <= Duration.zero) return false;
    final sum = rub(kop / 100), from = '${d['text'] ?? ''}'.trim();
    unawaited(NotificationService.instance
        .showUrgent(id: _noteId, title: 'Примите карту: $sum', body: 'Откройте кассу и нажмите «Принять»')
        .catchError((Object _) {}));
    final end = DateTime.now().add(left);
    bool gone = false;
    BuildContext? open;
    void close() {
      final c = open;
      open = null;
      if (c != null && c.mounted) Navigator.of(c).pop(false);
    }

    final sub = ref.snapshots().listen((s) {
      if (s.data()?['status'] == 'new') return;
      gone = true;
      close();
    }, onError: (Object _) {});
    final timer = Timer(left, close);
    try {
      while (!gone && DateTime.now().isBefore(end)) {
        final ctx = _ctx;
        if (!_ready || ctx == null || !ctx.mounted) {
          await Future<void>.delayed(const Duration(milliseconds: 500));
          continue;
        }
        return await showDialog<bool>(
              context: ctx,
              barrierDismissible: false,
              builder: (c) {
                open = c;
                return AlertDialog(
                  scrollable: true,
                  title: const Text('Принять карту здесь?'),
                  content: Column(mainAxisSize: MainAxisSize.min, children: [
                    _Sum(kop / 100),
                    if (from.isNotEmpty) Text('Просит $from', textAlign: TextAlign.center),
                  ]),
                  actions: [
                    TextButton(
                        onPressed: () {
                          open = null;
                          Navigator.pop(c, false);
                        },
                        child: const Text('Не сейчас')),
                    FilledButton(
                        key: const Key('phone-accept'),
                        onPressed: () {
                          open = null;
                          Navigator.pop(c, true);
                        },
                        child: const Text('Принять')),
                  ],
                );
              },
            ) ??
            false;
      }
      return false;
    } finally {
      timer.cancel();
      unawaited(sub.cancel());
      unawaited(NotificationService.instance.cancel(_noteId).catchError((Object _) {}));
    }
  }

  /// Приняли просьбу — проводим здесь; «другой телефон» уже не предлагаем.
  Future<TerminalPaymentResult> accept(double amount) async {
    final ctx = _ctx, a = app;
    if (a == null || ctx == null || !ctx.mounted) return const TerminalPaymentResult.failure('касса на телефоне закрыта');
    return _result(a, await _ask(ctx, a, amount, other: false));
  }

  /// Подпись кассы, которая просит, — видна на телефоне.
  static Future<String> who() async {
    try {
      return await DeviceName.label();
    } catch (_) {
      return '';
    }
  }

  static Future<void> _remember(double amount) async => (await SharedPreferences.getInstance())
      .setString(_prefOpen, jsonEncode({'kop': (amount * 100).round(), 'at': DateTime.now().millisecondsSinceEpoch}));
}

enum _Answer { paid, declined, far }

class _Sum extends StatelessWidget {
  const _Sum(this.amount);
  final double amount;

  @override
  Widget build(BuildContext context) => Padding(
        padding: const EdgeInsets.symmetric(vertical: 10),
        child: FittedBox(
          child: Text(rub(amount),
              key: const Key('phone-sum'),
              style: const TextStyle(fontSize: 44, fontWeight: FontWeight.w800, fontFeatures: [FontFeature.tabularFigures()])),
        ),
      );
}

class _PhonePayDialog extends StatefulWidget {
  const _PhonePayDialog({required this.app, required this.amount, required this.byHand, required this.keep, required this.other});
  final PhoneTerminalApp app;
  final double amount;

  /// Приложение открывает человек: его нет на этом устройстве или нет ссылки.
  final bool byHand;
  final bool keep, other;

  @override
  State<_PhonePayDialog> createState() => _PhonePayDialogState();
}

class _PhonePayDialogState extends State<_PhonePayDialog> {
  late bool _opened = widget.byHand;
  bool _missing = false, _busy = false;

  @override
  void initState() {
    super.initState();
    // Этот телефон уже принимал карты — открываем сразу, без лишнего нажатия.
    if (!widget.byHand && PhoneTerminalService.here) WidgetsBinding.instance.addPostFrameCallback((_) => _open());
  }

  Future<void> _open() async {
    if (_busy) return;
    setState(() => _busy = true);
    final kop = (widget.amount * 100).round();
    final plain = '${kop ~/ 100}${kop % 100 == 0 ? '' : ',${(kop % 100).toString().padLeft(2, '0')}'}';
    try {
      await Clipboard.setData(ClipboardData(text: plain));
    } catch (_) {}
    unawaited(NotificationService.instance
        .showUrgent(
            id: PhoneTerminalService._noteId, title: 'Наберите ${rub(widget.amount)}', body: '${widget.app.name}. После оплаты вернитесь в кассу')
        .catchError((Object _) {}));
    if (widget.keep) await PhoneTerminalService._remember(widget.amount);
    final ok = await launchInstalledApp(widget.app.androidPackage);
    if (!ok && !_opened && widget.keep) await (await SharedPreferences.getInstance()).remove(PhoneTerminalService._prefOpen);
    if (!mounted) return;
    setState(() {
      _busy = false;
      _missing = !ok;
      _opened = _opened || ok;
    });
  }

  Future<void> _install() async {
    try {
      await launchUrl(Uri.parse('https://www.rustore.ru/catalog/app/${widget.app.androidPackage}'), mode: LaunchMode.externalApplication);
    } catch (_) {}
    if (mounted) setState(() => _missing = false);
  }

  Future<void> _paid() async {
    if (!widget.byHand && !PhoneTerminalService.here) await PhoneTerminalService.setMode('here');
    if (mounted) Navigator.pop(context, _Answer.paid);
  }

  @override
  Widget build(BuildContext context) {
    final name = widget.app.name;
    final text = _missing
        ? '$name на этом устройстве не найден. Установите его и войдите или примите карту на другом телефоне.'
        : widget.byHand
            ? 'Откройте $name, наберите эту сумму и дайте гостю приложить карту.'
            : _opened
                ? 'Что показал $name?'
                : 'Касса откроет $name. Наберите в нём эту сумму: она скопирована и останется в уведомлении.';
    Widget wide(Widget b) => Padding(padding: const EdgeInsets.only(top: 8), child: SizedBox(width: double.infinity, child: b));
    return PopScope(
      canPop: false,
      child: AlertDialog(
        scrollable: true,
        title: Text(_opened && !_missing && !widget.byHand ? 'Оплата прошла?' : 'Примите карту телефоном'),
        content: Column(mainAxisSize: MainAxisSize.min, children: [
          _Sum(widget.amount),
          Text(text, textAlign: TextAlign.center, style: TextStyle(fontSize: 15, height: 1.4, color: AppColors.textMuted)),
          const SizedBox(height: 8),
          if (_missing) ...[
            wide(FilledButton(onPressed: _install, child: const Text('Установить из RuStore'))),
            wide(TextButton(onPressed: _busy ? null : _open, child: const Text('Уже установлен, открыть'))),
          ] else if (_opened) ...[
            wide(FilledButton(key: const Key('phone-paid'), onPressed: _paid, child: const Text('Оплата прошла'))),
            wide(OutlinedButton(
                key: const Key('phone-declined'), onPressed: () => Navigator.pop(context, _Answer.declined), child: const Text('Не прошла'))),
            if (!widget.byHand) wide(TextButton(onPressed: _busy ? null : _open, child: Text('Открыть $name ещё раз', textAlign: TextAlign.center))),
          ] else
            wide(FilledButton(key: const Key('phone-open'), onPressed: _busy ? null : _open, child: Text('Открыть $name', textAlign: TextAlign.center))),
          if (!_opened || _missing) ...[
            if (widget.other)
              wide(TextButton(
                  key: const Key('phone-far'), onPressed: () => Navigator.pop(context, _Answer.far), child: const Text('Принять на другом телефоне'))),
            wide(TextButton(onPressed: () => Navigator.pop(context), child: const Text('Отмена'))),
          ],
        ]),
      ),
    );
  }
}
