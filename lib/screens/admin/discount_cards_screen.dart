import '../../theme/app_colors.dart';
import 'package:flutter/material.dart';
import '../../models/discount_card.dart';
import '../../services/firestore_service.dart';
import '../../utils/adaptive.dart';
import '../../utils/parse.dart';
import '../../widgets/data_wait.dart';

class DiscountCardsScreen extends StatelessWidget {
  const DiscountCardsScreen({super.key});

  @override
  Widget build(BuildContext context) {
    final fs = FirestoreService();
    return Scaffold(
      appBar: AppBar(title: const Text('Скидочные карты')),
      floatingActionButton: FloatingActionButton(
        onPressed: () => _editCard(context, fs, null),
        child: const Icon(Icons.add),
      ),
      body: CenteredBody(
        maxWidth: 760,
        child: StreamBuilder<List<DiscountCard>>(
          stream: fs.discountCardsStream(),
          builder: (context, snap) {
            if (!snap.hasData) return DataWait(snap.error);
            final cards = snap.data!;
            if (cards.isEmpty) return const Center(child: Text('Карт пока нет'));
            return ListView(
              // Снизу — место под кнопку «+».
              padding: const EdgeInsets.only(bottom: 96),
              children: cards
                  .map((c) => ListTile(
                        leading: Icon(Icons.card_giftcard, color: c.active ? null : AppColors.textMuted),
                        title: Text('${c.guestName} · №${c.cardNumber}',
                            style: TextStyle(color: c.active ? null : AppColors.textMuted)),
                        subtitle: Text(
                            'Скидка ${percentText(c.discountPercent)}% ${c.notes}'
                            '${c.active ? '' : ' · отключена'}'),
                        trailing: Row(
                          mainAxisSize: MainAxisSize.min,
                          children: [
                            Switch(
                              value: c.active,
                              onChanged: (v) => fs.setDiscountCardActive(c.id, v),
                            ),
                            IconButton(
                              icon: const Icon(Icons.delete_outline),
                              onPressed: () async {
                                final confirm = await showDialog<bool>(
                                  context: context,
                                  builder: (ctx) => AlertDialog(
                                    scrollable: true,
                                    title: const Text('Удалить карту?'),
                                    content: Text('Карта «${c.guestName} · №${c.cardNumber}» будет удалена.'),
                                    actions: [
                                      TextButton(
                                          onPressed: () => Navigator.pop(ctx, false),
                                          child: const Text('Отмена')),
                                      FilledButton(
                                        style: FilledButton.styleFrom(backgroundColor: AppColors.danger),
                                        onPressed: () => Navigator.pop(ctx, true),
                                        child: const Text('Удалить'),
                                      ),
                                    ],
                                  ),
                                );
                                if (confirm == true) await fs.deleteDiscountCard(c.id);
                              },
                            ),
                          ],
                        ),
                        onTap: () => _editCard(context, fs, c),
                      ))
                  .toList(),
            );
          },
        ),
      ),
    );
  }

  Future<void> _editCard(BuildContext context, FirestoreService fs, DiscountCard? card) async {
    final numberCtrl = TextEditingController(text: card?.cardNumber ?? '');
    final nameCtrl = TextEditingController(text: card?.guestName ?? '');
    final percentCtrl = TextEditingController(text: card == null ? '' : numText(card.discountPercent));
    final notesCtrl = TextEditingController(text: card?.notes ?? '');
    String? numberError, percentError;

    final ok = await showDialog<bool>(
      context: context,
      builder: (ctx) => StatefulBuilder(builder: (ctx, setLocal) => AlertDialog(
        scrollable: true,
        title: Text(card == null ? 'Новая карта' : 'Редактировать карту'),
        content: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            TextField(
                controller: numberCtrl, decoration: InputDecoration(labelText: 'Номер карты', errorText: numberError)),
            const SizedBox(height: 12),
            // Только имя: карта хранится в облачной базе, и полное ФИО или
            // телефон здесь были бы лишними персональными данными (152-ФЗ).
            TextField(
              controller: nameCtrl,
              decoration:
                  const InputDecoration(labelText: 'Имя гостя', helperText: 'Только имя — без фамилии и телефона'),
            ),
            const SizedBox(height: 12),
            TextField(
              controller: percentCtrl,
              decoration: InputDecoration(labelText: 'Скидка, %', errorText: percentError),
              keyboardType: TextInputType.number,
            ),
            const SizedBox(height: 12),
            TextField(
              controller: notesCtrl,
              decoration: const InputDecoration(labelText: 'Заметка', helperText: 'Без телефонов и документов гостя'),
            ),
          ],
        ),
        actions: [
          TextButton(onPressed: () => Navigator.pop(ctx, false), child: const Text('Отмена')),
          FilledButton(
              onPressed: () {
                setLocal(() {
                  numberError = numberCtrl.text.trim().isEmpty ? 'Укажите номер карты' : null;
                  // 0 % — карта без скидки (для заметки о госте), её тоже можно хранить.
                  percentError = parsePercent(percentCtrl.text) == null && parseNumber(percentCtrl.text) != 0
                      ? 'Число от 0 до 100'
                      : null;
                });
                if (numberError == null && percentError == null) Navigator.pop(ctx, true);
              },
              child: const Text('Сохранить')),
        ],
      )),
    );
    if (ok != true || numberCtrl.text.trim().isEmpty) return;
    final newCard = DiscountCard(
      id: card?.id ?? '',
      cardNumber: numberCtrl.text.trim(),
      guestName: nameCtrl.text.trim(),
      discountPercent: parsePercent(percentCtrl.text) ?? 0,
      notes: notesCtrl.text.trim(),
      active: card?.active ?? true,
    );
    if (card == null) {
      await fs.addDiscountCard(newCard);
    } else {
      await fs.updateDiscountCard(newCard);
    }
  }
}
