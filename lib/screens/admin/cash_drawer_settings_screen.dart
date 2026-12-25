import 'package:flutter/material.dart';
import 'package:cloud_firestore/cloud_firestore.dart';

import '../../services/audit_log_service.dart';

import '../../services/app_scope.dart';
import '../../services/printer_service.dart';
import '../../theme/app_colors.dart';
import '../../utils/human_error.dart';

/// Денежный ящик (SaaS): Касса · Админ · «Интеграции» → «Денежный ящик».
/// Ящик подключают кабелем RJ-11/RJ-12 к разъёму «DK» (Drawer Kick) чекового
/// принтера — касса открывает его командой принтеру. Здесь: подключить,
/// выбрать контакт и импульс, когда открывать, и сразу проверить.
class CashDrawerSettingsScreen extends StatefulWidget {
  const CashDrawerSettingsScreen({super.key});

  @override
  State<CashDrawerSettingsScreen> createState() => _CashDrawerSettingsScreenState();
}

class _CashDrawerSettingsScreenState extends State<CashDrawerSettingsScreen> {
  bool _on = drawerOnCash;
  String _pin = drawerPin;
  bool _long = drawerLongPulse;
  bool _refund = drawerOnRefund;
  bool _ops = drawerOnCashOps;
  bool _busy = false;
  String? _result;
  bool _ok = false;

  void _apply() {
    drawerOnCash = _on;
    drawerPin = _pin;
    drawerLongPulse = _long;
    drawerOnRefund = _refund;
    drawerOnCashOps = _ops;
  }

  Future<void> _save() async {
    setState(() => _busy = true);
    try {
      await AppScope.col('settings').doc('integrations').set({
        'printerDrawerOnCash': _on,
        'drawerPin': _pin,
        'drawerLongPulse': _long,
        'drawerOnRefund': _refund,
        'drawerOnCashOps': _ops,
      }, SetOptions(merge: true));
      // Только после записи: не сохранилось — касса работает по-старому.
      _apply();
      if (mounted) {
        ScaffoldMessenger.of(context).showSnackBar(const SnackBar(content: Text('Денежный ящик сохранён')));
        Navigator.of(context).pop();
      }
    } catch (e) {
      if (mounted) {
        setState(() => _busy = false);
        ScaffoldMessenger.of(context)
            .showSnackBar(SnackBar(content: Text('Не удалось сохранить: ${humanError(e, lower: true)}')));
      }
    }
  }

  Future<void> _test() async {
    setState(() {
      _busy = true;
      _result = null;
    });
    final savedPin = drawerPin, savedLong = drawerLongPulse;
    drawerPin = _pin;
    drawerLongPulse = _long;
    final err = await openCashDrawer(manual: true).timeout(const Duration(seconds: 15), onTimeout: () => 'принтер не ответил');
    drawerPin = savedPin;
    drawerLongPulse = savedLong;
    if (err == null) {
      // Открытие без продажи — в журнал (видеоконтроль видит его).
      AuditLogService.instance.drawerOpened(employeeName: 'Админ: проверка ящика', reason: 'manual').ignore();
    }
    if (!mounted) return;
    setState(() {
      _busy = false;
      _ok = err == null;
      _result = err == null
          ? 'Команда ушла на принтер. Ящик открылся? Если нет — выберите «Контакт 2» или «Контакт 5», '
              'включите «Длинный импульс» и нажмите ещё раз.'
          : 'Не открылся: $err';
    });
  }

  @override
  Widget build(BuildContext context) {
    final printer = activeReceiptPrinter;
    return Scaffold(
      appBar: AppBar(title: const Text('Денежный ящик')),
      body: ListView(
        padding: const EdgeInsets.fromLTRB(16, 8, 16, 120),
        children: [
          Container(
            padding: const EdgeInsets.all(14),
            decoration: BoxDecoration(
              color: AppColors.surface,
              borderRadius: BorderRadius.circular(18),
              border: Border.all(color: AppColors.border),
            ),
            child: Row(children: [
              Icon(printer == null ? Icons.print_disabled_outlined : Icons.print_outlined,
                  color: printer == null ? AppColors.danger : AppColors.success),
              const SizedBox(width: 12),
              Expanded(
                child: Text(
                  printer == null
                      ? 'Чековый принтер не подключён. Ящик открывается через принтер — сначала подключите его '
                          'в «Интеграциях» → «Чековый принтер».'
                      : printer.drawerByDevice
                          ? 'Терминал со встроенной кассой: ящик открывает сама касса при оплате наличными.'
                          : 'Ящик подключают кабелем к разъёму «DK» чекового принтера. Отдельный блок питания ящику не нужен.',
                ),
              ),
            ]),
          ),
          const SizedBox(height: 8),
          SwitchListTile(
            key: const ValueKey('drawer-on'),
            contentPadding: EdgeInsets.zero,
            value: _on,
            onChanged: (v) => setState(() => _on = v),
            title: const Text('Ящик подключён'),
            subtitle: const Text('Открывается сам при оплате наличными'),
          ),
          if (_on) ...[
            SwitchListTile(
              contentPadding: EdgeInsets.zero,
              value: _refund,
              onChanged: (v) => setState(() => _refund = v),
              title: const Text('При возврате наличными'),
            ),
            SwitchListTile(
              contentPadding: EdgeInsets.zero,
              value: _ops,
              onChanged: (v) => setState(() => _ops = v),
              title: const Text('При внесении, выплате и инкассации'),
            ),
          ],
          const SizedBox(height: 8),
          const Text('Контакт разъёма', style: TextStyle(fontWeight: FontWeight.w600)),
          const SizedBox(height: 6),
          SegmentedButton<String>(
            segments: const [
              ButtonSegment(value: 'both', label: Text('Оба')),
              ButtonSegment(value: '2', label: Text('Контакт 2')),
              ButtonSegment(value: '5', label: Text('Контакт 5')),
            ],
            selected: {_pin},
            onSelectionChanged: (v) => setState(() => _pin = v.first),
          ),
          const SizedBox(height: 4),
          Text('«Оба» подходит почти всем ящикам. Если ящик щёлкает дважды — выберите один контакт.',
              style: TextStyle(color: AppColors.textMuted, fontSize: 12.5)),
          SwitchListTile(
            contentPadding: EdgeInsets.zero,
            value: _long,
            onChanged: (v) => setState(() => _long = v),
            title: const Text('Длинный импульс'),
            subtitle: const Text('Для тугого замка: щёлкает, но не открывается'),
          ),
          const SizedBox(height: 8),
          OutlinedButton.icon(
            key: const ValueKey('drawer-test'),
            style: OutlinedButton.styleFrom(minimumSize: const Size.fromHeight(52)),
            onPressed: _busy || printer == null ? null : _test,
            icon: const Icon(Icons.point_of_sale),
            label: const Text('Проверить — открыть ящик'),
          ),
          if (_result != null)
            Padding(
              padding: const EdgeInsets.only(top: 10),
              child: Text(_result!, style: TextStyle(color: _ok ? AppColors.success : AppColors.danger)),
            ),
        ],
      ),
      bottomNavigationBar: SafeArea(
        child: Padding(
          padding: const EdgeInsets.fromLTRB(16, 8, 16, 12),
          child: FilledButton(
            key: const ValueKey('drawer-save'),
            style: FilledButton.styleFrom(minimumSize: const Size.fromHeight(52)),
            onPressed: _busy ? null : _save,
            child: const Text('Сохранить'),
          ),
        ),
      ),
    );
  }
}
