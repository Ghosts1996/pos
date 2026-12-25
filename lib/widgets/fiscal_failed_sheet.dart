import 'dart:async';

import 'package:flutter/material.dart';

import '../services/app_lock.dart';
import '../services/audit_log_service.dart';
import '../services/fiscal_failed.dart';
import '../theme/app_colors.dart';
import '../utils/human_error.dart';
import '../utils/money.dart';

/// Непробитые кассовые чеки: что за чек, почему не вышел, «Пробить снова»
/// или «Пробил вручную».
class FiscalFailedSheet extends StatefulWidget {
  const FiscalFailedSheet({super.key});

  static Future<void> show(BuildContext context) => showModalBottomSheet<void>(
        context: context,
        isScrollControlled: true,
        useSafeArea: true,
        showDragHandle: true,
        builder: (_) => const FiscalFailedSheet(),
      );

  @override
  State<FiscalFailedSheet> createState() => _FiscalFailedSheetState();
}

class _FiscalFailedSheetState extends State<FiscalFailedSheet> {
  String _busy = '';
  final Map<String, String> _notes = {};

  static String _two(int n) => n.toString().padLeft(2, '0');

  static String _title(FailedReceipt f) {
    final r = f.receipt;
    final what = r == null || !r.refund ? 'Чек' : 'Чек возврата';
    return '$what на ${rub(f.sum)}${f.table.isEmpty ? '' : ' · ${f.table}'}';
  }

  Future<void> _retry(FailedReceipt f) async {
    setState(() => _busy = f.key);
    String? note;
    try {
      final res = await FiscalFailed.retry(f);
      if (!res.success) {
        note = res.unreachable
            ? 'Касса не отвечает. Проверьте, что она включена и на связи, и попробуйте ещё раз.'
            : 'Касса снова отклонила чек: ${res.errorMessage ?? 'без описания'}';
      }
    } catch (e) {
      note = 'Не получилось: ${humanError(e, lower: true)}';
    }
    if (!mounted) return;
    setState(() {
      _busy = '';
      note == null ? _notes.remove(f.key) : _notes[f.key] = note;
    });
    if (note == null) _done('Чек пробит');
  }

  Future<void> _byHand(FailedReceipt f) async {
    final ok = await showDialog<bool>(
      context: context,
      builder: (ctx) => AlertDialog(
        scrollable: true,
        title: const Text('Чек уже пробит на кассе?'),
        content: Text('${_title(f)} уйдёт из списка. Нажимайте, только если он вышел на кассовом аппарате.'),
        actions: [
          TextButton(onPressed: () => Navigator.pop(ctx, false), child: const Text('Отмена')),
          FilledButton(onPressed: () => Navigator.pop(ctx, true), child: const Text('Да, пробит')),
        ],
      ),
    );
    if (ok != true) return;
    await FiscalFailed.byHand(f);
    unawaited(AuditLogService.instance.log(
        action: 'fiscal_by_hand',
        employeeName: AppLock.instance.employee?.name ?? '',
        sessionId: f.sessionId,
        tableName: f.table,
        amount: f.sum,
        employeeId: AppLock.instance.employee?.id ?? ''));
    if (mounted) _done('Отмечено: чек пробит вручную');
  }

  void _done(String text) {
    ScaffoldMessenger.of(context).showSnackBar(SnackBar(content: Text(text)));
    if (FiscalFailed.list.value.isEmpty) Navigator.of(context).maybePop();
  }

  Widget _card(FailedReceipt f) {
    final names = {for (final i in f.receipt?.items ?? const []) i.name}.toList();
    final muted = TextStyle(color: AppColors.textMuted, fontSize: 13);
    final note = _notes[f.key];
    return Container(
      margin: const EdgeInsets.only(bottom: 12),
      padding: const EdgeInsets.all(14),
      decoration: BoxDecoration(
        color: AppColors.surface,
        borderRadius: BorderRadius.circular(20),
        border: Border.all(color: AppColors.border),
      ),
      child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
        Text(_title(f), style: const TextStyle(fontSize: 16, fontWeight: FontWeight.w700)),
        const SizedBox(height: 4),
        Text('${_two(f.at.day)}.${_two(f.at.month)} ${_two(f.at.hour)}:${_two(f.at.minute)}'
            '${names.isEmpty ? '' : ' · ${names.take(3).join(', ')}${names.length > 3 ? '…' : ''}'}', style: muted),
        const SizedBox(height: 8),
        Text(note ?? (f.rejected ? 'Касса отклонила чек: ${f.error}' : 'Программа закрылась во время оплаты, не дождавшись ответа кассы.'),
            style: TextStyle(color: AppColors.danger, fontSize: 13)),
        if (f.receipt == null) ...[
          const SizedBox(height: 6),
          Text('Посмотрите на кассовом аппарате, вышел ли чек. Не вышел — пробейте его на аппарате на эту сумму.',
              style: muted),
        ],
        const SizedBox(height: 12),
        if (f.receipt != null) ...[
          FilledButton.icon(
            style: FilledButton.styleFrom(minimumSize: const Size.fromHeight(48)),
            onPressed: _busy.isEmpty ? () => _retry(f) : null,
            icon: _busy == f.key
                ? const SizedBox(width: 16, height: 16, child: CircularProgressIndicator(strokeWidth: 2))
                : const Icon(Icons.receipt_long_rounded, size: 18),
            label: const Text('Пробить снова'),
          ),
          const SizedBox(height: 8),
        ],
        OutlinedButton(
          style: OutlinedButton.styleFrom(minimumSize: const Size.fromHeight(48), padding: EdgeInsets.zero),
          onPressed: _busy.isEmpty ? () => _byHand(f) : null,
          child: const Text('Пробит вручную'),
        ),
      ]),
    );
  }

  @override
  Widget build(BuildContext context) => ValueListenableBuilder<List<FailedReceipt>>(
        valueListenable: FiscalFailed.list,
        builder: (context, all, _) => ListView(
          shrinkWrap: true,
          padding: const EdgeInsets.fromLTRB(16, 0, 16, 20),
          children: [
            const Text('Не пробиты кассовые чеки', style: TextStyle(fontSize: 20, fontWeight: FontWeight.w700)),
            const SizedBox(height: 6),
            Text('Оплата записана, но кассовый чек гостю не вышел. По закону его нужно пробить.',
                style: TextStyle(color: AppColors.textMuted, fontSize: 13)),
            const SizedBox(height: 14),
            if (all.isEmpty) const Text('Все чеки пробиты'),
            for (final f in all) _card(f),
          ],
        ),
      );
}
