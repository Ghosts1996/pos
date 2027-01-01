import 'package:flutter/material.dart';

import '../theme/app_colors.dart';
import '../utils/stock_expiry.dart';
import '../utils/ask_date.dart';

/// Поле «Годен до» для прихода (только SaaS): необязательно. Нажатие —
/// календарь, крестик — убрать срок. Высота нажатия ≥ 48.
class ExpiryField extends StatelessWidget {
  final DateTime? value;
  final ValueChanged<DateTime?> onChanged;

  /// Подсказка под полем; в списке строк накладной она ни к чему.
  final bool hint;
  const ExpiryField({super.key, required this.value, required this.onChanged, this.hint = true});

  @override
  Widget build(BuildContext context) {
    final v = value;
    return InkWell(
      borderRadius: BorderRadius.circular(14),
      onTap: () async {
        final now = DateTime.now();
        final picked = await askDay(
          context: context,
          initialDate: v ?? now.add(const Duration(days: 3)),
          firstDate: DateTime(now.year, now.month, now.day).subtract(const Duration(days: 30)),
          lastDate: DateTime(now.year + 5),
          helpText: 'Годен до',
          cancelText: 'Отмена',
          confirmText: 'Готово',
        );
        if (picked != null) onChanged(picked);
      },
      child: InputDecorator(
        decoration: InputDecoration(
          labelText: hint ? 'Годен до (необязательно)' : 'Годен до',
          helperText: hint ? 'За 48 часов до конца срока касса и бот напомнят' : null,
          suffixIcon: v == null
              ? const Icon(Icons.event_outlined)
              : IconButton(
                  tooltip: 'Убрать срок',
                  icon: const Icon(Icons.close),
                  onPressed: () => onChanged(null),
                ),
        ),
        child: ConstrainedBox(
          constraints: const BoxConstraints(minHeight: 24),
          child: Text(
            v == null ? 'не указан' : '${dayMonth(v)}.${v.year}',
            style: TextStyle(color: v == null ? AppColors.textMuted : null),
          ),
        ),
      ),
    );
  }
}
