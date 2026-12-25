import 'package:flutter/material.dart';

import '../../models/employee.dart';
import '../../utils/adaptive.dart';
import '../../widgets/revision_home.dart';

/// Ревизия из меню сотрудника: заводить и править позиции склада может только
/// администратор, а участвовать в подсчёте — любой сотрудник со сменой.
class InventoryCountEntryScreen extends StatelessWidget {
  final Employee employee;
  const InventoryCountEntryScreen({super.key, required this.employee});

  @override
  Widget build(BuildContext context) => Scaffold(
        appBar: AppBar(title: const Text('Ревизия')),
        body: CenteredBody(maxWidth: 760, child: RevisionHome(employee: employee)),
      );
}
