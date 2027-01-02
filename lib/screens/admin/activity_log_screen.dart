import 'dart:convert';
import 'package:cloud_firestore/cloud_firestore.dart';
import '../../services/app_scope.dart';
import 'package:flutter/material.dart';
import '../../services/ai/ai_agents.dart';
import '../../services/ai/ai_scheduler.dart';
import '../../services/ai/ai_settings.dart';
import '../../services/audit_log_service.dart';
import '../../theme/app_colors.dart';
import '../../utils/human_error.dart';
import '../../utils/money.dart';
import '../../utils/parse.dart';
import '../../utils/table_label.dart' show pluralRu;
import '../../models/inventory_models.dart';
import '../../utils/adaptive.dart';
import '../../services/people_directory.dart';
import '../../widgets/ai_rich_text.dart';
import '../../build_info.dart';
import '../../widgets/empty_state_card.dart';
import '../../widgets/camera_record_button.dart';
import '../../widgets/data_wait.dart';

/// Три ленты в одном экране:
///  • «Сводки ИИ» — что фоновые агенты нашли и предложили;
///  • «Действия ИИ» — что агенты реально изменили в данных;
///  • «Журнал кассы» — удаления позиций, закрытия без оплаты, возвраты.
///
/// Отсюда же запускается ИИ-контролёр, который ищет аномалии в журнале.
class ActivityLogScreen extends StatelessWidget {
  const ActivityLogScreen({super.key});

  @override
  Widget build(BuildContext context) {
    return DefaultTabController(
      length: 3,
      child: Scaffold(
        appBar: AppBar(
          title: const Text('Активность и журнал'),
          bottom: const TabBar(
            tabs: [
              Tab(text: 'Сводки ИИ'),
              Tab(text: 'Действия ИИ'),
              Tab(text: 'Журнал кассы'),
            ],
          ),
        ),
        body: const CenteredBody(
          maxWidth: 900,
          child: TabBarView(
            children: [_NotesTab(), _AiActionsTab(), _AuditTab()],
          ),
        ),
      ),
    );
  }
}

class _NotesTab extends StatefulWidget {
  const _NotesTab();

  @override
  State<_NotesTab> createState() => _NotesTabState();
}

class _NotesTabState extends State<_NotesTab> {
  bool _busy = false;

  Future<void> _digestNow() async {
    setState(() => _busy = true);
    final messenger = ScaffoldMessenger.of(context);
    try {
      final text = await AiScheduler.instance.digestNow();
      messenger.showSnackBar(SnackBar(
          content: Text(text == null
              ? 'За последние сутки не было ни одного чека — разбирать пока нечего'
              : 'Разбор готов — он первый в списке')));
    } catch (e) {
      messenger.showSnackBar(SnackBar(content: Text(humanError(e))));
    } finally {
      if (mounted) setState(() => _busy = false);
    }
  }

  Widget _header() {
    final ready = AiSettingsStore.instance.current.isReady;
    return Container(
      margin: const EdgeInsets.fromLTRB(16, 16, 16, 0),
      padding: const EdgeInsets.all(14),
      decoration: BoxDecoration(
        color: AppColors.surface,
        borderRadius: BorderRadius.circular(18),
        border: Border.all(color: ready ? AppColors.border : AppColors.warning.withValues(alpha: 0.6)),
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Text(
            ready
                ? 'ИИ сам разбирает продажи, смены, журнал кассы, брони, отзывы, бонусы '
                    'и склад: каждое утро — сутки, по понедельникам — неделю. Имена '
                    'гостей, телефоны и адреса в ИИ не уходят, сотрудники — под номерами.'
                : 'ИИ не подключён, поэтому сводки не собираются. Добавьте ключ: '
                    'раздел «Настройки ИИ» в этом же меню.',
            style: TextStyle(color: AppColors.textMuted, height: 1.4),
          ),
          if (ready) ...[
            const SizedBox(height: 10),
            FilledButton.icon(
              onPressed: _busy ? null : _digestNow,
              icon: _busy
                  ? const SizedBox(
                      width: 16, height: 16, child: CircularProgressIndicator(strokeWidth: 2))
                  : const Icon(Icons.auto_awesome, size: 18),
              label: Text(_busy ? 'Собираю…' : 'Собрать разбор сейчас'),
            ),
          ],
        ],
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    return StreamBuilder<QuerySnapshot<Map<String, dynamic>>>(
      stream: AiScheduler.instance.notesStream(),
      builder: (context, snap) {
        if (!snap.hasData) return DataWait(snap.error);
        final docs = snap.data!.docs;
        if (docs.isEmpty) {
          return ListView(children: [
            _header(),
            Padding(
              padding: const EdgeInsets.all(24),
              child: Text('Сводок пока нет',
                  textAlign: TextAlign.center, style: TextStyle(color: AppColors.textMuted)),
            ),
          ]);
        }
        return ListView.separated(
          padding: const EdgeInsets.only(bottom: 16),
          itemCount: docs.length + 1,
          separatorBuilder: (_, __) => const SizedBox(height: 10),
          itemBuilder: (_, i) {
            if (i == 0) return _header();
            final d = docs[i - 1].data();
            final warning = d['priority'] == 'warning';
            final ts = d['createdAt'];
            final date = ts is Timestamp ? ts.toDate() : DateTime.now();
            return Container(
              margin: const EdgeInsets.symmetric(horizontal: 16),
              padding: const EdgeInsets.all(14),
              decoration: BoxDecoration(
                color: AppColors.surface,
                borderRadius: BorderRadius.circular(18),
                border: Border.all(
                    color: warning ? AppColors.warning.withValues(alpha: 0.6) : AppColors.border),
              ),
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Row(
                    children: [
                      Icon(warning ? Icons.warning_amber : Icons.auto_awesome,
                          size: 18, color: warning ? AppColors.warning : AppColors.accent),
                      const SizedBox(width: 8),
                      Expanded(
                        child: Text(d['title']?.toString() ?? 'Сводка',
                            style: TextStyle(
                                color: AppColors.textPrimary, fontWeight: FontWeight.w600)),
                      ),
                      Text(_fmt(date),
                          style: TextStyle(color: AppColors.textMuted, fontSize: 12)),
                    ],
                  ),
                  const SizedBox(height: 8),
                  AiRichText(d['text']?.toString() ?? '',
                      style: TextStyle(color: AppColors.textPrimary, height: 1.4)),
                ],
              ),
            );
          },
        );
      },
    );
  }
}

class _AiActionsTab extends StatelessWidget {
  const _AiActionsTab();

  @override
  Widget build(BuildContext context) {
    return StreamBuilder<QuerySnapshot<Map<String, dynamic>>>(
      stream: AppScope.col('aiActions')
          .orderBy('createdAt', descending: true)
          .limit(150)
          .snapshots(),
      builder: (context, snap) {
        if (!snap.hasData) return DataWait(snap.error);
        final docs = snap.data!.docs;
        if (docs.isEmpty && kSaasMode) {
          return const EmptyStateCard(
            icon: Icons.auto_awesome_outlined,
            title: 'ИИ пока ничего не менял',
            text: 'Здесь появится то, что ИИ-помощник сделал по просьбе сотрудника: '
                'стоп-лист, бронь, уведомление. Сам по себе ИИ данные не меняет.',
          );
        }
        if (docs.isEmpty) {
          return Center(
            child: Padding(
              padding: const EdgeInsets.all(24),
              child: Text(
                'Здесь появится то, что ИИ-помощник изменил по просьбе сотрудника: '
                'поставил позицию в стоп-лист, создал бронь, отправил уведомление.\n\n'
                'Сам по себе ИИ данные не меняет — он только собирает разборы '
                'во вкладке «Сводки ИИ». Пусто — значит, никто его об этом не просил.',
                textAlign: TextAlign.center,
                style: TextStyle(color: AppColors.textMuted, height: 1.4),
              ),
            ),
          );
        }
        return ListView.builder(
          padding: const EdgeInsets.all(12),
          itemCount: docs.length,
          itemBuilder: (_, i) {
            final d = docs[i].data();
            final ts = d['createdAt'];
            final date = ts is Timestamp ? ts.toDate() : DateTime.now();
            return ListTile(
              leading: Icon(Icons.smart_toy, color: AppColors.accent),
              title: Text(_toolLabel('${d['tool'] ?? ''}'),
                  style: TextStyle(color: AppColors.textPrimary)),
              subtitle: Text(
                '${d['scope'] == 'guest' ? 'по просьбе гостя' : Pd.whoName('${d['employeeName'] ?? ''}').isEmpty ? 'по просьбе сотрудника' : 'попросил(а) ${Pd.whoName('${d['employeeName']}')}'} · '
                '${_fmt(date)}${_argsText(d['args']).isEmpty ? '' : '\n${_argsText(d['args'])}'}',
                style: TextStyle(color: AppColors.textMuted, fontSize: 12),
              ),
              isThreeLine: true,
            );
          },
        );
      },
    );
  }
}

class _AuditTab extends StatefulWidget {
  const _AuditTab();

  @override
  State<_AuditTab> createState() => _AuditTabState();
}

class _AuditTabState extends State<_AuditTab> {
  String? _aiResult;
  bool _busy = false;

  static const _labels = {
    'order_item_removed': 'Удалена позиция',
    'order_item_voided': 'Отменена позиция',
    'closed_without_payment': 'Закрыт без оплаты',
    'fiscal_by_hand': 'Кассовый чек пробит вручную',
    'discount_applied': 'Применена скидка',
    'refund': 'Возврат',
    'online_refund': 'Онлайн-оплата возвращена гостю',
    'timer_changed': 'Изменён таймер',
    'inventory_adjusted': 'Правка склада',
  };

  /// SaaS: все события журнала — по-русски, без служебных ключей.
  static const _saasLabels = {
    ..._labels,
    'check_reopened': 'Чек открыт заново',
    'checks_merged': 'Счета объединены',
    'staff_shift_closed_manually': 'Смена закрыта вручную',
    'staff_shift_added': 'Смена добавлена вручную',
    'staff_shift_edited': 'Смена исправлена',
    'staff_shift_cancelled': 'Смена отменена',
    'pay_terms_changed': 'Изменены условия оплаты',
    'pin_bruteforce': 'Подбор PIN-кода: много неверных подряд',
    'cameras_changed': 'Изменён список камер',
    'card_unconfirmed': 'Карта мимо связанного терминала',
    'bill_receipt_cancelled': 'Отменён кассовый чек до оплаты',
    'prepay_returned': 'Предоплата брони возвращена',
    'prepay_kept': 'Предоплату брони оставили себе',
    'bonus_adjusted': 'Бонусы гостю вручную',
    'guest_app_linked': 'Приложение привязано к гостю',
    'permission_override': 'Действие разрешил администратор',
    'stock_price_changed': 'Исправлена цена закупки',
    'supplier_debt': 'Поступление отмечено: взяли в долг',
    'supplier_debt_off': 'Поступление отмечено: оплачено',
    'supplier_paid': 'Оплата поставщику',
    'supplier_pay_undone': 'Отменена оплата поставщику',
    'stock_move_cancelled': 'Отменено движение склада',
    'stock_receipt_fixed': 'Исправлен приход',
    'stock_receipt_added': 'Добавлено в накладную',
    'stock_returned': 'Возврат поставщику',
    'stock_supplier_changed': 'Сменили поставщика в накладной',
    'egais_to_shop': 'ЕГАИС: перевод в торговый зал',
    'egais_mark_added': 'ЕГАИС: марка привязана к остаткам зала',
    'supplier_refund': 'Поставщик вернул деньги',
    'stock_item_deleted': 'Удалён продукт склада',
    'recipe_changed': 'Изменена техкарта',
  };

  static String _title(Object? action) {
    final a = action?.toString() ?? '';
    if (!kSaasMode) return _labels[a] ?? a;
    return _saasLabels[a] ?? 'Действие в кассе';
  }

  /// SaaS: подробности события простыми словами (чья смена, время, что поменяли).
  static String _saasDetails(Map<String, dynamic> d, Map details) {
    String t(Object? iso) {
      final dt = DateTime.tryParse('${iso ?? ''}');
      if (dt == null) return '';
      final l = dt.toLocal();
      String two(int v) => v.toString().padLeft(2, '0');
      return '${two(l.day)}.${two(l.month)} ${two(l.hour)}:${two(l.minute)}';
    }

    String range(Object? a, Object? b) {
      final x = t(a), y = t(b);
      return y.isEmpty ? x : '$x – $y';
    }

    final who = details['employee'] != null ? Pd.whoName('${details['employee']}') : '';
    switch (d['action']) {
      case 'staff_shift_closed_manually':
        final end = t(details['endedAt']);
        return end.isEmpty ? '' : '\nКонец смены: $end';
      case 'bonus_adjusted':
        return '\n${details['add'] == true ? 'Начислены' : 'Списаны'}${'${details['reason'] ?? ''}'.isEmpty ? '' : ' — ${details['reason']}'}';
      case 'staff_shift_added':
      case 'staff_shift_cancelled':
        final r = range(details['startedAt'], details['endedAt']);
        return '\n${[who, r].where((x) => x.isNotEmpty).join(' · ')}';
      case 'staff_shift_edited':
        String fix(Object? v) {
          final parts = '${v ?? ''}'.split(' – ');
          return range(parts.first, parts.length > 1 ? parts[1] : null);
        }
        return '\n${who.isEmpty ? '' : '$who: '}${fix(details['before'])} → ${fix(details['after'])}';
      case 'stock_price_changed':
        final per = InventoryUnitX.fromName('${details['unit'] ?? ''}').priceUnit.label;
        String rubles(Object? v) => v is num && v > 0 ? '${numText(v)} ₽' : 'не было';
        return '\n${details['item'] ?? ''}: ${rubles(details['from'])} → ${rubles(details['to'])} за $per'
            '${details['receipt'] == true ? ', и в приходе' : ''}';
      case 'stock_supplier_changed':
        String name(Object? v) => '${v ?? ''}'.isEmpty ? 'не указан' : '$v';
        return '\n${name(details['from'])} → ${name(details['to'])}';
      case 'egais_to_shop':
        return '\n${details['item'] ?? ''}: ${details['qty'] ?? ''}';
      case 'egais_mark_added':
        return '\n${details['item'] ?? ''}';
      case 'stock_receipt_fixed':
      case 'stock_receipt_added':
      case 'stock_returned':
        final u = InventoryUnitX.fromName('${details['unit'] ?? ''}');
        String q(Object? v) => v is num ? u.formatWithLabel(v.toDouble()) : '';
        return '\n${details['item'] ?? ''}: ${q(details['from'])} → ${q(details['to'])}';
      case 'stock_move_cancelled':
      case 'stock_item_deleted':
        final u = InventoryUnitX.fromName('${details['unit'] ?? ''}');
        final what = switch (details['type']) { 'receipt' => 'приход ', 'writeoff' => 'списание ', _ => '' };
        final q = details['qty'];
        return '\n${details['item'] ?? ''}${q is num ? ': $what${u.formatWithLabel(q.toDouble())}' : ''}';
      case 'recipe_changed':
        final n = (details['lines'] as num?)?.toInt() ?? 0;
        final was = (details['was'] as num?)?.toInt() ?? 0;
        String products(int v) => '$v ${pluralRu(v, 'продукт', 'продукта', 'продуктов')}';
        return '\n${details['item'] ?? ''}: ${n == 0 ? 'техкарта убрана' : was == 0 ? 'новая, ${products(n)}' : was == n ? products(n) : 'было $was, стало ${products(n)}'}';
      case 'pay_terms_changed':
        return '\n${who.isEmpty ? '' : '$who: '}${details['change'] ?? ''}';
      default:
        return '';
    }
  }

  @override
  Widget build(BuildContext context) {
    return Column(
      children: [
        Padding(
          padding: const EdgeInsets.all(12),
          child: Row(
            children: [
              Expanded(
                child: Text(
                  _aiResult ?? 'ИИ-контролёр найдёт аномалии в журнале за неделю',
                  style: TextStyle(color: AppColors.textMuted, fontSize: 13),
                ),
              ),
              const SizedBox(width: 10),
              FilledButton.icon(
                onPressed: _busy
                    ? null
                    : () async {
                        setState(() => _busy = true);
                        try {
                          final journal = await AuditLogService.instance.snapshotForAi();
                          final sales = await AiService.instance.auditContext();
                          final text = await AiService.instance.ask(
                            AiAgents.auditor,
                            'Проверь журнал кассы и продажи за неделю на аномалии.',
                            extraContext: 'ЖУРНАЛ КАССЫ:\n$journal\n\nПРОДАЖИ ЗА НЕДЕЛЮ:\n$sales',
                          );
                          if (mounted) setState(() => _aiResult = text);
                        } catch (e) {
                          if (mounted) setState(() => _aiResult = 'Ошибка: ${humanError(e, lower: true)}');
                        }
                        if (mounted) setState(() => _busy = false);
                      },
                icon: const Icon(Icons.auto_awesome, size: 18),
                label: const Text('Проверить'),
              ),
            ],
          ),
        ),
        const Divider(height: 1),
        Expanded(
          child: StreamBuilder<QuerySnapshot<Map<String, dynamic>>>(
            stream: AuditLogService.instance.stream(),
            builder: (context, snap) {
              if (!snap.hasData) return DataWait(snap.error);
              final docs = snap.data!.docs;
              if (docs.isEmpty) {
                if (kSaasMode) {
                  return const EmptyStateCard(
                    icon: Icons.receipt_long_outlined,
                    title: 'Журнал пока пуст',
                    text: 'Здесь появятся отмены позиций, скидки, возвраты, правки смен и склада — кто и когда.',
                  );
                }
                return Center(
                  child: Text('Журнал пуст', style: TextStyle(color: AppColors.textMuted)),
                );
              }
              return ListView.builder(
                padding: const EdgeInsets.all(12),
                itemCount: docs.length,
                itemBuilder: (_, i) {
                  final d = docs[i].data();
                  final ts = d['createdAt'];
                  final date = ts is Timestamp ? ts.toDate() : DateTime.now();
                  final amount = (d['amount'] ?? 0).toDouble();
                  final details = d['details'] is Map ? Map<String, dynamic>.from(d['details'] as Map) : const {};
                  // Отмена: что, почему и кто разрешил.
                  final voidInfo = d['action'] == 'order_item_voided'
                      ? '\n${details['item'] ?? ''} — ${details['reason'] ?? ''}'
                          '${details['approvedBy'] != null && details['approvedBy'] != d['employeeName'] ? ' (разрешил ${Pd.whoName('${details['approvedBy']}')})' : ''}'
                      : d['action'] == 'permission_override'
                          ? '\n${details['what'] ?? ''} — разрешил ${Pd.whoName('${details['approvedBy'] ?? ''}')}'
                      : (d['action'] == 'order_item_removed' && (details['reason'] ?? '').toString().isNotEmpty
                          ? '\n${details['item'] ?? ''} — ${details['reason']}'
                          : '');
                  return ListTile(
                    dense: true,
                    leading: Icon(Icons.receipt_long, color: AppColors.textMuted),
                    title: Text(
                      _title(d['action']),
                      style: TextStyle(color: AppColors.textPrimary),
                    ),
                    subtitle: Text(
                      '${Pd.whoName('${d['employeeName'] ?? ''}')} · ${_fmt(date)}'
                      '${d['tableName'] != null && d['tableName'].toString().isNotEmpty ? ' · ${d['tableName']}' : ''}'
                      '$voidInfo${kSaasMode ? _saasDetails(d, details) : ''}',
                      style: TextStyle(color: AppColors.textMuted, fontSize: 12),
                    ),
                    trailing: kSaasMode
                        ? Row(mainAxisSize: MainAxisSize.min, children: [
                            if (amount != 0) Text(rub(amount), style: TextStyle(color: AppColors.textMuted)),
                            CameraRecordButton(at: date),
                          ])
                        : amount == 0
                            ? null
                            : Text(rub(amount),
                                style: TextStyle(color: AppColors.textMuted)),
                  );
                },
              );
            },
          ),
        ),
      ],
    );
  }
}

String _fmt(DateTime d) =>
    '${d.day.toString().padLeft(2, '0')}.${d.month.toString().padLeft(2, '0')} '
    '${d.hour.toString().padLeft(2, '0')}:${d.minute.toString().padLeft(2, '0')}';

/// Что сделал ИИ — по-русски, а не служебным именем команды.
String _toolLabel(String tool) => const {
      'create_reservation': 'Создал бронь',
      'set_menu_item_availability': 'Изменил стоп-лист',
      'add_reservation_note': 'Добавил заметку к брони',
      'call_staff': 'Позвал сотрудника к столу',
      'notify_staff': 'Отправил уведомление персоналу',
      'save_guest_taste_note': 'Запомнил вкус гостя',
    }[tool] ??
    'Действие: $tool';

/// Подробности действия строками «поле: значение» вместо JSON.
String _argsText(Object? raw) {
  Object? v = raw;
  if (raw is String) {
    try {
      v = jsonDecode(raw);
    } catch (_) {
      return raw.length > 200 ? '${raw.substring(0, 200)}…' : raw;
    }
  }
  if (v is! Map) return '';
  const names = {
    'name': 'имя', 'guests': 'гостей', 'date': 'дата', 'time': 'время', 'table': 'стол', 'tableName': 'стол',
    'note': 'заметка', 'text': 'текст', 'menuItemName': 'позиция', 'available': 'в продаже', 'message': 'сообщение', 'reason': 'причина',
  };
  final parts = <String>[];
  v.forEach((k, val) {
    if (val == null || '$val'.isEmpty || '$k'.toLowerCase().contains('id')) return;
    final shown = val is bool ? (val ? 'да' : 'нет') : '$val';
    parts.add('${names[k] ?? k}: $shown');
  });
  return parts.join(' · ');
}
