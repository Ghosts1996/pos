import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';

import '../models/client_models.dart';
import '../services/app_lock.dart';
import '../services/app_scope.dart';
import '../services/firestore_service.dart';
import '../services/pin_guard.dart';
import '../services/wallet_service.dart';
import '../theme/app_colors.dart';
import '../theme/app_theme.dart';
import '../utils/human_error.dart';
import 'data_wait.dart';

/// Карточки и окна «Депозиты и долги» кассы (SaaS). Стиль — как админка:
/// бумага, тонкие рамки, крупные цифры антиквой, латунь для депозита и
/// медь для долга, без кричащих красных плашек.

/// Крупная сумма кассы: Onest, плотный, цифры одной ширины.
TextStyle walletAmountStyle(double size, {Color? color}) => TextStyle(
      fontFamily: AppFonts.sans,
      fontSize: size,
      fontWeight: FontWeight.w700,
      letterSpacing: -0.4,
      height: 1.1,
      color: color ?? AppColors.textPrimary,
      fontFeatures: const [FontFeature.tabularFigures()],
    );

/// Цвет долга — тёплая медь (не тревожный красный: долг — договорённость).
Color get walletDebtColor => AppColors.copper;

/// Цвет депозита — латунь.
Color get walletDepositColor => AppColors.brass;

/// Один показатель: подпись капителью и сумма антиквой.
class WalletMetric extends StatelessWidget {
  final String label;
  final double amount;
  final Color color;
  final String? note;
  final IconData icon;
  const WalletMetric({super.key, required this.label, required this.amount, required this.color, required this.icon, this.note});

  @override
  Widget build(BuildContext context) {
    final muted = amount <= 0.004;
    return Container(
      padding: const EdgeInsets.fromLTRB(16, 14, 16, 14),
      decoration: BoxDecoration(
        color: Color.alphaBlend(color.withValues(alpha: muted ? 0.03 : (AppColors.isLight ? 0.07 : 0.10)), AppColors.surface),
        borderRadius: BorderRadius.circular(22),
        border: Border.all(color: (muted ? AppColors.border : color.withValues(alpha: 0.45)), width: 0.8),
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        mainAxisSize: MainAxisSize.min,
        children: [
          Row(children: [
            Icon(icon, size: 16, color: muted ? AppColors.textMuted : color),
            const SizedBox(width: 6),
            Flexible(
              child: Text(label.toUpperCase(),
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                  style: AppFonts.overline.copyWith(color: muted ? AppColors.textMuted : color)),
            ),
          ]),
          const SizedBox(height: 6),
          FittedBox(
            fit: BoxFit.scaleDown,
            alignment: Alignment.centerLeft,
            // Суммы — гротеском: у антиквы «1» похожа на «I».
            child: Text(walletRub(amount), style: walletAmountStyle(28, color: muted ? AppColors.textMuted : AppColors.textPrimary)),
          ),
          if (note != null && note!.isNotEmpty) ...[
            const SizedBox(height: 4),
            Text(note!, maxLines: 2, overflow: TextOverflow.ellipsis, style: TextStyle(fontSize: 12.5, color: AppColors.textMuted, height: 1.25)),
          ],
        ],
      ),
    );
  }
}

/// Пара «Депозит · Долг» — рядом на широком экране, друг под другом на узком.
class WalletBalances extends StatelessWidget {
  final ClientProfile guest;
  const WalletBalances({super.key, required this.guest});

  @override
  Widget build(BuildContext context) {
    final limit = guest.debtLimit ?? WalletSettings.debtLimit;
    final dep = WalletMetric(
      label: 'Депозит',
      amount: guest.depositBalance,
      color: walletDepositColor,
      icon: Icons.account_balance_wallet_outlined,
      note: guest.depositBalance > 0.004 ? 'Можно оплатить счёт' : 'Пока не вносил',
    );
    final debt = WalletMetric(
      label: 'Долг',
      amount: guest.debtBalance,
      color: walletDebtColor,
      icon: Icons.history_edu_outlined,
      note: guest.debtBalance > 0.004
          ? 'с ${_dm(guest.debtSince)} · лимит ${walletRub(limit)}'
          : 'Лимит ${walletRub(limit)}${guest.debtLimit != null ? ' (свой)' : ''}',
    );
    return LayoutBuilder(builder: (context, box) {
      if (box.maxWidth < 360) {
        return Column(children: [dep, const SizedBox(height: 10), debt]);
      }
      return IntrinsicHeight(
        child: Row(crossAxisAlignment: CrossAxisAlignment.stretch, children: [
          Expanded(child: dep),
          const SizedBox(width: 10),
          Expanded(child: debt),
        ]),
      );
    });
  }
}

String _dm(DateTime? d) {
  if (d == null) return '—';
  return '${d.day.toString().padLeft(2, '0')}.${d.month.toString().padLeft(2, '0')}';
}

String _dmHm(DateTime d) =>
    '${_dm(d)} · ${d.hour.toString().padLeft(2, '0')}:${d.minute.toString().padLeft(2, '0')}';

/// Строка истории: значок в кружке, что произошло, детали, сумма со знаком.
class WalletOpTile extends StatelessWidget {
  final WalletOp op;
  const WalletOpTile({super.key, required this.op});

  @override
  Widget build(BuildContext context) {
    final color = op.isDebt ? walletDebtColor : walletDepositColor;
    final icon = switch (op.kind) {
      'deposit_in' => Icons.south_west_rounded,
      'deposit_spend' => Icons.restaurant_rounded,
      'deposit_refund' => Icons.north_east_rounded,
      'deposit_back' => Icons.undo_rounded,
      'debt_give' => Icons.history_edu_outlined,
      'debt_repay' => Icons.check_rounded,
      'debt_cancel' => Icons.undo_rounded,
      'debt_manual' => Icons.edit_note_rounded,
      'debt_writeoff' => Icons.remove_done_rounded,
      _ => Icons.circle_outlined,
    };
    // Для депозита «+» — пришло на депозит; для долга «+» — долг вырос.
    final sign = op.adds ? '+' : '−';
    final details = WalletService.describe(op);
    return Padding(
      padding: const EdgeInsets.symmetric(vertical: 10),
      child: Row(children: [
        Container(
          width: 36,
          height: 36,
          alignment: Alignment.center,
          decoration: BoxDecoration(shape: BoxShape.circle, color: color.withValues(alpha: AppColors.isLight ? 0.10 : 0.14)),
          child: Icon(icon, size: 18, color: color),
        ),
        const SizedBox(width: 12),
        Expanded(
          child: Column(crossAxisAlignment: CrossAxisAlignment.start, mainAxisSize: MainAxisSize.min, children: [
            Text(op.title, style: const TextStyle(fontSize: 14.5, fontWeight: FontWeight.w600)),
            const SizedBox(height: 2),
            Text([_dmHm(op.createdAt), if (details.isNotEmpty) details, if (op.note.isNotEmpty) op.note].join(' · '),
                maxLines: 2, overflow: TextOverflow.ellipsis, style: TextStyle(fontSize: 12.5, color: AppColors.textMuted)),
          ]),
        ),
        const SizedBox(width: 8),
        Text('$sign${walletRub(op.amount)}',
            style: TextStyle(fontSize: 15, fontWeight: FontWeight.w700, color: op.adds ? color : AppColors.textPrimary)),
      ]),
    );
  }
}

/// Итог окна ввода суммы.
class WalletAmountResult {
  final double amount;
  final String method;
  final String note;
  const WalletAmountResult(this.amount, this.method, [this.note = '']);
}

/// Окно «сумма + наличные/карта». На телефоне — лист снизу над клавиатурой.
Future<WalletAmountResult?> showWalletAmountDialog(
  BuildContext context, {
  required String title,
  required String subtitle,
  required String action,
  double? max,
  double? suggest,
  bool askMethod = true,
  String? noteLabel,
  List<double> quick = const [1000, 3000, 5000, 10000],
}) {
  return showModalBottomSheet<WalletAmountResult>(
    context: context,
    isScrollControlled: true,
    useSafeArea: true,
    backgroundColor: AppColors.surface,
    shape: const RoundedRectangleBorder(borderRadius: BorderRadius.vertical(top: Radius.circular(24))),
    builder: (ctx) => _AmountSheet(
      title: title,
      subtitle: subtitle,
      action: action,
      max: max,
      suggest: suggest,
      askMethod: askMethod,
      noteLabel: noteLabel,
      quick: quick,
    ),
  );
}

class _AmountSheet extends StatefulWidget {
  final String title;
  final String subtitle;
  final String action;
  final double? max;
  final double? suggest;
  final bool askMethod;
  final String? noteLabel;
  final List<double> quick;
  const _AmountSheet({
    this.noteLabel,
    required this.title,
    required this.subtitle,
    required this.action,
    this.max,
    this.suggest,
    required this.askMethod,
    required this.quick,
  });

  @override
  State<_AmountSheet> createState() => _AmountSheetState();
}

class _AmountSheetState extends State<_AmountSheet> {
  late final _ctrl = TextEditingController(text: widget.suggest == null || widget.suggest! <= 0 ? '' : _plain(widget.suggest!));
  final _note = TextEditingController();
  String _method = 'cash';
  String? _error;

  static String _plain(double v) => v == v.roundToDouble() ? v.toStringAsFixed(0) : v.toStringAsFixed(2).replaceAll('.', ',');

  @override
  void dispose() {
    _ctrl.dispose();
    _note.dispose();
    super.dispose();
  }

  void _done() {
    final v = WalletSettings.cleanMoney(_ctrl.text, fallback: -1);
    if (v <= 0) {
      setState(() => _error = 'Укажите сумму');
      return;
    }
    if (widget.max != null && v > widget.max! + 0.004) {
      setState(() => _error = 'Не больше ${walletRub(widget.max!)}');
      return;
    }
    Navigator.pop(context, WalletAmountResult(v, _method, _note.text.trim()));
  }

  @override
  Widget build(BuildContext context) {
    final quick = [
      if (widget.max != null && widget.max! > 0) widget.max!,
      for (final q in widget.quick)
        if (widget.max == null || q < widget.max! - 0.004) q,
    ];
    return Padding(
      padding: EdgeInsets.only(bottom: MediaQuery.of(context).viewInsets.bottom),
      child: SingleChildScrollView(
        padding: const EdgeInsets.fromLTRB(20, 12, 20, 20),
        child: Column(crossAxisAlignment: CrossAxisAlignment.stretch, mainAxisSize: MainAxisSize.min, children: [
          Center(
            child: Container(
              width: 40,
              height: 4,
              margin: const EdgeInsets.only(bottom: 16),
              decoration: BoxDecoration(color: AppColors.border, borderRadius: BorderRadius.circular(2)),
            ),
          ),
          Text(widget.title, style: AppFonts.display(26)),
          const SizedBox(height: 4),
          Text(widget.subtitle, style: TextStyle(fontSize: 13.5, color: AppColors.textMuted, height: 1.35)),
          const SizedBox(height: 16),
          TextField(
            controller: _ctrl,
            autofocus: true,
            keyboardType: const TextInputType.numberWithOptions(decimal: true),
            inputFormatters: [FilteringTextInputFormatter.allow(RegExp(r'[0-9.,\s]'))],
            onSubmitted: (_) => _done(),
            style: walletAmountStyle(28),
            decoration: InputDecoration(labelText: 'Сумма', suffixText: '₽', errorText: _error),
          ),
          if (quick.isNotEmpty) ...[
            const SizedBox(height: 10),
            Wrap(spacing: 8, runSpacing: 8, children: [
              for (final q in quick.toSet())
                ActionChip(
                  label: Text(widget.max != null && q == widget.max ? 'Всё · ${walletRub(q)}' : walletRub(q)),
                  onPressed: () => setState(() {
                    _ctrl.text = _plain(q);
                    _error = null;
                  }),
                ),
            ]),
          ],
          if (widget.noteLabel != null) ...[
            const SizedBox(height: 14),
            TextField(
              controller: _note,
              maxLength: 120,
              textCapitalization: TextCapitalization.sentences,
              decoration: InputDecoration(labelText: widget.noteLabel, counterText: ''),
            ),
          ],
          if (widget.askMethod) ...[
            const SizedBox(height: 16),
            SegmentedButton<String>(
              segments: const [
                ButtonSegment(value: 'cash', label: Text('Наличные'), icon: Icon(Icons.payments_outlined)),
                ButtonSegment(value: 'card', label: Text('Карта'), icon: Icon(Icons.credit_card)),
              ],
              selected: {_method},
              onSelectionChanged: (s) => setState(() => _method = s.first),
            ),
          ],
          const SizedBox(height: 18),
          FilledButton(
            onPressed: _done,
            style: FilledButton.styleFrom(minimumSize: const Size.fromHeight(52)),
            child: Text(widget.action),
          ),
        ]),
      ),
    );
  }
}

/// Подтвердить действие PIN-кодом администратора: в долг отдаёт только
/// администратор. Сам администратор PIN повторно не вводит. Возвращает имя
/// администратора или null.
Future<String?> confirmAdminForDebt(BuildContext context) async {
  final me = AppLock.instance.employee;
  if (me != null && me.role == 'admin') return me.name;
  final pin = TextEditingController();
  String? error;
  final name = await showDialog<String>(
    context: context,
    builder: (ctx) => StatefulBuilder(
      builder: (ctx, setLocal) {
        Future<void> check() async {
          final wait = await PinGuard.instance.remaining();
          if (wait > Duration.zero) {
            setLocal(() => error = '${PinGuard.lockedTitle(PinGuard.instance.fails)}. ${PinGuard.lockedHint(wait)}');
            return;
          }
          final admin = await FirestoreService().findByPin(pin.text.trim()).catchError((_) => null);
          if (admin == null || admin.role != 'admin') {
            final lock = await PinGuard.instance.failed('admin');
            final warn = PinGuard.warnText(PinGuard.instance.fails);
            setLocal(() => error = lock > Duration.zero
                ? 'Это не PIN администратора. Ввод заблокирован на ${PinGuard.waitText(lock)}'
                : 'Это не PIN администратора${warn == null ? '' : '. $warn'}');
            return;
          }
          unawaited(PinGuard.instance.succeeded());
          if (ctx.mounted) Navigator.pop(ctx, admin.name);
        }

        return AlertDialog(
          scrollable: true,
          title: const Text('В долг — только с администратором'),
          content: Column(mainAxisSize: MainAxisSize.min, crossAxisAlignment: CrossAxisAlignment.start, children: [
            Text('Попросите администратора или управляющего ввести свой PIN.',
                style: TextStyle(color: AppColors.textMuted, fontSize: 13.5)),
            const SizedBox(height: 12),
            TextField(
              controller: pin,
              autofocus: true,
              obscureText: true,
              keyboardType: TextInputType.number,
              maxLength: 6,
              onSubmitted: (_) => check(),
              decoration: InputDecoration(labelText: 'PIN администратора', errorText: error, counterText: ''),
            ),
          ]),
          actions: [
            TextButton(onPressed: () => Navigator.pop(ctx), child: const Text('Отмена')),
            FilledButton(onPressed: check, child: const Text('Подтвердить')),
          ],
        );
      },
    ),
  );
  pin.dispose();
  return name;
}

/// Экран гостя «Депозит и долг» (Админ → «Гости» → карточка гостя и «Депозиты и долги»).
class GuestWalletScreen extends StatelessWidget {
  final String uid;
  final String guestName;
  const GuestWalletScreen({super.key, required this.uid, this.guestName = ''});

  @override
  Widget build(BuildContext context) {
    return Scaffold(
      appBar: AppBar(title: const Text('Депозит и долг')),
      body: StreamBuilder(
        stream: AppScope.loyaltyCol('clients').doc(uid).snapshots(),
        builder: (context, snap) {
          if (!snap.hasData) return DataWait(snap.error);
          if (!snap.data!.exists) return const Center(child: Text('Гость не найден'));
          final g = ClientProfile.fromDoc(snap.data!);
          return _GuestWalletBody(guest: g, fallbackName: guestName);
        },
      ),
    );
  }
}

class _GuestWalletBody extends StatelessWidget {
  final ClientProfile guest;
  final String fallbackName;
  const _GuestWalletBody({required this.guest, required this.fallbackName});

  String get _name => guest.name.isNotEmpty ? guest.name : (fallbackName.isNotEmpty ? fallbackName : 'Гость');

  Future<void> _run(BuildContext context, Future<String> Function() action, String done) async {
    final m = ScaffoldMessenger.of(context);
    try {
      final note = await action();
      m.showSnackBar(SnackBar(content: Text('$done · $note')));
    } catch (e) {
      m.showSnackBar(SnackBar(content: Text(humanError(e)), duration: const Duration(seconds: 8)));
    }
  }

  String get _by => AppLock.instance.employee?.name ?? '';
  String get _byId => AppLock.instance.employee?.id ?? '';

  @override
  Widget build(BuildContext context) {
    final g = guest;
    final w = WalletService.instance;
    return ListView(
      padding: const EdgeInsets.fromLTRB(16, 8, 16, 32),
      children: [
        Text(_name, style: AppFonts.display(30)),
        if (g.phone.isNotEmpty) Text(g.phone, style: TextStyle(color: AppColors.textMuted)),
        const SizedBox(height: 16),
        WalletBalances(guest: g),
        const SizedBox(height: 16),
        Wrap(spacing: 10, runSpacing: 10, children: [
          if (WalletSettings.depositsOn)
            FilledButton.icon(
              icon: const Icon(Icons.add_rounded),
              label: const Text('Внести депозит'),
              onPressed: () async {
                final r = await showWalletAmountDialog(context,
                    title: 'Депозит',
                    subtitle: 'Деньги гостя на будущие счета. Касса пробьёт чек «аванс».',
                    action: 'Принять депозит');
                if (r == null || !context.mounted) return;
                await _run(context,
                    () => w.depositIn(clientUid: g.uid, amount: r.amount, method: r.method, contact: g.phone, by: _by, byId: _byId),
                    'Депозит внесён');
              },
            ),
          if (g.depositBalance > 0.004)
            OutlinedButton.icon(
              icon: const Icon(Icons.north_east_rounded),
              label: const Text('Вернуть депозит'),
              onPressed: () async {
                final r = await showWalletAmountDialog(context,
                    title: 'Вернуть депозит',
                    subtitle: 'Касса пробьёт чек «возврат аванса». Наличные выдаются из кассы смены.',
                    action: 'Вернуть гостю',
                    max: g.depositBalance,
                    suggest: g.depositBalance);
                if (r == null || !context.mounted) return;
                await _run(context,
                    () => w.depositRefund(clientUid: g.uid, amount: r.amount, method: r.method, contact: g.phone, by: _by, byId: _byId),
                    'Депозит возвращён');
              },
            ),
          if (g.debtBalance > 0.004)
            FilledButton.tonalIcon(
              icon: const Icon(Icons.check_rounded),
              label: const Text('Погасить долг'),
              onPressed: () async {
                final r = await showWalletAmountDialog(context,
                    title: 'Погасить долг',
                    subtitle: 'Касса пробьёт чек «оплата кредита». Можно погасить часть.',
                    action: 'Принять оплату',
                    max: g.debtBalance,
                    suggest: g.debtBalance);
                if (r == null || !context.mounted) return;
                await _run(context,
                    () => w.repayDebt(clientUid: g.uid, amount: r.amount, method: r.method, contact: g.phone, by: _by, byId: _byId),
                    'Долг погашен');
              },
            ),
          if (WalletSettings.debtsOn)
            OutlinedButton.icon(
              key: const Key('wallet-add-debt'),
              icon: const Icon(Icons.edit_note_rounded),
              label: const Text('Записать долг'),
              onPressed: () async {
                final admin = await confirmAdminForDebt(context);
                if (admin == null || !context.mounted) return;
                final r = await showWalletAmountDialog(context,
                    title: 'Записать долг',
                    subtitle: 'Например, старый долг гостя, который был до ZalPOS. Чек не пробивается — '
                        'продажи здесь нет. Счёт за столом в долг закрывается на экране оплаты.',
                    action: 'Записать долг',
                    askMethod: false,
                    noteLabel: 'За что (видно в истории)',
                    quick: const [500, 1000, 3000, 5000]);
                if (r == null || !context.mounted) return;
                final m = ScaffoldMessenger.of(context);
                try {
                  await w.addManualDebt(clientUid: g.uid, amount: r.amount, note: r.note, by: admin);
                  m.showSnackBar(SnackBar(content: Text('Долг записан: ${walletRub(r.amount)}')));
                } catch (e) {
                  m.showSnackBar(SnackBar(content: Text(humanError(e))));
                }
              },
            ),
          if (g.debtBalance > 0.004)
            TextButton.icon(
              icon: const Icon(Icons.remove_done_rounded, size: 18),
              label: const Text('Списать долг'),
              onPressed: () async {
                final admin = await confirmAdminForDebt(context);
                if (admin == null || !context.mounted) return;
                final r = await showWalletAmountDialog(context,
                    title: 'Списать долг',
                    subtitle: 'Без оплаты: долг прощён или записан по ошибке. Деньги в кассу не поступают, чека нет.',
                    action: 'Списать',
                    askMethod: false,
                    max: g.debtBalance,
                    suggest: g.debtBalance,
                    noteLabel: 'Почему (видно в истории)');
                if (r == null || !context.mounted) return;
                final m = ScaffoldMessenger.of(context);
                try {
                  await w.writeOffDebt(clientUid: g.uid, amount: r.amount, note: r.note, by: admin);
                  m.showSnackBar(SnackBar(content: Text('Списано: ${walletRub(r.amount)}')));
                } catch (e) {
                  m.showSnackBar(SnackBar(content: Text(humanError(e))));
                }
              },
            ),
          if (WalletSettings.debtsOn)
            TextButton.icon(
              icon: const Icon(Icons.tune_rounded, size: 18),
              label: Text(g.debtLimit == null ? 'Свой лимит долга' : 'Лимит: ${walletRub(g.debtLimit!)}'),
              onPressed: () async {
                final admin = await confirmAdminForDebt(context);
                if (admin == null || !context.mounted) return;
                final r = await showWalletAmountDialog(context,
                    title: 'Лимит долга гостя',
                    subtitle: 'Сколько гостю можно быть должным. По умолчанию — ${walletRub(WalletSettings.debtLimit)} '
                        '(настройка заведения). Чтобы вернуть общий лимит, оставьте ${walletRub(WalletSettings.debtLimit)}.',
                    action: 'Сохранить лимит',
                    askMethod: false,
                    suggest: g.debtLimit ?? WalletSettings.debtLimit,
                    quick: const [1000, 3000, 5000, 10000, 20000]);
                if (r == null) return;
                await w.setDebtLimit(g.uid, (r.amount - WalletSettings.debtLimit).abs() < 0.01 ? null : r.amount);
              },
            ),
        ]),
        if (!WalletSettings.depositsOn || !WalletSettings.debtsOn) ...[
          const SizedBox(height: 16),
          Container(
            padding: const EdgeInsets.all(14),
            decoration: BoxDecoration(
              color: AppColors.surface,
              borderRadius: BorderRadius.circular(20),
              border: Border.all(color: AppColors.border, width: 0.8),
            ),
            child: Row(crossAxisAlignment: CrossAxisAlignment.start, children: [
              Icon(Icons.info_outline_rounded, size: 20, color: AppColors.textMuted),
              const SizedBox(width: 10),
              Expanded(
                child: Text(
                  [
                    if (!WalletSettings.depositsOn) 'Депозиты выключены',
                    if (!WalletSettings.debtsOn) 'Счёт в долг выключен',
                  ].join(' · ') +
                      '. Включить: Админ → «Профиль заведения» → «Функции» или «Депозиты и долги» → «Настройки».',
                  style: TextStyle(fontSize: 13, color: AppColors.textMuted, height: 1.35),
                ),
              ),
            ]),
          ),
        ],
        const SizedBox(height: 24),
        Text('ИСТОРИЯ', style: AppFonts.overline.copyWith(color: AppColors.textMuted)),
        const SizedBox(height: 6),
        StreamBuilder<List<WalletOp>>(
          stream: w.opsStream(g.uid),
          builder: (context, snap) {
            final ops = snap.data ?? const [];
            if (snap.connectionState == ConnectionState.waiting && ops.isEmpty) {
              return const Padding(padding: EdgeInsets.all(16), child: Center(child: CircularProgressIndicator()));
            }
            if (ops.isEmpty) {
              return Padding(
                padding: const EdgeInsets.symmetric(vertical: 12),
                child: Text('Операций пока не было', style: TextStyle(color: AppColors.textMuted)),
              );
            }
            return Container(
              padding: const EdgeInsets.symmetric(horizontal: 14),
              decoration: BoxDecoration(
                color: AppColors.surface,
                borderRadius: BorderRadius.circular(22),
                border: Border.all(color: AppColors.border, width: 0.8),
              ),
              child: Column(children: [
                for (var i = 0; i < ops.length; i++) ...[
                  if (i > 0) Divider(height: 1, thickness: 0.6, color: AppColors.border),
                  WalletOpTile(op: ops[i]),
                ],
              ]),
            );
          },
        ),
      ],
    );
  }
}
