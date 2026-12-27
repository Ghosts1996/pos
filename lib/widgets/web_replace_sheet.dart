import 'package:flutter/material.dart';

import '../services/web/web_twins.dart';
import '../theme/app_colors.dart';
import '../theme/app_theme.dart';

/// «Это новый айфон или вместо прежнего?» — номер прежнего; null — новый.
Future<String?> askWebReplace(BuildContext context, List<WebTwin> others) => showModalBottomSheet<String?>(
      context: context,
      isScrollControlled: true,
      isDismissible: false,
      enableDrag: false,
      useSafeArea: true,
      builder: (context) => _ReplaceSheet(others),
    );

class _ReplaceSheet extends StatelessWidget {
  const _ReplaceSheet(this.others);
  final List<WebTwin> others;

  static String seen(DateTime? at, DateTime now) {
    if (at == null) return 'ещё не работал';
    final d = now.difference(at);
    if (d.inMinutes < 60) return 'работал меньше часа назад';
    if (d.inHours < 24) return 'работал ${d.inHours} ч назад';
    return 'работал ${d.inDays} дн. назад';
  }

  @override
  Widget build(BuildContext context) => SafeArea(
        child: SingleChildScrollView(
          padding: const EdgeInsets.fromLTRB(20, 20, 20, 16),
          child: Column(mainAxisSize: MainAxisSize.min, crossAxisAlignment: CrossAxisAlignment.stretch, children: [
            Text('Это новый айфон?', style: AppFonts.display(24)),
            const SizedBox(height: 8),
            Text('Новый займёт ещё одно место в тарифе. Если вы поменяли телефон или заново поставили значок, выберите прежний: его место перейдёт сюда, а сам он отключится.',
                style: TextStyle(color: AppColors.textMuted, fontSize: 14, height: 1.4)),
            const SizedBox(height: 18),
            FilledButton(
              key: const Key('web-new-device'),
              style: FilledButton.styleFrom(minimumSize: const Size.fromHeight(52)),
              onPressed: () => Navigator.pop(context),
              child: const Text('Да, новый'),
            ),
            const SizedBox(height: 18),
            Text('Вместо прежнего', style: TextStyle(color: AppColors.textMuted, fontSize: 13)),
            for (final d in others)
              ListTile(
                key: Key('web-old-${d.id}'),
                contentPadding: EdgeInsets.zero,
                minTileHeight: 56,
                leading: Icon(d.model == 'iPad' ? Icons.tablet_mac_rounded : Icons.phone_iphone_rounded, color: AppColors.brass),
                title: Text(d.name.isEmpty ? (d.model == 'iPad' ? 'Айпад' : 'Айфон') : d.name),
                subtitle: Text(seen(d.seenAt, DateTime.now())),
                trailing: const Text('Заменить'),
                onTap: () => Navigator.pop(context, d.id),
              ),
          ]),
        ),
      );
}
