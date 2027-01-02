import 'dart:async';

import 'package:flutter/material.dart';
import '../../utils/menu_tree.dart';
import '../../services/staff_perms.dart';
import 'package:flutter/services.dart';
import '../../models/fiscal_receipt.dart';
import '../../theme/app_colors.dart';
import '../../models/session_model.dart';
import '../../models/menu_models.dart';
import '../../services/audit_log_service.dart';
import '../../services/firestore_service.dart';
import '../../services/kitchen_cancel_print.dart';
import '../../widgets/printer_issue_snack.dart';
import '../../services/sale_scan.dart';
import '../../services/scanner_service.dart';
import '../../services/chestny_znak_service.dart';
import '../../services/piot_service.dart';
import '../../services/chestny_znak_api_service.dart';
import '../../utils/human_error.dart';
import '../../utils/money.dart';
import '../../utils/happy_price.dart';
import '../../utils/adaptive.dart';
import '../../utils/table_label.dart';
import '../../utils/voice_order.dart';
import '../../build_info.dart';
import '../../widgets/happy_price_text.dart';
import '../../widgets/app_backdrop.dart';
import '../../widgets/dish_photo.dart';
import '../../widgets/hall_table_art.dart';
import '../../widgets/list_search_field.dart';
import '../../widgets/menu_card.dart';
import '../../widgets/weigh_dialog.dart';
import '../../widgets/ai_voice_input.dart';
import '../../widgets/voice_order_sheet.dart';
import '../../widgets/modifier_picker_sheet.dart';
import '../../widgets/scan_resolver.dart' show ScanProblem;
import '../../widgets/void_item_dialog.dart';
import '../../widgets/data_wait.dart';

/// Меню для добавления в открытый счёт — на одном экране.
///
/// Разделы — строкой сверху (на моноблоке колонкой слева, подразделы под
/// своим разделом), рядом кнопка «Все разделы»: в большом меню нужный раздел
/// находится сразу, а не прокруткой. Внутри раздела подразделы идут
/// заголовками («Светлое», «Тёмное»), вкладками можно оставить один.
/// Внизу — счёт: сколько блюд и на какую сумму.
class MenuSelectionScreen extends StatefulWidget {
  final SessionModel session;

  /// Кто добавляет позиции — по нему кальянщику и бармену идёт процент.
  final String employeeId;

  /// Имя для журнала кассы, если позицию убирают отсюда.
  final String employeeName;
  const MenuSelectionScreen({super.key, required this.session, this.employeeId = '', this.employeeName = ''});

  @override
  State<MenuSelectionScreen> createState() => _MenuSelectionScreenState();
}

class _MenuSelectionScreenState extends State<MenuSelectionScreen> {
  final _fs = FirestoreService();
  final _cz = ChestnyZnakService();
  String _query = '';
  // Подписки создаются один раз на экран, а не в build(): поиск делает
  // setState на каждую букву, и без этого каждая буква заново открывала
  // три подписки на базу (категории, позиции, счёт).
  late final Stream<List<MenuCategory>> _categories = _fs.categoriesStream();
  late final Stream<List<MenuItem>> _items = _fs.menuItemsStream();
  late final Stream<SessionModel?> _sessionUpdates = _fs.sessionStream(widget.session.id);
  bool _scanBusy = false;

  /// Доступные позиции меню на экране — по ним разбирается голосовой заказ.
  List<MenuItem> _menuNow = const [];

  /// Голосовой заказ (только SaaS): телефон распознаёт речь сам, на
  /// устройстве; фраза разбирается по меню, кассир проверяет и подтверждает.
  Future<void> _onVoice(String text) async {
    final parsed = parseVoiceOrder<MenuItem>(text, _menuNow, (i) => i.name);
    if (parsed.isEmpty) {
      _showSnack('Не нашёл в меню: «$text»');
      return;
    }
    final picked = await showModalBottomSheet<List<VoiceOrderLine<MenuItem>>>(
      context: context,
      useSafeArea: true, isScrollControlled: true,
      showDragHandle: true,
      builder: (_) => VoiceOrderSheet(heard: text, parsed: parsed),
    );
    if (picked == null || picked.isEmpty || !mounted) return;
    if (!await StaffPerms.ensure(context, employeeId: widget.employeeId, key: StaffPerms.add, employeeName: widget.employeeName)) return;
    if (!mounted) return;
    var added = 0;
    for (final line in picked) {
      if (line.item.hasModifiers || (kSaasMode && line.item.byWeight)) {
        // Добавки выбираются на каждую порцию отдельно — как при нажатии «+».
        for (var n = 0; n < line.qty; n++) {
          if (await _add(line.item)) added++;
        }
        continue;
      }
      try {
        await _fs.addOrderItem(widget.session.id, line.item, qty: line.qty, employeeId: widget.employeeId);
        added += line.qty;
      } catch (e) {
        _showSnack('Не удалось добавить «${line.item.name}»: ${humanError(e, lower: true)}');
      }
    }
    if (added > 0) _showSnack('Добавлено голосом: $added шт.');
  }

  void _onVoiceError(String code) {
    if (code == 'error_no_match' || code == 'error_speech_timeout') {
      _showSnack('Не расслышал — нажмите на микрофон и скажите ещё раз');
    } else if (code.contains('language') || code.contains('server') || code.contains('network')) {
      // Звук не отправляем в облако — нужен офлайн-пакет русского языка.
      _showSnack('Голосовой ввод работает без интернета: в настройках телефона скачайте русский язык для офлайн-распознавания речи');
    } else if (code.contains('permission')) {
      _showSnack('Разрешите доступ к микрофону в настройках телефона');
    } else {
      _showSnack('Голосовой ввод не сработал ($code)');
    }
  }

  /// Общий обработчик для обоих способов сканирования — HID-сканера
  /// (see [HidScannerListener] в build()) и камеры (см. кнопку в AppBar).
  /// Сначала пробуем распознать код как маркировку «Честного знака»
  /// (DataMatrix), если это не она — ищем позицию склада по обычному
  /// штрихкоду (GTIN) и добавляем связанную позицию меню.
  Future<void> _onScan(String rawCode) async {
    if (_scanBusy) return;
    _scanBusy = true;
    try {
      // SaaS: сначала — что это за товар: код мог быть коробом, акцизной
      // маркой или чужим, и проверять его в «Честном знаке» незачем.
      final hit = kSaasMode ? await SaleScan.find(_fs, rawCode) : null;
      final marking = _cz.parse(rawCode);
      final gtin = marking?.gtin ?? rawCode;
      MarkingPermit? permit;
      SellCheck? asked;

      // Режим общепита: товар списан при приёмке, в чек идёт код товара —
      // проверять и запоминать код бутылки незачем (табак — по коду всегда).
      final byCode = marking != null && !(czHoreca && !marking.tobacco);
      if (byCode && kSaasMode) {
        final check = asked = await _cz.sellCheck(marking, receiptId: widget.session.id);
        if (check.problem != null) return _showSnack(check.problem!);
        if (check.note != null) _showSnack(check.note!);
        permit = check.permit;
      } else if (marking != null && !kSaasMode) {
        final sold = await _cz.isAlreadySold(marking)
            ? 'Этот код маркировки уже был продан ранее — повторно продать нельзя'
            : null;
        if (sold != null) {
          _showSnack(sold);
          return;
        }
        // Онлайн-проверка в «Честном знаке» ловит код, проданный на другой
        // точке, или подделку. Без токена в Интеграциях checkOnlineStatus
        // вернёт null — остаётся локальная проверка.
        try {
          final online = await _cz.checkOnlineStatus(marking);
          if (online != null) {
            if (!online.valid) {
              // Через ТС ПИоТ причина точнее (не введён в оборот, заблокирован, просрочен).
              _showSnack(activePiot != null && online.errorMessage != null
                  ? 'Честный знак: ${online.errorMessage} — продавать нельзя'
                  : 'Код не найден в системе «Честный знак» — похоже на подделку, продавать нельзя');
              return;
            }
            if (online.alreadyRetired) {
              _showSnack('По данным «Честного знака» этот код уже выведен из оборота — продавать нельзя');
              return;
            }
            if (online.reqId.isNotEmpty) {
              permit = MarkingPermit(reqId: online.reqId, reqTimestamp: online.reqTimestamp);
            }
          }
        } on ChestnyZnakApiException catch (e) {
          // Не блокируем продажу из-за сбоя связи с «Честным знаком» —
          // локальной проверки выше достаточно, чтобы не продать код
          // дважды с этой же кассы; просто предупреждаем.
          _showSnack('Честный знак: онлайн-проверка недоступна (${humanError(e, lower: true)}), код принят по локальной проверке');
        }
      }

      final MenuItem menuItem;
      var weightKg = 0.0;
      if (hit != null) {
        final picked = hit.items.length == 1 ? hit.items.first : await _pickPortion(hit);
        if (picked == null) return;
        menuItem = picked;
        weightKg = hit.weightKg;
      } else {
        final invItem = await _fs.findInventoryItemByGtin(gtin);
        if (invItem == null) {
          _showSnack('Позиция с этим кодом не найдена на складе');
          return;
        }
        final found = await _fs.findMenuItemByInventoryItemId(invItem.id);
        if (found == null) {
          _showSnack('Для "${invItem.name}" нет связанной позиции меню');
          return;
        }
        menuItem = found;
      }

      // Код маркировки — только к реально добавленной позиции: иначе он
      // числился бы проданным, а бутылка оставалась на полке.
      if (!await _add(menuItem, weightKg: weightKg)) return;
      if (marking != null && (byCode || !kSaasMode)) {
        await _cz.attachToReceipt(
          marking,
          receiptId: widget.session.id,
          menuItemId: menuItem.id,
          itemName: menuItem.name,
          permit: permit,
        );
        if (asked?.late != null) {
          unawaited(_cz.settleLate(marking, asked!.late!,
              receiptId: widget.session.id, onRefused: (why) => mounted ? _showSnack('${menuItem?.name}: $why') : null));
        }
      }
    } on ScanProblem catch (e) {
      _showSnack(e.message);
    } catch (e) {
      _showSnack('Ошибка сканирования: ${humanError(e, lower: true)}');
    } finally {
      _scanBusy = false;
    }
  }

  /// Один продукт продают разными порциями — какую пробить.
  Future<MenuItem?> _pickPortion(SaleScan hit) async {
    if (!mounted) return null;
    return showDialog<MenuItem>(
      context: context,
      builder: (ctx) => SimpleDialog(
        title: Text('${hit.product.name}: что продаём?'),
        children: [
          for (final m in hit.items)
            SimpleDialogOption(
              key: Key('scan-pick-${m.id}'),
              padding: const EdgeInsets.symmetric(horizontal: 24, vertical: 14),
              onPressed: () => Navigator.pop(ctx, m),
              child: Row(children: [
                Expanded(child: Text(m.name, style: const TextStyle(fontSize: 16))),
                const SizedBox(width: 12),
                Text(rub(m.price), style: TextStyle(color: AppColors.brass, fontWeight: FontWeight.w600)),
              ]),
            ),
        ],
      ),
    );
  }

  void _showSnack(String text) {
    if (!mounted) return;
    ScaffoldMessenger.of(context).showSnackBar(SnackBar(content: Text(text)));
  }

  Future<void> _scanWithCamera() async {
    final code = await showCameraScanner(context, title: 'Сканировать позицию');
    if (code != null) await _onScan(code);
  }

  /// Разделы вне своих часов, про которые официант уже ответил «добавить».
  final _askedHours = <String>{};

  /// «Завтраки» после 12:00: переспросить один раз за раздел.
  Future<bool> _servedOrAsk(MenuItem item) async {
    if (HappyPrices.served(item) || _askedHours.contains(item.categoryId)) return true;
    final h = HappyPrices.serveOf(item.categoryId)!;
    final ok = await showDialog<bool>(
      context: context,
      builder: (c) => AlertDialog(
        title: const Text('Сейчас не подают'),
        content: Text('«${item.name}» подают ${h.label}. Если кухня согласна, добавьте.'),
        actions: [
          TextButton(onPressed: () => Navigator.pop(c, false), child: const Text('Не добавлять')),
          FilledButton(onPressed: () => Navigator.pop(c, true), child: const Text('Добавить')),
        ],
      ),
    );
    if (ok == true) _askedHours.add(item.categoryId);
    return ok == true;
  }

  /// [weightKg] — вес уже известен из этикетки весов.
  Future<bool> _add(MenuItem item, {double weightKg = 0}) async {
    if (!await StaffPerms.ensure(context, employeeId: widget.employeeId, key: StaffPerms.add, employeeName: widget.employeeName)) {
      return false;
    }
    if (!mounted || !await _servedOrAsk(item)) return false;
    if (!mounted) return false;
    // Весовой товар (SaaS): вес с весов или вручную — своя строка счёта.
    if (kSaasMode && item.byWeight && weightKg <= 0) {
      final kg = await showWeighDialog(context, name: item.name, perKg: HappyPrices.priceOf(item));
      if (kg == null) return false;
      weightKg = kg;
    }
    if (!mounted) return false;
    var mods = const <String>[];
    if (item.hasModifiers) {
      final picked = await showModifierPicker(context, item);
      if (picked == null) return false;
      mods = picked;
    }
    try {
      await _fs.addOrderItem(widget.session.id, item, employeeId: widget.employeeId, mods: mods, weightKg: weightKg);
      // SaaS: без плашки «Добавлено» — количество видно на карточке, а плашки
      // копились одна за другой и мешали выбирать дальше.
      if (kSaasMode) {
        unawaited(HapticFeedback.lightImpact());
      } else if (mounted) {
        ScaffoldMessenger.of(context).showSnackBar(SnackBar(
            content: Text('Добавлено: ${item.name}'), duration: const Duration(seconds: 1)));
      }
      return true;
    } catch (e) {
      if (mounted) {
        ScaffoldMessenger.of(context).showSnackBar(
            SnackBar(content: Text('Не удалось добавить: ${humanError(e, lower: true)}')));
      }
      return false;
    }
  }

  // ---------- Что показано ----------

  /// Телефон: меню открывается карточками разделов, «Назад» из блюд — к ним
  /// же (владелец, 26.12.2026: без отдельной кнопки «Все разделы»).
  bool _home = true;

  /// Моноблок и планшет: разделы всегда на виду колонкой слева.
  bool get _rail860 => MediaQuery.sizeOf(context).width >= 860;

  void _back() {
    if (_query.isNotEmpty) {
      _search.clear();
      setState(() => _query = '');
    } else {
      setState(() => _home = true);
      if (_scroll.hasClients) _scroll.jumpTo(0);
    }
  }

  /// Раздел, открытый в этом счёте в прошлый раз, — отмечен рамкой.
  static final _lastSection = <String, String>{};
  String get _section => _lastSection[widget.session.id] ?? '';

  /// Выбранный подраздел; пусто — все, заголовками.
  String _sub = '';
  final _scroll = ScrollController();
  final _chips = <String, GlobalKey>{};

  @override
  void dispose() {
    _scroll.dispose();
    _search.dispose();
    super.dispose();
  }

  void _pick(String id, {String sub = ''}) {
    setState(() {
      _lastSection[widget.session.id] = id;
      _sub = sub;
      _home = false;
    });
    if (_scroll.hasClients) _scroll.jumpTo(0);
    WidgetsBinding.instance.addPostFrameCallback((_) {
      final c = _chips[id]?.currentContext;
      if (c != null && c.mounted) {
        Scrollable.ensureVisible(c, alignment: 0.5, duration: const Duration(milliseconds: 220));
      }
    });
  }

  /// Убрать штуку из последней добавленной строки этой позиции (у позиции с
  /// добавками строк может быть несколько). То, что уже готовят, отсюда не
  /// убрать — только из счёта, с причиной (журнал отмен).
  Future<void> _removeOne(MenuItem item, SessionModel? now) async {
    final session = now ?? widget.session;
    final line = session.orderItems.lastWhere((o) => o.menuItemId == item.id,
        orElse: () => OrderItem(menuItemId: item.id, name: '', price: 0, qty: 0));
    if (line.qty == 0) return;
    if (voidNeedsApproval(line)) {
      _showSnack('Позицию уже готовят — отменить можно в счёте, с причиной');
      return;
    }
    if (!await StaffPerms.ensure(context, employeeId: widget.employeeId, key: StaffPerms.remove, employeeName: widget.employeeName)) return;
    if (!mounted) return;
    // SaaS: причина удаления — одним нажатием, в журнал кассы.
    var reason = '';
    if (kSaasMode) {
      final r = await askRemoveReason(context, line);
      if (r == null || !mounted) return;
      reason = r;
    }
    try {
      await _fs.changeOrderItemQty(session.id, line.lineId, -1, employeeId: widget.employeeId);
      unawaited(printKitchenCancel(session, line, 1, reason: reason, waiter: widget.employeeName).then((problem) {
        if (problem != null && mounted) showPrinterIssue(context, problem);
      }));
      // Любое удаление — в журнал кассы: владелец видит, что и кто убрал.
      unawaited(AuditLogService.instance.orderItemRemoved(
        employeeName: widget.employeeName,
        sessionId: session.id,
        tableName: session.tableName,
        itemName: line.displayName,
        qty: 1,
        sum: line.price,
        afterPrecheck: kSaasMode && (session.precheckAt != null || session.billReceipt != null),
        tableId: session.tableId,
        reason: reason,
        employeeId: widget.employeeId,
        draft: line.draft >= 1,
      ));
      AuditLogService.instance
          .noteRemoval(session, line, 1, employeeName: widget.employeeName, employeeId: widget.employeeId);
    } catch (e) {
      _showSnack(humanError(e));
    }
  }

  // ---------- Экран ----------

  @override
  Widget build(BuildContext context) {
    return PopScope(
      canPop: _rail860 || (_home && _query.isEmpty),
      onPopInvokedWithResult: (done, _) {
        if (!done) _back();
      },
      child: HidScannerListener(
      // HID-сканер (USB/BT "пистолет") работает в фоне на всём экране меню
      // без отдельной кнопки — просто сканируешь, пока курсор ввода нигде
      // не открыт в текстовом поле.
      onCode: _onScan,
      child: StreamBuilder<SessionModel?>(
        stream: _sessionUpdates,
        builder: (context, sessSnap) => AppBackdrop(
          child: Scaffold(
            backgroundColor: Colors.transparent,
            appBar: AppBar(
              backgroundColor: Colors.transparent,
              titleSpacing: 6,
              title: _searchField(),
              actions: [
                if (kSaasMode && !isWindowsApp)
                  Container(
                    width: 42,
                    height: 42,
                    margin: const EdgeInsets.symmetric(horizontal: 3),
                    decoration: BoxDecoration(color: AppColors.secondary, shape: BoxShape.circle),
                    child: AiVoiceInput(
                      onDevice: true,
                      tooltip: 'Заказ голосом: «два латте и пицца маргарита»',
                      color: Theme.of(context).colorScheme.onSurface,
                      onResult: _onVoice,
                      onError: _onVoiceError,
                    ),
                  ),
                // На Windows нет камеры для сканера (mobile_scanner её не
                // поддерживает); USB/Bluetooth-«пистолет» работает везде.
                if (!isWindowsApp)
                  RoundAction(tip: 'Сканировать камерой', icon: Icons.qr_code_scanner_rounded, onTap: _scanWithCamera),
                const SizedBox(width: 8),
              ],
            ),
            body: _body(sessSnap.data),
          ),
        ),
      ),
    ));
  }

  final _search = TextEditingController();

  Widget _searchField() => SizedBox(
        height: 46,
        child: TextField(
          controller: _search,
          textInputAction: TextInputAction.search,
          textAlignVertical: TextAlignVertical.center,
          style: const TextStyle(fontSize: 16),
          decoration: InputDecoration(
            hintText: 'Поиск по меню',
            prefixIcon: Icon(Icons.search_rounded, color: AppColors.textMuted),
            suffixIcon: _query.isEmpty
                ? null
                : IconButton(
                    tooltip: 'Очистить',
                    icon: const Icon(Icons.close_rounded, size: 20),
                    onPressed: () {
                      _search.clear();
                      setState(() => _query = '');
                      FocusScope.of(context).unfocus();
                    }),
            isDense: true,
            contentPadding: EdgeInsets.zero,
            filled: true,
            fillColor: AppColors.secondary.withValues(alpha: 0.75),
            border: const OutlineInputBorder(borderRadius: BorderRadius.all(Radius.circular(23)), borderSide: BorderSide.none),
            enabledBorder: const OutlineInputBorder(borderRadius: BorderRadius.all(Radius.circular(23)), borderSide: BorderSide.none),
          ),
          onChanged: (v) => setState(() => _query = v.trim()),
        ),
      );

  Widget _body(SessionModel? session) => Column(children: [
        const HappyBanner(),
        Expanded(
          child: StreamBuilder<List<MenuCategory>>(
            stream: _categories,
            builder: (context, catSnap) {
              if (!catSnap.hasData) return DataWait(catSnap.error);
              final categories = catSnap.data!;
              return StreamBuilder<List<MenuItem>>(
                stream: _items,
                builder: (context, itemSnap) {
                  if (!itemSnap.hasData) return DataWait(itemSnap.error);
                  final items = itemSnap.data!.where((i) => i.available).toList();
                  _menuNow = items;
                  if (categories.isEmpty) return const Center(child: Text('Меню пока пустое'));
                  return LayoutBuilder(builder: (context, box) => _menu(box, categories, items, session));
                },
              );
            },
          ),
        ),
      ]);

  Widget _menu(BoxConstraints box, List<MenuCategory> categories, List<MenuItem> items, SessionModel? session) {
    final tree = MenuTree(categories);
    final byCat = <String, List<MenuItem>>{};
    for (final i in items) {
      (byCat[i.categoryId] ??= []).add(i);
    }
    int countOf(String id) => tree.familyIds(id).fold(0, (a, c) => a + (byCat[c]?.length ?? 0));
    final tops = tree.tops.where((c) => countOf(c.id) > 0).toList();
    if (tops.isEmpty) return const Center(child: Text('В меню пока нет блюд'));
    if (tops.length == 1) _home = false;
    // Открываем там, где были; первый раз — раздел, который подают сейчас.
    final top = tops.where((c) => c.id == _section).firstOrNull ??
        tops.where((c) => HappyPrices.serveOf(c.id)?.matches(HappyPrices.clock()) ?? true).firstOrNull ??
        tops.first;
    // Раздел выбран один раз: сменилось время подачи — экран сам не прыгает.
    final subs = tree.childrenOf(top.id).where((c) => (byCat[c.id] ?? const []).isNotEmpty).toList();
    if (_sub.isNotEmpty && !subs.any((c) => c.id == _sub)) _sub = '';

    final qty = <String, int>{};
    for (final o in session?.orderItems ?? const <OrderItem>[]) {
      qty[o.menuItemId] = (qty[o.menuItemId] ?? 0) + o.qty;
    }

    final groups = <(String, List<MenuItem>)>[];
    if (_query.isNotEmpty) {
      final names = {for (final c in categories) c.id: tree.fullName(c)};
      groups.add(('', items.where((i) => searchMatches(_query, [i.name, names[i.categoryId] ?? ''])).toList()));
    } else {
      final own = byCat[top.id] ?? const <MenuItem>[];
      if (own.isNotEmpty && _sub.isEmpty) groups.add((subs.isEmpty ? '' : top.name, own));
      for (final c in subs) {
        if (_sub.isEmpty || _sub == c.id) groups.add((_sub.isEmpty ? c.name : '', byCat[c.id]!));
      }
    }

    final rail = _rail860;
    final peek = box.maxWidth >= 1180;
    if (!rail && _home && _query.isEmpty) {
      return Stack(children: [
        Positioned.fill(child: _sections(tops, countOf)),
        Positioned(left: 12, right: 12, bottom: 0, child: _checkBar(session)),
      ]);
    }
    _lastSection[widget.session.id] ??= top.id;
    final grid = _grid(groups, qty, session, tree, categories);
    final hours = HappyPrices.serveOf(top.id);
    final late = _query.isEmpty && hours != null && !hours.matches(HappyPrices.clock());
    final content = Column(crossAxisAlignment: CrossAxisAlignment.stretch, children: [
      if (!rail && _query.isEmpty) _sectionBar(tops, top),
      if (subs.isNotEmpty && _query.isEmpty) _subTabs(subs),
      if (late)
        Padding(
          padding: const EdgeInsets.fromLTRB(18, 4, 18, 6),
          child: Text('Раздел подают ${hours.label}. Сейчас добавить можно с подтверждением.',
              style: TextStyle(fontSize: 13.5, color: AppColors.warning, fontWeight: FontWeight.w600)),
        ),
      Expanded(
        child: Stack(children: [
          Positioned.fill(child: grid),
          if (!peek) Positioned(left: 12, right: 12, bottom: 0, child: _checkBar(session)),
        ]),
      ),
    ]);
    if (!rail) return content;
    return Row(crossAxisAlignment: CrossAxisAlignment.stretch, children: [
      SizedBox(width: 236, child: _rail(tops, top, tree, byCat, countOf)),
      Expanded(child: content),
      if (peek) SizedBox(width: 340, child: _billPeek(session)),
    ]);
  }

  Widget _grid(List<(String, List<MenuItem>)> groups, Map<String, int> qty, SessionModel? session, MenuTree tree,
      List<MenuCategory> categories) {
    if (groups.every((g) => g.$2.isEmpty)) {
      return Center(
        child: Column(mainAxisSize: MainAxisSize.min, children: [
          Icon(Icons.search_off_rounded, size: 40, color: AppColors.textMuted),
          const SizedBox(height: 10),
          Text(_query.isEmpty ? 'В разделе пока пусто' : 'Ничего не нашлось: «$_query»',
              textAlign: TextAlign.center, style: const TextStyle(fontSize: 16, fontWeight: FontWeight.w600)),
        ]),
      );
    }
    final byId = {for (final c in categories) c.id: c};
    final scale = MediaQuery.textScalerOf(context).scale(1).clamp(1.0, 2.0);
    return CustomScrollView(
      key: const Key('menu-grid'),
      controller: _scroll,
      slivers: [
        for (final (title, list) in groups) ...[
          if (title.isNotEmpty)
            SliverPadding(
              padding: const EdgeInsets.fromLTRB(18, 14, 18, 10),
              sliver: SliverToBoxAdapter(
                child: Text.rich(
                  TextSpan(text: title, children: [
                    TextSpan(text: '  ${list.length}', style: TextStyle(color: AppColors.textMuted, fontWeight: FontWeight.w500, fontSize: 15)),
                  ]),
                  style: const TextStyle(fontSize: 19, fontWeight: FontWeight.w700, letterSpacing: -0.4),
                ),
              ),
            ),
          // Ни у одного блюда нет фото — карточки ниже: на экране их больше.
          SliverPadding(
            padding: EdgeInsets.fromLTRB(14, title.isEmpty ? 6 : 0, 14, 4),
            sliver: SliverGrid(
              gridDelegate: SliverGridDelegateWithMaxCrossAxisExtent(
                maxCrossAxisExtent: 216,
                mainAxisExtent: (list.any((i) => i.imageUrl.isNotEmpty) ? 172 : 106) + 56 * (scale - 1),
                crossAxisSpacing: 10,
                mainAxisSpacing: 10,
              ),
              delegate: SliverChildBuilderDelegate(
                (context, n) {
                  final item = list[n];
                  final cat = byId[item.categoryId];
                  return MenuDishCard(
                    key: ValueKey('dish-${item.id}'),
                    item: item,
                    qty: qty[item.id] ?? 0,
                    section: _query.isEmpty || cat == null ? '' : tree.fullName(cat).replaceAll(' · ', ', '),
                    dim: !HappyPrices.served(item),
                    onAdd: () => _add(item),
                    onRemoveOne: () => _removeOne(item, session),
                  );
                },
                childCount: list.length,
              ),
            ),
          ),
        ],
        SliverToBoxAdapter(child: SizedBox(height: 100 + MediaQuery.paddingOf(context).bottom)),
      ],
    );
  }

  /// Разделы строкой: перейти в соседний, не возвращаясь.
  Widget _sectionBar(List<MenuCategory> tops, MenuCategory top) => SizedBox(
        height: 56,
        child: ListView(
          scrollDirection: Axis.horizontal,
          padding: const EdgeInsets.fromLTRB(14, 5, 14, 5),
          children: [
            for (final c in tops)
              Padding(
                key: _chips[c.id] ??= GlobalKey(),
                padding: const EdgeInsets.only(right: 8),
                child: _pill(c.name, on: c.id == top.id, onTap: () => _pick(c.id), time: _closedNow(c.id)),
              ),
          ],
        ),
      );

  /// Раздел сейчас не подают — его часы, иначе пусто.
  String _closedNow(String id) {
    final h = HappyPrices.serveOf(id);
    return h == null || h.matches(HappyPrices.clock()) ? '' : h.window;
  }

  Widget _pill(String text, {required bool on, required VoidCallback onTap, String time = ''}) => Semantics(
        button: true,
        selected: on,
        child: Material(
          color: on ? AppColors.palette.chipSelected : AppColors.secondary.withValues(alpha: 0.72),
          shape: const StadiumBorder(),
          child: InkWell(
            customBorder: const StadiumBorder(),
            onTap: onTap,
            child: Container(
              constraints: const BoxConstraints(minWidth: 56),
              alignment: Alignment.center,
              padding: const EdgeInsets.symmetric(horizontal: 18),
              child: Text.rich(
                  TextSpan(text: text, children: [
                    if (time.isNotEmpty)
                      TextSpan(
                          text: '  $time',
                          style: TextStyle(
                              fontSize: 13.5,
                              fontWeight: FontWeight.w500,
                              color: on ? AppColors.palette.onChipSelected.withValues(alpha: 0.75) : AppColors.textMuted)),
                  ]),
                  style: TextStyle(
                      fontSize: 15.5,
                      fontWeight: FontWeight.w600,
                      color: on ? AppColors.palette.onChipSelected : AppColors.textPrimary)),
            ),
          ),
        ),
      );

  /// Подразделы — вкладками с чертой: их не спутать с разделами.
  Widget _subTabs(List<MenuCategory> subs) => SizedBox(
        height: 44,
        child: ListView(
          key: const Key('menu-sub-chips'),
          scrollDirection: Axis.horizontal,
          padding: const EdgeInsets.symmetric(horizontal: 16),
          children: [
            for (final c in <MenuCategory?>[null, ...subs])
              InkWell(
                key: Key('menu-sub-${c?.id ?? 'all'}'),
                borderRadius: BorderRadius.circular(12),
                onTap: () {
                  setState(() => _sub = c?.id ?? '');
                  if (_scroll.hasClients) _scroll.jumpTo(0);
                },
                child: Container(
                  constraints: const BoxConstraints(minWidth: 44),
                  margin: const EdgeInsets.only(right: 18),
                  alignment: Alignment.center,
                  child: Column(mainAxisSize: MainAxisSize.min, children: [
                    Text(c?.name ?? 'Все',
                        style: TextStyle(
                            fontSize: 15,
                            fontWeight: _sub == (c?.id ?? '') ? FontWeight.w700 : FontWeight.w500,
                            color: _sub == (c?.id ?? '') ? AppColors.textPrimary : AppColors.textMuted)),
                    const SizedBox(height: 4),
                    Container(
                        width: 22,
                        height: 3,
                        decoration: BoxDecoration(
                            color: _sub == (c?.id ?? '') ? AppColors.accent : Colors.transparent, borderRadius: BorderRadius.circular(2))),
                  ]),
                ),
              ),
          ],
        ),
      );

  /// Моноблок и планшет: разделы колонкой, под выбранным — его подразделы.
  Widget _rail(List<MenuCategory> tops, MenuCategory top, MenuTree tree, Map<String, List<MenuItem>> byCat, int Function(String) countOf) {
    Widget row(String text, int n, {required bool on, required VoidCallback onTap, bool sub = false, Key? key}) => Padding(
          key: key,
          padding: EdgeInsets.only(left: sub ? 16 : 0, bottom: 2),
          child: Material(
            color: on ? (sub ? AppColors.secondary : AppColors.palette.chipSelected) : Colors.transparent,
            borderRadius: BorderRadius.circular(18),
            child: InkWell(
              borderRadius: BorderRadius.circular(18),
              onTap: onTap,
              child: Container(
                constraints: BoxConstraints(minHeight: sub ? 44 : 50),
                padding: const EdgeInsets.fromLTRB(16, 6, 14, 6),
                child: Row(children: [
                  Expanded(
                    child: Text(text,
                        maxLines: 2,
                        overflow: TextOverflow.ellipsis,
                        style: TextStyle(
                            fontSize: sub ? 15 : 16,
                            height: 1.15,
                            fontWeight: on ? FontWeight.w700 : (sub ? FontWeight.w500 : FontWeight.w600),
                            color: on && !sub ? AppColors.palette.onChipSelected : AppColors.textPrimary)),
                  ),
                  const SizedBox(width: 8),
                  Text('$n',
                      style: TextStyle(
                          fontSize: 13.5, color: on && !sub ? AppColors.palette.onChipSelected.withValues(alpha: 0.65) : AppColors.textMuted)),
                ]),
              ),
            ),
          ),
        );
    return ListView(padding: const EdgeInsets.fromLTRB(12, 6, 6, 20), children: [
      for (final c in tops) ...[
        row(c.name, countOf(c.id), on: c.id == top.id && _query.isEmpty, onTap: () {
          _search.clear();
          _query = '';
          _pick(c.id);
        }),
        if (c.id == top.id && _query.isEmpty)
          for (final s in tree.childrenOf(c.id))
            if ((byCat[s.id] ?? const []).isNotEmpty)
              row(s.name, byCat[s.id]!.length, sub: true, on: _sub == s.id, onTap: () => _pick(c.id, sub: _sub == s.id ? '' : s.id)),
      ],
    ]);
  }

  /// Первый экран меню: разделы карточками.
  Widget _sections(List<MenuCategory> tops, int Function(String) countOf) {
    final scale = MediaQuery.textScalerOf(context).scale(1).clamp(1.0, 2.0);
    return GridView.builder(
      key: const Key('menu-sections'),
      controller: _scroll,
      padding: EdgeInsets.fromLTRB(14, 8, 14, 100 + MediaQuery.paddingOf(context).bottom),
      gridDelegate: SliverGridDelegateWithMaxCrossAxisExtent(
        maxCrossAxisExtent: 260,
        mainAxisExtent: (tops.any((c) => c.imageUrl.isNotEmpty) ? 138 : 92) + 64 * (scale - 1),
        crossAxisSpacing: 10,
        mainAxisSpacing: 10,
      ),
      itemCount: tops.length,
      itemBuilder: (_, n) => _SectionTile(
        key: ValueKey('menu-section-${tops[n].id}'),
        category: tops[n],
        count: countOf(tops[n].id),
        current: tops[n].id == _section,
        onTap: () => _pick(tops[n].id),
      ),
    );
  }

  int _count(SessionModel? s) => s?.orderItems.fold<int>(0, (a, i) => a + i.qty) ?? 0;

  Widget _checkBar(SessionModel? session) {
    final n = _count(session);
    return SafeArea(
      minimum: const EdgeInsets.only(bottom: 12),
      child: SizedBox(
        height: 60,
        child: ElevatedButton(
          key: const Key('menu-to-check'),
          style: ElevatedButton.styleFrom(
              minimumSize: const Size(0, 60), padding: const EdgeInsets.symmetric(horizontal: 24), elevation: 6, shadowColor: Colors.black54),
          onPressed: () => Navigator.of(context).pop(),
          child: Row(mainAxisAlignment: n == 0 ? MainAxisAlignment.center : MainAxisAlignment.start, children: [
            Text(n == 0 ? 'Вернуться к счёту' : 'К счёту, $n ${pluralRu(n, 'блюдо', 'блюда', 'блюд')}'),
            if (n > 0) ...[
              const SizedBox(width: 12),
              Expanded(
                child: FittedBox(
                  fit: BoxFit.scaleDown,
                  alignment: Alignment.centerRight,
                  child: Text(rub(session!.totalWithDiscount), style: const TextStyle(fontFeatures: [FontFeature.tabularFigures()])),
                ),
              ),
            ],
          ]),
        ),
      ),
    );
  }

  /// Моноблок: счёт виден рядом, пока выбирают блюда.
  Widget _billPeek(SessionModel? session) {
    final lines = session?.orderItems ?? const <OrderItem>[];
    final n = _count(session);
    return RaisedPanel(
      margin: const EdgeInsets.fromLTRB(4, 4, 12, 12),
      padding: const EdgeInsets.fromLTRB(20, 20, 20, 18),
      child: Column(crossAxisAlignment: CrossAxisAlignment.stretch, children: [
        Text(hallTitle(widget.session.tableName), style: const TextStyle(fontSize: 22, fontWeight: FontWeight.w700, letterSpacing: -0.6)),
        const SizedBox(height: 2),
        Text(n == 0 ? 'Счёт пока пуст' : '$n ${pluralRu(n, 'блюдо', 'блюда', 'блюд')}',
            style: TextStyle(fontSize: 14, color: AppColors.textMuted)),
        const SizedBox(height: 10),
        Expanded(
          child: ListView.separated(
            itemCount: lines.length,
            separatorBuilder: (_, __) => const Divider(),
            itemBuilder: (_, i) => Padding(
              padding: const EdgeInsets.symmetric(vertical: 10),
              child: Row(crossAxisAlignment: CrossAxisAlignment.start, children: [
                Expanded(
                  child: Text(lines[i].qty > 1 ? '${lines[i].displayName} × ${lines[i].qty}' : lines[i].displayName,
                      style: const TextStyle(fontSize: 15, fontWeight: FontWeight.w600, height: 1.25)),
                ),
                const SizedBox(width: 10),
                Text(rub(lines[i].total),
                    style: const TextStyle(fontSize: 15, fontWeight: FontWeight.w700, fontFeatures: [FontFeature.tabularFigures()])),
              ]),
            ),
          ),
        ),
        const SizedBox(height: 12),
        ElevatedButton(
          key: const Key('menu-to-check'),
          style: ElevatedButton.styleFrom(minimumSize: const Size(0, 58)),
          onPressed: () => Navigator.of(context).pop(),
          child: FittedBox(child: Text(n == 0 ? 'Вернуться к счёту' : 'К счёту, ${rub(session!.totalWithDiscount)}')),
        ),
      ]),
    );
  }
}

/// Карточка раздела на первом экране меню.
class _SectionTile extends StatelessWidget {
  const _SectionTile({super.key, required this.category, required this.count, required this.current, required this.onTap});
  final MenuCategory category;
  final int count;
  final bool current;
  final VoidCallback onTap;

  @override
  Widget build(BuildContext context) {
    final photo = category.imageUrl.isNotEmpty;
    final hours = category.serve;
    final sub = hours == null ? '$count ${pluralRu(count, 'позиция', 'позиции', 'позиций')}' : hours.window;
    final ink = photo ? const Color(0xFFFDF6EA) : AppColors.textPrimary;
    return Material(
      color: AppColors.secondary.withValues(alpha: 0.7),
      shape: RoundedRectangleBorder(
        borderRadius: BorderRadius.circular(22),
        side: current ? BorderSide(color: AppColors.accent, width: 2.5) : BorderSide.none,
      ),
      clipBehavior: Clip.antiAlias,
      child: InkWell(
        onTap: onTap,
        child: Stack(fit: StackFit.expand, children: [
          if (photo) ...[
            DishPhoto(url: category.imageUrl, name: category.name, radius: 0),
            const DecoratedBox(
              decoration: BoxDecoration(
                gradient: LinearGradient(
                    begin: Alignment.topCenter, end: Alignment.bottomCenter, colors: [Color(0x2618100A), Color(0xE6140D08)]),
              ),
            ),
          ],
          Padding(
            padding: const EdgeInsets.fromLTRB(15, 10, 12, 11),
            child: Column(mainAxisAlignment: photo ? MainAxisAlignment.end : MainAxisAlignment.center, crossAxisAlignment: CrossAxisAlignment.start, children: [
              Text(category.name,
                  maxLines: 2,
                  overflow: TextOverflow.ellipsis,
                  style: TextStyle(fontSize: 15.5, fontWeight: FontWeight.w700, height: 1.15, color: ink)),
              const SizedBox(height: 2),
              Text(sub, maxLines: 1, style: TextStyle(fontSize: 13, color: photo ? const Color(0xCCEBDDC6) : AppColors.textMuted)),
            ]),
          ),
        ]),
      ),
    );
  }
}
