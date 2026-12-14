import 'package:flutter/material.dart' hide Text;

import '../i18n/guest_lang.dart';
import '../services/menu_translate.dart';
import '../theme/kolibri_theme.dart';
import '../i18n/tr_text.dart';

/// Кнопка «Язык» внизу экранов гостя (меню, профиль): «🌐 English ›».
/// Нажатие — шторка со списком языков (как в веб-версии гостя). Язык
/// меняет весь интерфейс сразу; меню и афишу переводит ИИ заведения
/// (`MenuTranslate`), если он подключён.
class MenuLangBar extends StatelessWidget {
  final MenuTranslate translate;
  /// Показывать подпись о переводе меню (на экране меню).
  final bool menuNote;
  const MenuLangBar({super.key, required this.translate, this.menuNote = true});

  @override
  Widget build(BuildContext context) {
    final lang = GuestLangScope.of(context);
    return ListenableBuilder(
      listenable: translate,
      builder: (context, _) {
        final t = translate;
        final note = !menuNote
            ? ''
            : t.busy
                ? 'Переводим меню…'
                : t.error.isNotEmpty
                    ? t.error
                    : t.lang != 'ru' && t.available == true
                        ? 'Меню переведено автоматически'
                        : '';
        return Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            Semantics(
              button: true,
              label: 'Язык',
              child: Material(
                color: KolibriColors.surface,
                shape: StadiumBorder(side: BorderSide(color: KolibriColors.border)),
                elevation: 0,
                child: InkWell(
                  key: const ValueKey('lang-open'),
                  customBorder: const StadiumBorder(),
                  onTap: () => showGuestLangSheet(context, translate),
                  child: ConstrainedBox(
                    constraints: const BoxConstraints(minHeight: 44),
                    child: Padding(
                      padding: const EdgeInsetsDirectional.fromSTEB(14, 8, 12, 8),
                      child: Row(
                        mainAxisSize: MainAxisSize.min,
                        children: [
                          Icon(Icons.language_rounded, size: 18, color: KolibriColors.primary),
                          const SizedBox(width: 8),
                          // Имя языка — на нём самом, без перевода.
                          _Raw(lang.name, style: TextStyle(color: KolibriColors.textPrimary, fontSize: 15, fontWeight: FontWeight.w600)),
                          const SizedBox(width: 6),
                          Icon(Icons.expand_more_rounded, size: 18, color: KolibriColors.textMuted),
                        ],
                      ),
                    ),
                  ),
                ),
              ),
            ),
            if (note.isNotEmpty) ...[
              const SizedBox(height: 6),
              Text(note, textAlign: TextAlign.center, style: TextStyle(color: KolibriColors.textMuted, fontSize: 12)),
            ],
          ],
        );
      },
    );
  }
}

/// Текст без перевода (названия языков пишутся на своём языке).
class _Raw extends StatelessWidget {
  final String text;
  final TextStyle? style;
  const _Raw(this.text, {this.style});
  @override
  Widget build(BuildContext context) => RichText(
        text: TextSpan(text: text, style: DefaultTextStyle.of(context).style.merge(style)),
        textScaler: MediaQuery.textScalerOf(context),
        maxLines: 1,
        overflow: TextOverflow.ellipsis,
      );
}

/// Шторка выбора языка.
Future<void> showGuestLangSheet(BuildContext context, MenuTranslate translate) {
  return showModalBottomSheet<void>(
    context: context,
    useSafeArea: true,
    isScrollControlled: true,
    backgroundColor: KolibriColors.surface,
    shape: const RoundedRectangleBorder(borderRadius: BorderRadius.vertical(top: Radius.circular(24))),
    builder: (ctx) => _LangSheet(translate: translate),
  );
}

class _LangSheet extends StatefulWidget {
  final MenuTranslate translate;
  const _LangSheet({required this.translate});
  @override
  State<_LangSheet> createState() => _LangSheetState();
}

class _LangSheetState extends State<_LangSheet> {
  String? _busy;

  Future<void> _pick(String id) async {
    setState(() => _busy = id);
    final ok = await GuestLang.instance.set(id);
    if (!mounted) return;
    setState(() => _busy = null);
    if (!ok) {
      ScaffoldMessenger.maybeOf(context)
          ?.showSnackBar(const SnackBar(content: Text('Не удалось загрузить язык — проверьте интернет')));
      return;
    }
    final t = widget.translate;
    if (t.available == true) {
      t.choose(id);
    } else {
      t.lang = id;
    }
    Navigator.of(context).maybePop();
  }

  @override
  Widget build(BuildContext context) {
    final cur = GuestLangScope.of(context).code;
    return SingleChildScrollView(
      padding: const EdgeInsets.fromLTRB(20, 10, 20, 20),
      child: Column(
        mainAxisSize: MainAxisSize.min,
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          Center(
            child: Container(
              width: 40,
              height: 4,
              decoration: BoxDecoration(color: KolibriColors.border, borderRadius: BorderRadius.circular(2)),
            ),
          ),
          const SizedBox(height: 16),
          Row(children: [
            Icon(Icons.language_rounded, color: KolibriColors.primary),
            const SizedBox(width: 10),
            Text('Язык', style: KolibriFonts.display(26, color: KolibriColors.textPrimary)),
          ]),
          const SizedBox(height: 12),
          DecoratedBox(
            decoration: BoxDecoration(
              border: Border.all(color: KolibriColors.border),
              borderRadius: BorderRadius.circular(16),
            ),
            child: ClipRRect(
              borderRadius: BorderRadius.circular(16),
              child: Column(
                children: [
                  for (final (i, l) in GuestLang.langs.indexed) ...[
                    if (i > 0) Divider(height: 1, thickness: 1, color: KolibriColors.border),
                    _LangRow(
                      key: ValueKey('lang-${l.id}'),
                      name: l.name,
                      ru: l.id == 'ru' ? '' : l.ru,
                      on: l.id == cur,
                      busy: _busy == l.id,
                      rtl: l.id == 'ar',
                      onTap: _busy == null ? () => _pick(l.id) : null,
                    ),
                  ],
                ],
              ),
            ),
          ),
          const SizedBox(height: 12),
          Text(
            'Меню переводит заведение автоматически. Перечень позиций 18+ и юридические тексты — на русском, как требует закон.',
            style: TextStyle(color: KolibriColors.textMuted, fontSize: 12, height: 1.4),
          ),
        ],
      ),
    );
  }
}

class _LangRow extends StatelessWidget {
  final String name;
  final String ru;
  final bool on;
  final bool busy;
  final bool rtl;
  final VoidCallback? onTap;
  const _LangRow({
    super.key,
    required this.name,
    required this.ru,
    required this.on,
    required this.busy,
    required this.rtl,
    required this.onTap,
  });

  @override
  Widget build(BuildContext context) => Semantics(
        button: true,
        selected: on,
        label: name,
        child: InkWell(
          onTap: onTap,
          child: ConstrainedBox(
            constraints: const BoxConstraints(minHeight: 56),
            child: Padding(
              padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 8),
              child: Row(
                children: [
                  Expanded(
                    child: Column(
                      crossAxisAlignment: rtl ? CrossAxisAlignment.end : CrossAxisAlignment.start,
                      mainAxisSize: MainAxisSize.min,
                      children: [
                        _Raw(name, style: TextStyle(
                          fontSize: 16,
                          fontWeight: FontWeight.w600,
                          color: on ? KolibriColors.primary : KolibriColors.textPrimary,
                        )),
                        if (ru.isNotEmpty) _Raw(ru, style: TextStyle(fontSize: 12, color: KolibriColors.textMuted)),
                      ],
                    ),
                  ),
                  const SizedBox(width: 12),
                  AnimatedContainer(
                    duration: const Duration(milliseconds: 180),
                    width: 26,
                    height: 26,
                    decoration: BoxDecoration(
                      shape: BoxShape.circle,
                      color: on ? KolibriColors.primary : Colors.transparent,
                      border: Border.all(color: on ? KolibriColors.primary : KolibriColors.border),
                    ),
                    child: busy
                        ? Padding(
                            padding: const EdgeInsets.all(5),
                            child: CircularProgressIndicator(strokeWidth: 2, color: KolibriColors.primary),
                          )
                        : on
                            ? Icon(Icons.check_rounded, size: 16, color: KolibriColors.onPrimary)
                            : null,
                  ),
                ],
              ),
            ),
          ),
        ),
      );
}
