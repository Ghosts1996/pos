import 'package:flutter/material.dart';

import '../../models/client_models.dart';
import '../../utils/parse.dart';
import '../../models/table_model.dart';
import '../../services/app_scope.dart';
import '../../services/wallet_service.dart';
import '../../theme/app_colors.dart';
import '../../theme/app_theme.dart';
import '../../utils/adaptive.dart';
import '../../utils/human_error.dart';
import '../../widgets/save_bar.dart';
import '../../widgets/wallet_widgets.dart';
import '../../widgets/data_wait.dart';

/// Админ → «Депозиты и долги» (только SaaS): должники, депозиты гостей,
/// депозит столов и настройки (документ settings/wallet).
class WalletScreen extends StatelessWidget {
  const WalletScreen({super.key});

  @override
  Widget build(BuildContext context) {
    return DefaultTabController(
      length: 4,
      child: Scaffold(
        appBar: AppBar(
          title: const Text('Депозиты и долги'),
          bottom: const TabBar(
            isScrollable: true,
            tabAlignment: TabAlignment.start,
            tabs: [
              Tab(text: 'Долги'),
              Tab(text: 'Депозиты'),
              Tab(text: 'Депозит стола'),
              Tab(text: 'Настройки'),
            ],
          ),
        ),
        body: const TabBarView(children: [
          _GuestsList(debts: true),
          _GuestsList(debts: false),
          _TableDeposits(),
          _WalletSettingsTab(),
        ]),
      ),
    );
  }
}

/// Список должников или гостей с депозитом: сверху — итог крупно.
class _GuestsList extends StatelessWidget {
  final bool debts;
  const _GuestsList({required this.debts});

  @override
  Widget build(BuildContext context) {
    final w = WalletService.instance;
    final on = debts ? WalletSettings.debtsOn : WalletSettings.depositsOn;
    return StreamBuilder<List<ClientProfile>>(
      stream: debts ? w.debtorsStream() : w.depositorsStream(),
      builder: (context, snap) {
        final list = snap.data ?? const <ClientProfile>[];
        final total = list.fold<double>(0, (a, g) => a + (debts ? g.debtBalance : g.depositBalance));
        return CenteredBody(
          maxWidth: Breakpoints.form,
          child: ListView(
            padding: const EdgeInsets.fromLTRB(16, 16, 16, 32),
            children: [
              if (!on)
                _Hint(
                  icon: Icons.toggle_off_outlined,
                  text: debts
                      ? 'Долги выключены. Включите их во вкладке «Настройки» — тогда на экране оплаты появится «В долг».'
                      : 'Депозиты выключены. Включите их во вкладке «Настройки» — тогда на экране оплаты появится «С депозита».',
                ),
              WalletMetric(
                label: debts ? 'Должны заведению' : 'На депозитах гостей',
                amount: total,
                color: debts ? walletDebtColor : walletDepositColor,
                icon: debts ? Icons.history_edu_outlined : Icons.account_balance_wallet_outlined,
                note: list.isEmpty
                    ? (debts ? 'Должников нет' : 'Депозитов нет')
                    : '${list.length} ${_guests(list.length)}',
              ),
              const SizedBox(height: 18),
              if (snap.connectionState == ConnectionState.waiting && list.isEmpty)
                const Padding(padding: EdgeInsets.all(24), child: Center(child: CircularProgressIndicator()))
              else if (list.isNotEmpty)
                Container(
                  decoration: BoxDecoration(
                    color: AppColors.surface,
                    borderRadius: BorderRadius.circular(22),
                    border: Border.all(color: AppColors.border, width: 0.8),
                  ),
                  clipBehavior: Clip.antiAlias,
                  child: Column(children: [
                    for (var i = 0; i < list.length; i++) ...[
                      if (i > 0) Padding(
                        padding: const EdgeInsets.only(left: 66),
                        child: Divider(height: 1, thickness: 0.6, color: AppColors.border),
                      ),
                      _GuestRow(guest: list[i], debts: debts),
                    ],
                  ]),
                ),
              if (debts && list.isNotEmpty) ...[
                const SizedBox(height: 12),
                Text(
                  'Долг погашают здесь (нажмите на гостя) или при оплате следующего счёта — касса сама предложит.',
                  style: TextStyle(fontSize: 12.5, color: AppColors.textMuted, height: 1.35),
                ),
              ],
            ],
          ),
        );
      },
    );
  }

  static String _guests(int n) {
    final m10 = n % 10, m100 = n % 100;
    if (m10 == 1 && m100 != 11) return 'гость';
    if (m10 >= 2 && m10 <= 4 && (m100 < 12 || m100 > 14)) return 'гостя';
    return 'гостей';
  }
}

class _GuestRow extends StatelessWidget {
  final ClientProfile guest;
  final bool debts;
  const _GuestRow({required this.guest, required this.debts});

  @override
  Widget build(BuildContext context) {
    final g = guest;
    final name = g.name.isNotEmpty ? g.name : 'Гость без имени';
    final color = debts ? walletDebtColor : walletDepositColor;
    final days = g.debtSince == null ? 0 : DateTime.now().difference(g.debtSince!).inDays;
    final old = debts && WalletSettings.remindDays > 0 && days >= WalletSettings.remindDays;
    final sub = [
      if (g.phone.isNotEmpty) g.phone,
      if (debts && g.debtSince != null) days == 0 ? 'с сегодня' : '$days ${_days(days)}',
    ].join(' · ');
    return InkWell(
      onTap: () => Navigator.of(context)
          .push(MaterialPageRoute(builder: (_) => GuestWalletScreen(uid: g.uid, guestName: name))),
      child: Padding(
        padding: const EdgeInsets.fromLTRB(16, 13, 16, 13),
        child: Row(children: [
          Container(
            width: 38,
            height: 38,
            alignment: Alignment.center,
            decoration: BoxDecoration(shape: BoxShape.circle, color: color.withValues(alpha: AppColors.isLight ? 0.10 : 0.14)),
            child: Text(name.characters.first.toUpperCase(),
                style: AppFonts.display(18, color: color)),
          ),
          const SizedBox(width: 14),
          Expanded(
            child: Column(crossAxisAlignment: CrossAxisAlignment.start, mainAxisSize: MainAxisSize.min, children: [
              Text(name, maxLines: 1, overflow: TextOverflow.ellipsis, style: const TextStyle(fontSize: 15, fontWeight: FontWeight.w600)),
              if (sub.isNotEmpty) ...[
                const SizedBox(height: 2),
                Text(sub,
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                    style: TextStyle(fontSize: 12.5, color: old ? AppColors.warning : AppColors.textMuted)),
              ],
            ]),
          ),
          const SizedBox(width: 10),
          Text(walletRub(debts ? g.debtBalance : g.depositBalance), style: walletAmountStyle(17)),
        ]),
      ),
    );
  }

  static String _days(int n) {
    final m10 = n % 10, m100 = n % 100;
    if (m10 == 1 && m100 != 11) return 'день';
    if (m10 >= 2 && m10 <= 4 && (m100 < 12 || m100 > 14)) return 'дня';
    return 'дней';
  }
}

class _Hint extends StatelessWidget {
  final IconData icon;
  final String text;
  const _Hint({required this.icon, required this.text});

  @override
  Widget build(BuildContext context) => Container(
        margin: const EdgeInsets.only(bottom: 14),
        padding: const EdgeInsets.all(14),
        decoration: BoxDecoration(
          color: Color.alphaBlend(AppColors.brass.withValues(alpha: 0.07), AppColors.surface),
          borderRadius: BorderRadius.circular(18),
          border: Border.all(color: AppColors.brass.withValues(alpha: 0.35), width: 0.8),
        ),
        child: Row(crossAxisAlignment: CrossAxisAlignment.start, children: [
          Icon(icon, size: 20, color: AppColors.brass),
          const SizedBox(width: 10),
          Expanded(child: Text(text, style: const TextStyle(fontSize: 13.5, height: 1.4))),
        ]),
      );
}

/// Депозит у каждого стола: сумма минимального заказа.
class _TableDeposits extends StatelessWidget {
  const _TableDeposits();

  @override
  Widget build(BuildContext context) {
    return StreamBuilder(
      stream: AppScope.col('tables').snapshots(),
      builder: (context, snap) {
        final tables = (snap.data?.docs ?? const []).map(TableModel.fromDoc).where((t) => !t.id.startsWith('_')).toList()
          ..sort((a, b) => a.name.compareTo(b.name));
        return CenteredBody(
          maxWidth: Breakpoints.form,
          child: ListView(
            padding: const EdgeInsets.fromLTRB(16, 16, 16, 32),
            children: [
              _Hint(
                icon: Icons.table_bar_outlined,
                text: WalletSettings.tableDepositOn
                    ? (WalletSettings.tableDepositBurn
                        ? 'Депозит стола — минимальная сумма заказа. Если гости заказали меньше, недобор встаёт в счёт '
                            'строкой «Депозит стола». Предупредите гостей заранее: в меню, при брони и на столе.'
                        : 'Депозит стола — минимальная сумма заказа. Недобор не сгорает: при оплате касса только покажет, '
                            'сколько гости не дозаказали.')
                    : 'Депозит стола выключен. Включите его во вкладке «Настройки» и укажите суммы ниже.',
              ),
              if (snap.connectionState == ConnectionState.waiting && tables.isEmpty)
                const Padding(padding: EdgeInsets.all(24), child: Center(child: CircularProgressIndicator()))
              else
                Container(
                  decoration: BoxDecoration(
                    color: AppColors.surface,
                    borderRadius: BorderRadius.circular(22),
                    border: Border.all(color: AppColors.border, width: 0.8),
                  ),
                  clipBehavior: Clip.antiAlias,
                  child: _InkColumn(children: [
                    for (var i = 0; i < tables.length; i++) ...[
                      if (i > 0) Divider(height: 1, thickness: 0.6, color: AppColors.border),
                      ListTile(
                        leading: Icon(Icons.table_restaurant_outlined, color: AppColors.brass),
                        title: Text(tables[i].name.isEmpty ? 'Стол' : tables[i].name,
                            style: const TextStyle(fontWeight: FontWeight.w600)),
                        subtitle: Text(tables[i].zone.isEmpty ? '${tables[i].seats} мест' : '${tables[i].zone} · ${tables[i].seats} мест'),
                        trailing: Text(
                          tables[i].deposit > 0 ? walletRub(tables[i].deposit) : 'без депозита',
                          style: tables[i].deposit > 0
                              ? walletAmountStyle(16)
                              : TextStyle(color: AppColors.textMuted, fontSize: 13),
                        ),
                        onTap: () => _edit(context, tables[i]),
                      ),
                    ],
                  ]),
                ),
            ],
          ),
        );
      },
    );
  }

  Future<void> _edit(BuildContext context, TableModel t) async {
    final r = await showWalletAmountDialog(context,
        title: t.name.isEmpty ? 'Депозит стола' : 'Депозит · ${t.name}',
        subtitle: 'Минимальная сумма заказа за этим столом. Чтобы убрать депозит, нажмите «Без депозита».',
        action: 'Сохранить',
        askMethod: false,
        suggest: t.deposit,
        quick: const [3000, 5000, 10000, 15000]);
    if (r == null) return;
    await AppScope.col('tables').doc(t.id).update({'deposit': r.amount});
  }
}

class _WalletSettingsTab extends StatefulWidget {
  const _WalletSettingsTab();

  @override
  State<_WalletSettingsTab> createState() => _WalletSettingsTabState();
}

class _WalletSettingsTabState extends State<_WalletSettingsTab> {
  final _doc = AppScope.col('settings').doc('wallet');
  bool _loading = true;

  /// Настройки не пришли: «Сохранить» записало бы поверх значения по умолчанию.
  Object? _loadError;
  bool _saving = false;
  String? _error;

  bool _deposits = WalletSettings.depositsOn;
  bool _tableDeposit = WalletSettings.tableDepositOn;
  bool _burn = WalletSettings.tableDepositBurn;
  bool _debts = WalletSettings.debtsOn;
  bool _showGuest = WalletSettings.debtShowGuest;
  bool _repayOnPay = WalletSettings.debtRepayOnPay;
  int _remind = WalletSettings.remindDays;
  late final _limit = TextEditingController(text: numText(WalletSettings.debtLimit));

  @override
  void initState() {
    super.initState();
    _load();
  }

  @override
  void dispose() {
    _limit.dispose();
    super.dispose();
  }

  Future<void> _load() async {
    try {
      final d = (await _doc.get()).data();
      if (d != null) WalletSettings.apply(d);
      if (!mounted) return;
      setState(() {
        _deposits = WalletSettings.depositsOn;
        _tableDeposit = WalletSettings.tableDepositOn;
        _burn = WalletSettings.tableDepositBurn;
        _debts = WalletSettings.debtsOn;
        _showGuest = WalletSettings.debtShowGuest;
        _repayOnPay = WalletSettings.debtRepayOnPay;
        _remind = WalletSettings.remindDays;
        _limit.text = numText(WalletSettings.debtLimit);
      });
    } catch (e) {
      _loadError = e;
    } finally {
      if (mounted) setState(() => _loading = false);
    }
  }

  Future<void> _save() async {
    final limit = WalletSettings.cleanMoney(_limit.text, fallback: -1);
    if (_debts && limit < 0) {
      setState(() => _error = 'Укажите лимит долга числом, например 5000');
      return;
    }
    final data = WalletSettings.toMap(
      depositsOn: _deposits,
      tableDepositOn: _tableDeposit,
      tableDepositBurn: _burn,
      debtsOn: _debts,
      debtLimit: limit < 0 ? WalletSettings.defaultDebtLimit : limit,
      debtShowGuest: _showGuest,
      debtRepayOnPay: _repayOnPay,
      remindDays: _remind,
    );
    setState(() {
      _saving = true;
      _error = null;
    });
    try {
      await _doc.set(data);
      WalletSettings.apply(data);
      if (mounted) ScaffoldMessenger.of(context).showSnackBar(const SnackBar(content: Text('Сохранено')));
    } catch (e) {
      if (mounted) setState(() => _error = 'Не удалось сохранить: ${humanError(e, lower: true)}');
    } finally {
      if (mounted) setState(() => _saving = false);
    }
  }

  Widget _group(String title, List<Widget> children) => Padding(
        padding: const EdgeInsets.only(bottom: 22),
        child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
          Padding(
            padding: const EdgeInsets.fromLTRB(4, 0, 4, 8),
            child: Text(title.toUpperCase(), style: AppFonts.overline.copyWith(color: AppColors.textMuted)),
          ),
          Container(
            decoration: BoxDecoration(
              color: AppColors.surface,
              borderRadius: BorderRadius.circular(22),
              border: Border.all(color: AppColors.border, width: 0.8),
            ),
            clipBehavior: Clip.antiAlias,
            child: _InkColumn(children: [
              for (var i = 0; i < children.length; i++) ...[
                if (i > 0) Divider(height: 1, thickness: 0.6, color: AppColors.border),
                children[i],
              ],
            ]),
          ),
        ]),
      );

  Widget _switch(String title, String hint, bool value, ValueChanged<bool> onChanged, {bool enabled = true}) => SwitchListTile(
        title: Text(title, style: const TextStyle(fontWeight: FontWeight.w600)),
        subtitle: Text(hint, style: TextStyle(fontSize: 12.5, color: AppColors.textMuted, height: 1.3)),
        value: value,
        onChanged: enabled ? onChanged : null,
      );

  @override
  Widget build(BuildContext context) {
    if (_loading || _loadError != null) return DataWait(_loadError);
    return Column(children: [
      Expanded(child: _list()),
      SaveBar(onPressed: _save, saving: _saving),
    ]);
  }

  Widget _list() {
    return CenteredBody(
      maxWidth: Breakpoints.form,
      child: ListView(
        padding: const EdgeInsets.fromLTRB(16, 16, 16, 24),
        children: [
          _group('Депозит гостя', [
            _switch('Депозиты гостей', 'Гость вносит деньги заранее и платит ими счёт. Касса пробивает чек «аванс».', _deposits,
                (v) => setState(() => _deposits = v)),
          ]),
          _group('Депозит стола', [
            _switch('Депозит стола', 'Минимальная сумма заказа у стола. Суммы — во вкладке «Депозит стола».', _tableDeposit,
                (v) => setState(() => _tableDeposit = v)),
            _switch(
              _burn ? 'Недобор сгорает' : 'Недобор не сгорает',
              _burn
                  ? 'Заказали меньше депозита — разница встаёт в счёт строкой «Депозит стола».'
                  : 'Заказали меньше — касса только покажет, сколько не дозаказали.',
              _burn,
              (v) => setState(() => _burn = v),
              enabled: _tableDeposit,
            ),
          ]),
          if (_tableDeposit && _burn)
            Padding(
              padding: const EdgeInsets.only(bottom: 22),
              child: _Hint(
                icon: Icons.gavel_outlined,
                text: 'Сгорающий депозит законен, только если гость знал о нём заранее: укажите условия в меню, '
                    'при брони и на столе. Иначе гость вправе потребовать разницу обратно (закон о защите прав потребителей).',
              ),
            ),
          _group('Долги', [
            _switch('Счёт в долг', 'На экране оплаты появится «В долг». Отдать в долг может только администратор (его PIN).',
                _debts, (v) => setState(() => _debts = v)),
            Padding(
              padding: const EdgeInsets.fromLTRB(16, 12, 16, 14),
              child: TextField(
                controller: _limit,
                enabled: _debts,
                keyboardType: TextInputType.number,
                decoration: const InputDecoration(
                  labelText: 'Лимит долга на гостя',
                  suffixText: '₽',
                  helperText: 'У отдельного гостя можно поставить свой — в его карточке',
                ),
              ),
            ),
            _switch('Показывать гостю долг', 'В приложении и веб-версии гость видит свой долг и историю.', _showGuest,
                (v) => setState(() => _showGuest = v),
                enabled: _debts),
            _switch(
                'Погашать долг вместе со счётом',
                'При оплате касса предложит взять сверх счёта сумму в погашение долга — отдельным чеком «оплата кредита».',
                _repayOnPay,
                (v) => setState(() => _repayOnPay = v),
                enabled: _debts),
            Padding(
              padding: const EdgeInsets.fromLTRB(16, 12, 16, 14),
              child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
                const Text('Напоминать в бот о долгах старше', style: TextStyle(fontWeight: FontWeight.w600)),
                const SizedBox(height: 8),
                Wrap(spacing: 8, runSpacing: 8, children: [
                  for (final d in const [0, 7, 14, 30])
                    ChoiceChip(
                      label: Text(d == 0 ? 'не напоминать' : '$d дней'),
                      selected: _remind == d,
                      onSelected: _debts ? (_) => setState(() => _remind = d) : null,
                    ),
                ]),
              ]),
            ),
          ]),
          if (_error != null)
            Padding(
              padding: const EdgeInsets.only(bottom: 12),
              child: Text(_error!, style: TextStyle(color: AppColors.danger)),
            ),
        ],
      ),
    );
  }
}

/// Столбец строк на цветной карточке: отклик нажатия виден поверх неё.
class _InkColumn extends StatelessWidget {
  final List<Widget> children;
  const _InkColumn({required this.children});

  @override
  Widget build(BuildContext context) => Material(type: MaterialType.transparency, child: Column(children: children));
}
