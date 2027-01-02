import 'dart:async';

import 'package:flutter/material.dart';

import '../build_info.dart';
import '../models/session_model.dart';
import '../services/gateway_api.dart';
import '../services/payment_terminal_service.dart';
import '../theme/app_colors.dart';
import '../utils/money.dart';

/// Вернуть гостю деньги по чеку, который уже вернули или отменили (SaaS):
/// онлайн-оплату возвращает банк, карту — связанный с кассой терминал.
/// Раньше и то и другое делали в стороне от кассы, и гостя забывали.
class RefundMoney {
  RefundMoney._();

  /// Тесты подменяют сервер.
  static Future<Map<String, dynamic>> Function(Map<String, dynamic> body) ask =
      (body) => GatewayApi.post('onlineRefund', body, const Duration(seconds: 90));

  static double _r2(double v) => (v * 100).round() / 100;

  /// Платил ли гость через банк онлайн-оплаты: со своего телефона или по QR
  /// с экрана кассы.
  static bool hasOnline(SessionModel s) => kSaasMode && (s.guestPaidTotal > 0.004 || (s.paymentTerminal > 0.004 && s.terminalBank.contains('QR')));

  /// Терминал, который умеет вернуть деньги по команде кассы.
  static NetworkTerminalService? get terminal {
    final t = paymentTerminalService;
    return kSaasMode && t is NetworkTerminalService && t.isAvailable ? t : null;
  }

  /// Всё, что можно вернуть отсюда. Ошибки показывает сам.
  static Future<void> run(BuildContext context, SessionModel s, {bool card = true}) async {
    var online = 0.0;
    if (hasOnline(s)) online = await returnOnline(context, s);
    if (!card || !context.mounted) return;
    final rest = _r2(s.paymentTerminal + s.paymentCard - (online > s.paymentTerminal ? s.paymentTerminal : online));
    await cardBack(context, rest);
  }

  /// Возврат на карту через связанный терминал; не связан — ничего.
  static Future<void> cardBack(BuildContext context, double rest) async {
    final t = terminal;
    if (rest < 0.01 || t == null) return;
    final ok = await showDialog<bool>(
      context: context,
      builder: (ctx) => AlertDialog(
        scrollable: true,
        title: Text('Вернуть ${rub(rest)} на карту?'),
        content: const Text('Терминал попросит приложить ту же карту, которой платили.'),
        actions: [
          TextButton(onPressed: () => Navigator.pop(ctx, false), child: const Text('Уже вернули')),
          FilledButton(key: const Key('refund-terminal'), onPressed: () => Navigator.pop(ctx, true), child: const Text('Вернуть на терминале')),
        ],
      ),
    );
    if (ok != true || !context.mounted) return;
    final r = await t.refund(rest, context: context);
    if (!context.mounted) return;
    await _say(context, r.success ? 'Деньги вернулись на карту' : 'Терминал не вернул деньги',
        [Text(r.success ? '${rub(rest)}${r.maskedCardNumber == null ? '' : ', карта ${r.maskedCardNumber}'}.' : '${r.errorMessage}. Верните ${rub(rest)} на самом терминале.')]);
  }

  /// Просит банк вернуть онлайн-оплату. → сколько её было по этому чеку.
  static Future<double> returnOnline(BuildContext context, SessionModel s) async =>
      (await bankBack(context, {'sessionId': s.id}, paid: s.guestPaidTotal, left: 'Чек уже возвращён, осталось вернуть деньги.')).$1;

  /// То же по любому платежу: [what] — чек или бронь. → сколько было и
  /// принял ли банк возврат (false — можно попробовать ещё раз).
  static Future<(double, bool)> bankBack(BuildContext context, Map<String, dynamic> what,
      {required double paid, required String left}) async {
    while (true) {
      final nav = Navigator.of(context, rootNavigator: true);
      var open = true;
      unawaited(showDialog<void>(
        context: context,
        barrierDismissible: false,
        builder: (_) => const PopScope(
          canPop: false,
          child: AlertDialog(
            content: Row(children: [
              SizedBox(width: 24, height: 24, child: CircularProgressIndicator(strokeWidth: 2.5)),
              SizedBox(width: 16),
              Expanded(child: Text('Прошу банк вернуть деньги гостю')),
            ]),
          ),
        ),
      ).whenComplete(() => open = false));
      List<Map<String, dynamic>> list = const [];
      String? error;
      try {
        final r = await ask({...what, 'action': 'refund'});
        list = [for (final p in (r['payments'] as List? ?? const [])) Map<String, dynamic>.from(p as Map)];
      } catch (e) {
        error = e is GatewayException ? e.message : 'Нет связи с сервером';
      }
      if (open && nav.mounted) nav.pop();
      if (!context.mounted) return (paid, false);
      final total = error == null ? _r2(list.fold(0.0, (a, p) => a + _sum(p))) : paid;
      if (error == null && list.isEmpty) return (paid, true); // аванс, принятый кассой: его возвращают как приняли
      final bad = error != null || list.any((p) => const {'failed', 'unsure'}.contains(p['status']));
      final again = await _say(
        context,
        error != null || bad ? 'Онлайн-оплата не вернулась' : list.every((p) => p['status'] == 'manual') ? 'Верните в кабинете банка' : 'Деньги возвращаются гостю',
        [
          if (error != null) Text('$error. $left'),
          for (final p in list) _line(p),
        ],
        retry: bad,
      );
      if (again != true || !context.mounted) return (total, !bad);
    }
  }

  static double _sum(Map<String, dynamic> p) => (p['amount'] as num?)?.toDouble() ?? 0;

  static Widget _line(Map<String, dynamic> p) {
    final (icon, color, text) = switch (p['status']) {
      'done' => (Icons.check_circle_rounded, AppColors.success, 'вернулись туда, откуда гость платил'),
      'progress' => (Icons.schedule_rounded, AppColors.success, 'банк принял возврат, деньги в пути'),
      'manual' => (Icons.open_in_new_rounded, AppColors.warning, '${p['message'] ?? 'верните в кабинете банка'}'),
      _ => (Icons.error_rounded, AppColors.danger, '${p['message'] ?? 'банк возврат не провёл'}'),
    };
    return Padding(
      padding: const EdgeInsets.symmetric(vertical: 6),
      child: Row(crossAxisAlignment: CrossAxisAlignment.start, children: [
        Icon(icon, color: color, size: 22),
        const SizedBox(width: 10),
        Expanded(child: Text('${rub(_sum(p))}, ${p['bank'] ?? 'банк'}: $text')),
      ]),
    );
  }

  static Future<bool?> _say(BuildContext context, String title, List<Widget> lines, {bool retry = false}) => showDialog<bool>(
        context: context,
        builder: (ctx) => AlertDialog(
          scrollable: true,
          title: Text(title),
          content: Column(mainAxisSize: MainAxisSize.min, crossAxisAlignment: CrossAxisAlignment.start, children: lines),
          actions: [
            if (retry) TextButton(key: const Key('refund-again'), onPressed: () => Navigator.pop(ctx, true), child: const Text('Ещё раз')),
            FilledButton(onPressed: () => Navigator.pop(ctx, false), child: const Text('Понятно')),
          ],
        ),
      );
}

/// «Сверка итогов» — банк ждёт её от терминала раз в день. Раньше её искали
/// в меню терминала, теперь она рядом с закрытием смены.
class TerminalSettleButton extends StatefulWidget {
  const TerminalSettleButton({super.key});

  @override
  State<TerminalSettleButton> createState() => _TerminalSettleButtonState();
}

class _TerminalSettleButtonState extends State<TerminalSettleButton> {
  bool _busy = false;
  bool? _ok;
  String _text = '';

  Future<void> _run() async {
    final t = RefundMoney.terminal;
    if (t == null) return;
    setState(() => _busy = true);
    final r = await t.settle();
    if (!mounted) return;
    setState(() {
      _busy = false;
      _ok = r.ok;
      _text = r.text;
    });
  }

  @override
  Widget build(BuildContext context) {
    if (RefundMoney.terminal == null) return const SizedBox.shrink();
    return Column(crossAxisAlignment: CrossAxisAlignment.stretch, children: [
      OutlinedButton.icon(
        key: const Key('terminal-settle'),
        onPressed: _busy ? null : _run,
        icon: _busy
            ? const SizedBox(width: 18, height: 18, child: CircularProgressIndicator(strokeWidth: 2.2))
            : Icon(_ok == true ? Icons.check_circle_rounded : Icons.credit_score_rounded, size: 20, color: _ok == true ? AppColors.success : null),
        label: Text(_busy ? 'Терминал сверяет итоги' : 'Сверка итогов на терминале'),
      ),
      if (_text.isNotEmpty)
        Padding(
          padding: const EdgeInsets.only(top: 6),
          child: Text(_text, style: TextStyle(fontSize: 13.5, height: 1.35, color: _ok == true ? AppColors.success : AppColors.danger)),
        ),
    ]);
  }
}
