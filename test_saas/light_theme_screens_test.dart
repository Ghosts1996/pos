// Светлая тема кассы: главные экраны на телефоне, планшете и моноблоке — без
// ошибок и «переполнений», подписи читаются (контраст WCAG AA). Зал — со
// столами во всех состояниях: свободен, занят, скоро конец, время вышло,
// бронь, гость зовёт. На настоящем сервере данных, с настоящим шрифтом Onest.
//   node saas-gateway/test-data-harness.js 8787 &
//   LOCAL_DB_URL=http://127.0.0.1:8787 flutter test --dart-define=SAAS_MODE=true test_saas/light_theme_screens_test.dart
// THEME_SHOTS=<папка> — снимки экранов, THEME=dark — то же в тёмной теме.
// ignore_for_file: invalid_use_of_visible_for_testing_member
@Timeout(Duration(minutes: 10))
library;

import 'dart:convert';
import 'dart:io';
import 'dart:math' as math;
import 'dart:ui' as ui;

import 'package:cloud_firestore/cloud_firestore.dart' show SetOptions, Timestamp;
import 'package:flutter/material.dart';
import 'package:flutter/rendering.dart';
import 'package:flutter/services.dart';
import 'package:flutter_local_notifications/flutter_local_notifications.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:hookah_pos/data/app_db.dart';
import 'package:hookah_pos/data/local_engine.dart';
import 'package:hookah_pos/data/local_firestore.dart';
import 'package:hookah_pos/models/employee.dart';
import 'package:hookah_pos/models/menu_models.dart';
import 'package:hookah_pos/models/session_model.dart';
import 'package:hookah_pos/models/table_model.dart';
import 'package:hookah_pos/screens/admin/activity_log_screen.dart';
import 'package:hookah_pos/screens/admin/admin_home_screen.dart';
import 'package:hookah_pos/screens/admin/ai_insights_screen.dart';
import 'package:hookah_pos/screens/admin/ai_settings_screen.dart';
import 'package:hookah_pos/screens/admin/cameras_screen.dart';
import 'package:hookah_pos/screens/admin/cash_drawer_settings_screen.dart';
import 'package:hookah_pos/screens/admin/employee_edit_screen.dart';
import 'package:hookah_pos/screens/admin/employees_screen.dart';
import 'package:hookah_pos/screens/admin/floor_plan_editor_screen.dart';
import 'package:hookah_pos/screens/admin/guests_screen.dart';
import 'package:hookah_pos/screens/admin/integrations_settings_screen.dart';
import 'package:hookah_pos/screens/admin/inventory_item_detail_screen.dart';
import 'package:hookah_pos/screens/admin/inventory_screen.dart';
import 'package:hookah_pos/screens/admin/loyalty_settings_screen.dart';
import 'package:hookah_pos/screens/admin/menu_editor_screen.dart';
import 'package:hookah_pos/screens/admin/menu_item_editor.dart';
import 'package:hookah_pos/screens/admin/payroll_screen.dart';
import 'package:hookah_pos/screens/admin/reports_screen.dart';
import 'package:hookah_pos/screens/admin/reviews_screen.dart';
import 'package:hookah_pos/screens/admin/scale_settings_screen.dart';
import 'package:hookah_pos/screens/admin/service_charge_settings_screen.dart';
import 'package:hookah_pos/screens/admin/session_settings_screen.dart';
import 'package:hookah_pos/screens/admin/signals_settings_screen.dart';
import 'package:hookah_pos/screens/admin/staff_shifts_screen.dart';
import 'package:hookah_pos/screens/admin/stories_editor_screen.dart';
import 'package:hookah_pos/screens/admin/venue_profile_screen.dart';
import 'package:hookah_pos/screens/admin/wallet_screen.dart';
import 'package:hookah_pos/screens/admin/z_report_screen.dart';
import 'package:hookah_pos/screens/employee/bar_shelf_screen.dart';
import 'package:hookah_pos/screens/employee/cash_screen.dart';
import 'package:hookah_pos/screens/employee/floor_plan_screen.dart';
import 'package:hookah_pos/screens/employee/kds_screen.dart';
import 'package:hookah_pos/screens/employee/kegs_screen.dart';
import 'package:hookah_pos/screens/employee/kitchen_screen.dart';
import 'package:hookah_pos/screens/employee/menu_selection_screen.dart';
import 'package:hookah_pos/screens/employee/payment_screen.dart';
import 'package:hookah_pos/screens/employee/receipts_history_screen.dart';
import 'package:hookah_pos/screens/employee/reservations_screen.dart';
import 'package:hookah_pos/screens/employee/split_bill_screen.dart';
import 'package:hookah_pos/screens/employee/stock_view_screen.dart';
import 'package:hookah_pos/screens/employee/table_detail_screen.dart';
import 'package:hookah_pos/screens/employee/tobacco_shelf_screen.dart';
import 'package:hookah_pos/screens/employee/waitlist_screen.dart';
import 'package:hookah_pos/screens/employee/x_report_screen.dart';
import 'package:hookah_pos/screens/login_screen.dart';
import 'package:hookah_pos/screens/pin_lock_screen.dart';
import 'package:hookah_pos/services/ai/ai_agents.dart';
import 'package:hookah_pos/services/app_scope.dart';
import 'package:hookah_pos/services/firestore_service.dart';
import 'package:hookah_pos/theme/app_colors.dart';
import 'package:hookah_pos/theme/app_theme.dart';
import 'package:hookah_pos/utils/constants.dart';
import 'package:hookah_pos/utils/hall_layout.dart';
import 'package:hookah_pos/widgets/ai_assistant_sheet.dart';
import 'package:hookah_pos/widgets/theme_picker.dart';
import 'package:http/http.dart' as http;
import 'package:shared_preferences/shared_preferences.dart';

import 'support/harness_lock.dart';

class _TestAuth implements EngineAuth {
  _TestAuth(this.uid);
  @override
  final String uid;
  @override
  Future<String?> token({bool force = false}) async => 'test:$uid';
  @override
  Stream<String> get uidChanges => const Stream.empty();
}

final _url = Platform.environment['LOCAL_DB_URL'] ?? '';
final _shots = Platform.environment['THEME_SHOTS'];
final _dark = Platform.environment['THEME'] == 'dark';

const _sizes = <(String, Size, double)>[
  ('телефон', Size(393, 851), 2.75),
  ('планшет', Size(1180, 820), 2),
  ('моноблок', Size(1366, 768), 1),
];

/// Стол с левым верхним углом в точке [left], [top] холста схемы.
TableModel _t(String id, String name, double left, double top,
    {String shape = 'rect', int rotation = 0, int seats = 4, String zone = 'Основной зал'}) {
  final t = TableModel(id: 'lt-$id', name: name, x: 0, y: 0, shape: shape, rotation: rotation, seats: seats, zone: zone);
  final f = hallFractionForTopLeft(left, top, hallTileSize(t));
  return t.copyWith(x: f.x, y: f.y);
}

double _contrast(Color a, Color b) {
  final x = a.computeLuminance(), y = b.computeLuminance();
  return (math.max(x, y) + 0.05) / (math.min(x, y) + 0.05);
}

/// Подписи экрана, которые бледнее нормы: цвет текста берём у самой надписи,
/// фон — с готовой картинки (самый частый цвет в её прямоугольнике).
Future<List<String>> _faintTexts(WidgetTester t) async {
  final view = t.view.physicalSize / t.view.devicePixelRatio;
  final root = t.binding.renderViews.first;
  late ByteData px;
  late int w, h;
  await t.runAsync(() async {
    final img = await (root.debugLayer! as OffsetLayer).toImage(root.paintBounds, pixelRatio: 1 / t.view.devicePixelRatio);
    px = (await img.toByteData())!;
    w = img.width;
    h = img.height;
  });
  final out = <String>{};
  void visit(RenderObject o) {
    if (o is RenderParagraph && o.attached && o.hasSize && !o.size.isEmpty) {
      final r = MatrixUtils.transformRect(o.getTransformTo(null), Offset.zero & o.size).intersect(Offset.zero & view);
      // Закрытое окном, затемнением или нижней панелью — не видно и пальцу.
      final hit = r.width > 4 && r.height > 4 && t.hitTestOnBinding(r.center).path.any((e) => e.target == o);
      if (hit) {
        final seen = <int, int>{};
        for (var y = r.top.floor(); y < r.bottom.floor() && y < h; y++) {
          for (var x = r.left.floor(); x < r.right.floor() && x < w; x++) {
            final c = px.getUint32((y * w + x) * 4);
            seen[c] = (seen[c] ?? 0) + 1;
          }
        }
        if (seen.isNotEmpty) {
          Color rgb(int c) => Color.fromARGB(255, (c >> 24) & 255, (c >> 16) & 255, (c >> 8) & 255);
          final byCount = seen.entries.toList()..sort((a, b) => b.value.compareTo(a.value));
          o.text.visitChildren((span) {
            if (span is TextSpan && (span.text ?? '').trim().isNotEmpty) {
              final style = o.text.style?.merge(span.style) ?? span.style;
              final c = style?.color;
              // Полупрозрачное — неактивная кнопка, норма на неё не действует.
              if (c != null && c.a > 0.5) {
                // Плотный значок закрашивает больше фона — сам себе не фон.
                final bg = byCount.map((e) => rgb(e.key)).firstWhere((x) => x.toARGB32() != c.toARGB32(), orElse: () => c);
                final fg = Color.alphaBlend(c, bg);
                final size = style?.fontSize ?? 14;
                final big = size >= 18 || (size >= 14 && (style?.fontWeight?.value ?? 400) >= 700);
                final ratio = _contrast(fg, bg);
                if (ratio < (big ? 3.0 : 4.5)) {
                  final text = span.text!.length > 40 ? '${span.text!.substring(0, 40)}…' : span.text!;
                  out.add('«$text» ${ratio.toStringAsFixed(2)}:1 (${_hex(fg)} на ${_hex(bg)})');
                }
              }
            }
            return true;
          });
        }
      }
    }
    o.visitChildren(visit);
  }

  visit(root);
  return out.toList();
}

String _hex(Color c) => '#${(c.toARGB32() & 0xFFFFFF).toRadixString(16).padLeft(6, '0').toUpperCase()}';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  HttpOverrides.global = null;
  requireSaasHarness(url: _url);
  useHarnessExclusively(_url);
  late LocalEngine engine;
  late SessionModel session;
  final emp = Employee(id: 'lt-adm', name: 'Мария Иванова', pinCode: '', role: AppConstants.roleAdmin);
  final t1 = _t('1', 'Стол 1', 78, 78);
  final t2 = _t('2', 'Стол 2', 234, 78);
  final t3 = _t('3', 'Стол 3', 390, 78, shape: 'circle', seats: 2);
  final t4 = _t('4', 'Стол 4', 572, 78, shape: 'long', seats: 8);
  final t5 = _t('5', 'Стол 5', 78, 234);
  final t6 = _t('6', 'Стол 6', 234, 234);
  final t7 = _t('7', 'Стол 7', 390, 234, shape: 'oval', seats: 6);
  final t8 = _t('8', 'Стол 8', 676, 234, shape: 'circle', seats: 2);
  final vip = _t('9', 'VIP-комната', 78, 390, shape: 'corner', seats: 10);
  final bar = _t('10', 'Барная стойка', 416, 442, shape: 'bar', seats: 6);
  final terrace = _t('11', 'Терраса 1', 78, 78, zone: 'Терраса');

  setUpAll(() async {
    SharedPreferences.setMockInitialValues({});
    for (final f in jsonDecode(await rootBundle.loadString('FontManifest.json')) as List) {
      final l = FontLoader(f['family'] as String);
      for (final x in f['fonts'] as List) {
        l.addFont(rootBundle.load(x['asset'] as String));
      }
      await l.load();
    }
    // Уведомления: экран броней спрашивает разрешение — отвечаем «выдано».
    AndroidFlutterLocalNotificationsPlugin.registerWith();
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger.setMockMethodCallHandler(
        const MethodChannel('dexterous.com/flutter/local_notifications'), (_) async => true);
    FieldValueRecorder.install();
    engine = LocalEngine(baseUrl: _url, storageDir: Directory.systemTemp.createTempSync('light'), auth: _TestAuth('ownerA'));
    engine.start();
    AppDb.debugUse(LocalFirestore(engine), engine: engine);
    AppScope.enterTenant('tenantA');
    final fs = FirestoreService();
    await AppScope.col('settings').doc('integrations').set({'printerType': 'network', 'printerIp': '192.168.0.50'});
    await AppScope.col('meta').doc('venueProfile').set({'name': 'Веранда', 'deliveryEnabled': true}, SetOptions(merge: true));
    await AppScope.col('menuCategories').doc('lt-hot').set({'name': 'Горячие блюда', 'kind': 'kitchen', 'order': 1});
    await AppScope.col('menuCategories').doc('lt-cold').set({'name': 'Салаты и закуски', 'kind': 'kitchen', 'order': 2});
    await AppScope.col('menuCategories').doc('lt-bar').set({'name': 'Кофе и напитки', 'kind': 'bar', 'order': 3});
    final items = [
      MenuItem(id: 'lt-1', categoryId: 'lt-hot', name: 'Стейк рибай с овощами', price: 1890),
      MenuItem(id: 'lt-2', categoryId: 'lt-hot', name: 'Борщ с пампушками', price: 390),
      MenuItem(id: 'lt-3', categoryId: 'lt-cold', name: 'Цезарь с курицей', price: 520),
      MenuItem(id: 'lt-4', categoryId: 'lt-bar', name: 'Капучино 300 мл', price: 240),
      MenuItem(id: 'lt-5', categoryId: 'lt-bar', name: 'Лимонад облепиха-маракуйя', price: 390),
      MenuItem(id: 'lt-6', categoryId: 'lt-hot', name: 'Паста карбонара', price: 590, available: false),
    ];
    for (final m in items) {
      await AppScope.col('menuItems').doc(m.id).set(m.toMap());
    }
    await AppScope.col('hallWalls').doc('lt-w').set({
      'zone': 'Основной зал', 'closed': true,
      'points': [39, 39, 806, 39, 806, 637, 39, 637],
    });
    await AppScope.col('hallLabels').doc('lt-l1').set({'zone': 'Основной зал', 'text': 'Вход', 'x': 700, 'y': 610});
    await AppScope.col('hallLabels').doc('lt-l2').set({'zone': 'Основной зал', 'text': 'Кухня', 'x': 760, 'y': 60});
    for (final t in [t1, t2, t3, t4, t5, t6, t7, t8, vip, bar, terrace]) {
      await fs.addTable(t);
    }
    Future<String> open(TableModel t, int minutes, List<(MenuItem, int)> order, {String tag = '', int guests = 2, int started = 40}) async {
      final id = await fs.openSession(
          table: t, employeeName: emp.name, employeeId: emp.id, durationMinutes: AppConstants.defaultSessionMinutes, guests: guests, guestTag: tag);
      for (final (m, q) in order) {
        await fs.addOrderItem(id, m, qty: q);
      }
      final now = DateTime.now();
      final end = now.add(Duration(minutes: minutes));
      await AppScope.col('sessions').doc(id).update({
        'startTime': Timestamp.fromDate(now.subtract(Duration(minutes: started))),
        'plannedEnd': Timestamp.fromDate(end),
      });
      await AppScope.col('tables').doc(t.id).update({'busyUntil': Timestamp.fromDate(end)});
      return id;
    }

    final main = await open(t2, 52, [(items[0], 1), (items[1], 2), (items[3], 2), (items[4], 1)], tag: 'Алина', guests: 3);
    await open(t4, 9, [(items[2], 2), (items[4], 4)], tag: 'Компания у окна', guests: 7, started: 81);
    await open(t5, -14, [(items[1], 2)], started: 104);
    final calling = await open(t8, 33, [(items[3], 2)]);
    await open(vip, 527040 * 2, [(items[0], 4), (items[2], 3)], tag: 'День рождения', guests: 9);
    // Вызов пишет гость, а не касса, — кладём готовым.
    await http.post(Uri.parse('$_url/__seed'), body: jsonEncode({
      'path': 'tenants/tenantA/waiterCalls/lt-c',
      'data': {'tableId': t8.id, 'tableName': t8.name, 'sessionId': calling, 'type': 'waiter', 'status': 'new'},
      'times': {'createdAt': DateTime.now().subtract(const Duration(minutes: 2)).millisecondsSinceEpoch},
    }));
    await AppScope.col('reservations').doc('lt-r').set({
      'clientUid': '', 'guestName': 'Сергей', 'phone': '', 'guestsCount': 5, 'tableId': t7.id, 'tableName': t7.name,
      'startTime': Timestamp.fromDate(DateTime.now().add(const Duration(minutes: 55))), 'durationMinutes': 120,
      'status': 'confirmed', 'comment': 'У окна', 'source': 'app', 'preOrder': [], 'createdAt': Timestamp.now(),
    });
    await AppScope.col('inventoryItems').doc('lt-i1').set({'name': 'Говядина рибай', 'unit': 'kg', 'quantity': 12.4, 'costPrice': 1450, 'minQuantity': 5, 'category': 'Мясо'});
    await AppScope.col('inventoryItems').doc('lt-i2').set({'name': 'Молоко 3,2 %', 'unit': 'l', 'quantity': 3.5, 'costPrice': 92, 'minQuantity': 6, 'category': 'Молочное'});
    await AppScope.col('inventoryItems').doc('lt-i3').set({'name': 'Кофе в зёрнах', 'unit': 'g', 'quantity': -120, 'costPrice': 1980, 'minQuantity': 1000, 'category': 'Бар'});
    // Смена, закрытые чеки, отзыв, журнал — чтобы отчёты были не пустыми.
    await fs.openShiftIfNeeded(emp.name);
    final done = await fs.openSession(table: terrace, employeeName: emp.name, employeeId: emp.id, guests: 2);
    await fs.addOrderItem(done, items[0]);
    await fs.addOrderItem(done, items[3], qty: 2);
    final paid = await fs.sessionStream(done).where((x) => x != null && x.orderItems.length >= 2).map((x) => x!).first;
    await fs.closeSessionWithPayment(done, terrace.id,
        cash: 1000, card: 1370, comp: 0, orderItems: paid.orderItems, employeeName: emp.name);
    await http.post(Uri.parse('$_url/__seed'), body: jsonEncode({
      'path': 'tenants/tenantA/reviews/lt-rv',
      'data': {'rating': 4, 'comment': 'Вкусно, но долго ждали', 'tableName': 'Стол 2', 'employeeName': emp.name, 'clientUid': 'g'},
      'times': {'createdAt': DateTime.now().millisecondsSinceEpoch},
    }));
    await http.post(Uri.parse('$_url/__seed'), body: jsonEncode({
      'path': 'tenants/tenantA/auditLog/lt-recipe',
      'data': {
        'action': 'recipe_changed', 'employeeName': 'Кабинет', 'sessionId': '', 'tableName': '', 'amount': 0,
        'details': {'kind': 'dish', 'itemId': 'lt-x', 'item': 'Томатный суп', 'lines': 6, 'was': 5},
      },
      'times': {'createdAt': DateTime.now().millisecondsSinceEpoch + 60000},
    }));
    await AppScope.col('barShelf').doc('lt-b1').set({'name': 'Beefeater', 'brand': 'Beefeater', 'kind': 'gin', 'style': '', 'inStock': true, 'homemade': false, 'note': ''});
    await AppScope.col('barShelf').doc('lt-b2').set({'name': 'Campari', 'brand': 'Campari', 'kind': 'campari', 'style': '', 'inStock': true, 'homemade': false, 'note': ''});
    session = await fs.sessionStream(main).where((s) => s != null && s.orderItems.length >= 4).map((s) => s!).first.timeout(const Duration(seconds: 15));
  });
  tearDownAll(() {
    AppColors.palette = AppPalette.dark;
    engine.dispose();
  });

  final home = GlobalKey<NavigatorState>();
  Future<void> drawer(WidgetTester t) async => t.state<ScaffoldState>(find.byType(Scaffold).first).openDrawer();
  final screens = <String, (Widget Function(), Future<void> Function(WidgetTester)?)>{
    'зал — схема': (() => FloorPlanScreen(employee: emp), null),
    'зал — список': (() => FloorPlanScreen(employee: emp), (t) async => t.tap(find.byTooltip('Показать списком'))),
    'меню персонала': (() => FloorPlanScreen(employee: emp), drawer),
    'счёт стола': (() => TableDetailScreen(table: t2, employee: emp, sessionId: session.id), null),
    'меню': (() => MenuSelectionScreen(session: session, employeeId: emp.id, employeeName: emp.name), null),
    'оплата': (() => PaymentScreen(session: session, employeeId: emp.id, employeeName: emp.name), null),
    'кухня': (() => KitchenScreen(employee: emp), null),
    'брони': (() => ReservationsScreen(employee: emp), null),
    'касса и смена': (() => CashScreen(employee: emp), null),
    'управление': (() => AdminHomeScreen(employee: emp), null),
    'склад': (() => InventoryScreen(employee: emp), null),
    'меню в админке': (() => const MenuEditorScreen(), null),
    'карточка блюда': (() => MenuItemEditorScreen(
          item: MenuItem(
              id: 'lt-5x', categoryId: 'lt-bar', name: 'Лимонад домашний облепиха-маракуйя', price: 390, staffBonusPct: 5,
              description: 'Облепиха, маракуйя, мёд, тимьян', fiscalName: 'Лимонад 1 л'),
          category: MenuCategory(id: 'lt-bar', name: 'Напитки', kind: 'bar')), null),
    'интеграции': (() => const IntegrationsSettingsScreen(), null),
    'отчёты': (() => const ReportsScreen(), null),
    'вход по PIN': (() => const LoginScreen(), null),
    'выбор темы': (() => FloorPlanScreen(employee: emp), (t) async => showThemePicker(home.currentContext!).ignore()),
  };

  // Остальные экраны — на телефоне: там теснее всего.
  final more = <String, (Widget Function(), Future<void> Function(WidgetTester)?)>{
    'блокировка PIN': (() => PinLockScreen(employee: emp), null),
    'сотрудники': (() => EmployeesScreen(employee: emp), null),
    'сотрудник': (() => EmployeeEditScreen(employee: emp), null),
    'гости': (() => const GuestsScreen(), null),
    'история чеков': (() => ReceiptsHistoryScreen(employee: emp), null),
    'депозиты и долги': (() => const WalletScreen(), null),
    'камеры': (() => CamerasScreen(employee: emp), null),
    'барная полка': (() => BarShelfScreen(employeeId: emp.id), null),
    'обучение бармена': (() => const BarShelfScreen(initialTab: BarShelfScreen.trainingTab), null),
    'полка миксов': (() => TobaccoShelfScreen(employeeId: emp.id), null),
    'обучение миксам': (() => const TobaccoShelfScreen(initialTab: TobaccoShelfScreen.trainingTab), null),
    'очередь заказов': (() => KdsScreen(employee: emp), null),
    'X-отчёт': (() => XReportScreen(employee: emp), null),
    'Z-отчёт': (() => ZReportScreen(employee: emp), null),
    'лояльность': (() => const LoyaltySettingsScreen(), null),
    'профиль заведения': (() => const VenueProfileScreen(), null),
    'ИИ-разборы': (() => const AiInsightsScreen(), null),
    'настройки ИИ': (() => const AiSettingsScreen(), null),
    'сигналы': (() => const SignalsSettingsScreen(), null),
    'лист ожидания': (() => WaitlistScreen(employee: emp), null),
    'остатки склада': (() => const StockViewScreen(), null),
    'продукт склада': (() => InventoryItemDetailScreen(itemId: 'lt-i1', employee: emp), null),
    'смены сотрудников': (() => StaffShiftsScreen(employee: emp), null),
    'зарплата': (() => PayrollScreen(actor: emp), null),
    'афиша': (() => const StoriesEditorScreen(), null),
    'отзывы': (() => const ReviewsScreen(), null),
    'сводки ИИ': (() => const ActivityLogScreen(), null),
    'журнал': (() => const ActivityLogScreen(), (t) async => t.tap(find.text('Журнал кассы'))),
    'редактор зала': (() => const FloorPlanEditorScreen(), null),
    'кеги': (() => KegsScreen(employee: emp), null),
    'разделить счёт': (() => SplitBillScreen(session: session, table: t2, employee: emp), null),
    'денежный ящик': (() => const CashDrawerSettingsScreen(), null),
    'весы': (() => const ScaleSettingsScreen(), null),
    'обслуживание': (() => const ServiceChargeSettingsScreen(), null),
    'сеанс': (() => const SessionSettingsScreen(), null),
    'ассистент зала': (() => FloorPlanScreen(employee: emp), (t) async => AiAssistantSheet.show(home.currentContext!, agent: AiAgents.hall, quickPrompts: const ['Какие столы освободятся через час?', 'Что заканчивается на складе?']).ignore()),
  };

  for (final (label, size, dpr) in _sizes) {
    for (final e in [...screens.entries, if (label == 'телефон') ...more.entries]) {
      testWidgets('$label · ${e.key}', (t) async {
        AppColors.palette = _dark ? AppPalette.dark : AppPalette.light;
        SharedPreferences.setMockInitialValues({});
        t.view.physicalSize = size * dpr;
        t.view.devicePixelRatio = dpr;
        addTearDown(t.view.reset);
        final problems = <String>[];
        final old = FlutterError.onError;
        FlutterError.onError = (d) => problems.add(d.exceptionAsString().split('\n').first);
        addTearDown(() => FlutterError.onError = old);
        // На снимках — настоящие мягкие тени (в тестах они рисуются рамкой).
        if (_shots != null) debugDisableShadows = false;
        final edge = GlobalKey();
        final (screen, act) = e.value;
        await t.pumpWidget(RepaintBoundary(
          key: edge,
          child: MaterialApp(navigatorKey: home, debugShowCheckedModeBanner: false, theme: AppTheme.current, home: screen()),
        ));
        Future<void> settle(int n) async {
          for (var i = 0; i < n; i++) {
            await t.runAsync(() => Future<void>.delayed(const Duration(milliseconds: 60)));
            await t.pump(const Duration(milliseconds: 60));
          }
        }

        await settle(18);
        if (act != null) {
          await act(t);
          await settle(10);
        }
        expect(find.byType(Scaffold), findsWidgets);
        if (e.key == 'журнал') expect(find.textContaining('Томатный суп: было 5, стало 6 продуктов'), findsOneWidget, reason: 'правка рецепта из кабинета видна в журнале');
        // Подписи читаются: обычный текст ≥ 4.5:1, крупный ≥ 3:1 (WCAG AA).
        final faint = await _faintTexts(t);
        if (_shots != null) {
          await t.runAsync(() async {
            final box = edge.currentContext!.findRenderObject()! as RenderRepaintBoundary;
            final img = await box.toImage(pixelRatio: size.width < 600 ? 2 : 1);
            final png = await img.toByteData(format: ui.ImageByteFormat.png);
            File('$_shots/$label — ${e.key}.png').writeAsBytesSync(png!.buffer.asUint8List());
          });
        }
        debugDisableShadows = true;
        // Отписки ставят свои таймеры уже после закрытия экрана — дождаться,
        // потом закрыть поток данных (следующий экран откроет его сам: иначе
        // движок в «ускоренном» времени теста решил бы, что связь пропала, и
        // переподключался бы без конца) и промотать часовые таймеры служб.
        await t.pumpWidget(const SizedBox());
        for (var i = 0; i < 3; i++) {
          await t.runAsync(() => Future<void>.delayed(const Duration(milliseconds: 40)));
          await t.pump(const Duration(seconds: 6));
        }
        engine.dispose();
        // Ответы на последние запросы — до промотки: после неё они оставили
        // бы таймер простоя соединения.
        await t.runAsync(() => Future<void>.delayed(const Duration(milliseconds: 80)));
        await t.pump(const Duration(hours: 2));
        FlutterError.onError = old;
        expect(problems, isEmpty, reason: '$label, ${e.key}');
        if (!_dark) expect(faint, isEmpty, reason: '$label, ${e.key}: бледные подписи');
      });
    }
  }
}
