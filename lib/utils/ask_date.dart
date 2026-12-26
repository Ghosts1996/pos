import 'package:flutter/material.dart';

/// Выбор дня. Прежняя дата вне рамок (старый банкет, «этот месяц» до 31-го) —
/// ближайший возможный день: сам календарь на ней падает.
Future<DateTime?> askDay({
  required BuildContext context,
  required DateTime initialDate,
  required DateTime firstDate,
  required DateTime lastDate,
  String? helpText,
  String? cancelText,
  String? confirmText,
  TransitionBuilder? builder,
}) =>
    showDatePicker(
        context: context, initialDate: _within(initialDate, firstDate, lastDate), firstDate: firstDate, lastDate: lastDate, helpText: helpText, cancelText: cancelText, confirmText: confirmText, builder: builder);

/// Выбор периода — так же.
Future<DateTimeRange?> askDays({
  required BuildContext context,
  required DateTime firstDate,
  required DateTime lastDate,
  DateTimeRange? initialDateRange,
  String? helpText,
  String? cancelText,
  String? confirmText,
  TransitionBuilder? builder,
}) =>
    showDateRangePicker(
        context: context,
        firstDate: firstDate,
        lastDate: lastDate,
        initialDateRange: initialDateRange == null
            ? null
            : DateTimeRange(start: _within(initialDateRange.start, firstDate, lastDate), end: _within(initialDateRange.end, firstDate, lastDate)),
        helpText: helpText,
        cancelText: cancelText,
        confirmText: confirmText,
        builder: builder);

DateTime _within(DateTime d, DateTime first, DateTime last) {
  final day = DateUtils.dateOnly(d), a = DateUtils.dateOnly(first), b = DateUtils.dateOnly(last);
  return day.isBefore(a) ? a : (day.isAfter(b) ? b : day);
}
