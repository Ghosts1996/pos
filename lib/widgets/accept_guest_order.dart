import 'package:flutter/material.dart';

import '../models/client_models.dart';
import '../models/employee.dart';
import '../models/table_model.dart';
import '../services/guest_link_service.dart';
import '../services/kitchen_print.dart';
import '../utils/human_error.dart';
import 'printer_issue_snack.dart';

/// Гость успел заказать то, что уже в стоп-листе. За столом такая позиция в
/// счёт не встаёт, в оформленном заказе с собой — встаёт.
String stoppedNote(List<String> names, {required bool inBill}) {
  final what = names.map((n) => '«$n»').join(', ');
  return inBill
      ? '$what — в стоп-листе. В чек добавили: проверьте с кухней или свяжитесь с гостем'
      : '$what — в стоп-листе, в счёт не попало. Скажите гостю';
}

/// «В чек» у заказа гостя: позиции — в счёт, бегунок — в цех.
Future<void> acceptOrderAndPrint(BuildContext context, GuestOrder order, Employee employee) async {
  // Обращение исчезает с экрана вместе со своей карточкой — сообщения
  // показываем через экран под ней.
  final messenger = ScaffoldMessenger.maybeOf(context);
  final nav = Navigator.maybeOf(context, rootNavigator: true);
  final List<String> stopped;
  try {
    stopped = await GuestLinkService().acceptGuestOrder(order, employee.name, employeeId: employee.id);
  } catch (e) {
    messenger?.showSnackBar(SnackBar(content: Text(humanError(e))));
    return;
  }
  if (stopped.isNotEmpty) {
    messenger?.showSnackBar(SnackBar(
      duration: const Duration(seconds: 8),
      content: Text(stoppedNote(stopped, inBill: order.tableId == TableModel.takeawayId)),
    ));
  }
  final problem = await printAcceptedOrder(order.sessionId);
  final under = nav?.context;
  if (problem == null || under == null || !under.mounted) return;
  showPrinterIssue(under, 'Не напечаталось: $problem',
      detail: 'Заказ уже в счёте, на бумаге его ещё нет', retry: () => reprintSlips(order.sessionId));
}
