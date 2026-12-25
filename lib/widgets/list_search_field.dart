import 'package:flutter/material.dart';

import '../theme/app_colors.dart';

/// Совпадает ли строка поиска с текстами: без регистра, «ё» = «е», все слова
/// поиска должны встретиться (в любом из текстов, с любого места).
bool searchMatches(String query, Iterable<String> texts) {
  String norm(String s) => s.toLowerCase().replaceAll('ё', 'е');
  final words = norm(query).split(RegExp(r'\s+')).where((w) => w.isNotEmpty).toList();
  if (words.isEmpty) return true;
  final hay = norm(texts.join(' '));
  return words.every(hay.contains);
}

/// Поле поиска над списком (склад: «Остатки», «Рецепты»; 23.12.2026, просьба
/// клиента «набирать слово, чтобы выдавал, а не крутить колесико»).
class ListSearchField extends StatefulWidget {
  final String hint;
  final ValueChanged<String> onChanged;
  const ListSearchField({super.key, required this.hint, required this.onChanged});

  @override
  State<ListSearchField> createState() => _ListSearchFieldState();
}

class _ListSearchFieldState extends State<ListSearchField> {
  final _c = TextEditingController();

  @override
  void dispose() {
    _c.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) => Padding(
        padding: const EdgeInsets.fromLTRB(12, 10, 12, 4),
        child: TextField(
          controller: _c,
          textInputAction: TextInputAction.search,
          onChanged: (v) {
            setState(() {});
            widget.onChanged(v);
          },
          decoration: InputDecoration(
            hintText: widget.hint,
            prefixIcon: const Icon(Icons.search),
            isDense: true,
            filled: true,
            fillColor: AppColors.surface,
            border: OutlineInputBorder(borderRadius: BorderRadius.circular(18)),
            suffixIcon: _c.text.isEmpty
                ? null
                : IconButton(
                    tooltip: 'Очистить',
                    icon: const Icon(Icons.close),
                    onPressed: () {
                      _c.clear();
                      setState(() {});
                      widget.onChanged('');
                      FocusScope.of(context).unfocus();
                    },
                  ),
          ),
        ),
      );
}

/// «Ничего не нашлось» под полем поиска.
class SearchNothingFound extends StatelessWidget {
  final String query;
  const SearchNothingFound({super.key, required this.query});

  @override
  Widget build(BuildContext context) => Padding(
        padding: const EdgeInsets.fromLTRB(24, 32, 24, 24),
        child: Text('По запросу «${query.trim()}» ничего не нашлось',
            textAlign: TextAlign.center, style: TextStyle(color: AppColors.textMuted)),
      );
}
