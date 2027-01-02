import 'package:flutter/material.dart';

import '../data/app_db.dart';
import '../data/missing_data.dart';
import '../services/fiscal_failed.dart';
import '../services/integration_health.dart';
import '../services/fiscal_queue.dart';
import '../services/net_status.dart';
import '../theme/app_colors.dart';
import '../build_info.dart';
import 'fiscal_failed_sheet.dart';

/// Плашка «Нет интернета — касса работает»: заказы, оплата и бегунки идут
/// дальше, данные уйдут на сервер сами, когда связь вернётся. Если есть
/// чеки, которые ждут кассу, — показывает и их. Сервер не принял изменение,
/// сделанное без связи, — красная плашка с причиной (закрывается крестиком).
class OfflineBanner extends StatelessWidget {
  const OfflineBanner({super.key});

  @override
  Widget build(BuildContext context) {
    MissingData.mute(ModalRoute.of(context));
    return ListenableBuilder(
        listenable: Listenable.merge([
          NetStatus.online,
          NetStatus.serverOnly,
          FiscalQueue.pending,
          FiscalFailed.list,
          FiscalQueue.noCodes,
          IntegrationHealth.lost,
          if (AppDb.engine != null) AppDb.engine!.unsent,
          if (AppDb.engine != null) AppDb.engine!.lastRejected,
        ]),
        builder: (context, _) {
          final online = NetStatus.online.value;
          final receipts = FiscalQueue.pending.value;
          final unsent = AppDb.engine?.unsent.value ?? 0;
          final rejected = AppDb.engine?.lastRejected.value;
          if (rejected != null) {
            return _RejectedBar(rejected, onClose: () => AppDb.engine?.lastRejected.value = null);
          }
          final String? text;
          if (!online && NetStatus.serverOnly.value) {
            // Интернет есть, сервер ZalPOS не отвечает — обычно зарубежный VPN.
            text = 'Нет связи с сервером ZalPOS — интернет есть. Если включён VPN, выключите его '
                'или добавьте zalpos.ru в исключения VPN. Касса работает: заказы и оплаты сохранены '
                'и отправятся сами.'
                '${unsent > 0 ? ' Ждут отправки: $unsent.' : ''}'
                '${receipts > 0 ? ' Чеков ждут кассу: $receipts.' : ''}';
          } else if (!online) {
            text = 'Нет интернета — касса работает. Заказы и оплаты сохранены на устройстве '
                'и отправятся сами, когда связь вернётся.'
                '${unsent > 0 ? ' Ждут отправки: $unsent.' : ''}'
                '${receipts > 0 ? ' Чеков ждут кассу: $receipts.' : ''}';
          } else if (receipts > 0) {
            text = 'Чеков ждут кассу: $receipts — отправляются автоматически.';
          } else {
            text = null;
          }
          final failed = kSaasMode ? FiscalFailed.list.value.length : 0;
          final bar = AnimatedSize(
            duration: const Duration(milliseconds: 220),
            child: text == null
                ? const SizedBox(width: double.infinity)
                : Container(
                    width: double.infinity,
                    padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 8),
                    color: AppColors.wash(AppColors.warning, 0.16),
                    child: Row(
                      children: [
                        Icon(online ? Icons.receipt_long_rounded : Icons.wifi_off_rounded,
                            size: 18, color: AppColors.warning),
                        const SizedBox(width: 10),
                        Expanded(child: Text(text, style: const TextStyle(fontSize: 13))),
                      ],
                    ),
                  ),
          );
          final noCodes = kSaasMode ? FiscalQueue.noCodes.value : null;
          final lost = kSaasMode ? IntegrationHealth.lost.value : const <String, String>{};
          if (failed == 0 && noCodes == null && lost.isEmpty) return bar;
          return Column(mainAxisSize: MainAxisSize.min, children: [
            bar,
            if (failed > 0) _FailedBar(failed),
            for (final e in lost.entries) _LostBar(e.key, e.value),
            if (noCodes != null)
              _RejectedBar(
                'Касса не приняла код товара «Честного знака» — чек пробит без него. Включите в настройках кассового '
                'аппарата режим «Общественное питание» и проверьте, что он работает по ФФД 1.2. Ответ кассы: $noCodes',
                onClose: () => FiscalQueue.noCodes.value = null,
              ),
          ]);
        },
      );
  }
}

class _RejectedBar extends StatelessWidget {
  const _RejectedBar(this.text, {required this.onClose});
  final String text;
  final VoidCallback onClose;

  @override
  Widget build(BuildContext context) => Container(
        width: double.infinity,
        padding: const EdgeInsets.fromLTRB(14, 6, 4, 6),
        color: AppColors.wash(AppColors.danger, 0.14),
        child: Row(
          children: [
            Icon(Icons.error_outline_rounded, size: 18, color: AppColors.danger),
            const SizedBox(width: 10),
            Expanded(child: Text(text, style: const TextStyle(fontSize: 13))),
            IconButton(
              tooltip: 'Понятно',
              icon: const Icon(Icons.close_rounded, size: 18),
              onPressed: onClose,
            ),
          ],
        ),
      );
}

/// Устройство работало и замолчало: знать об этом надо до того, как гость
/// попросит счёт. Ответило — полоса уходит сама.
class _LostBar extends StatelessWidget {
  const _LostBar(this.id, this.why);
  final String id, why;

  @override
  Widget build(BuildContext context) => Container(
        key: ValueKey('lost-$id'),
        width: double.infinity,
        padding: const EdgeInsets.fromLTRB(14, 4, 4, 4),
        color: AppColors.wash(AppColors.warning, 0.16),
        child: Row(children: [
          Icon(Icons.power_off_rounded, size: 18, color: AppColors.warning),
          const SizedBox(width: 10),
          Expanded(
            child: Text('Не отвечает ${IntegrationHealth.titles[id]}. $why',
                maxLines: 3, overflow: TextOverflow.ellipsis, style: const TextStyle(fontSize: 13)),
          ),
          TextButton(onPressed: () => IntegrationHealth.check([id]), child: const Text('Проверить')),
        ]),
      );
}

/// Кассовый чек сам не пробьётся — это нарушение 54-ФЗ, строка не
/// закрывается, пока чек не пробьют.
class _FailedBar extends StatelessWidget {
  const _FailedBar(this.count);
  final int count;

  @override
  Widget build(BuildContext context) => Material(
        color: AppColors.wash(AppColors.danger, 0.14),
        child: InkWell(
          onTap: () => FiscalFailedSheet.show(context),
          child: Padding(
            padding: const EdgeInsets.fromLTRB(14, 6, 8, 6),
            child: Row(children: [
              Icon(Icons.receipt_long_rounded, size: 18, color: AppColors.danger),
              const SizedBox(width: 10),
              Expanded(
                child: Text(count == 1 ? 'Не пробит кассовый чек' : 'Не пробиты кассовые чеки: $count',
                    style: const TextStyle(fontSize: 13, fontWeight: FontWeight.w600)),
              ),
              TextButton(onPressed: () => FiscalFailedSheet.show(context), child: const Text('Разобрать')),
            ]),
          ),
        ),
      );
}
