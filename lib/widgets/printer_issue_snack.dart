import 'package:flutter/material.dart';

import '../theme/app_colors.dart';

/// Короткое сообщение о проблеме с принтером (SaaS): не больше двух строк
/// над нижним краем и кнопка «Что делать →» — окно с понятными шагами.
/// Длинные тексты в снекбаре кассир не дочитывает, а настройки принтера
/// у администратора — поэтому шаги, а не переход в настройки с кассы.
void showPrinterIssue(BuildContext context, String title, {String? detail}) {
  final messenger = ScaffoldMessenger.maybeOf(context);
  if (messenger == null) return;
  messenger.hideCurrentSnackBar();
  messenger.showSnackBar(SnackBar(
    behavior: SnackBarBehavior.floating,
    duration: const Duration(seconds: 8),
    content: Row(children: [
      const Icon(Icons.print_disabled_outlined, size: 20, color: Colors.white70),
      const SizedBox(width: 10),
      Expanded(
        child: Text(
          detail == null || detail.isEmpty ? title : '$title\n$detail',
          maxLines: 2,
          overflow: TextOverflow.ellipsis,
          style: const TextStyle(height: 1.3),
        ),
      ),
    ]),
    action: SnackBarAction(
      label: 'Что делать →',
      onPressed: () => showPrinterHelp(context),
    ),
  ));
}

/// Шаги, если чек не печатается.
Future<void> showPrinterHelp(BuildContext context) {
  Widget step(String n, String t) => Padding(
        padding: const EdgeInsets.only(bottom: 10),
        child: Row(crossAxisAlignment: CrossAxisAlignment.start, children: [
          SizedBox(
            width: 22,
            child: Text(n, style: TextStyle(fontWeight: FontWeight.w700, color: AppColors.primary)),
          ),
          Expanded(child: Text(t, style: const TextStyle(height: 1.35))),
        ]),
      );
  return showDialog<void>(
    context: context,
    builder: (ctx) => AlertDialog(
      title: const Text('Чек не напечатался'),
      content: SingleChildScrollView(
        child: Column(mainAxisSize: MainAxisSize.min, children: [
          step('1', 'Проверьте бумагу и закрыта ли крышка принтера.'),
          step('2', 'Принтер включён? Индикатор горит без мигания.'),
          step('3', 'Сеть/Bluetooth/USB: принтер в той же сети Wi-Fi или кабель на месте.'),
          step('4', 'Администратор: Админ → «Интеграции» → «Чековый принтер» → «Тестовая печать».'),
          step('5', 'Кракозябры вместо букв — там же выберите «Картинкой» или «Подобрать кодировку».'),
        ]),
      ),
      actions: [TextButton(onPressed: () => Navigator.pop(ctx), child: const Text('Понятно'))],
    ),
  );
}
