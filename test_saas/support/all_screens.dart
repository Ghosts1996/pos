// Все экраны кассы для проверок «каждый экран при …»: сбой сервера, пустое
// заведение, большие данные. Новый экран — добавить сюда.
import 'package:flutter/material.dart';
import 'package:hookah_pos/models/employee.dart';
import 'package:hookah_pos/models/menu_models.dart';
import 'package:hookah_pos/models/session_model.dart';
import 'package:hookah_pos/models/table_model.dart';
import 'package:hookah_pos/screens/admin/activity_log_screen.dart';
import 'package:hookah_pos/screens/admin/admin_home_screen.dart';
import 'package:hookah_pos/screens/admin/ai_insights_screen.dart';
import 'package:hookah_pos/screens/admin/ai_settings_screen.dart';
import 'package:hookah_pos/screens/admin/cameras_screen.dart';
import 'package:hookah_pos/screens/admin/share_device_screen.dart';
import 'package:hookah_pos/screens/admin/cash_drawer_settings_screen.dart';
import 'package:hookah_pos/screens/admin/category_hours_screen.dart';
import 'package:hookah_pos/screens/admin/category_order_screen.dart';
import 'package:hookah_pos/screens/admin/chain_transfer_screen.dart';
import 'package:hookah_pos/screens/admin/discount_cards_screen.dart';
import 'package:hookah_pos/screens/admin/egais_stock_screen.dart';
import 'package:hookah_pos/screens/admin/employee_edit_screen.dart';
import 'package:hookah_pos/screens/admin/employees_screen.dart';
import 'package:hookah_pos/screens/admin/floor_plan_editor_screen.dart';
import 'package:hookah_pos/screens/admin/gift_cards_screen.dart';
import 'package:hookah_pos/screens/admin/guests_screen.dart';
import 'package:hookah_pos/screens/admin/happy_hours_screen.dart';
import 'package:hookah_pos/screens/admin/hardware_screen.dart';
import 'package:hookah_pos/screens/admin/hourly_settings_screen.dart';
import 'package:hookah_pos/screens/admin/integrations_settings_screen.dart';
import 'package:hookah_pos/screens/admin/inventory_count_screen.dart';
import 'package:hookah_pos/screens/admin/inventory_item_detail_screen.dart';
import 'package:hookah_pos/screens/admin/inventory_screen.dart';
import 'package:hookah_pos/screens/admin/loyalty_settings_screen.dart';
import 'package:hookah_pos/screens/admin/marks_screen.dart';
import 'package:hookah_pos/screens/admin/menu_editor_screen.dart';
import 'package:hookah_pos/screens/admin/menu_item_editor.dart';
import 'package:hookah_pos/screens/admin/payroll_screen.dart';
import 'package:hookah_pos/screens/admin/processing_screen.dart';
import 'package:hookah_pos/screens/admin/purchase_screen.dart';
import 'package:hookah_pos/screens/admin/receipts_journal_screen.dart';
import 'package:hookah_pos/screens/admin/supplier_debts_screen.dart';
import 'package:hookah_pos/screens/admin/receiving_screen.dart';
import 'package:hookah_pos/screens/admin/recipes_tab.dart';
import 'package:hookah_pos/screens/admin/reports_screen.dart';
import 'package:hookah_pos/screens/admin/reviews_screen.dart';
import 'package:hookah_pos/screens/admin/scale_settings_screen.dart';
import 'package:hookah_pos/screens/admin/second_legal_entity_screen.dart';
import 'package:hookah_pos/screens/admin/service_charge_settings_screen.dart';
import 'package:hookah_pos/screens/admin/session_settings_screen.dart';
import 'package:hookah_pos/screens/admin/signals_settings_screen.dart';
import 'package:hookah_pos/screens/admin/staff_shifts_screen.dart';
import 'package:hookah_pos/screens/admin/stories_editor_screen.dart';
import 'package:hookah_pos/screens/admin/table_qr_screen.dart';
import 'package:hookah_pos/screens/admin/time_cafe_settings_screen.dart';
import 'package:hookah_pos/screens/admin/venue_profile_screen.dart';
import 'package:hookah_pos/screens/admin/wallet_screen.dart';
import 'package:hookah_pos/screens/admin/writeoff_screen.dart';
import 'package:hookah_pos/screens/admin/z_report_screen.dart';
import 'package:hookah_pos/screens/employee/banquet_screen.dart';
import 'package:hookah_pos/screens/employee/bar_shelf_screen.dart';
import 'package:hookah_pos/screens/employee/cash_screen.dart';
import 'package:hookah_pos/screens/employee/floor_plan_screen.dart';
import 'package:hookah_pos/screens/employee/inventory_count_entry_screen.dart';
import 'package:hookah_pos/screens/employee/journals_screen.dart';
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

Map<String, Widget Function()> allScreens({
  required Employee emp,
  required TableModel table,
  required SessionModel session,
  required MenuCategory hot,
  String stockId = 'lt-i1',
  String countId = 'нет',
}) => {
    'зал — схема': () => FloorPlanScreen(employee: emp),
    'счёт стола': () => TableDetailScreen(table: table, employee: emp, sessionId: session.id),
    'меню': () => MenuSelectionScreen(session: session, employeeId: emp.id, employeeName: emp.name),
    'оплата': () => PaymentScreen(session: session, employeeId: emp.id, employeeName: emp.name),
    'кухня': () => KitchenScreen(employee: emp),
    'брони': () => ReservationsScreen(employee: emp),
    'касса и смена': () => CashScreen(employee: emp),
    'управление': () => AdminHomeScreen(employee: emp),
    'склад': () => InventoryScreen(employee: emp),
    'меню в админке': () => const MenuEditorScreen(),
    'карточка блюда': () => MenuItemEditorScreen(
          item: MenuItem(
              id: 'lt-5x', categoryId: 'lt-bar', name: 'Лимонад домашний облепиха-маракуйя', price: 390, staffBonusPct: 5,
              description: 'Облепиха, маракуйя, мёд, тимьян', fiscalName: 'Лимонад 1 л'),
          category: MenuCategory(id: 'lt-bar', name: 'Напитки', kind: 'bar')),
    'интеграции': () => const IntegrationsSettingsScreen(),
    'отчёты': () => const ReportsScreen(),
    'вход по PIN': () => const LoginScreen(),
    'блокировка PIN': () => PinLockScreen(employee: emp),
    'сотрудники': () => EmployeesScreen(employee: emp),
    'сотрудник': () => EmployeeEditScreen(employee: emp),
    'гости': () => const GuestsScreen(),
    'история чеков': () => ReceiptsHistoryScreen(employee: emp),
    'депозиты и долги': () => const WalletScreen(),
    'камеры': () => CamerasScreen(employee: emp),
    'барная полка': () => BarShelfScreen(employeeId: emp.id),
    'обучение бармена': () => const BarShelfScreen(initialTab: BarShelfScreen.trainingTab),
    'полка миксов': () => TobaccoShelfScreen(employeeId: emp.id),
    'обучение миксам': () => const TobaccoShelfScreen(initialTab: TobaccoShelfScreen.trainingTab),
    'очередь заказов': () => KdsScreen(employee: emp),
    'X-отчёт': () => XReportScreen(employee: emp),
    'Z-отчёт': () => ZReportScreen(employee: emp),
    'лояльность': () => const LoyaltySettingsScreen(),
    'профиль заведения': () => const VenueProfileScreen(),
    'ИИ-разборы': () => const AiInsightsScreen(),
    'настройки ИИ': () => const AiSettingsScreen(),
    'сигналы': () => const SignalsSettingsScreen(),
    'лист ожидания': () => WaitlistScreen(employee: emp),
    'остатки склада': () => const StockViewScreen(),
    'продукт склада': () => InventoryItemDetailScreen(itemId: stockId, employee: emp),
    'смены сотрудников': () => StaffShiftsScreen(employee: emp),
    'зарплата': () => PayrollScreen(actor: emp),
    'афиша': () => const StoriesEditorScreen(),
    'отзывы': () => const ReviewsScreen(),
    'сводки ИИ': () => const ActivityLogScreen(),
    'редактор зала': () => const FloorPlanEditorScreen(),
    'кеги': () => KegsScreen(employee: emp),
    'разделить счёт': () => SplitBillScreen(session: session, table: table, employee: emp),
    'денежный ящик': () => const CashDrawerSettingsScreen(),
    'весы': () => const ScaleSettingsScreen(),
    'обслуживание': () => const ServiceChargeSettingsScreen(),
    'сеанс': () => const SessionSettingsScreen(),
    'время подачи': () => CategoryHoursScreen(category: hot),
    'порядок разделов': () => CategoryOrderScreen(categories: [hot]),
    'перемещение между точками': () => ChainTransferScreen(employee: emp),
    'карты гостей': () => const DiscountCardsScreen(),
    'сертификаты': () => GiftCardsScreen(employee: emp),
    'счастливые часы': () => const HappyHoursScreen(),
    'оборудование': () => const HardwareScreen(),
    'раздача с устройства': () => const ShareDeviceScreen(),
    'почасовая оплата': () => const HourlySettingsScreen(),
    'ревизия': () => InventoryCountScreen(countId: countId, employee: emp),
    'разделка': () => ProcessingScreen(employee: emp),
    'что заказать': () => const PurchaseScreen(),
    'приход': () => const ReceivingScreen(),
    'журнал поступлений': () => const ReceiptsJournalScreen(),
    'маркировка': () => const MarksScreen(),
    'расчёты с поставщиками': () => const SupplierDebtsScreen(),
    'остатки егаис': () => const EgaisStockScreen(service: null),
    'техкарты': () => const Scaffold(body: RecipesTab()),
    'второе юрлицо': () => const SecondLegalEntityScreen(),
    'QR столов': () => const TableQrScreen(),
    'тайм-кафе': () => const TimeCafeSettingsScreen(),
    'списание': () => WriteOffScreen(employeeName: emp.name),
    'банкет': () => BanquetScreen(day: DateTime.now(), employeeName: emp.name, pickTable: (start, minutes) async => null),
    'ревизия сотрудника': () => InventoryCountEntryScreen(employee: emp),
    'журналы': () => JournalsScreen(employee: emp),
  };
