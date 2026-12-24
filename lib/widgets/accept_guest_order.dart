import 'package:flutter/material.dart';

import '../models/client_models.dart';
import '../models/employee.dart';
import '../services/guest_link_service.dart';
import '../services/kitchen_print.dart';
import '../utils/human_error.dart';
import 'printer_issue_snack.dart';

/// «В чек» у заказа гостя: позиции — в счёт, бегунок — в цех.
Future<void> acceptOrderAndPrint(BuildContext context, GuestOrder order, Employee employee) async {
  // Обращение исчезает с экрана вместе со своей карточкой — сообщения
  // показываем через экран под ней.
  final messenger = ScaffoldMessenger.maybeOf(context);
  final nav = Navigator.maybeOf(context, rootNavigator: true);
  try {
    await GuestLinkService().acceptGuestOrder(order, employee.name, employeeId: employee.id);
  } catch (e) {
    messenger?.showSnackBar(SnackBar(content: Text(humanError(e))));
    return;
  }
  final problem = await printAcceptedOrder(order.sessionId);
  final under = nav?.context;
  if (problem == null || under == null || !under.mounted) return;
  showPrinterIssue(under, 'Не напечаталось: $problem',
      detail: 'Заказ уже в счёте. Откройте стол и нажмите кнопку отправки ещё раз');
}
