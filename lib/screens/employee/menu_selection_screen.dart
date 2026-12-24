import 'dart:async';

import 'package:flutter/material.dart';
import '../../utils/menu_tree.dart';
import '../../services/staff_perms.dart';
import 'package:flutter/services.dart';
import '../../models/fiscal_receipt.dart';
import 'package:cached_network_image/cached_network_image.dart';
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
import '../../utils/voice_order.dart';
import '../../build_info.dart';
import '../../widgets/hold_to_remove.dart';
import '../../widgets/happy_price_text.dart';
import '../../widgets/weigh_dialog.dart';
import '../../widgets/ai_voice_input.dart';
import '../../widgets/voice_order_sheet.dart';
import '../../widgets/modifier_picker_sheet.dart';
import '../../widgets/scan_resolver.dart' show ScanProblem;
import '../../widgets/void_item_dialog.dart';

/// Выбор позиций меню для добавления в открытый счёт.
///
/// Верхний уровень — сетка плиток категорий с фото (как на плитках
/// "Бургеры" / "Барная карта" / "Вторые блюда" в Restik POS). Тап по
/// плитке открывает список блюд этой категории с фото и степпером
/// количества. Понизу — постоянная чёрная плашка "Перейти к чеку (N)" с
/// живым счётчиком позиций в текущем счёте, как на скриншоте.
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
      isScrollControlled: true,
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

      if (marking != null) {
        final sold = kSaasMode
            ? await _cz.soldProblem(marking, receiptId: widget.session.id)
            : await _cz.isAlreadySold(marking)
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
      if (marking != null) {
        await _cz.attachToReceipt(
          marking,
          receiptId: widget.session.id,
          menuItemId: menuItem.id,
          itemName: menuItem.name,
          permit: permit,
        );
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

  void _openCategory(MenuCategory category, List<MenuItem> items, {List<MenuCategory> subs = const []}) {
    Navigator.of(context).push(MaterialPageRoute(
      builder: (_) => _CategoryItemsScreen(
        session: widget.session,
        employeeId: widget.employeeId,
        employeeName: widget.employeeName,
        category: category,
        items: items,
        subs: subs,
        onAdd: _add,
      ),
    ));
  }

  @override
  Widget build(BuildContext context) {
    return HidScannerListener(
      // HID-сканер (USB/BT "пистолет") работает в фоне на всём экране меню
      // без отдельной кнопки — просто сканируешь, пока курсор ввода нигде
      // не открыт в текстовом поле.
      onCode: _onScan,
      child: Scaffold(
      appBar: AppBar(
        title: const Text('Меню'),
        actions: [
          // На Windows нет камеры для превью сканера (mobile_scanner её не
          // поддерживает) — кнопка вела бы только к ошибке. HID-сканер
          // (USB/Bluetooth "пистолет", эмулирующий клавиатуру) продолжает
          // работать одинаково на всех платформах без этой кнопки — она
          // только для сканирования именно КАМЕРОЙ устройства.
          if (kSaasMode && !isWindowsApp)
            AiVoiceInput(
              onDevice: true,
              tooltip: 'Заказ голосом: «два латте и пицца маргарита»',
              color: Theme.of(context).colorScheme.onSurface,
              onResult: _onVoice,
              onError: _onVoiceError,
            ),
          if (!isWindowsApp)
            IconButton(
              tooltip: 'Сканировать камерой',
              icon: const Icon(Icons.qr_code_scanner),
              onPressed: _scanWithCamera,
            ),
        ],
        bottom: PreferredSize(
          preferredSize: const Size.fromHeight(56),
          child: Padding(
            padding: const EdgeInsets.fromLTRB(12, 0, 12, 8),
            child: TextField(
              decoration: const InputDecoration(
                hintText: 'Поиск по меню…',
                prefixIcon: Icon(Icons.search),
                filled: true,
                isDense: true,
                border: OutlineInputBorder(borderRadius: BorderRadius.all(Radius.circular(10))),
              ),
              onChanged: (v) => setState(() => _query = v.trim().toLowerCase()),
            ),
          ),
        ),
      ),
      body: Column(children: [
        const HappyBanner(),
        Expanded(child: StreamBuilder<List<MenuCategory>>(
        stream: _categories,
        builder: (context, catSnap) {
          if (!catSnap.hasData) return const Center(child: CircularProgressIndicator());
          final categories = catSnap.data!;
          return StreamBuilder<List<MenuItem>>(
            stream: _items,
            builder: (context, itemSnap) {
              if (!itemSnap.hasData) return const Center(child: CircularProgressIndicator());
              final allAvailable = itemSnap.data!.where((i) => i.available).toList();
              _menuNow = allAvailable;

              if (categories.isEmpty) {
                return const Center(child: Text('Меню пока пустое'));
              }

              // Пока идёт поиск — плоский список найденных блюд из всех
              // категорий вместо сетки плиток, как в большинстве POS-систем.
              if (_query.isNotEmpty) {
                final found = allAvailable
                    .where((i) => i.name.toLowerCase().contains(_query))
                    .toList();
                return _SearchResultsList(items: found, onAdd: _add);
              }

              final tree = MenuTree(categories);
              final tops = tree.tops;
              return GridView.builder(
                padding: const EdgeInsets.fromLTRB(12, 12, 12, 96),
                // Ширина плитки, а не число колонок: на телефоне так же 3
                // колонки, а на планшете кассы — 7–8, а не три плитки во
                // весь экран.
                gridDelegate: const SliverGridDelegateWithMaxCrossAxisExtent(
                  maxCrossAxisExtent: 160,
                  crossAxisSpacing: 10,
                  mainAxisSpacing: 10,
                  childAspectRatio: 0.82,
                ),
                itemCount: tops.length,
                itemBuilder: (context, index) {
                  final cat = tops[index];
                  // Раздел с подкатегориями: на плитке — все позиции,
                  // внутри — строка подкатегорий.
                  final family = tree.familyIds(cat.id);
                  final catItems = allAvailable.where((i) => family.contains(i.categoryId)).toList();
                  final subs = [
                    for (final c in tree.childrenOf(cat.id))
                      if (catItems.any((i) => i.categoryId == c.id)) c,
                  ];
                  return _CategoryTile(
                    category: cat,
                    itemCount: catItems.length,
                    onTap: catItems.isEmpty ? null : () => _openCategory(cat, catItems, subs: subs),
                  );
                },
              );
            },
          );
        },
      )),
      ]),
      bottomNavigationBar: _CheckoutBar(updates: _sessionUpdates),
      ),
    );
  }
}

/// Живая чёрная плашка "Перейти к чеку (N)" внизу — N считается по сумме
/// количеств всех позиций текущего счёта. Тап возвращает на экран стола,
/// где виден весь счёт целиком (аналог перехода к чеку в Restik POS).
class _CheckoutBar extends StatelessWidget {
  final Stream<SessionModel?> updates;

  /// Сколько экранов закрыть, чтобы оказаться на экране стола: из меню — 1,
  /// из категории — 2 (иначе кнопку приходилось нажимать дважды).
  final int depth;
  const _CheckoutBar({required this.updates, this.depth = 1});

  @override
  Widget build(BuildContext context) {
    return StreamBuilder<SessionModel?>(
      stream: updates,
      builder: (context, snap) {
        final count = snap.data?.orderItems.fold<int>(0, (sum, i) => sum + i.qty) ?? 0;
        return SafeArea(
          minimum: const EdgeInsets.fromLTRB(12, 0, 12, 12),
          child: SizedBox(
            height: 52,
            child: ElevatedButton(
              style: ElevatedButton.styleFrom(
                backgroundColor: AppColors.primary,
                foregroundColor: AppColors.onAccent,
                shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(12)),
              ),
              onPressed: () {
                final nav = Navigator.of(context);
                for (var i = 0; i < depth && nav.canPop(); i++) {
                  nav.pop();
                }
              },
              child: Text(
                count > 0 ? 'Перейти к чеку ($count)' : 'Перейти к чеку',
                style: const TextStyle(fontSize: 16, fontWeight: FontWeight.w600),
              ),
            ),
          ),
        );
      },
    );
  }
}

/// Плитка категории: фото сверху, название снизу на белой подложке —
/// повторяет визуальный стиль плиток "Бургеры" / "Десерты" в Restik POS.
class _CategoryTile extends StatelessWidget {
  final MenuCategory category;
  final int itemCount;
  final VoidCallback? onTap;

  const _CategoryTile({required this.category, required this.itemCount, this.onTap});

  @override
  Widget build(BuildContext context) {
    final hours = kSaasMode ? category.serve : null;
    return Material(
      color: AppColors.surface,
      borderRadius: BorderRadius.circular(12),
      clipBehavior: Clip.antiAlias,
      elevation: 0,
      child: InkWell(
        onTap: onTap,
        child: Opacity(
          opacity: onTap == null ? 0.4 : (hours?.matches(HappyPrices.clock()) ?? true) ? 1 : 0.55,
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              Expanded(child: _MenuImage(url: category.imageUrl, icon: Icons.restaurant_menu)),
              Padding(
                padding: const EdgeInsets.symmetric(horizontal: 6, vertical: 8),
                child: Text(
                  category.name,
                  textAlign: TextAlign.center,
                  maxLines: 2,
                  overflow: TextOverflow.ellipsis,
                  style: TextStyle(
                    fontWeight: FontWeight.w600,
                    fontSize: 13,
                    color: AppColors.textPrimary,
                  ),
                ),
              ),
              if (hours != null)
                Padding(
                  padding: const EdgeInsets.fromLTRB(6, 0, 6, 8),
                  child: FittedBox(
                    fit: BoxFit.scaleDown,
                    child: Text(hours.window, style: TextStyle(fontSize: 12, color: AppColors.accent, fontWeight: FontWeight.w600)),
                  ),
                ),
            ],
          ),
        ),
      ),
    );
  }
}

/// Экран блюд одной категории: сетка карточек с фото, ценой и степпером
/// количества (+/-), который живьём отражает то, что уже добавлено в счёт.
class _CategoryItemsScreen extends StatefulWidget {
  final SessionModel session;
  final MenuCategory category;

  /// Позиции раздела и всех его подкатегорий.
  final List<MenuItem> items;

  /// Подкатегории раздела (с позициями): строка фильтров над сеткой.
  final List<MenuCategory> subs;
  final ValueChanged<MenuItem> onAdd;
  final String employeeId;
  final String employeeName;

  const _CategoryItemsScreen({
    required this.session,
    required this.employeeId,
    this.employeeName = '',
    required this.category,
    required this.items,
    this.subs = const [],
    required this.onAdd,
  });

  @override
  State<_CategoryItemsScreen> createState() => _CategoryItemsScreenState();
}

class _CategoryItemsScreenState extends State<_CategoryItemsScreen> {
  /// Выбранная подкатегория; пусто — «Все».
  String _sub = '';

  SessionModel get session => widget.session;
  MenuCategory get category => widget.category;
  ValueChanged<MenuItem> get onAdd => widget.onAdd;
  String get employeeId => widget.employeeId;
  String get employeeName => widget.employeeName;
  List<MenuItem> get items => _sub.isEmpty ? widget.items : widget.items.where((i) => i.categoryId == _sub).toList();

  Widget _subChips() => SizedBox(
        height: 52,
        child: ListView(
          key: const Key('menu-sub-chips'),
          scrollDirection: Axis.horizontal,
          padding: const EdgeInsets.fromLTRB(12, 8, 12, 4),
          children: [
            for (final c in [null, ...widget.subs])
              Padding(
                padding: const EdgeInsets.only(right: 6),
                child: ChoiceChip(
                  key: Key('menu-sub-${c?.id ?? 'all'}'),
                  label: Text(c == null ? 'Все' : c.name),
                  selected: _sub == (c?.id ?? ''),
                  onSelected: (_) => setState(() => _sub = c?.id ?? ''),
                ),
              ),
          ],
        ),
      );

  @override
  Widget build(BuildContext context) {
    final fs = FirestoreService();
    return Scaffold(
      appBar: AppBar(
        title: Text(category.name),
        bottom: widget.subs.isEmpty ? null : PreferredSize(preferredSize: const Size.fromHeight(52), child: _subChips()),
      ),
      body: StreamBuilder<SessionModel?>(
        stream: fs.sessionStream(session.id),
        builder: (context, snap) {
          final orderItems = snap.data?.orderItems ?? const [];
          int qtyOf(String menuItemId) => orderItems
              .where((o) => o.menuItemId == menuItemId)
              .fold<int>(0, (sum, o) => sum + o.qty);

          return GridView.builder(
            padding: const EdgeInsets.fromLTRB(12, 12, 12, 24),
            // На телефоне 2 колонки, на планшете 4–5.
            gridDelegate: const SliverGridDelegateWithMaxCrossAxisExtent(
              maxCrossAxisExtent: 260,
              crossAxisSpacing: 10,
              mainAxisSpacing: 10,
              childAspectRatio: 0.78,
            ),
            itemCount: items.length,
            itemBuilder: (context, index) {
              final item = items[index];
              return _MenuItemCard(
                item: item,
                qty: qtyOf(item.id),
                onAdd: () => onAdd(item),
                // Убираем штуку из последней добавленной строки этой позиции
                // (у позиции с модификаторами строк может быть несколько).
                // То, что уже готовят, отсюда не убрать — только из счёта,
                // с причиной (журнал отмен).
                onRemoveOne: () async {
                  final line = orderItems.lastWhere((o) => o.menuItemId == item.id,
                      orElse: () => OrderItem(menuItemId: item.id, name: '', price: 0, qty: 0));
                  if (voidNeedsApproval(line)) {
                    ScaffoldMessenger.of(context).showSnackBar(const SnackBar(
                        content: Text('Позицию уже готовят — отменить можно в счёте, с причиной')));
                    return;
                  }
                  if (!await StaffPerms.ensure(context, employeeId: employeeId, key: StaffPerms.remove, employeeName: employeeName)) return;
                  if (!context.mounted) return;
                  // SaaS: причина удаления — одним нажатием, в журнал кассы.
                  var reason = '';
                  if (kSaasMode) {
                    final r = await askRemoveReason(context, line);
                    if (r == null || !context.mounted) return;
                    reason = r;
                  }
                  try {
                    await fs.changeOrderItemQty(session.id, line.lineId, -1, employeeId: employeeId);
                    unawaited(printKitchenCancel(snap.data ?? session, line, 1, reason: reason, waiter: employeeName)
                        .then((problem) {
                      if (problem != null && context.mounted) showPrinterIssue(context, problem);
                    }));
                    // Любое удаление — в журнал кассы: владелец видит, что и кто убрал.
                    unawaited(AuditLogService.instance.orderItemRemoved(
                      employeeName: employeeName,
                      sessionId: session.id,
                      tableName: session.tableName,
                      itemName: line.displayName,
                      qty: 1,
                      sum: line.price,
                      afterPrecheck: kSaasMode && (snap.data ?? session).precheckAt != null,
                      tableId: session.tableId,
                      reason: reason,
                      employeeId: employeeId,
                      draft: line.draft >= 1,
                    ));
                    AuditLogService.instance.noteRemoval(snap.data ?? session, line, 1, employeeName: employeeName, employeeId: employeeId);
                  } catch (e) {
                    if (context.mounted) {
                      ScaffoldMessenger.of(context).showSnackBar(SnackBar(content: Text(humanError(e))));
                    }
                  }
                },
              );
            },
          );
        },
      ),
      bottomNavigationBar: _CheckoutBar(updates: fs.sessionStream(session.id), depth: 2),
    );
  }
}

class _MenuItemCard extends StatelessWidget {
  final MenuItem item;
  final int qty;
  final VoidCallback onAdd;
  final VoidCallback onRemoveOne;

  const _MenuItemCard({
    required this.item,
    required this.qty,
    required this.onAdd,
    required this.onRemoveOne,
  });

  @override
  Widget build(BuildContext context) {
    return Material(
      color: AppColors.surface,
      borderRadius: BorderRadius.circular(12),
      clipBehavior: Clip.antiAlias,
      elevation: 0,
      child: InkWell(
        onTap: onAdd,
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            Expanded(child: _MenuImage(url: item.imageUrl, icon: Icons.fastfood_outlined, label: item.name)),
            Padding(
              padding: const EdgeInsets.fromLTRB(10, 8, 10, 4),
              child: Text(
                item.name,
                maxLines: 2,
                overflow: TextOverflow.ellipsis,
                style: TextStyle(
                  fontWeight: FontWeight.w600,
                  fontSize: 13,
                  color: AppColors.textPrimary,
                ),
              ),
            ),
            Padding(
              padding: const EdgeInsets.fromLTRB(10, 0, 6, 8),
              child: Row(
                children: [
                  Expanded(
                    child: FittedBox(
                      fit: BoxFit.scaleDown,
                      alignment: Alignment.centerLeft,
                      child: HappyPriceText(item,
                          stacked: true,
                          suffix: kSaasMode && item.byWeight ? '/кг' : '', style: TextStyle(color: AppColors.textMuted, fontSize: 13)),
                    ),
                  ),
                  if (qty == 0)
                    IconButton(
                      visualDensity: VisualDensity.compact,
                      icon: Icon(Icons.add_circle, color: AppColors.primary),
                      onPressed: onAdd,
                    )
                  else
                    Row(
                      mainAxisSize: MainAxisSize.min,
                      children: [
                        // Убрать — только долгим нажатием, как в счёте.
                        HoldToRemove(
                          onRemove: onRemoveOne,
                          child: const Padding(
                            padding: EdgeInsets.all(8),
                            child: Icon(Icons.remove_circle_outline),
                          ),
                        ),
                        Text('$qty', style: const TextStyle(fontWeight: FontWeight.bold)),
                        IconButton(
                          visualDensity: VisualDensity.compact,
                          icon: Icon(Icons.add_circle, color: AppColors.primary),
                          onPressed: onAdd,
                        ),
                      ],
                    ),
                ],
              ),
            ),
          ],
        ),
      ),
    );
  }
}

class _SearchResultsList extends StatelessWidget {
  final List<MenuItem> items;
  final ValueChanged<MenuItem> onAdd;

  const _SearchResultsList({required this.items, required this.onAdd});

  @override
  Widget build(BuildContext context) {
    if (items.isEmpty) {
      return const Center(child: Text('Ничего не найдено'));
    }
    return ListView.separated(
      padding: const EdgeInsets.fromLTRB(12, 12, 12, 96),
      itemCount: items.length,
      separatorBuilder: (_, __) => const SizedBox(height: 8),
      itemBuilder: (context, index) {
        final item = items[index];
        return Material(
          color: AppColors.surface,
          borderRadius: BorderRadius.circular(10),
          child: ListTile(
            leading: SizedBox(
              width: kSaasMode ? 44 : 48,
              height: kSaasMode ? 44 : 48,
              child: ClipRRect(
                borderRadius: BorderRadius.circular(kSaasMode ? 10 : 8),
                child: _MenuImage(url: item.imageUrl, icon: Icons.fastfood_outlined, label: item.name),
              ),
            ),
            title: Text(item.name),
            subtitle: HappyPriceText(item, suffix: kSaasMode && item.byWeight ? ' за кг' : '', style: const TextStyle()),
            trailing: const Icon(Icons.add_circle_outline),
            onTap: () => onAdd(item),
          ),
        );
      },
    );
  }
}

/// Общий виджет фото с заглушкой — используется и для категорий, и для
/// блюд. Если imageUrl пуст или загрузка не удалась, рисует нейтральную
/// серую плашку с иконкой вместо сломанной картинки.
class _MenuImage extends StatelessWidget {
  final String url;
  final IconData icon;
  /// SaaS: первая буква названия на латунной подложке вместо серой плашки.
  final String? label;
  const _MenuImage({required this.url, required this.icon, this.label});

  @override
  Widget build(BuildContext context) {
    if (url.isEmpty) {
      return _placeholder();
    }
    // Плитки на экране маленькие (доли ширины экрана), а исходники после
    // загрузки могут доходить до 1600×1600 (см. StorageService.pickImage).
    // Без memCacheWidth Flutter декодирует и держит в памяти картинку в
    // полном разрешении на КАЖДУЮ плитку сетки — на слабых POS-планшетах
    // это и есть основная причина лагов/фризов при скролле меню. Декодируем
    // сразу под реальный размер плитки с учётом плотности экрана.
    final cacheWidth = (MediaQuery.of(context).devicePixelRatio * 220).round();
    // CachedNetworkImage: фото с дискового кэша (его прогревает
    // ImagePreloadService), а не из сети при каждом открытии меню.
    return CachedNetworkImage(
      imageUrl: url,
      fit: BoxFit.cover,
      width: double.infinity,
      memCacheWidth: cacheWidth,
      // Не показываем плейсхолдер поверх уже загруженной картинки при
      // перерисовке виджета (например, при каждом обновлении стрима меню) —
      // без этого фото на плитках заметно мигали.
      useOldImageOnUrlChange: true,
      fadeInDuration: Duration.zero,
      fadeOutDuration: Duration.zero,
      placeholder: (context, url) => Container(
        color: AppColors.surfaceElevated,
        child: const Center(
          child: SizedBox(
            width: 20,
            height: 20,
            child: CircularProgressIndicator(strokeWidth: 2),
          ),
        ),
      ),
      errorWidget: (context, url, error) => _placeholder(),
    );
  }

  Widget _placeholder() {
    if (kSaasMode) {
      final name = (label ?? '').trim();
      final letter = name.isEmpty ? '' : name.characters.first.toUpperCase();
      return DecoratedBox(
        decoration: BoxDecoration(
          gradient: LinearGradient(
            begin: Alignment.topLeft,
            end: Alignment.bottomRight,
            // Светлая тема — шампань на белом, а не серый отсвет бронзы.
            colors: AppColors.isLight
                ? [AppColors.selectionStrong, AppColors.selection]
                : [AppColors.accent.withValues(alpha: 0.22), AppColors.accent.withValues(alpha: 0.07)],
          ),
        ),
        child: Center(
          child: letter.isEmpty
              ? Icon(icon, color: AppColors.accent.withValues(alpha: 0.75), size: 22)
              : LayoutBuilder(builder: (context, c) {
                  final side = c.biggest.shortestSide.isFinite ? c.biggest.shortestSide : 44.0;
                  return Text(
                    letter,
                    style: TextStyle(
                      fontSize: (side * 0.42).clamp(16.0, 40.0),
                      fontWeight: FontWeight.w600,
                      color: AppColors.accent.withValues(alpha: 0.85),
                      height: 1,
                    ),
                  );
                }),
        ),
      );
    }
    return Container(
      color: AppColors.surfaceElevated,
      alignment: Alignment.center,
      child: Icon(icon, color: AppColors.textMuted, size: 28),
    );
  }
}
