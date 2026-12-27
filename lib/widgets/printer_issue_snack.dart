import 'dart:async';

import 'package:flutter/foundation.dart' show kIsWeb;
import 'package:flutter/material.dart';

import '../screens/admin/integrations_settings_screen.dart';
import '../services/app_lock.dart';
import '../theme/app_colors.dart';
import '../utils/constants.dart';
import '../utils/human_error.dart';

/// Айфон сам к принтеру не подключается.
const kWebPrintHelp = 'Айфон печатает через кассу заведения. На ней: Админ → «Раздача с этого устройства» → печать';

/// Принтера нет — что сказать.
String noPrinterText([String rest = '']) => kIsWeb ? '$kWebPrintHelp$rest' : 'Чековый принтер не подключён: Админ → «Интеграции»$rest';

/// Короткое сообщение о проблеме с принтером (SaaS): что случилось — в две
/// строки, подробности и «Напечатать ещё раз» — в окне «Что делать».
///
/// Сообщение живёт дольше экрана, который его показал: оплата закрывается
/// сразу, а сообщение остаётся в зале. Поэтому окно открывается от главного
/// навигатора кассы, а не от [context] — тот к нажатию уже закрыт.
///
/// [setup] — принтер ещё не подключён: шаги ведут в настройки.
/// [retry] — напечатать то же самое ещё раз; ошибка печати — исключением.
void showPrinterIssue(
  BuildContext context,
  String title, {
  String? detail,
  bool setup = false,
  Future<void> Function()? retry,
}) {
  final messenger = ScaffoldMessenger.maybeOf(context);
  final nav = Navigator.maybeOf(context, rootNavigator: true);
  if (messenger == null || nav == null) return;
  if (kIsWeb && setup) detail = kWebPrintHelp;
  void open() {
    messenger.hideCurrentSnackBar();
    if (nav.mounted) unawaited(showPrinterHelp(nav.context, title: title, detail: detail, setup: setup, retry: retry));
  }

  final short = shortPrinterDetail(detail);
  messenger.hideCurrentSnackBar();
  messenger.showSnackBar(SnackBar(
    behavior: SnackBarBehavior.floating,
    duration: const Duration(seconds: 8),
    // Нажимают и на сам текст, а не только на «Что делать».
    content: GestureDetector(
      behavior: HitTestBehavior.opaque,
      onTap: open,
      child: Row(children: [
        const Icon(Icons.print_disabled_outlined, size: 20, color: Colors.white70),
        const SizedBox(width: 10),
        Expanded(
          child: Column(mainAxisSize: MainAxisSize.min, crossAxisAlignment: CrossAxisAlignment.start, children: [
            Text(title, maxLines: 2, overflow: TextOverflow.ellipsis, style: const TextStyle(height: 1.25, fontWeight: FontWeight.w600)),
            if (short.isNotEmpty) Text(short, maxLines: 2, overflow: TextOverflow.ellipsis, style: const TextStyle(height: 1.25, fontSize: 13)),
          ]),
        ),
      ]),
    ),
    action: SnackBarAction(label: 'Что делать', onPressed: open),
  ));
}

/// Причина для маленького сообщения: первая мысль, без адреса и порта —
/// «Принтер 192.168.0.250 не отвечает — по этому…» → «Принтер не отвечает».
String shortPrinterDetail(String? detail) {
  var s = (detail ?? '').replaceAll(RegExp(r'\s*\b\d{1,3}(\.\d{1,3}){3}(:\d+)?\b'), '').trim();
  if (s.contains('Админ → ')) return s;
  final cut = RegExp(r'( — |\. )').firstMatch(s);
  if (cut != null) s = s.substring(0, cut.start);
  return s;
}

/// Окно «Что делать»: причина целиком, шаги, «Напечатать ещё раз».
Future<void> showPrinterHelp(
  BuildContext context, {
  String title = 'Чек не напечатался',
  String? detail,
  bool setup = false,
  Future<void> Function()? retry,
}) =>
    showModalBottomSheet<void>(
      context: context,
      useRootNavigator: true,
      useSafeArea: true,
      isScrollControlled: true,
      showDragHandle: true,
      builder: (_) => _PrinterHelp(title: title, detail: detail ?? '', setup: setup, retry: retry),
    );

class _PrinterHelp extends StatefulWidget {
  final String title, detail;
  final bool setup;
  final Future<void> Function()? retry;
  const _PrinterHelp({required this.title, required this.detail, required this.setup, this.retry});

  @override
  State<_PrinterHelp> createState() => _PrinterHelpState();
}

class _PrinterHelpState extends State<_PrinterHelp> {
  late String _why = widget.detail;
  bool _busy = false, _done = false;

  bool get _admin => AppLock.instance.employee?.role == AppConstants.roleAdmin;

  List<String> get _steps => kIsWeb
      ? const [
          'Айфон печатает через кассу заведения на Android или Windows. Проверьте, что она включена и на ней открыт ZalPOS.',
          'На ней: Админ → «Раздача с этого устройства» → включите печать.',
          'Проверьте на ней бумагу и «Тестовую печать»: Админ → «Интеграции» → «Чековый принтер».',
        ]
      : widget.setup
      ? const [
          'Включите принтер и подключите его к той же сети Wi-Fi, что и касса (или по Bluetooth, USB).',
          'Администратор: Админ → «Интеграции» → «Чековый принтер». Принтер кухни или бара — там же, «Принтеры цехов».',
          'Нажмите «Найти в сети», выберите принтер и напечатайте пробную страницу.',
        ]
      : const [
          'Проверьте бумагу и закрыта ли крышка принтера.',
          'Принтер включён, лампочка горит ровно и не мигает.',
          'Принтер и касса в одной сети Wi-Fi. Bluetooth или USB — принтер рядом, кабель на месте.',
          'Не помогло — администратор: Админ → «Интеграции» → «Чековый принтер» → «Тестовая печать».',
        ];

  Future<void> _again() async {
    setState(() => _busy = true);
    String? problem;
    try {
      await widget.retry!().timeout(const Duration(seconds: 20),
          onTimeout: () => throw 'Принтер не ответил за 20 секунд. Проверьте бумагу, питание и связь');
    } catch (e) {
      problem = humanError(e);
    }
    if (!mounted) return;
    setState(() {
      _busy = false;
      _done = problem == null;
      if (problem != null) _why = problem;
    });
  }

  void _settings() {
    final nav = Navigator.of(context);
    nav.pop();
    nav.push(MaterialPageRoute<void>(builder: (_) => const IntegrationsSettingsScreen()));
  }

  @override
  Widget build(BuildContext context) {
    final tone = _done ? AppColors.success : AppColors.warning;
    return SingleChildScrollView(
      padding: const EdgeInsets.fromLTRB(20, 0, 20, 20),
      child: Column(mainAxisSize: MainAxisSize.min, crossAxisAlignment: CrossAxisAlignment.stretch, children: [
        Row(children: [
          Container(
            width: 44,
            height: 44,
            decoration: BoxDecoration(shape: BoxShape.circle, color: AppColors.wash(tone, 0.14)),
            child: Icon(_done ? Icons.check_rounded : Icons.print_disabled_outlined, color: tone, size: 22),
          ),
          const SizedBox(width: 14),
          Expanded(
            child: Text(_done ? 'Напечатано' : widget.title,
                style: TextStyle(fontSize: 20, fontWeight: FontWeight.w700, height: 1.2, color: AppColors.textPrimary)),
          ),
        ]),
        if (!_done && _why.isNotEmpty) ...[
          const SizedBox(height: 14),
          Container(
            padding: const EdgeInsets.all(14),
            decoration: BoxDecoration(
              color: AppColors.surface,
              borderRadius: BorderRadius.circular(14),
              border: Border.all(color: AppColors.border),
            ),
            child: Text(_why, style: TextStyle(height: 1.4, color: AppColors.textPrimary)),
          ),
        ],
        if (!_done) ...[
          const SizedBox(height: 18),
          for (final (i, s) in _steps.indexed)
            Padding(
              padding: const EdgeInsets.only(bottom: 12),
              child: Row(crossAxisAlignment: CrossAxisAlignment.start, children: [
                SizedBox(
                  width: 26,
                  child: Text('${i + 1}',
                      style: TextStyle(fontWeight: FontWeight.w700, height: 1.4, color: AppColors.accent)),
                ),
                Expanded(child: Text(s, style: TextStyle(height: 1.4, color: AppColors.textMuted))),
              ]),
            ),
        ],
        const SizedBox(height: 10),
        if (widget.retry != null && !_done) ...[
          FilledButton.icon(
            key: const ValueKey('printer-again'),
            onPressed: _busy ? null : _again,
            icon: _busy
                ? const SizedBox(width: 18, height: 18, child: CircularProgressIndicator(strokeWidth: 2))
                : const Icon(Icons.print_outlined, size: 20),
            label: Text(_busy ? 'Печатаем…' : 'Напечатать ещё раз'),
          ),
          const SizedBox(height: 8),
        ],
        if (_admin && !_done) ...[
          OutlinedButton.icon(
            key: const ValueKey('printer-settings'),
            onPressed: _busy ? null : _settings,
            icon: const Icon(Icons.tune_rounded, size: 20),
            label: const Text('Настройки принтера'),
          ),
          const SizedBox(height: 8),
        ],
        TextButton(onPressed: () => Navigator.of(context).pop(), child: Text(_done ? 'Готово' : 'Закрыть')),
      ]),
    );
  }
}
