import 'package:flutter/material.dart';

import '../services/birthday_service.dart';

/// День и месяц рождения, без года. [monthName] — подпись месяца на языке
/// экрана; [clearable] — можно убрать дату (вернётся (0, 0)).
Future<(int day, int month)?> pickBirthday(
  BuildContext context, {
  int day = 0,
  int month = 0,
  bool clearable = false,
  String title = 'День рождения',
  String note = '',
  String save = 'Сохранить',
  String cancel = 'Отмена',
  String dayLabel = 'День',
  String monthLabel = 'Месяц',
  String Function(int month)? monthName,
}) =>
    showDialog<(int, int)>(
      context: context,
      builder: (_) => _BirthdayDialog(
          day: day == 0 ? 1 : day,
          month: month == 0 ? 1 : month,
          clearable: clearable,
          texts: (title, note, save, cancel, dayLabel, monthLabel),
          monthName: monthName ?? (m) => BirthdayService.months[m - 1]),
    );

class _BirthdayDialog extends StatefulWidget {
  final int day, month;
  final bool clearable;
  final (String, String, String, String, String, String) texts;
  final String Function(int month) monthName;
  const _BirthdayDialog(
      {required this.day, required this.month, required this.clearable, required this.texts, required this.monthName});

  @override
  State<_BirthdayDialog> createState() => _BirthdayDialogState();
}

class _BirthdayDialogState extends State<_BirthdayDialog> {
  late int _day = widget.day, _month = widget.month;

  @override
  Widget build(BuildContext context) {
    final (title, note, save, cancel, dayLabel, monthLabel) = widget.texts;
    final days = DateTime(2000, _month + 1, 0).day;
    return AlertDialog(
      scrollable: true,
      title: Text(title),
      content: Column(mainAxisSize: MainAxisSize.min, crossAxisAlignment: CrossAxisAlignment.stretch, children: [
        if (note.isNotEmpty) ...[Text(note), const SizedBox(height: 14)],
        DropdownButtonFormField<int>(
          isExpanded: true,
          key: const ValueKey('birthday-month'),
          initialValue: _month,
          decoration: InputDecoration(labelText: monthLabel),
          items: [for (var m = 1; m <= 12; m++) DropdownMenuItem(value: m, child: Text(widget.monthName(m)))],
          onChanged: (v) => setState(() {
            _month = v ?? _month;
            _day = _day.clamp(1, DateTime(2000, _month + 1, 0).day);
          }),
        ),
        const SizedBox(height: 12),
        DropdownButtonFormField<int>(
          isExpanded: true,
          key: ValueKey('birthday-day-$_month'),
          initialValue: _day,
          decoration: InputDecoration(labelText: dayLabel),
          items: [for (var d = 1; d <= days; d++) DropdownMenuItem(value: d, child: Text('$d'))],
          onChanged: (v) => setState(() => _day = v ?? _day),
        ),
      ]),
      actions: [
        if (widget.clearable)
          TextButton(onPressed: () => Navigator.pop(context, (0, 0)), child: const Text('Убрать дату')),
        TextButton(onPressed: () => Navigator.pop(context), child: Text(cancel)),
        FilledButton(onPressed: () => Navigator.pop(context, (_day, _month)), child: Text(save)),
      ],
    );
  }
}
