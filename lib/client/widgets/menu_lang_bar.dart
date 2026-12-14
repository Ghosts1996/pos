import 'package:flutter/material.dart';

import '../services/menu_translate.dart';
import '../theme/kolibri_theme.dart';

/// Переключатель языка меню — компактная «таблетка» RU · EN · 中文
/// (как в веб-версии гостя), а не кнопки во всю ширину.
class MenuLangBar extends StatelessWidget {
  final MenuTranslate translate;
  const MenuLangBar({super.key, required this.translate});

  @override
  Widget build(BuildContext context) {
    final t = translate;
    final note = t.busy
        ? 'Переводим…'
        : t.lang != 'ru'
            ? 'Перевод автоматический'
            : '';
    return Wrap(
      crossAxisAlignment: WrapCrossAlignment.center,
      spacing: 12,
      runSpacing: 6,
      children: [
        SingleChildScrollView(
          scrollDirection: Axis.horizontal,
          child: Container(
          padding: const EdgeInsets.all(3),
          decoration: BoxDecoration(
            color: KolibriColors.surface,
            borderRadius: BorderRadius.circular(999),
            border: Border.all(color: KolibriColors.border),
          ),
          child: Row(
            mainAxisSize: MainAxisSize.min,
            children: [
              for (final (id, label) in MenuTranslate.langs)
                _Seg(
                  key: ValueKey('mlang-$id'),
                  label: label,
                  on: t.lang == id,
                  onTap: t.busy ? null : () => t.choose(id),
                ),
            ],
          ),
        ),
        ),
        if (note.isNotEmpty) Text(note, style: TextStyle(color: KolibriColors.textMuted, fontSize: 12)),
      ],
    );
  }
}

class _Seg extends StatelessWidget {
  final String label;
  final bool on;
  final VoidCallback? onTap;
  const _Seg({super.key, required this.label, required this.on, required this.onTap});

  @override
  Widget build(BuildContext context) => Semantics(
        button: true,
        selected: on,
        label: 'Язык меню: $label',
        child: InkWell(
          onTap: onTap,
          borderRadius: BorderRadius.circular(999),
          child: AnimatedContainer(
            duration: const Duration(milliseconds: 180),
            constraints: const BoxConstraints(minWidth: 44, minHeight: 40),
            padding: const EdgeInsets.symmetric(horizontal: 12),
            alignment: Alignment.center,
            decoration: BoxDecoration(
              color: on ? KolibriColors.primary : Colors.transparent,
              borderRadius: BorderRadius.circular(999),
            ),
            child: Text(
              label,
              style: TextStyle(
                fontSize: 13,
                fontWeight: FontWeight.w700,
                letterSpacing: .4,
                color: on ? KolibriColors.onPrimary : KolibriColors.textMuted,
              ),
            ),
          ),
        ),
      );
}
