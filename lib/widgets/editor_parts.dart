import 'package:flutter/material.dart';

import '../theme/app_colors.dart';
import '../theme/app_theme.dart';

/// Части больших форм (карточка блюда, приёмка товара): раздел с подписью,
/// выбор одного из нескольких, строка «настройка — значение», список
/// вариантов снизу. Один вид во всех формах — касса читается с ходу.

/// Раздел формы: подпись капителью и карточка под ней.
class EditorSection extends StatelessWidget {
  final String title;
  final Widget? trailing;
  final List<Widget> children;
  final EdgeInsets padding;

  const EditorSection({
    super.key,
    required this.title,
    this.trailing,
    required this.children,
    this.padding = const EdgeInsets.fromLTRB(16, 16, 16, 16),
  });

  @override
  Widget build(BuildContext context) {
    return Padding(
      padding: const EdgeInsets.only(bottom: 20),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          Padding(
            padding: const EdgeInsets.fromLTRB(4, 0, 4, 8),
            child: Row(
              children: [
                Expanded(child: Semantics(header: true, child: Text(title.toUpperCase(), style: AppFonts.overline))),
                if (trailing != null) trailing!,
              ],
            ),
          ),
          // Material, а не просто цвет: нажатие на строку внутри видно.
          Material(
            color: AppColors.surface,
            clipBehavior: Clip.antiAlias,
            shape: RoundedRectangleBorder(
              borderRadius: BorderRadius.circular(20),
              side: BorderSide(color: AppColors.border),
            ),
            child: Padding(
              padding: padding,
              child: Column(crossAxisAlignment: CrossAxisAlignment.stretch, children: children),
            ),
          ),
        ],
      ),
    );
  }
}

/// Один вариант переключателя [ChoiceBar].
class ChoiceBarItem<T> {
  final T value;
  final String label;
  const ChoiceBarItem(this.value, this.label);
}

/// Выбор одного из двух–четырёх вариантов в одну строку. Выбранный — заливка,
/// остальные — тихие. Нажатие ≥ 44 dp, крупный шрифт переносит слова.
class ChoiceBar<T> extends StatelessWidget {
  final List<ChoiceBarItem<T>> items;
  final T value;
  final ValueChanged<T> onChanged;

  const ChoiceBar({super.key, required this.items, required this.value, required this.onChanged});

  @override
  Widget build(BuildContext context) {
    return MediaQuery.withClampedTextScaling(
      maxScaleFactor: 1.25,
      child: DecoratedBox(
        decoration: BoxDecoration(
          color: AppColors.background,
          borderRadius: BorderRadius.circular(16),
          border: Border.all(color: AppColors.border),
        ),
        child: Padding(
          padding: const EdgeInsets.all(3),
          child: IntrinsicHeight(
            child: Row(
              crossAxisAlignment: CrossAxisAlignment.stretch,
              children: [
                for (final i in items) Expanded(child: _segment(i)),
              ],
            ),
          ),
        ),
      ),
    );
  }

  Widget _segment(ChoiceBarItem<T> i) {
    final on = i.value == value;
    return Semantics(
      button: true,
      selected: on,
      child: Material(
        color: on ? AppColors.palette.chipSelected : Colors.transparent,
        borderRadius: BorderRadius.circular(9),
        child: InkWell(
          key: ValueKey('choice-${i.label}'),
          borderRadius: BorderRadius.circular(9),
          onTap: on ? null : () => onChanged(i.value),
          child: ConstrainedBox(
            constraints: const BoxConstraints(minHeight: 44),
            child: Center(
              child: Padding(
                padding: const EdgeInsets.symmetric(horizontal: 6, vertical: 6),
                child: Text(
                  i.label,
                  textAlign: TextAlign.center,
                  style: TextStyle(
                    fontSize: 13.5,
                    height: 1.15,
                    fontWeight: on ? FontWeight.w600 : FontWeight.w500,
                    color: on ? AppColors.palette.onChipSelected : AppColors.textMuted,
                  ),
                ),
              ),
            ),
          ),
        ),
      ),
    );
  }
}

/// Строка настройки: что это — мелко, значение — крупно, стрелка справа.
class EditorRow extends StatelessWidget {
  final String label;
  final String value;
  final VoidCallback onTap;
  final bool muted;
  final bool last;

  const EditorRow({
    super.key,
    required this.label,
    required this.value,
    required this.onTap,
    this.muted = false,
    this.last = false,
  });

  @override
  Widget build(BuildContext context) {
    return DecoratedBox(
      decoration: BoxDecoration(
        border: last ? null : Border(bottom: BorderSide(color: AppColors.palette.divider)),
      ),
      child: InkWell(
        onTap: onTap,
        child: ConstrainedBox(
          constraints: const BoxConstraints(minHeight: 58),
          child: Padding(
            padding: const EdgeInsets.symmetric(vertical: 9),
            child: Row(
              children: [
                Expanded(
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    mainAxisSize: MainAxisSize.min,
                    children: [
                      Text(label, style: TextStyle(fontSize: 12.5, color: AppColors.textMuted)),
                      const SizedBox(height: 2),
                      Text(
                        value,
                        style: TextStyle(
                          fontSize: 15.5,
                          fontWeight: FontWeight.w600,
                          color: muted ? AppColors.textMuted : AppColors.textPrimary,
                        ),
                      ),
                    ],
                  ),
                ),
                const SizedBox(width: 8),
                Icon(Icons.chevron_right_rounded, color: AppColors.textMuted),
              ],
            ),
          ),
        ),
      ),
    );
  }
}

/// Пояснение под полем: коротко, приглушённо.
class EditorHint extends StatelessWidget {
  final String text;
  final Color? color;
  final EdgeInsets padding;
  const EditorHint(this.text, {super.key, this.color, this.padding = const EdgeInsets.only(top: 8)});

  @override
  Widget build(BuildContext context) => Padding(
        padding: padding,
        child: Text(text, style: TextStyle(fontSize: 13, height: 1.35, color: color ?? AppColors.textMuted)),
      );
}

/// Подсказка кассы с кнопкой: «Похоже на алкоголь — поставить?».
class EditorTip extends StatelessWidget {
  final String text;
  final String action;
  final VoidCallback onAction;
  const EditorTip({super.key, required this.text, required this.action, required this.onAction});

  @override
  Widget build(BuildContext context) {
    return Container(
      margin: const EdgeInsets.only(top: 10),
      padding: const EdgeInsets.fromLTRB(12, 6, 6, 6),
      decoration: BoxDecoration(
        color: AppColors.wash(AppColors.brass, .12),
        borderRadius: BorderRadius.circular(16),
      ),
      child: Row(
        children: [
          Icon(Icons.auto_awesome_outlined, size: 18, color: AppColors.brass),
          const SizedBox(width: 10),
          Expanded(child: Text(text, style: TextStyle(fontSize: 13, height: 1.3, color: AppColors.textPrimary))),
          TextButton(
            style: TextButton.styleFrom(minimumSize: const Size(48, 44), foregroundColor: AppColors.accent),
            onPressed: onAction,
            child: Text(action),
          ),
        ],
      ),
    );
  }
}

/// Вариант в списке [showChoiceSheet].
class SheetChoice<T> {
  final T value;
  final String title;
  final String subtitle;
  const SheetChoice(this.value, this.title, [this.subtitle = '']);
}

/// Список вариантов снизу экрана: у каждого — что это значит простыми
/// словами. Возвращает выбранный или null (закрыли).
Future<T?> showChoiceSheet<T>(
  BuildContext context, {
  required String title,
  required List<SheetChoice<T>> items,
  required T value,
  String note = '',
}) {
  return showModalBottomSheet<T>(
    context: context,
    isScrollControlled: true,
    useSafeArea: true,
    constraints: const BoxConstraints(maxWidth: 640),
    builder: (ctx) => SafeArea(
      top: false,
      child: ListView(
        shrinkWrap: true,
        padding: const EdgeInsets.fromLTRB(8, 18, 8, 12),
        children: [
          Padding(
            padding: const EdgeInsets.fromLTRB(16, 0, 16, 10),
            child: Text(title, style: const TextStyle(fontSize: 19, fontWeight: FontWeight.w600)),
          ),
          for (final i in items)
            InkWell(
              borderRadius: BorderRadius.circular(16),
              onTap: () => Navigator.pop(ctx, i.value),
              child: ConstrainedBox(
                constraints: const BoxConstraints(minHeight: 56),
                child: Padding(
                  padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 9),
                  child: Row(
                    children: [
                      Expanded(
                        child: Column(
                          crossAxisAlignment: CrossAxisAlignment.start,
                          mainAxisSize: MainAxisSize.min,
                          children: [
                            Text(i.title, style: const TextStyle(fontSize: 15.5, fontWeight: FontWeight.w600)),
                            if (i.subtitle.isNotEmpty)
                              Padding(
                                padding: const EdgeInsets.only(top: 2),
                                child: Text(i.subtitle,
                                    style: TextStyle(fontSize: 13, height: 1.3, color: AppColors.textMuted)),
                              ),
                          ],
                        ),
                      ),
                      const SizedBox(width: 12),
                      Icon(
                        i.value == value ? Icons.radio_button_checked_rounded : Icons.radio_button_unchecked_rounded,
                        color: i.value == value ? AppColors.palette.controlOn : AppColors.textMuted,
                      ),
                    ],
                  ),
                ),
              ),
            ),
          if (note.isNotEmpty)
            Padding(
              padding: const EdgeInsets.fromLTRB(16, 10, 16, 6),
              child: Text(note, style: TextStyle(fontSize: 12.5, height: 1.4, color: AppColors.textMuted)),
            ),
        ],
      ),
    ),
  );
}
