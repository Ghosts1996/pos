import 'package:cached_network_image/cached_network_image.dart';
import '../../widgets/modifier_picker_sheet.dart';
import '../../services/venue_service.dart';
import 'package:flutter/material.dart' hide Text;
import '../../models/client_models.dart';
import '../../models/menu_models.dart';
import '../../models/inventory_models.dart' show InventoryUnitX;
import '../../models/session_model.dart';
import '../../services/guest_link_service.dart';
import '../services/kolibri_auth_service.dart';
import '../theme/kolibri_theme.dart';
import '../../utils/human_error.dart';
import '../../utils/table_label.dart';
import '../../utils/money.dart';
import '../../utils/constants.dart';
import '../../utils/promo_policy.dart';
import '../../models/venue_models.dart';
import '../../utils/remote_sale.dart';
import '../../utils/menu_tree.dart';
import '../../utils/happy_price.dart';
import '../../widgets/happy_price_text.dart';
import 'kolibri_checkout_screen.dart';
import '../../build_info.dart';
import '../../services/app_scope.dart';
import '../services/menu_translate.dart';
import '../widgets/menu_lang_bar.dart';
import '../i18n/tr_text.dart';
import '../i18n/guest_lang.dart';

/// Живое меню заведения для гостя — как в кассе: сначала плитки категорий
/// с фото (и «Популярное» лентой), внутри категории — карточки позиций
/// сеткой, поиск — плоским списком по всему меню. Позиции без категории
/// собираются в «Прочее», а не теряются.
///
/// Табак по закону № 15-ФЗ нельзя рекламировать и продавать дистанционно,
/// а в месте продажи его показывают списком без изображений. Поэтому
/// табачные позиции видны только гостю за столом и всегда без фото.
class KolibriMenuScreen extends StatefulWidget {
  /// Режим предзаказа: корзина отдаётся наружу (экран брони), а не
  /// отправляется на кухню.
  final bool preOrderMode;

  /// Открыто кнопкой «Сделать заказ» с экрана «Мой стол»: после отправки
  /// гость возвращается к своему столу и видит там статус заказа.
  final bool tableOrderMode;

  const KolibriMenuScreen({super.key, this.preOrderMode = false, this.tableOrderMode = false});

  @override
  State<KolibriMenuScreen> createState() => _KolibriMenuScreenState();
}

class _KolibriMenuScreenState extends State<KolibriMenuScreen> {
  final _link = GuestLinkService();
  final _auth = KolibriAuthService();

  final Map<String, OrderItem> _cart = {};
  String _categoryId = '';

  /// Подкатегория внутри открытого раздела; пусто — «Все».
  String _subId = '';
  String _search = '';
  bool _sending = false;
  // Подписки — одни на весь экран: корзина, чипы категорий и поиск делают
  // setState, и подписка в build() переоткрывалась бы на каждое нажатие.
  late final Stream<List<MenuCategory>> _categories = _link.publicCategoriesStream();
  late final Stream<List<MenuItem>> _menu = _link.publicMenuStream();
  late final Stream<ClientProfile?> _profile = _link.profileStream(_auth.uid);

  /// Перевод названий и описаний меню (RU / EN / 中文, только SaaS).
  String _tr(String text) => kSaasMode ? MenuTranslate.instance.tr(text) : text;

  void _onTranslate() {
    if (mounted) setState(() {});
  }

  @override
  void initState() {
    super.initState();
    if (kSaasMode) {
      MenuTranslate.instance.addListener(_onTranslate);
      MenuTranslate.instance.probe(AppScope.tenantId ?? '');
    }
  }

  @override
  void dispose() {
    if (kSaasMode) MenuTranslate.instance.removeListener(_onTranslate);
    super.dispose();
  }

  double get _cartTotal => _cart.values.fold(0.0, (s, i) => s + i.total);

  /// Гость сейчас за столом — заказ уходит на стол; иначе, если заведение
  /// возит и отдаёт с собой, — оформление доставки.
  bool _atTable = false;

  /// Текущее меню по id — для правил продажи навынос в корзине.
  Map<String, MenuItem> _menuById = const {};

  @override
  Widget build(BuildContext context) => StreamBuilder<ClientProfile?>(
        stream: _profile,
        // Предзаказ к брони — заказ не из заведения: табак в него нельзя.
        builder: (context, snap) => _menuBody(
            atTable: !widget.preOrderMode && (snap.data?.activeSessionId.isNotEmpty ?? false)),
      );

  /// Табак, кальяны и принадлежности — не плиткой с фото, а отдельной
  /// «категорией» со строгим перечнем (ст. 19 закона № 15-ФЗ).
  static const _tobaccoKey = '__tobacco';

  /// Названия категорий: по ним видно, что позиция — кальян (см. _add).
  Map<String, String> _catNames = const {};
  Map<String, String> _catKinds = const {};
  static const _otherKey = '__other';

  /// «Счастливые часы» — для гостя за столом; навынос цена обычная.
  bool _cheaper(MenuItem i) => _atTable && HappyPrices.ruleFor(i) != null;

  static int _byName(MenuItem a, MenuItem b) => _alphaKey(a.name).compareTo(_alphaKey(b.name));

  Widget _menuBody({required bool atTable}) {
    return StreamBuilder<List<MenuCategory>>(
      stream: _categories,
      builder: (context, catSnap) {
        final allCategories = catSnap.data ?? const <MenuCategory>[];
        final catNames = {for (final c in allCategories) c.id: c.name};
        // Нужны и корзине: кальян из неё уходит кальянщику, а не официанту.
        _catNames = catNames;
        _catKinds = {for (final c in allCategories) c.id: c.kind};
        // Категория кальянного цеха — кальяны, как бы ни называлась
        // («Миксы», «Авторские»): без фото, только перечнем (ст. 19 15-ФЗ).
        bool tobacco(MenuItem i) => kSaasMode
            ? PromoPolicy.guestTobacco(i,
                categoryName: catNames[i.categoryId] ?? '', categoryKind: _catKinds[i.categoryId] ?? '')
            : PromoPolicy.menuTobacco(i, catNames[i.categoryId] ?? '');

        return StreamBuilder<List<MenuItem>>(
          stream: _menu,
          builder: (context, itemSnap) {
            if (itemSnap.hasError) {
              return Center(
                child: Padding(
                  padding: const EdgeInsets.all(32),
                  child: Text('Не удалось загрузить меню. Проверьте интернет.',
                      textAlign: TextAlign.center,
                      style: TextStyle(color: KolibriColors.textMuted)),
                ),
              );
            }
            if (!itemSnap.hasData) {
              return const Center(child: CircularProgressIndicator());
            }

            final items = itemSnap.data!;
            _atTable = atTable;
            _menuById = {for (final i in items) i.id: i};
            final regular = items.where((i) => !tobacco(i)).toList();
            // Табак — только гостю за столом: продавать его дистанционно нельзя.
            final tobaccoItems = atTable ? (items.where(tobacco).toList()..sort(_byName)) : <MenuItem>[];
            final hidden = atTable ? 0 : items.length - regular.length;

            // Категории — плитками, как в кассе, в порядке справочника;
            // позиции без категории собираются в «Прочее», а не теряются.
            // Подкатегории («Пиво» → «Светлое») — внутри своего раздела:
            // на плитке все позиции, на странице — строка подкатегорий.
            final sections = <_MenuSection>[];
            final known = <String>{};
            final tree = MenuTree(allCategories);
            for (final c in tree.tops) {
              final family = tree.familyIds(c.id);
              known.addAll(family);
              final list = regular.where((i) => family.contains(i.categoryId)).toList()..sort(_byName);
              final subs = [
                for (final k in tree.childrenOf(c.id))
                  if (list.any((i) => i.categoryId == k.id)) (k.id, k.name),
              ];
              if (list.isNotEmpty) sections.add(_MenuSection(c.id, c.name, c.imageUrl, list, subs: subs));
            }
            final rest = regular.where((i) => !known.contains(i.categoryId)).toList()..sort(_byName);
            if (rest.isNotEmpty) sections.add(_MenuSection(_otherKey, 'Прочее', '', rest));

            final q = _search.trim().toLowerCase();
            final Widget body;
            if (q.isNotEmpty) {
              bool match(MenuItem i) => i.name.toLowerCase().contains(q) || i.description.toLowerCase().contains(q)
                  || _tr(i.name).toLowerCase().contains(q);
              body = _searchResults(regular.where(match).toList()..sort(_byName), tobaccoItems.where(match).toList());
            } else if (_categoryId == _tobaccoKey && tobaccoItems.isNotEmpty) {
              body = _categoryPage(
                'Табак и кальяны',
                ListView(
                  padding: const EdgeInsets.fromLTRB(16, 0, 16, 140),
                  children: [_tobaccoList(tobaccoItems, first: true)],
                ),
              );
            } else {
              final open = sections.where((s) => s.id == _categoryId).firstOrNull;
              body = open != null
                  ? _categoryPage(_tr(open.name), _sectionBody(open))
                  : _categoryGrid(sections, regular, tobaccoCount: tobaccoItems.length, hidden: hidden);
            }

            return PopScope(
              // «Назад» из категории возвращает к плиткам, а не закрывает меню.
              canPop: _categoryId.isEmpty,
              onPopInvokedWithResult: (didPop, _) {
                if (!didPop) setState(() => _categoryId = '');
              },
              child: Column(
                children: [
                  _searchBar(),
                  if (atTable) _happyNote(),
                  Expanded(child: body),
                  if (_cart.isNotEmpty) _cartBar(),
                ],
              ),
            );
          },
        );
      },
    );
  }

  /// «Счастливые часы до 17:00: −20 %» — гостю за столом, пока идёт акция.
  Widget _happyNote() => ValueListenableBuilder<int>(
        valueListenable: HappyPrices.changes,
        builder: (_, __, ___) => Column(children: [
          for (final h in HappyPrices.active())
            Container(
              key: const Key('guest-happy'),
              width: double.infinity,
              margin: const EdgeInsets.fromLTRB(16, 0, 16, 10),
              padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 10),
              decoration: BoxDecoration(color: KolibriColors.primary.withValues(alpha: .14), borderRadius: BorderRadius.circular(12)),
              child: Text('${h.title} до ${h.until}: −${percentLabel(h.discountPercent)}', style: const TextStyle(fontWeight: FontWeight.w600)),
            ),
        ]),
      );

  /// Главный экран меню: «Популярное» лентой и плитки категорий с фото.
  Widget _categoryGrid(List<_MenuSection> sections, List<MenuItem> regular,
      {required int tobaccoCount, required int hidden}) {
    if (sections.isEmpty && tobaccoCount == 0) {
      return Center(child: Text('Меню пока пустое', style: TextStyle(color: KolibriColors.textMuted)));
    }
    final hits = regular.where((i) => i.isHit).toList()..sort((a, b) => a.popularRank.compareTo(b.popularRank));
    return CustomScrollView(
      slivers: [
        if (hits.isNotEmpty) ...[
          SliverToBoxAdapter(child: _heading('Популярное')),
          SliverToBoxAdapter(
            child: SizedBox(
              height: 232,
              child: ListView.separated(
                scrollDirection: Axis.horizontal,
                padding: const EdgeInsets.symmetric(horizontal: 16),
                itemCount: hits.length,
                separatorBuilder: (_, __) => const SizedBox(width: 12),
                itemBuilder: (_, i) => SizedBox(width: 156, child: _itemCard(hits[i])),
              ),
            ),
          ),
        ],
        if (sections.isNotEmpty) SliverToBoxAdapter(child: _heading('Категории')),
        SliverPadding(
          padding: const EdgeInsets.fromLTRB(16, 0, 16, 0),
          sliver: SliverGrid(
            // Ширина плитки, а не число колонок: на телефоне 2–3 плитки в
            // ряд, на планшете больше, как в кассе.
            gridDelegate: const SliverGridDelegateWithMaxCrossAxisExtent(
              maxCrossAxisExtent: 190,
              crossAxisSpacing: 12,
              mainAxisSpacing: 12,
              childAspectRatio: 0.92,
            ),
            delegate: SliverChildBuilderDelegate((_, i) => _categoryTile(sections[i]), childCount: sections.length),
          ),
        ),
        if (tobaccoCount > 0) SliverToBoxAdapter(child: _tobaccoTile(tobaccoCount)),
        if (hidden > 0)
          SliverToBoxAdapter(
            child: Padding(
              padding: const EdgeInsets.fromLTRB(16, 18, 16, 0),
              child: Text('Часть позиций (18+) видна только в заведении, когда вы за столом.',
                  style: TextStyle(color: KolibriColors.textMuted, fontSize: 13)),
            ),
          ),
        // Кнопка «Язык» внизу меню (8 языков): весь интерфейс + меню заведения.
        if (kSaasMode)
          SliverToBoxAdapter(
            child: Padding(
              padding: const EdgeInsets.fromLTRB(16, 28, 16, 0),
              child: Center(child: MenuLangBar(translate: MenuTranslate.instance)),
            ),
          ),
        const SliverToBoxAdapter(child: SizedBox(height: 140)),
      ],
    );
  }

  Widget _heading(String text) => Padding(
        padding: const EdgeInsets.fromLTRB(16, 14, 16, 10),
        child: Text(text, style: const TextStyle(fontSize: 18, fontWeight: FontWeight.w700)),
      );

  Widget _categoryTile(_MenuSection s) {
    // Своего фото у категории нет — берём фото первой позиции с фото.
    final image = s.imageUrl.isNotEmpty
        ? s.imageUrl
        : s.items.firstWhere((i) => i.imageUrl.isNotEmpty, orElse: () => s.items.first).imageUrl;
    return Material(
      color: KolibriColors.surface,
      borderRadius: BorderRadius.circular(18),
      clipBehavior: Clip.antiAlias,
      child: InkWell(
        onTap: () => setState(() {
          _categoryId = s.id;
          _subId = '';
        }),
        child: Stack(
          fit: StackFit.expand,
          children: [
            _photo(image, width: 190),
            const DecoratedBox(
              decoration: BoxDecoration(
                gradient: LinearGradient(
                  begin: Alignment.topCenter,
                  end: Alignment.bottomCenter,
                  colors: [Color(0x00000000), Color(0xD9000000)],
                  stops: [0.4, 1],
                ),
              ),
            ),
            Positioned(
              left: 12,
              right: 12,
              bottom: 10,
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                mainAxisSize: MainAxisSize.min,
                children: [
                  Text(_tr(s.name),
                      maxLines: 2,
                      overflow: TextOverflow.ellipsis,
                      style: const TextStyle(color: Colors.white, fontSize: 15, fontWeight: FontWeight.w700)),
                  const SizedBox(height: 2),
                  if (HappyPrices.serveOf(s.id) case final h?)
                    Text('Подаём ${h.window}', style: const TextStyle(color: Color(0xCCFFFFFF), fontSize: 12))
                  else
                    Text('${s.items.length} ${pluralRu(s.items.length, 'позиция', 'позиции', 'позиций')}',
                        style: const TextStyle(color: Color(0xCCFFFFFF), fontSize: 12)),
                ],
              ),
            ),
          ],
        ),
      ),
    );
  }

  /// Вход в перечень табака — такой же строгий: чёрные буквы одного размера
  /// на белом, без изображений. Форма — как у плиток категорий.
  Widget _tobaccoTile(int count) {
    return Padding(
      padding: const EdgeInsets.fromLTRB(16, 12, 16, 0),
      child: Material(
        color: Colors.white,
        borderRadius: BorderRadius.circular(18),
        clipBehavior: Clip.antiAlias,
        child: InkWell(
          onTap: () => setState(() => _categoryId = _tobaccoKey),
          child: Padding(
            padding: const EdgeInsets.fromLTRB(18, 14, 14, 14),
            child: Row(
              children: [
                Expanded(
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      Text('Табак и кальяны',
                          style: _tobaccoText.copyWith(fontWeight: FontWeight.w600)),
                      const SizedBox(height: 2),
                      Text('Перечень с ценами, $count ${pluralRu(count, 'позиция', 'позиции', 'позиций')}. '
                          'Продажа лицам младше 18 лет запрещена.',
                          style: _tobaccoText),
                    ],
                  ),
                ),
                const SizedBox(width: 12),
                const ExcludeSemantics(child: Text('→', style: _tobaccoText)),
              ],
            ),
          ),
        ),
      ),
    );
  }

  Widget _categoryPage(String title, Widget child) => Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          Padding(
            padding: const EdgeInsets.fromLTRB(4, 0, 16, 4),
            child: Row(
              children: [
                IconButton(
                  tooltip: tr(context, 'Все категории'),
                  icon: const Icon(Icons.arrow_back),
                  onPressed: () => setState(() => _categoryId = ''),
                ),
                Expanded(
                  child: Text(title,
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                      style: const TextStyle(fontSize: 20, fontWeight: FontWeight.w700)),
                ),
              ],
            ),
          ),
          Expanded(child: child),
        ],
      );

  /// Раздел: строка подкатегорий (если есть) и позиции выбранной.
  Widget _sectionBody(_MenuSection sec) {
    if (sec.subs.isEmpty) return _itemsGrid(sec.items);
    final sub = sec.subs.any((x) => x.$1 == _subId) ? _subId : '';
    final shown = sub.isEmpty ? sec.items : sec.items.where((i) => i.categoryId == sub).toList();
    return Column(crossAxisAlignment: CrossAxisAlignment.stretch, children: [
      SizedBox(
        height: 48,
        child: ListView(
          key: const Key('guest-sub-chips'),
          scrollDirection: Axis.horizontal,
          padding: const EdgeInsets.fromLTRB(16, 4, 16, 4),
          children: [
            for (final x in [('', ''), ...sec.subs])
              Padding(
                padding: const EdgeInsets.only(right: 6),
                child: ChoiceChip(
                  key: Key('guest-sub-${x.$1.isEmpty ? 'all' : x.$1}'),
                  label: Text(x.$1.isEmpty ? 'Все' : _tr(x.$2)),
                  selected: sub == x.$1,
                  onSelected: (_) => setState(() => _subId = x.$1),
                ),
              ),
          ],
        ),
      ),
      Expanded(child: _itemsGrid(shown)),
    ]);
  }

  Widget _itemsGrid(List<MenuItem> items) => GridView.builder(
        padding: const EdgeInsets.fromLTRB(16, 4, 16, 140),
        gridDelegate: const SliverGridDelegateWithMaxCrossAxisExtent(
          maxCrossAxisExtent: 240,
          crossAxisSpacing: 12,
          mainAxisSpacing: 12,
          childAspectRatio: 0.64,
        ),
        itemCount: items.length,
        itemBuilder: (_, i) => _itemCard(items[i]),
      );

  /// Карточка позиции: фото, название, состав, цена и «+» / «− N +».
  /// Нажатие на карточку — подробности (крупное фото и полный состав).
  Widget _itemCard(MenuItem item) {
    final inCart = _qtyOf(item.id);
    return Material(
      color: KolibriColors.surface,
      clipBehavior: Clip.antiAlias,
      shape: RoundedRectangleBorder(
        borderRadius: BorderRadius.circular(18),
        side: BorderSide(color: inCart > 0 ? KolibriColors.primary : KolibriColors.border),
      ),
      child: InkWell(
        onTap: () => _showItem(item),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            Expanded(
              child: Stack(
                fit: StackFit.expand,
                children: [
                  _photo(item.imageUrl, width: 240),
                  // «Хит» — топ продаж за 30 дней (сервер не ставит его табаку).
                  if (item.isHit) Positioned(left: 8, top: 8, child: _hitBadge(onPhoto: true)),
                ],
              ),
            ),
            Padding(
              padding: const EdgeInsets.fromLTRB(12, 10, 12, 0),
              child: Text(_tr(item.name),
                  maxLines: 2,
                  overflow: TextOverflow.ellipsis,
                  style: const TextStyle(fontSize: 14, fontWeight: FontWeight.w600, height: 1.25)),
            ),
            if (item.description.isNotEmpty)
              Padding(
                padding: const EdgeInsets.fromLTRB(12, 3, 12, 0),
                child: Text(_tr(item.description),
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                    style: TextStyle(color: KolibriColors.textMuted, fontSize: 12)),
              ),
            Padding(
              padding: const EdgeInsets.fromLTRB(12, 4, 2, 4),
              child: Row(
                children: [
                  // Цена не переносится на две строки рядом с «− N +».
                  Expanded(
                    child: FittedBox(
                      fit: BoxFit.scaleDown,
                      alignment: Alignment.centerLeft,
                      child: HappyPriceText(item,
                          on: _atTable,
                          stacked: true,
                          accent: KolibriColors.primary,
                          style: TextStyle(color: _cheaper(item) ? KolibriColors.textMuted : KolibriColors.primary, fontSize: 15, fontWeight: FontWeight.w700)),
                    ),
                  ),
                  _qtyControls(item, inCart, compact: true),
                ],
              ),
            ),
          ],
        ),
      ),
    );
  }

  /// Раздел вне своих часов: вместо «+» — когда подают.
  Widget _notServed(MenuItem item) {
    final h = HappyPrices.serveOf(item.categoryId)!;
    return Padding(
      padding: const EdgeInsets.symmetric(horizontal: 6, vertical: 8),
      child: Text('Подаём ${h.window}', style: TextStyle(color: KolibriColors.textMuted, fontSize: 11.5)),
    );
  }

  Widget _qtyControls(MenuItem item, int inCart, {bool compact = false}) {
    if (inCart == 0 && !HappyPrices.served(item)) return _notServed(item);
    final density = compact ? VisualDensity.compact : VisualDensity.standard;
    // В карточке кнопки поуже — иначе на узком телефоне не хватает места цене.
    final small = compact ? const BoxConstraints(minWidth: 34, minHeight: 34) : null;
    final pad = compact ? EdgeInsets.zero : null;
    if (inCart == 0) {
      return IconButton(
        visualDensity: density,
        constraints: small,
        padding: pad,
        tooltip: tr(context, 'Добавить'),
        onPressed: () => _add(item),
        icon: Icon(Icons.add_circle, color: KolibriColors.primary, size: compact ? 28 : 30),
      );
    }
    return Row(
      mainAxisSize: MainAxisSize.min,
      children: [
        IconButton(
          visualDensity: density,
          constraints: small,
          padding: pad,
          onPressed: () => _remove(item),
          icon: Icon(Icons.remove_circle_outline, color: KolibriColors.textMuted),
        ),
        Text('$inCart', style: const TextStyle(fontWeight: FontWeight.w700)),
        IconButton(
          visualDensity: density,
          constraints: small,
          padding: pad,
          onPressed: () => _add(item),
          icon: Icon(Icons.add_circle, color: KolibriColors.primary),
        ),
      ],
    );
  }

  Widget _hitBadge({bool onPhoto = false}) => Container(
        padding: const EdgeInsets.symmetric(horizontal: 7, vertical: 3),
        decoration: BoxDecoration(
          color: onPhoto ? KolibriColors.gold : KolibriColors.gold.withValues(alpha: 0.18),
          borderRadius: BorderRadius.circular(8),
        ),
        child: Text('Хит',
            style: TextStyle(
                color: onPhoto ? Colors.black : KolibriColors.gold, fontSize: 11, fontWeight: FontWeight.w800)),
      );

  /// Фото позиции или категории с запасной плашкой, если фото нет.
  Widget _photo(String url, {required double width}) {
    Widget fallback() => Container(
          color: KolibriColors.surfaceElevated,
          alignment: Alignment.center,
          child: Icon(Icons.restaurant, color: KolibriColors.textMuted, size: 32),
        );
    if (url.isEmpty) return fallback();
    return CachedNetworkImage(
      imageUrl: url,
      fit: BoxFit.cover,
      // Декодируем под размер плитки, а не всё фото: иначе длинное меню
      // дёргается при прокрутке и съедает память на слабых телефонах.
      memCacheWidth: (width * MediaQuery.of(context).devicePixelRatio).round(),
      fadeInDuration: const Duration(milliseconds: 150),
      placeholder: (_, __) => Container(color: KolibriColors.surfaceElevated),
      errorWidget: (_, __, ___) => fallback(),
    );
  }

  /// Подробности позиции: крупное фото, полный состав, вес и кнопка.
  void _showItem(MenuItem item) {
    showModalBottomSheet<void>(
      context: context,
      useSafeArea: true, isScrollControlled: true,
      backgroundColor: KolibriColors.surface,
      shape: const RoundedRectangleBorder(borderRadius: BorderRadius.vertical(top: Radius.circular(24))),
      builder: (ctx) => StatefulBuilder(
        builder: (ctx, setSheet) {
          final inCart = _qtyOf(item.id);
          void change(void Function() f) {
            f();
            setSheet(() {});
          }

          return SafeArea(
            child: Column(
              mainAxisSize: MainAxisSize.min,
              crossAxisAlignment: CrossAxisAlignment.stretch,
              children: [
                if (item.imageUrl.isNotEmpty)
                  ClipRRect(
                    borderRadius: const BorderRadius.vertical(top: Radius.circular(24)),
                    child: AspectRatio(aspectRatio: 16 / 10, child: _photo(item.imageUrl, width: 480)),
                  ),
                Padding(
                  padding: const EdgeInsets.fromLTRB(20, 16, 20, 4),
                  child: Row(
                    children: [
                      Expanded(
                        child: Text(_tr(item.name), style: const TextStyle(fontSize: 20, fontWeight: FontWeight.w700)),
                      ),
                      if (item.isHit) _hitBadge(),
                    ],
                  ),
                ),
                if (item.description.isNotEmpty)
                  Padding(
                    padding: const EdgeInsets.fromLTRB(20, 4, 20, 0),
                    child: Text(_tr(item.description),
                        style: TextStyle(color: KolibriColors.textMuted, fontSize: 14, height: 1.4)),
                  ),
                Padding(
                  padding: const EdgeInsets.fromLTRB(20, 12, 12, 12),
                  child: Row(
                    children: [
                      Expanded(
                        child: HappyPriceText(
                          item,
                          on: _atTable,
                          accent: KolibriColors.primary,
                          suffix: item.weight > 0 ? ' · ${item.weightUnit.formatWithLabel(item.weight)}' : '',
                          style: TextStyle(color: _cheaper(item) ? KolibriColors.textMuted : KolibriColors.primary, fontSize: 18, fontWeight: FontWeight.w700),
                        ),
                      ),
                      if (inCart == 0 && !HappyPrices.served(item))
                        _notServed(item)
                      else if (inCart == 0)
                        FilledButton.icon(
                          onPressed: () => change(() => _add(item)),
                          icon: const Icon(Icons.add),
                          label: const Text('Добавить'),
                        )
                      else
                        Row(
                          mainAxisSize: MainAxisSize.min,
                          children: [
                            IconButton(
                              onPressed: () => change(() => _remove(item)),
                              icon: Icon(Icons.remove_circle_outline, color: KolibriColors.textMuted),
                            ),
                            Text('$inCart', style: const TextStyle(fontSize: 18, fontWeight: FontWeight.w700)),
                            IconButton(
                              onPressed: () => change(() => _add(item)),
                              icon: Icon(Icons.add_circle, color: KolibriColors.primary, size: 30),
                            ),
                          ],
                        ),
                    ],
                  ),
                ),
              ],
            ),
          );
        },
      ),
    );
  }

  /// Поиск — плоским списком по всему меню, как в кассе.
  Widget _searchResults(List<MenuItem> found, List<MenuItem> tobaccoFound) {
    if (found.isEmpty && tobaccoFound.isEmpty) {
      return Center(child: Text('Ничего не найдено', style: TextStyle(color: KolibriColors.textMuted)));
    }
    return ListView(
      padding: const EdgeInsets.fromLTRB(16, 4, 16, 140),
      children: [
        for (final item in found)
          Padding(padding: const EdgeInsets.only(bottom: 10), child: _itemTile(item)),
        if (tobaccoFound.isNotEmpty) _tobaccoList(tobaccoFound, first: found.isEmpty),
      ],
    );
  }

  Widget _searchBar() => Padding(
        padding: const EdgeInsets.fromLTRB(16, 12, 16, 8),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            TextField(
              onChanged: (v) => setState(() => _search = v),
              decoration: InputDecoration(
                hintText: tr(context, 'Поиск по меню'),
                prefixIcon: Icon(Icons.search, color: KolibriColors.textMuted),
              ),
            ),
          ],
        ),
      );

  /// Алфавитный порядок для перечня табака: без учёта регистра, «ё» как «е».
  static String _alphaKey(String s) => s.toLowerCase().replaceAll('ё', 'е');

  /// Текст перечня табака: один размер, чёрный, цифры одной ширины.
  static const _tobaccoText = TextStyle(
    color: Colors.black,
    fontSize: 15,
    fontWeight: FontWeight.w400,
    height: 1.4,
    fontFeatures: [FontFeature.tabularFigures()],
  );

  /// Перечень табака, кальянов и принадлежностей по ст. 19 закона № 15-ФЗ:
  /// буквы одного размера, чёрные на белом, по алфавиту, с ценой и без
  /// изображений — даже кнопки заказа здесь текстом, без иконок. Красота —
  /// только вёрсткой, как у бумажного меню: название, отточие, цена.
  Widget _tobaccoList(List<MenuItem> items, {required bool first}) {
    return Container(
      margin: EdgeInsets.only(top: first ? 4 : 22),
      padding: const EdgeInsets.fromLTRB(18, 16, 14, 6),
      decoration: BoxDecoration(
        color: Colors.white,
        borderRadius: BorderRadius.circular(18),
      ),
      child: DefaultTextStyle.merge(
        style: _tobaccoText,
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            const Padding(
              padding: EdgeInsets.only(right: 4, bottom: 12),
              child: Text('Табачная и никотинсодержащая продукция, кальяны. '
                  'Продажа лицам младше 18 лет запрещена.'),
            ),
            for (final item in items) ...[
              const Divider(height: 1, thickness: 1, color: Color(0x1A000000)),
              _tobaccoRow(item),
            ],
          ],
        ),
      ),
    );
  }

  Widget _tobaccoRow(MenuItem item) {
    final inCart = _qtyOf(item.id);
    return Padding(
      padding: const EdgeInsets.symmetric(vertical: 10),
      child: Row(
        crossAxisAlignment: CrossAxisAlignment.center,
        children: [
          Expanded(
            child: _MenuLeaderLine(
              name: item.name,
              // Неразрывные пробелы — цена не рвётся на «1 200» и «₽».
              price: rub(item.price).replaceAll(' ', '\u00A0'),
              style: _tobaccoText,
            ),
          ),
          const SizedBox(width: 12),
          if (inCart > 0) _tobaccoStepper(item, inCart) else _tobaccoAdd(item),
        ],
      ),
    );
  }

  /// «+» — знаком того же шрифта в тонкой круглой рамке: без иконок и
  /// цвета заведения, и название с ценой помещаются в одну строку.
  Widget _tobaccoAdd(MenuItem item) => Semantics(
        button: true,
        label: 'Добавить: ${item.name}',
        excludeSemantics: true,
        child: Material(
          color: Colors.white,
          shape: const CircleBorder(side: BorderSide(color: Colors.black)),
          clipBehavior: Clip.antiAlias,
          child: InkWell(
            onTap: () => _add(item),
            child: const SizedBox(
              width: 40,
              height: 40,
              child: Center(child: Text('+', style: _tobaccoText)),
            ),
          ),
        ),
      );

  /// Сколько в заказе: «− 2 +» в той же рамке, знаки — текстом.
  Widget _tobaccoStepper(MenuItem item, int qty) {
    Widget step(String sign, String label, VoidCallback onTap) => Semantics(
          button: true,
          label: label,
          excludeSemantics: true,
          child: InkWell(
            onTap: onTap,
            customBorder: const CircleBorder(),
            child: SizedBox(
              width: 40,
              height: 40,
              child: Center(child: Text(sign, style: _tobaccoText)),
            ),
          ),
        );
    return Material(
      color: Colors.white,
      shape: const StadiumBorder(side: BorderSide(color: Colors.black)),
      clipBehavior: Clip.antiAlias,
      child: Row(
        mainAxisSize: MainAxisSize.min,
        children: [
          step('−', 'Убрать одну', () => _remove(item)),
          ConstrainedBox(
            constraints: const BoxConstraints(minWidth: 18),
            child: Text('$qty', textAlign: TextAlign.center, style: _tobaccoText),
          ),
          step('+', 'Добавить ещё', () => _add(item)),
        ],
      ),
    );
  }

  Widget _itemTile(MenuItem item) {
    final inCart = _qtyOf(item.id);

    return Container(
      padding: const EdgeInsets.all(12),
      decoration: BoxDecoration(
        color: KolibriColors.surface,
        borderRadius: BorderRadius.circular(18),
        border: Border.all(
          color: inCart > 0 ? KolibriColors.primary : KolibriColors.border,
        ),
      ),
      child: Row(
        children: [
          ClipRRect(
            borderRadius: BorderRadius.circular(14),
            child: SizedBox(
              width: 72,
              height: 72,
              child: item.imageUrl.isEmpty
                  ? Container(
                      color: KolibriColors.surfaceElevated,
                      child: Icon(
                          VenueService.instance.terms.isHookah
                              ? Icons.local_fire_department
                              : Icons.restaurant,
                          color: KolibriColors.textMuted),
                    )
                  : CachedNetworkImage(
                      imageUrl: item.imageUrl,
                      fit: BoxFit.cover,
                      // Декодируем под размер миниатюры, а не всё фото
                      // (до 1600px): иначе длинное меню дёргается при
                      // прокрутке и съедает память на слабых телефонах.
                      memCacheWidth: (72 * MediaQuery.of(context).devicePixelRatio).round(),
                      placeholder: (_, __) =>
                          Container(color: KolibriColors.surfaceElevated),
                      errorWidget: (_, __, ___) => Container(
                        color: KolibriColors.surfaceElevated,
                        child: Icon(Icons.image_not_supported,
                            color: KolibriColors.textMuted),
                      ),
                    ),
            ),
          ),
          const SizedBox(width: 14),
          Expanded(
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Row(children: [
                  Flexible(
                    child: Text(_tr(item.name),
                        style: const TextStyle(fontSize: 15, fontWeight: FontWeight.w600)),
                  ),
                  // «Хит» — топ продаж за 30 дней (сервер не ставит его табаку).
                  if (item.isHit) ...[
                    const SizedBox(width: 6),
                    Container(
                      padding: const EdgeInsets.symmetric(horizontal: 6, vertical: 2),
                      decoration: BoxDecoration(
                        color: KolibriColors.gold.withValues(alpha: 0.18),
                        borderRadius: BorderRadius.circular(6),
                      ),
                      child: Text('Хит',
                          style: TextStyle(color: KolibriColors.gold, fontSize: 11, fontWeight: FontWeight.w700)),
                    ),
                  ],
                ]),
                if (item.description.isNotEmpty) ...[
                  const SizedBox(height: 3),
                  Text(_tr(item.description),
                      maxLines: 2,
                      overflow: TextOverflow.ellipsis,
                      style: TextStyle(color: KolibriColors.textMuted, fontSize: 12.5, height: 1.3)),
                ],
                const SizedBox(height: 4),
                HappyPriceText(
                  item,
                  on: _atTable,
                  accent: KolibriColors.primary,
                  suffix: item.weight > 0 ? ' · ${item.weightUnit.formatWithLabel(item.weight)}' : '',
                  style: TextStyle(color: KolibriColors.textMuted, fontSize: 13),
                ),
              ],
            ),
          ),
          if (inCart == 0 && !HappyPrices.served(item))
            _notServed(item)
          else if (inCart == 0)
            IconButton(
              onPressed: () => _add(item),
              icon: Icon(Icons.add_circle, color: KolibriColors.primary, size: 30),
            )
          else
            Row(
              children: [
                IconButton(
                  onPressed: () => _remove(item),
                  icon: Icon(Icons.remove_circle_outline,
                      color: KolibriColors.textMuted),
                ),
                Text('$inCart', style: const TextStyle(fontWeight: FontWeight.w600)),
                IconButton(
                  onPressed: () => _add(item),
                  icon: Icon(Icons.add_circle, color: KolibriColors.primary),
                ),
              ],
            ),
        ],
      ),
    );
  }

  /// Сколько штук позиции в корзине — по всем вариантам модификаторов.
  int _qtyOf(String menuItemId) =>
      _cart.values.where((i) => i.menuItemId == menuItemId).fold(0, (n, i) => n + i.qty);

  /// Ключи корзины в порядке добавления: «−» убирает последний вариант.
  final List<String> _cartOrder = [];

  Future<void> _add(MenuItem item) async {
    if (!HappyPrices.served(item)) {
      setState(() {}); // часы раздела кончились, пока меню было открыто
      return;
    }
    var mods = const <String>[];
    if (item.hasModifiers) {
      final picked = await showModifierPicker(context, item);
      if (picked == null || !mounted) return;
      mods = picked;
    }
    setState(() {
      final key = OrderItem.lineIdOf(item.id, mods);
      final existing = _cart[key];
      _cart[key] = OrderItem(
        menuItemId: item.id,
        name: item.name,
        price: _atTable ? HappyPrices.priceWith(item, mods) : item.priceWith(mods),
        qty: (existing?.qty ?? 0) + 1,
        mods: mods,
        // Кальян/табак: по этому признаку заказ уйдёт кальянщику.
        noPromo: PromoPolicy.menuTobacco(item, _catNames[item.categoryId] ?? ''),
      );
      _cartOrder
        ..remove(key)
        ..add(key);
    });
  }

  void _remove(MenuItem item) {
    setState(() {
      final keys = _cartOrder.where((k) => _cart[k]?.menuItemId == item.id).toList();
      final key = keys.isNotEmpty ? keys.last : (_cart.containsKey(item.id) ? item.id : null);
      final existing = key == null ? null : _cart[key];
      if (key == null || existing == null) return;
      if (existing.qty <= 1) {
        _cart.remove(key);
        _cartOrder.remove(key);
      } else {
        _cart[key] = existing.copyWith(qty: existing.qty - 1);
      }
    });
  }

  /// Панель корзины закреплена внизу — единственное место в клиентском
  /// приложении, где плавающая кнопка ИИ-консьержа может что-то перекрыть.
  /// Справа оставляем под неё место, чтобы кнопка «Заказать» не пряталась
  /// под кружком консьержа.
  Widget _cartBar() => Container(
        padding: EdgeInsets.fromLTRB(16, 12, widget.tableOrderMode ? 16 : 72, 24),
        decoration: BoxDecoration(
          color: KolibriColors.surfaceElevated,
          border: Border(top: BorderSide(color: KolibriColors.border)),
        ),
        child: Row(
          children: [
            Expanded(
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Text('${_cart.length} ${pluralRu(_cart.length, 'позиция', 'позиции', 'позиций')}',
                      style: TextStyle(color: KolibriColors.textMuted, fontSize: 12)),
                  Text(rub(_cartTotal),
                      style: const TextStyle(fontSize: 20, fontWeight: FontWeight.w700)),
                ],
              ),
            ),
            if (widget.preOrderMode)
              FilledButton(
                onPressed: () => Navigator.pop(context, _cart.values.toList()),
                child: const Text('В предзаказ'),
              )
            else
              ValueListenableBuilder<VenueProfile>(
                valueListenable: VenueService.instance.notifier,
                builder: (context, venue, _) => !_atTable && venue.deliveryEnabled && venue.sellerReady && !widget.tableOrderMode
                    ? FilledButton.icon(
                        onPressed: _checkout,
                        icon: const Icon(Icons.delivery_dining_rounded),
                        label: const Text('Доставка или с собой'),
                      )
                    : FilledButton(
                        onPressed: _sending ? null : _sendOrder,
                        child: _sending
                            ? const SizedBox(
                                height: 18, width: 18, child: CircularProgressIndicator(strokeWidth: 2))
                            : const Text('Заказать за стол'),
                      ),
              ),
          ],
        ),
      );

  /// Оформление доставки или «заберу сам»: табак, кальяны и алкоголь в
  /// корзине помечаются — навынос их не продают.
  Future<void> _checkout() async {
    final banned = <String>{
      for (final i in _cart.values)
        if (_menuById[i.menuItemId] case final m?)
          if (RemoteSale.banned(m, categoryName: _catNames[m.categoryId] ?? '', categoryKind: _catKinds[m.categoryId] ?? '')) i.menuItemId,
    };
    final profile = await _link.profileStream(_auth.uid).first;
    if (!mounted) return;
    final done = await Navigator.of(context).push<bool>(MaterialPageRoute(
      builder: (_) => KolibriCheckoutScreen(
        items: _cart.values.toList(),
        banned: banned,
        defaultName: profile?.name ?? '',
        defaultPhone: profile?.phone ?? '',
      ),
    ));
    if (done == true && mounted) {
      setState(() {
        _cart.clear();
        _cartOrder.clear();
      });
    }
  }

  /// Отправка заказа на POS. Заказ не попадает в чек автоматически: блюда
  /// и напитки подтверждает официант, кальян — кальянщик, каждый у себя.
  Future<void> _sendOrder() async {
    // Платформа: второе нажатие, пока первое отправляется, — не второй заказ.
    if (kSaasMode && _sending) return;
    if (kSaasMode) setState(() => _sending = true);
    ClientProfile? profile;
    if (kSaasMode) {
      // Нет связи — профиль не придёт: не держим кнопку «Отправить» вечно.
      try {
        profile = await _link.profileStream(_auth.uid).first.timeout(const Duration(seconds: 12));
      } catch (_) {
        if (mounted) {
          setState(() => _sending = false);
          ScaffoldMessenger.of(context).showSnackBar(
            const SnackBar(content: Text('Нет связи с заведением — проверьте интернет и отправьте ещё раз')),
          );
        }
        return;
      }
    } else {
      profile = await _link.profileStream(_auth.uid).first;
    }
    if (profile == null || profile.activeSessionId.isEmpty) {
      if (kSaasMode && mounted) setState(() => _sending = false);
      if (!mounted) return;
      ScaffoldMessenger.of(context).showSnackBar(
        const SnackBar(content: Text('Сначала откройте свой стол на вкладке «Мой стол»')),
      );
      return;
    }

    setState(() => _sending = true);
    try {
      final targets = await _link.placeRoutedGuestOrder(
        sessionId: profile.activeSessionId,
        tableId: profile.activeTableId,
        items: _cart.values.toList(),
        clientUid: profile.uid,
        guestName: profile.name,
      );
      if (!mounted) return;
      setState(_cart.clear);
      ScaffoldMessenger.of(context).showSnackBar(
        SnackBar(content: Text(orderSentMessage(targets))),
      );
      if (widget.tableOrderMode) {
        Navigator.of(context).pop(true);
        return;
      }
    } catch (e) {
      if (mounted) {
        ScaffoldMessenger.of(context).showSnackBar(SnackBar(content: Text(humanError(e))));
      }
    }
    if (mounted) setState(() => _sending = false);
  }
}

/// «Сделать заказ» с экрана «Мой стол»: меню с корзиной поверх стола.
/// true — заказ отправлен.
Future<bool> openTableOrder(BuildContext context, {String tableName = ''}) async {
  final sent = await Navigator.push<bool>(
    context,
    MaterialPageRoute(
      builder: (_) => Scaffold(
        appBar: AppBar(title: Text(tableName.isEmpty ? 'Заказ за стол' : 'Заказ · ${tableLabel(tableName)}')),
        body: const KolibriMenuScreen(tableOrderMode: true),
      ),
    ),
  );
  return sent == true;
}

/// Открыть меню как выбор предзаказа к брони.
Future<List<OrderItem>?> pickPreOrder(BuildContext context) {
  return Navigator.push<List<OrderItem>>(
    context,
    MaterialPageRoute(
      builder: (_) => Scaffold(
        appBar: AppBar(title: const Text('Предзаказ')),
        body: const KolibriMenuScreen(preOrderMode: true),
      ),
    ),
  );
}

/// Категория меню для плитки: id, название, фото и её позиции.
class _MenuSection {
  final String id;
  final String name;
  final String imageUrl;
  final List<MenuItem> items;

  /// Подкатегории с позициями: (id, название).
  final List<(String, String)> subs;
  const _MenuSection(this.id, this.name, this.imageUrl, this.items, {this.subs = const []});
}

/// Строка меню «название …… цена»: отточие тянется от конца названия до
/// цены, длинное название переносится, а отточие с ценой встают на его
/// последнюю строку. Точки — обычные символы того же шрифта и цвета.
class _MenuLeaderLine extends StatelessWidget {
  final String name;
  final String price;
  final TextStyle style;

  const _MenuLeaderLine({required this.name, required this.price, required this.style});

  static const _gap = 6.0;
  static const _minLeader = 18.0;

  @override
  Widget build(BuildContext context) {
    final effective = DefaultTextStyle.of(context).style.merge(style);
    final scaler = MediaQuery.textScalerOf(context);
    final dir = Directionality.of(context);
    TextPainter measure(String text, double maxWidth) =>
        TextPainter(text: TextSpan(text: text, style: effective), textDirection: dir, textScaler: scaler)
          ..layout(maxWidth: maxWidth);

    return LayoutBuilder(builder: (context, c) {
      final width = c.maxWidth;
      final priceW = measure(price, double.infinity).width;
      final nameMax = (width - priceW - _gap * 2 - _minLeader).clamp(40.0, width);
      final nameTp = measure(name, nameMax);
      final lines = nameTp.computeLineMetrics();
      final lastW = lines.isEmpty ? 0.0 : lines.last.width;
      final dotW = measure('.', double.infinity).width;
      final leaderLeft = lastW + _gap;
      final leaderW = width - priceW - _gap - leaderLeft;
      final dots = dotW > 0 && leaderW > 0 ? (leaderW / dotW).floor() : 0;

      return SizedBox(
        width: width,
        height: nameTp.height,
        child: Stack(
          children: [
            Positioned(
              left: 0,
              top: 0,
              width: nameMax,
              child: Text(name, style: effective),
            ),
            if (dots > 0)
              Positioned(
                left: leaderLeft,
                width: leaderW,
                bottom: 0,
                child: ExcludeSemantics(
                  child: Text('.' * dots,
                      maxLines: 1,
                      softWrap: false,
                      overflow: TextOverflow.clip,
                      textAlign: TextAlign.right,
                      style: effective),
                ),
              ),
            Positioned(
              right: 0,
              bottom: 0,
              child: Text(price, maxLines: 1, softWrap: false, style: effective),
            ),
          ],
        ),
      );
    });
  }
}

/// Подпись после отправки заказа: кому что ушло.
String orderSentMessage(List<String> targets) {
  const hookah = AppConstants.positionHookahMaster;
  if (targets.length > 1 && targets.contains(hookah)) {
    final other = targets.firstWhere((t) => t != hookah);
    return 'Заказ передан: блюда и напитки — ${AppConstants.orderTargetDat(other)}, '
        'кальян — ${AppConstants.orderTargetDat(hookah)}';
  }
  final who = targets.isEmpty ? AppConstants.positionWaiter : targets.first;
  return 'Заказ передан ${AppConstants.orderTargetDat(who)} — он подтвердит его';
}
