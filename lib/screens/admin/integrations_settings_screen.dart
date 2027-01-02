import 'dart:async';

import 'package:cloud_firestore/cloud_firestore.dart';
import '../../services/integration_health.dart';
import '../../services/venue_service.dart';
import '../../services/app_scope.dart';
import 'package:flutter/foundation.dart' show kIsWeb;
import 'package:flutter/material.dart';
import 'package:print_bluetooth_thermal/print_bluetooth_thermal.dart';
import 'package:esc_pos_utils_plus/esc_pos_utils_plus.dart' show PaperSize;
import '../../services/printer_service.dart';
import '../../services/printers/device_printers.dart';
import '../../services/printers/lan_scan.dart';
import '../../services/win/touch_keyboard.dart';
import '../../services/egais_service.dart';
import '../employee/egais_bottles_screen.dart';
import 'egais_stock_screen.dart';
import 'egais_waybills_screen.dart';
import 'second_legal_entity_screen.dart';
import 'cash_drawer_settings_screen.dart';
import 'scale_settings_screen.dart';
import 'hardware_screen.dart';
import '../../services/hardware_check.dart';
import '../../services/scales/scale.dart';
import '../../services/kassa_service.dart';
import '../../services/chestny_znak_api_service.dart';
import '../../services/piot_service.dart';
import '../../models/terminal_bank.dart';
import '../../services/payment_terminal_service.dart';
import '../../services/terminal/inpas.dart';
import '../../services/terminal/phone_terminal.dart';
import '../../widgets/refund_money_flow.dart';
import '../../widgets/terminal_link_card.dart';
import '../../services/scanner_service.dart';
import '../../build_info.dart';
import '../../models/fiscal_receipt.dart';
import '../../models/online_pay.dart';
import '../../models/aggregator.dart';
import '../../services/gateway_api.dart';
import '../../utils/human_error.dart';
import '../../utils/adaptive.dart';
import '../../widgets/load_failed_view.dart';
import '../../utils/kitchen_slips.dart';
import '../../utils/sale_kind.dart';
import '../../theme/app_colors.dart';
import '../../services/ui_scale.dart';
import '../../utils/parse.dart';

/// Настройки интеграций: чековый принтер (Bluetooth/сеть) и адрес УТМ
/// ЕГАИС. Значения хранятся в Firestore (settings/integrations), чтобы не
/// настраивать заново на каждом планшете и не терять их при обновлении
/// приложения.
class IntegrationsSettingsScreen extends StatefulWidget {
  const IntegrationsSettingsScreen({super.key, this.focus = ''});

  /// Какой раздел открыть сразу (см. [_IntegrationsSettingsScreenState._sectionOf]).
  final String focus;

  @override
  State<IntegrationsSettingsScreen> createState() => _IntegrationsSettingsScreenState();
}

class _IntegrationsSettingsScreenState extends State<IntegrationsSettingsScreen> {
  final _doc = AppScope.col('settings').doc('integrations');

  final _scroll = ScrollController();

  /// Раздел, который просили открыть из «Подключения оборудования».
  late String _focus = widget.focus;

  String _printerType = 'none'; // none | bluetooth | network
  bool _splitHookah = true;
  bool _kitchenTickets = false;
  bool _kitchenAuto = false;
  bool _kitchenByButton = kSaasMode;
  final _kitchenIpCtrl = TextEditingController();
  final _barIpCtrl = TextEditingController();
  final _hookahIpCtrl = TextEditingController();
  String _btMac = '';
  final _networkIpCtrl = TextEditingController();
  // Только SaaS: лента, кодировка, ящик, облачная печать, принтер устройства.
  String _paper = '58';
  String _encoding = defaultPrintEncoding;
  bool _printHub = false;
  String _devType = '';
  final _devNameCtrl = TextEditingController();
  bool _devHub = false;
  bool _scanning = false;
  final _utmHostCtrl = TextEditingController();
  final _fsrarIdCtrl = TextEditingController();
  bool _egaisEnabled = false;
  List<EgaisIncomingDoc>? _egaisDocs;
  /// Настройки кальянов — только заведениям, где их подают (или где принтер
  /// кальянщика уже вписан): кафе и бару они ни к чему.
  bool get _hookah => !kSaasMode || VenueService.instance.terms.isHookah || _hookahIpCtrl.text.trim().isNotEmpty;

  String _kassaType = 'none'; // none | atol_local | atol_cloud | orange_data | kkmserver | cloudkassir | dreamkas
  final _kassaBaseUrlCtrl = TextEditingController();
  final _kassaGroupCodeCtrl = TextEditingController();
  final _kassaLoginCtrl = TextEditingController();
  final _kassaPasswordCtrl = TextEditingController();
  final _kassaInnCtrl = TextEditingController();
  final _kassaEmailCtrl = TextEditingController();
  final _kassaPaymentAddressCtrl = TextEditingController();
  final _kassaCashierCtrl = TextEditingController();
  final _kassaCashierInnCtrl = TextEditingController();
  // Номер устройства: в kkmserver (0 — первое) или кассы в Кабинете Дримкас.
  final _kassaDeviceCtrl = TextEditingController();
  String _kassaSno = 'osn';
  String _kassaVat = 'none';
  bool _deliveryAutoFiscal = true;
  bool _billFirst = true; // кассовый чек до оплаты (54-ФЗ, ст. 1.2, п. 5.11)
  String _kassaApiVersion = 'v5';
  final _kassaOrangeKeyNameCtrl = TextEditingController();
  final _kassaOrangeCertPemCtrl = TextEditingController();
  final _kassaOrangeKeyPemCtrl = TextEditingController();
  final _kassaOrangeKeyPassCtrl = TextEditingController();
  final _kassaOrangeSignKeyPemCtrl = TextEditingController();
  final _kassaOrangeCaPemCtrl = TextEditingController();
  String _czCircuit = 'pilot'; // pilot | prod
  final _czTokenCtrl = TextEditingController();
  // ТС ПИоТ (только SaaS): способ проверки кодов «Честного знака» с 2026 г.
  String _czMode = 'token'; // token | piot
  final _piotUrlCtrl = TextEditingController();
  final _piotIdCtrl = TextEditingController();
  final _piotTokenCtrl = TextEditingController();
  final _piotLoginCtrl = TextEditingController();
  final _piotPassCtrl = TextEditingController();
  final _czTestCodeCtrl = TextEditingController();
  TerminalProvider _terminalProvider = TerminalProvider.manual;
  final _terminalLoginCtrl = TextEditingController();
  final _terminalPasswordCtrl = TextEditingController();
  // Терминалы каких банков стоят в заведении (TerminalBank.id).
  List<String> _terminalBanks = [];
  final _terminalBankOtherCtrl = TextEditingController();
  // Терминал в сети (NetworkTerminalService): адрес, кто отвечает и его номер.
  final _netCtrl = TextEditingController();
  String _netKind = '', _netTid = '';
  bool _netBusy = false;
  bool? _netOk;
  String _netText = '';
  // Терминал в телефоне: приложение банка (PhoneTerminalService).
  String _phoneApp = '';
  final _phoneNameCtrl = TextEditingController(), _phoneLinkCtrl = TextEditingController();
  PhoneTerminalApp? get _phone => PhoneTerminalApp.fromSettings(_terminalSettings);
  // Терминал по кабелю через программу банка (CliTerminalService).
  final _cliExeCtrl = TextEditingController();
  final _cliArgsCtrl = TextEditingController();
  final _cliResultCtrl = TextEditingController();
  final _cliApproveCtrl = TextEditingController();
  bool _loading = true;
  Object? _loadError;
  bool _testing = false;
  String? _printerResult;
  String? _utmResult;
  String? _kassaResult;
  bool _czTesting = false;
  String? _czTestResult;
  bool _terminalTesting = false;
  String? _terminalTestResult;
  // Онлайн-оплата гостей (счёт за столом и доставка) — через шлюз.
  String _onlineProvider = '';
  final _onlineLoginCtrl = TextEditingController();
  final _onlinePasswordCtrl = TextEditingController();
  final _onlinePassword2Ctrl = TextEditingController();
  final _onlineUrlCtrl = TextEditingController();
  bool _onlineTest = false;
  String _onlineHash = 'md5';
  bool _onlineChecking = false;
  String? _onlineCheckResult;
  bool _onlineVerified = false;
  // Агрегаторы доставки — отдельный способ оплаты на кассе.
  List<AggregatorSettings> _aggs = AggregatorSettings.listFrom(null);
  final Map<String, TextEditingController> _aggCommissionCtrl = {
    for (final a in Aggregator.all) a.id: TextEditingController(),
  };
  final _aggNameCtrl = TextEditingController();

  @override
  void initState() {
    super.initState();
    IntegrationHealth.states.addListener(_liveChanged);
    _load();
  }

  Future<void> _load() async {
    final DocumentSnapshot<Map<String, dynamic>> snap;
    try {
      snap = await _doc.get();
    } catch (e) {
      // SaaS: нет связи и копии настроек на устройстве — не крутим загрузку
      // вечно; пустыми настройками экран не открываем, чтобы «Сохранить» не
      // затёрло настоящие.
      if (!kSaasMode) rethrow;
      if (mounted) setState(() => _loadError = e);
      return;
    }
    if (!mounted) return;
    final data = snap.data() ?? {};
    _printerType = data['printerType'] ?? 'none';
    _splitHookah = data['printSplitHookah'] as bool? ?? true;
    _kitchenTickets = data['printKitchenTickets'] as bool? ?? false;
    _kitchenAuto = data['printKitchenAuto'] as bool? ?? false;
    _kitchenByButton = data['kitchenByButton'] as bool? ?? kSaasMode;
    _kitchenIpCtrl.text = data['kitchenPrinterIp'] as String? ?? '';
    _barIpCtrl.text = data['barPrinterIp'] as String? ?? '';
    _hookahIpCtrl.text = data['hookahPrinterIp'] as String? ?? '';
    _btMac = data['printerBtMac'] ?? '';
    _networkIpCtrl.text = data['printerIp'] ?? '';
    if (kSaasMode) {
      _paper = '${data['printerPaper'] ?? ''}' == '80' ? '80' : '58';
      final enc = '${data['printerEncoding'] ?? ''}';
      _encoding = printEncodings.containsKey(enc) ? enc : defaultPrintEncoding;
      _printHub = data['printHub'] as bool? ?? false;
      await DevicePrinterPrefs.load();
      await ScalePrefs.load();
      if (!mounted) return; // ушли с экрана, пока грузилось
      _devType = DevicePrinterPrefs.type;
      _devNameCtrl.text = DevicePrinterPrefs.name;
      _devHub = DevicePrinterPrefs.hub;
    }
    _utmHostCtrl.text = data['utmHost'] ?? '';
    _fsrarIdCtrl.text = data['egaisFsrarId'] ?? '';
    _egaisEnabled = data['egaisEnabled'] as bool? ?? (data['utmHost'] ?? '').toString().trim().isNotEmpty;
    final kassaType = (data['kassaType'] as String?) ?? 'none';
    // Старые «тестовый режим» и CloudKassir ничего не фискализировали.
    _kassaType = [
      'atol_local', 'atol_cloud', 'orange_data',
      // SaaS: kkmserver (ШТРИХ-М, РР-Электро, Дримкас-Ф, Эвотор), CloudKassir, облако Дримкас.
      if (kSaasMode) ...['kkmserver', 'cloudkassir', 'dreamkas', 'evotor'],
    ].contains(kassaType)
        ? kassaType
        : 'none';
    _kassaBaseUrlCtrl.text = data['kassaBaseUrl'] ?? '';
    _kassaGroupCodeCtrl.text = data['kassaGroupCode'] ?? '';
    _kassaLoginCtrl.text = data['kassaLogin'] ?? '';
    _kassaPasswordCtrl.text = data['kassaPassword'] ?? '';
    _kassaInnCtrl.text = data['kassaInn'] ?? '';
    _kassaEmailCtrl.text = data['kassaEmail'] ?? '';
    _kassaPaymentAddressCtrl.text = data['kassaPaymentAddress'] ?? '';
    _kassaCashierCtrl.text = data['kassaCashier'] ?? '';
    _kassaCashierInnCtrl.text = data['kassaCashierInn'] ?? '';
    _kassaDeviceCtrl.text = (data['kassaDevice'] ?? '').toString();
    _kassaSno = data['kassaSno'] ?? 'osn';
    _kassaVat = FiscalVatRateX.fromId(data['kassaVat'] as String?).id;
    _deliveryAutoFiscal = data['deliveryAutoFiscal'] != false;
    _billFirst = data['kassaBillFirst'] != false;
    _kassaApiVersion = data['kassaApiVersion'] == 'v4' ? 'v4' : 'v5';
    _kassaOrangeKeyNameCtrl.text = data['kassaOrangeKeyName'] ?? '';
    _kassaOrangeCertPemCtrl.text = data['kassaOrangeCertPem'] ?? '';
    _kassaOrangeKeyPemCtrl.text = data['kassaOrangeKeyPem'] ?? '';
    _kassaOrangeKeyPassCtrl.text = data['kassaOrangeKeyPass'] ?? '';
    _kassaOrangeSignKeyPemCtrl.text = data['kassaOrangeSignKeyPem'] ?? '';
    _kassaOrangeCaPemCtrl.text = data['kassaOrangeCaPem'] ?? '';
    _czCircuit = data['czCircuit'] ?? 'pilot';
    _czTokenCtrl.text = data['czToken'] ?? '';
    _czMode = horecaFromSettings(data) ? 'horeca' : kSaasMode && data['czMode'] == 'piot' ? 'piot' : 'token';
    _piotUrlCtrl.text = data['czPiotUrl'] as String? ?? PiotService.defaultUrl;
    _piotIdCtrl.text = data['czPiotId'] as String? ?? '';
    _piotTokenCtrl.text = data['czPiotToken'] as String? ?? '';
    _piotLoginCtrl.text = data['czPiotLogin'] as String? ?? '';
    _piotPassCtrl.text = data['czPiotPassword'] as String? ?? '';
    _terminalProvider = TerminalProvider.fromId(data['terminalProvider'] ?? 'manual');
    _terminalLoginCtrl.text = data['terminalLogin'] ?? '';
    _terminalPasswordCtrl.text = data['terminalPassword'] ?? '';
    _terminalBanks = TerminalBank.parseIds(data['terminalBanks']);
    _terminalBankOtherCtrl.text = data['terminalBankOther'] as String? ?? '';
    _netCtrl.text = data['terminalNetAddress'] as String? ?? '';
    _netKind = data['terminalNetKind'] as String? ?? '';
    _netTid = data['terminalNetTid'] as String? ?? '';
    _phoneApp = data['terminalPhoneApp'] as String? ?? '';
    _phoneNameCtrl.text = data['terminalPhoneName'] as String? ?? '';
    _phoneLinkCtrl.text = data['terminalPhoneLink'] as String? ?? '';
    _cliExeCtrl.text = data['terminalCliExe'] as String? ?? '';
    _cliArgsCtrl.text = data['terminalCliArgs'] as String? ?? '';
    _cliResultCtrl.text = data['terminalCliResult'] as String? ?? '';
    _cliApproveCtrl.text = data['terminalCliApprove'] as String? ?? '';
    _onlineProvider = (data['onlinePayProvider'] as String?) ?? '';
    _onlineLoginCtrl.text = data['onlinePayLogin'] as String? ?? '';
    _onlinePasswordCtrl.text = data['onlinePayPassword'] as String? ?? '';
    _onlinePassword2Ctrl.text = data['onlinePayPassword2'] as String? ?? '';
    _onlineUrlCtrl.text = data['onlinePayUrl'] as String? ?? '';
    _onlineTest = data['onlinePayTest'] as bool? ?? false;
    _onlineHash = data['onlinePayHash'] as String? ?? 'md5';
    // Раньше оплата гостей шла через «терминал» Т-Банка QR СБП — переносим.
    if (_onlineProvider.isEmpty && data['terminalProvider'] == 'tinkoff_sbp') {
      _onlineProvider = 'tinkoff';
      _onlineLoginCtrl.text = data['terminalLogin'] as String? ?? '';
      _onlinePasswordCtrl.text = data['terminalPassword'] as String? ?? '';
    }
    _onlineSaved = _onlineSignature;
    _aggs = AggregatorSettings.listFrom(data);
    for (final a in _aggs) {
      _aggCommissionCtrl[a.id]!.text = a.commission == 0 ? '' : _percentText(a.commission);
      if (a.id == 'custom') _aggNameCtrl.text = a.customName;
    }
    try {
      final profile = await AppScope.col('meta').doc('venueProfile').get();
      _onlineVerified = _onlineProvider.isNotEmpty && profile.data()?['onlinePay'] == _onlineProvider;
    } catch (_) {}
    if (!mounted) return;
    _applyActivePrinter();
    setState(() => _loading = false);
    _checkLive();
    _pingPiot();
    unawaited(_reachTerminal());
    unawaited(PhoneTerminalService.load().then((_) {
      if (mounted) setState(() {});
    }));
  }

  void _applyActivePrinter() {
    // На Windows print_bluetooth_thermal работает через BLE-скан
    // (win_ble), а не через classic-SPP, на котором держится подавляющее
    // большинство дешёвых 58/80-мм принтеров (Xprinter/Gprinter/Rongta) —
    // "подключение" на Windows либо не находит принтер вовсе, либо
    // обманчиво "подключается" к чему-то, что не умеет печатать. Настройка
    // принтера общая на всех устройств заведения (один документ settings),
    // поэтому если её включили с Android-планшета, здесь просто не
    // применяем её, а не пытаемся честно воспроизвести — молчаливый
    // отказ печати хуже, чем никакого принтера. Сеть (LAN) работает
    // одинаково на всех платформах.
    if (_printerType == 'bluetooth' && _btMac.isNotEmpty && !isWindowsApp) {
      activeReceiptPrinter = BluetoothReceiptPrinter(macAddress: _btMac);
    } else if (_printerType == 'network' && _networkIpCtrl.text.trim().isNotEmpty) {
      activeReceiptPrinter = NetworkReceiptPrinter(ip: _networkIpCtrl.text.trim());
    } else {
      activeReceiptPrinter = null;
    }
    if (kSaasMode) {
      sharedReceiptPrinter = activeReceiptPrinter;
      printPaper = _paper == '80' ? PaperSize.mm80 : PaperSize.mm58;
      printEncoding = _encoding;
      printHubOn = _printHub;
      DevicePrinterPrefs.type = _devType;
      DevicePrinterPrefs.name = _devNameCtrl.text.trim();
      DevicePrinterPrefs.hub = _devHub;
      pickDevicePrinter();
    }
  }

  Future<void> _save() async {
    printHookahSeparately = _splitHookah;
    printKitchenTickets = _kitchenTickets;
    printKitchenAuto = _kitchenAuto;
    if (kSaasMode) kitchenByButton = _kitchenByButton;
    kitchenPrinterIp = _kitchenIpCtrl.text.trim();
    barPrinterIp = _barIpCtrl.text.trim();
    hookahPrinterIp = _hookahIpCtrl.text.trim();
    final aggregators = {for (final a in _aggsEdited) a.id: a.toMap()};
    await _doc.set({
      'printSplitHookah': _splitHookah,
      'printKitchenTickets': _kitchenTickets,
      'printKitchenAuto': _kitchenAuto,
      if (kSaasMode) 'kitchenByButton': _kitchenByButton,
      'kitchenPrinterIp': _kitchenIpCtrl.text.trim(),
      'barPrinterIp': _barIpCtrl.text.trim(),
      'hookahPrinterIp': _hookahIpCtrl.text.trim(),
      'printerType': _printerType,
      'printerBtMac': _btMac,
      'printerIp': _networkIpCtrl.text.trim(),
      if (kSaasMode) ...{
        'printerPaper': _paper,
        'printerEncoding': _encoding,
        'printHub': _printHub,
      },
      'utmHost': _utmHostCtrl.text.trim(),
      'egaisEnabled': _egaisEnabled,
      'egaisFsrarId': _fsrarIdCtrl.text.trim(),
      'kassaType': _kassaType,
      'kassaBaseUrl': _kassaBaseUrlCtrl.text.trim(),
      'kassaGroupCode': _kassaGroupCodeCtrl.text.trim(),
      'kassaLogin': _kassaLoginCtrl.text.trim(),
      'kassaPassword': _kassaPasswordCtrl.text.trim(),
      'kassaInn': _kassaInnCtrl.text.trim(),
      'kassaEmail': _kassaEmailCtrl.text.trim(),
      'kassaPaymentAddress': _kassaPaymentAddressCtrl.text.trim(),
      'kassaCashier': _kassaCashierCtrl.text.trim(),
      'kassaCashierInn': _kassaCashierInnCtrl.text.trim(),
      if (kSaasMode) 'kassaDevice': _kassaDeviceCtrl.text.trim(),
      'kassaSno': _kassaSno,
      'kassaVat': _kassaVat,
      if (kSaasMode) 'deliveryAutoFiscal': _deliveryAutoFiscal,
      if (kSaasMode) 'kassaBillFirst': _billFirst,
      'kassaApiVersion': _kassaApiVersion,
      'kassaOrangeKeyName': _kassaOrangeKeyNameCtrl.text.trim(),
      'kassaOrangeCertPem': _kassaOrangeCertPemCtrl.text.trim(),
      'kassaOrangeKeyPem': _kassaOrangeKeyPemCtrl.text.trim(),
      'kassaOrangeKeyPass': _kassaOrangeKeyPassCtrl.text,
      'kassaOrangeSignKeyPem': _kassaOrangeSignKeyPemCtrl.text.trim(),
      'kassaOrangeCaPem': _kassaOrangeCaPemCtrl.text.trim(),
      'czCircuit': _czCircuit,
      'czToken': _czTokenCtrl.text.trim(),
      if (kSaasMode) ..._piotSettings,
      ..._terminalSettings,
      'onlinePayProvider': _onlineProvider,
      'onlinePayLogin': _onlineLoginCtrl.text.trim(),
      'onlinePayPassword': _onlinePasswordCtrl.text.trim(),
      'onlinePayPassword2': _onlinePassword2Ctrl.text.trim(),
      'onlinePayUrl': _onlineUrlCtrl.text.trim(),
      'onlinePayTest': _onlineTest,
      'onlinePayHash': _onlineHash,
      'aggregators': aggregators,
    }, SetOptions(merge: true));
    // Окно оплаты на этом устройстве видит изменения сразу.
    applyAggregatorSettings({'aggregators': aggregators});
    // Гостю — только какой банк подключён (без ключей): по нему приложение
    // показывает кнопку оплаты. Ставит его шлюз, когда банк подтвердил
    // реквизиты (onlinePayCheck). Реквизиты поменяли или убрали — кнопку
    // прячем до новой проверки.
    if (_onlineSignature != _onlineSaved || !_onlineReady) {
      await AppScope.col('meta').doc('venueProfile').set({'onlinePay': ''}, SetOptions(merge: true));
      _onlineVerified = false;
    }
    _onlineSaved = _onlineSignature;
    if (kSaasMode) {
      await DevicePrinterPrefs.save(type: _devType, name: _devNameCtrl.text.trim(), hub: _devHub);
    }
    _applyActivePrinter();
    _applyActiveKassa();
    _applyActiveEgais();
    _applyActiveChestnyZnak();
    _applyActiveTerminal();
    _checkLive();
    if (mounted) {
      ScaffoldMessenger.of(context).showSnackBar(const SnackBar(content: Text('Сохранено')));
    }
  }

  /// Реквизиты онлайн-оплаты, с которыми их последний раз сохранили.
  String _onlineSaved = '';
  String get _onlineSignature => [
        _onlineProvider,
        _onlineLoginCtrl.text.trim(),
        _onlinePasswordCtrl.text.trim(),
        _onlinePassword2Ctrl.text.trim(),
        _onlineTest,
        _onlineHash,
        if (_onlineProvider == 'rbs_custom') _onlineUrlCtrl.text.trim(),
      ].join('\u0001');

  bool get _onlineReady {
    final p = OnlinePayProvider.byId(_onlineProvider);
    if (p == null) return false;
    if (_onlineLoginCtrl.text.trim().isEmpty || _onlinePasswordCtrl.text.trim().isEmpty) return false;
    if (p.urlLabel != null && OnlinePayProvider.urlProblem(_onlineUrlCtrl.text) != null) return false;
    return p.password2Label == null || _onlinePassword2Ctrl.text.trim().isNotEmpty;
  }

  /// Проверка реквизитов банком — без списания денег (см. guest-pay.js checkCreds).
  Future<void> _checkOnlinePay() async {
    final p = OnlinePayProvider.byId(_onlineProvider);
    if (p?.urlLabel != null) {
      final problem = OnlinePayProvider.urlProblem(_onlineUrlCtrl.text);
      if (problem != null) {
        setState(() => _onlineCheckResult = '✗ $problem');
        return;
      }
    }
    setState(() {
      _onlineChecking = true;
      _onlineCheckResult = null;
    });
    try {
      await _save();
      final r = await GatewayApi.post('onlinePayCheck');
      final ok = r['ok'] == true;
      final enabled = r['enabled'] == true;
      final seller = r['sellerReady'] == true;
      _onlineVerified = ok;
      _onlineCheckResult = '${ok ? '✓' : '✗'} ${r['message'] ?? ''}'
          '${ok && !enabled ? '\nВключите «Гость оплачивает онлайн» в Профиле заведения — тогда гости увидят кнопку оплаты.' : ''}'
          '${ok && !seller ? '\nЗаполните реквизиты продавца в Профиле заведения — без них кнопки оплаты у гостей не будет.' : ''}';
    } catch (e) {
      _onlineCheckResult = '✗ $e';
    }
    if (mounted) setState(() => _onlineChecking = false);
  }

  /// «Т-Банк — СБП» → «Т-Банк» и «СБП»: название крупно, способ — подписью.
  static String _bankName(OnlinePayProvider p) => p.label.split(' — ').first;
  static String _bankKind(OnlinePayProvider p) {
    final kind = p.label.contains(' — ') ? p.label.split(' — ').last : '';
    return kind.isEmpty ? '' : kind[0].toUpperCase() + kind.substring(1);
  }

  Widget _onlinePaySection() {
    final p = OnlinePayProvider.byId(_onlineProvider);
    const base = kSaasGatewayUrl;
    final verified = p != null && _onlineVerified && _onlineSignature == _onlineSaved;
    return _Section(
      icon: Icons.qr_code_2,
      title: 'Онлайн-оплата гостей',
        live: _live(IntegrationHealth.online),
      status: p == null ? 'Не подключена' : '${_bankName(p)} · ${verified ? 'банк подтвердил' : 'не проверено'}',
      active: verified,
      children: [
        const _Hint('Гость оплачивает из приложения счёт за столом и заказ с собой или доставку. '
            'Деньги приходят на счёт заведения, касса видит «Оплачено онлайн». Кнопка оплаты '
            'у гостей появится, когда банк подтвердит подключение, а в Профиле заведения '
            'включена онлайн-оплата и заполнены реквизиты продавца.'),
        _Choice<String>(
          value: p == null ? '' : _onlineProvider,
          options: [
            const _Opt('', 'Не подключена'),
            for (final x in OnlinePayProvider.all) _Opt(x.id, _bankName(x), _bankKind(x)),
          ],
          onChanged: (v) => setState(() {
            _onlineProvider = v;
            _onlineCheckResult = null;
          }),
        ),
        if (p != null) ...[
          _Hint(p.hint),
          if (p.urlLabel != null)
            TextField(
              controller: _onlineUrlCtrl,
              keyboardType: TextInputType.url,
              autocorrect: false,
              onChanged: (_) => setState(() {}),
              decoration: InputDecoration(
                labelText: p.urlLabel,
                errorText:
                    _onlineUrlCtrl.text.trim().isEmpty ? null : OnlinePayProvider.urlProblem(_onlineUrlCtrl.text),
              ),
            ),
          TextField(controller: _onlineLoginCtrl, decoration: InputDecoration(labelText: p.loginLabel)),
          TextField(
            controller: _onlinePasswordCtrl,
            obscureText: true,
            decoration: InputDecoration(labelText: p.passwordLabel),
          ),
          if (p.password2Label != null)
            TextField(
              controller: _onlinePassword2Ctrl,
              obscureText: true,
              decoration: InputDecoration(labelText: p.password2Label),
            ),
          if (p.id == 'robokassa') ...[
            const _Label('Алгоритм хеша — как в магазине Робокассы'),
            _Choice<String>(
              compact: true,
              value: const ['md5', 'sha1', 'sha256', 'sha384', 'sha512'].contains(_onlineHash) ? _onlineHash : 'md5',
              options: const [
                _Opt('md5', 'MD5'),
                _Opt('sha1', 'SHA1'),
                _Opt('sha256', 'SHA256'),
                _Opt('sha384', 'SHA384'),
                _Opt('sha512', 'SHA512'),
              ],
              onChanged: (v) => setState(() => _onlineHash = v),
            ),
            const _CodeBox('Технические настройки магазина Робокассы:\n'
                'Result URL — $base/guestPayRobokassa (POST или GET)\n'
                'Success URL и Fail URL — $base/guestPayDone (GET)'),
          ],
          if (p.hasTestMode)
            SwitchListTile(
              contentPadding: EdgeInsets.zero,
              title: const Text('Тестовый режим'),
              subtitle: Text(p.id == 'robokassa'
                  ? 'Деньги не списываются; нужны тестовые пароли магазина'
                  : p.id == 'raiffeisen'
                      ? 'Тестовый контур банка; нужны тестовые ID партнёра и ключ'
                      : 'Тестовый контур банка; нужны тестовые логин и пароль'),
              value: _onlineTest,
              onChanged: (v) => setState(() => _onlineTest = v),
            ),
          OutlinedButton.icon(
            onPressed: _onlineChecking ? null : _checkOnlinePay,
            icon: const Icon(Icons.verified_outlined),
            label: Text(_onlineChecking ? 'Проверяем…' : 'Сохранить и проверить подключение'),
          ),
          if (_onlineCheckResult != null) _Result(_onlineCheckResult!),
        ],
      ],
    );
  }

  static String _percentText(double v) =>
      v == v.roundToDouble() ? v.toStringAsFixed(0) : v.toString().replaceAll('.', ',');

  /// Комиссия из поля: пусто — 0; null — введено не число от 0 до 100.
  static double? _parsePercent(String text) {
    final t = text.trim().replaceAll(',', '.').replaceAll('%', '').trim();
    if (t.isEmpty) return 0;
    final v = parseNumber(t);
    return v == null || v < 0 || v > 100 ? null : v;
  }

  /// Агрегаторы с тем, что сейчас введено в поля.
  List<AggregatorSettings> get _aggsEdited => [
        for (final a in _aggs)
          a.copyWith(
            commission: _parsePercent(_aggCommissionCtrl[a.id]!.text) ?? a.commission,
            customName: a.id == 'custom' ? _aggNameCtrl.text.trim() : null,
          ),
      ];

  void _setAgg(AggregatorSettings a) => setState(() => _aggs = [for (final x in _aggs) x.id == a.id ? a : x]);

  Widget _aggregatorSection() {
    final on = _aggsEdited.where((a) => a.enabled).toList();
    return _Section(
      icon: Icons.delivery_dining_outlined,
      title: 'Агрегаторы доставки',
        live: _live(IntegrationHealth.aggregators),
      status: on.isEmpty ? 'Не подключены' : on.map((a) => a.label).join(', '),
      active: on.isNotEmpty,
      children: [
        const _Hint('Заказ из Яндекс Еды, Купера или Мегамаркета гость уже оплатил в приложении '
            'агрегатора, а деньги заведению агрегатор переведёт позже — по своему графику и за вычетом '
            'комиссии. Включите агрегатор — в окне оплаты появится способ «Агрегатор». Такие чеки '
            'в отчётах идут отдельной строкой и не смешиваются с наличными и эквайрингом.'),
        for (final a in _aggs) _aggregatorTile(a),
      ],
    );
  }

  Widget _aggregatorTile(AggregatorSettings a) {
    final commissionCtrl = _aggCommissionCtrl[a.id]!;
    final bad = _parsePercent(commissionCtrl.text) == null;
    return Container(
      padding: const EdgeInsets.fromLTRB(12, 4, 12, 4),
      decoration: BoxDecoration(
        color: a.enabled ? AppColors.selection : AppColors.surfaceElevated,
        borderRadius: BorderRadius.circular(16),
        border: Border.all(color: a.enabled ? AppColors.accent : AppColors.border, width: a.enabled ? 1.5 : 1),
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          SwitchListTile(
            contentPadding: EdgeInsets.zero,
            value: a.enabled,
            onChanged: (v) => _setAgg(a.copyWith(enabled: v)),
            title: Text(Aggregator.byId(a.id)?.name ?? a.label, style: const TextStyle(fontWeight: FontWeight.w600)),
            subtitle: a.id == 'custom' ? const Text('Delivery Club, Самокат, свой сервис доставки…') : null,
          ),
          if (a.enabled) ...[
            if (a.id == 'custom') ...[
              TextField(
                controller: _aggNameCtrl,
                textCapitalization: TextCapitalization.sentences,
                onChanged: (_) => setState(() {}),
                decoration: const InputDecoration(labelText: 'Название — как его увидит кассир'),
              ),
              const SizedBox(height: 12),
            ],
            TextField(
              controller: commissionCtrl,
              keyboardType: const TextInputType.numberWithOptions(decimal: true),
              onChanged: (_) => setState(() {}),
              decoration: InputDecoration(
                labelText: 'Комиссия по договору, %',
                hintText: 'например, 25',
                helperText: 'Для отчёта: сколько агрегатор должен перевести заведению',
                helperMaxLines: 2,
                errorText: bad ? 'Число от 0 до 100' : null,
              ),
            ),
            SwitchListTile(
              contentPadding: EdgeInsets.zero,
              value: a.aggregatorIssuesReceipt,
              onChanged: (v) => _setAgg(a.copyWith(aggregatorIssuesReceipt: v)),
              title: const Text('Чек покупателю пробивает агрегатор'),
              subtitle: Text(a.aggregatorIssuesReceipt
                  ? 'Обычно так, когда гость платит в приложении агрегатора. Касса свой фискальный чек '
                      'не пробьёт — иначе продажа попадёт в налоговую дважды.'
                  : 'Чек пробивает заведение: касса пробьёт его как оплату безналичными.'),
            ),
          ],
        ],
      ),
    );
  }

  void _applyActiveKassa() {
    kassaService = buildKassaService({
      'kassaType': _kassaType,
      'kassaBaseUrl': _kassaBaseUrlCtrl.text.trim(),
      'kassaGroupCode': _kassaGroupCodeCtrl.text.trim(),
      'kassaLogin': _kassaLoginCtrl.text.trim(),
      'kassaPassword': _kassaPasswordCtrl.text.trim(),
      'kassaInn': _kassaInnCtrl.text.trim(),
      'kassaEmail': _kassaEmailCtrl.text.trim(),
      'kassaPaymentAddress': _kassaPaymentAddressCtrl.text.trim(),
      'kassaCashier': _kassaCashierCtrl.text.trim(),
      'kassaCashierInn': _kassaCashierInnCtrl.text.trim(),
      if (kSaasMode) 'kassaDevice': _kassaDeviceCtrl.text.trim(),
      'kassaSno': _kassaSno,
      'kassaVat': _kassaVat,
      if (kSaasMode) 'deliveryAutoFiscal': _deliveryAutoFiscal,
      if (kSaasMode) 'kassaBillFirst': _billFirst,
      'kassaApiVersion': _kassaApiVersion,
      'kassaOrangeKeyName': _kassaOrangeKeyNameCtrl.text.trim(),
      'kassaOrangeCertPem': _kassaOrangeCertPemCtrl.text.trim(),
      'kassaOrangeKeyPem': _kassaOrangeKeyPemCtrl.text.trim(),
      'kassaOrangeKeyPass': _kassaOrangeKeyPassCtrl.text,
      'kassaOrangeSignKeyPem': _kassaOrangeSignKeyPemCtrl.text.trim(),
      'kassaOrangeCaPem': _kassaOrangeCaPemCtrl.text.trim(),
    });
  }

  /// Настройки терминала — и для сохранения, и для проверки до него.
  Map<String, dynamic> get _terminalSettings => {
        'terminalProvider': _terminalProvider.id,
        'terminalLogin': _terminalLoginCtrl.text.trim(),
        'terminalPassword': _terminalPasswordCtrl.text.trim(),
        'terminalBanks': _terminalBanks,
        'terminalBankOther': _terminalBankOtherCtrl.text.trim(),
        'terminalNetAddress': _netCtrl.text.trim(),
        'terminalNetKind': _netKind,
        'terminalNetTid': _netTid,
        'terminalPhoneApp': _phoneApp,
        'terminalPhoneName': _phoneNameCtrl.text.trim(),
        'terminalPhoneLink': _phoneLinkCtrl.text.trim(),
        'terminalCliExe': _cliExeCtrl.text.trim(),
        'terminalCliArgs': _cliArgsCtrl.text.trim(),
        'terminalCliResult': _cliResultCtrl.text.trim(),
        'terminalCliApprove': _cliApproveCtrl.text.trim(),
      };

  void _applyActiveTerminal() {
    paymentTerminalService = buildTerminalService(_terminalSettings);
  }

  void _applyActiveEgais() {
    activeEgaisService = buildEgaisService({
      'utmHost': _utmHostCtrl.text.trim(),
      'egaisEnabled': _egaisEnabled,
      'egaisFsrarId': _fsrarIdCtrl.text.trim(),
    });
  }

  void _applyActiveChestnyZnak() {
    final token = _czTokenCtrl.text.trim();
    activeChestnyZnakApi = token.isNotEmpty ? ChestnyZnakApiService(token: token, isPilot: _czCircuit != 'prod') : null;
    activePiot = kSaasMode ? piotFromSettings(_piotSettings) : null;
  }

  Map<String, dynamic> get _piotSettings => {
        'czMode': _czMode,
        'czPiotUrl': _piotUrlCtrl.text.trim(),
        'czPiotId': _piotIdCtrl.text.trim(),
        'czPiotToken': _piotTokenCtrl.text.trim(),
        'czPiotLogin': _piotLoginCtrl.text.trim(),
        'czPiotPassword': _piotPassCtrl.text,
      };

  Future<void> _pickBluetoothDevice() async {
    List<BluetoothInfo> devices;
    try {
      devices = await BluetoothReceiptPrinter.pairedDevices();
    } catch (e) {
      _showSnack('Не удалось получить список Bluetooth-устройств: ${humanError(e, lower: true)}');
      return;
    }
    if (!mounted) return;
    if (devices.isEmpty) {
      _showSnack('Нет сопряжённых Bluetooth-устройств — сначала свяжите принтер '
          'в системных настройках Bluetooth телефона/планшета');
      return;
    }
    final chosen = await showModalBottomSheet<BluetoothInfo>(
      context: context,
      builder: (_) => ListView(
        shrinkWrap: true,
        children: devices
            .map((d) => ListTile(
                  title: Text(d.name),
                  subtitle: Text(d.macAdress),
                  onTap: () => Navigator.of(context).pop(d),
                ))
            .toList(),
      ),
    );
    if (chosen != null) {
      setState(() {
        _printerType = 'bluetooth';
        _btMac = chosen.macAdress;
      });
    }
  }

  /// Пробный бегунок на принтер каждого цеха — видно, что куда печатает.
  Future<void> _testStations() async {
    setState(() {
      _testing = true;
      _printerResult = null;
    });
    _applyActivePrinter();
    kitchenPrinterIp = _kitchenIpCtrl.text.trim();
    barPrinterIp = _barIpCtrl.text.trim();
    hookahPrinterIp = _hookahIpCtrl.text.trim();
    final report = <String>[];
    for (final station in SaleKind.all) {
      final slip = KitchenSlip(
        station: station,
        tableName: 'Проверка',
        at: DateTime.now(),
        lines: const [KitchenSlipLine(menuItemId: 'test', name: 'Пробный бегунок', qty: 1, lineQty: 1)],
      );
      final target = printerForStation(station);
      if (target == null) {
        report.add('${slip.title}: принтер не подключён');
        continue;
      }
      try {
        await target.$1.printKitchenSlips([slip]);
        report.add('${slip.title}: напечатано');
      } catch (e) {
        report.add('${slip.title}: ${humanError(e, lower: true)}');
      }
    }
    if (mounted) {
      setState(() {
        _printerResult = report.join('\n');
        _testing = false;
      });
    }
  }

  // ------------------------------------------------ SaaS: дополнительно

  Widget _findButton(TextEditingController ctrl) => IconButton(
        tooltip: 'Найти в сети',
        onPressed: _scanning ? null : () => _findLan(ctrl),
        icon: _scanning
            ? const SizedBox(width: 18, height: 18, child: CircularProgressIndicator(strokeWidth: 2))
            : const Icon(Icons.wifi_find),
      );

  /// «Найти в сети»: принтеры с открытым портом 9100 в своей Wi-Fi/LAN.
  Future<void> _findLan(TextEditingController ctrl) async {
    setState(() => _scanning = true);
    List<String> found;
    try {
      found = await scanLanPrinters();
    } catch (_) {
      found = const [];
    }
    if (!mounted) return;
    setState(() => _scanning = false);
    if (found.isEmpty) {
      final hint = lanNotFoundHint(await localNetworkInfo());
      if (!mounted) return;
      await showDialog<void>(
        context: context,
        builder: (ctx) => AlertDialog(
          title: const Text('Принтер не найден'),
          content: Text(hint),
          actions: [FilledButton(onPressed: () => Navigator.pop(ctx), child: const Text('Понятно'))],
        ),
      );
      return;
    }
    final chosen = await showModalBottomSheet<String>(
      context: context,
      builder: (ctx) => SafeArea(
        child: ListView(
          shrinkWrap: true,
          children: [
            const ListTile(title: Text('Найдены принтеры (порт 9100)')),
            for (final ip in found)
              ListTile(
                  leading: const Icon(Icons.print_outlined), title: Text(ip), onTap: () => Navigator.of(ctx).pop(ip)),
          ],
        ),
      ),
    );
    if (chosen != null && mounted) setState(() => ctrl.text = chosen);
  }

  Future<void> _pickWindowsPrinter() async {
    final list = await windowsPrinters();
    if (!mounted) return;
    if (list.isEmpty) {
      _showSnack('В Windows не установлено ни одного принтера. Подключите принтер по USB и установите его драйвер '
          '(или «Generic / Text Only») в «Параметры → Принтеры и сканеры».');
      return;
    }
    final chosen = await showModalBottomSheet<String>(
      context: context,
      builder: (ctx) => SafeArea(
        child: ListView(
          shrinkWrap: true,
          children: [
            for (final n in list)
              ListTile(
                  leading: const Icon(Icons.print_outlined), title: Text(n), onTap: () => Navigator.of(ctx).pop(n)),
          ],
        ),
      ),
    );
    if (chosen != null && mounted) setState(() => _devNameCtrl.text = chosen);
  }

  List<Widget> _saasPrinterExtras() {
    final devOptions = <_Opt<String>>[
      const _Opt('', 'Как у заведения', 'Принтер выше или облачная печать'),
      if (isAndroidApp) const _Opt('rawbt', 'USB-принтер (OTG)', 'Касса печатает на него сама'),
      if (isAndroidApp) const _Opt('evotor', 'Встроенный принтер Эвотора', 'Касса стоит на смарт-терминале Эвотор'),
      if (isWindowsApp) const _Opt('system', 'Принтер Windows', 'USB или общий принтер из «Принтеры и сканеры»'),
    ];
    final devType = devOptions.any((o) => o.value == _devType) ? _devType : '';
    final hasOwn = devType.isNotEmpty || _printerType != 'none';
    return [
      const SizedBox(height: 8),
      const _Label('Ширина ленты'),
      _Choice<String>(
        value: _paper,
        compact: true,
        options: const [_Opt('58', '58 мм'), _Opt('80', '80 мм')],
        onChanged: (v) => setState(() => _paper = v),
      ),
      DropdownButtonFormField<String>(
        initialValue: _encoding,
        decoration: const InputDecoration(
          labelText: 'Кодировка русского текста',
          helperText:
              'Вместо букв непонятные символы — нажмите «Подобрать кодировку» и выберите номер строки, которая читается',
          helperMaxLines: 2,
        ),
        isExpanded: true,
        items: [
          for (final e in printEncodings.entries)
            DropdownMenuItem(value: e.key, child: Text(e.value, maxLines: 2, overflow: TextOverflow.ellipsis)),
        ],
        onChanged: (v) => setState(() => _encoding = v ?? defaultPrintEncoding),
      ),
      const SizedBox(height: 8),
      // Номер таблицы у принтеров разный — печатаем все варианты сразу.
      Align(
        alignment: Alignment.centerLeft,
        child: OutlinedButton.icon(
          onPressed: _testing ? null : _calibratePrinter,
          icon: const Icon(Icons.translate_rounded),
          label: const Text('Подобрать кодировку'),
        ),
      ),
      if (devOptions.length > 1) ...[
        const SizedBox(height: 12),
        const _Label('Принтер этого устройства'),
        const _Hint('Только для этого телефона или компьютера: остальные устройства заведения не меняются.'),
        _Choice<String>(value: devType, options: devOptions, onChanged: (v) => setState(() => _devType = v)),
        if (devType == 'evotor')
          const _Hint('Чеки, предчеки, бегунки и отчёты печатаются на встроенном принтере Эвотора картинкой — '
              'русский текст без настройки кодировки. Фискальный чек пробивает сама касса Эвотора: '
              '«Онлайн-касса» → «Эвотор — встроенная касса».'),
        if (devType == 'rawbt')
          const _Hint('Воткните принтер в это устройство (в планшет через переходник OTG) и нажмите «Тестовая печать». '
              'Android спросит о доступе: отметьте «Использовать по умолчанию» и нажмите «ОК». '
              'Других приложений для печати не нужно.'),
        if (devType == 'system') ...[
          TextField(
            controller: _devNameCtrl,
            decoration: const InputDecoration(labelText: 'Имя принтера в Windows', hintText: 'XP-58'),
          ),
          Align(
            alignment: Alignment.centerLeft,
            child: OutlinedButton.icon(
              onPressed: _pickWindowsPrinter,
              icon: const Icon(Icons.list, size: 18),
              label: const Text('Выбрать из установленных'),
            ),
          ),
        ],
      ],
      SwitchListTile(
        contentPadding: EdgeInsets.zero,
        value: _printHub,
        onChanged: (v) => setState(() {
          _printHub = v;
          if (!v) _devHub = false;
        }),
        title: const Text('Облачная печать'),
        subtitle: const Text('Телефоны официантов без принтера печатают через кассу с принтером — '
            'чек уходит через сервер, даже если телефон в другой сети.'),
      ),
      if (_printHub)
        SwitchListTile(
          contentPadding: EdgeInsets.zero,
          value: _devHub && hasOwn,
          onChanged: hasOwn ? (v) => setState(() => _devHub = v) : null,
          title: const Text('Это устройство печатает за всех'),
          subtitle: Text(hasOwn
              ? 'Включите на кассе, к которой подключён принтер. Держите ZalPOS на ней открытым.'
              : 'Сначала подключите к этому устройству принтер.'),
        ),
    ];
  }

  Future<void> _testPrinter() async {
    setState(() {
      _testing = true;
      _printerResult = null;
    });
    _applyActivePrinter();
    final printer = activeReceiptPrinter;
    if (printer == null) {
      setState(() {
        _testing = false;
        _printerResult = 'Принтер не выбран';
      });
      return;
    }
    try {
      await printTestReceipt(printer);
      var msg = 'Чек отправлен на печать';
      if (kSaasMode && printer is WindowsSystemPrinter) {
        // Windows «принимает» задание, даже когда принтер выключен или стоит
        // не на том порту, — смотрим, ушло ли оно на самом деле.
        String? issue;
        for (var i = 0; i < 4 && issue == null; i++) {
          await Future.delayed(const Duration(seconds: 2));
          issue = await windowsPrinterCheck(printer.name, afterTest: i == 3);
        }
        if (issue != null) msg = 'Windows приняла чек, но принтер не печатает: $issue.';
      }
      if (mounted) setState(() => _printerResult = msg);
    } catch (e) {
      if (mounted) setState(() => _printerResult = 'Ошибка печати: ${humanError(e, lower: true)}');
    } finally {
      if (mounted) setState(() => _testing = false);
    }
  }

  /// Полоска со всеми вариантами кодировки под номерами — какая строка
  /// читается, тот номер и выбирают в списке.
  Future<void> _calibratePrinter() async {
    setState(() {
      _testing = true;
      _printerResult = null;
    });
    _applyActivePrinter();
    final printer = activeReceiptPrinter;
    if (printer == null) {
      setState(() {
        _testing = false;
        _printerResult = 'Принтер не выбран';
      });
      return;
    }
    try {
      await printer.printBytes(await buildEncodingTestBytes());
      if (mounted) {
        setState(() => _printerResult = 'Напечатаны строки 1–${printEncodingOptions.length}. Найдите строку, где '
            'русский текст читается нормально, выберите этот номер в списке «Кодировка», нажмите «Тестовая печать» '
            'и «Сохранить».');
      }
    } catch (e) {
      if (mounted) setState(() => _printerResult = 'Ошибка печати: ${humanError(e, lower: true)}');
    } finally {
      if (mounted) setState(() => _testing = false);
    }
  }

  /// УТМ стоит на этом же моноблоке или на другом компьютере заведения.
  Future<void> _findUtm() async {
    setState(() {
      _testing = true;
      _utmResult = 'Ищем УТМ в сети заведения…';
    });
    List<String> found = const [];
    try {
      found = await EgaisUtmService.find();
    } catch (_) {}
    if (!mounted) return;
    if (found.isEmpty) {
      setState(() {
        _testing = false;
        _utmResult = 'УТМ не найден. Проверьте: Рутокен вставлен, программа УТМ запущена, компьютер в этой же сети, '
            'а Windows не закрывает порт 8080.';
      });
      return;
    }
    _utmHostCtrl.text = found.first;
    await _testUtm();
  }

  Future<void> _testUtm() async {
    setState(() {
      _testing = true;
      _utmResult = null;
    });
    final host = _utmHostCtrl.text.trim();
    if (host.isEmpty) {
      setState(() {
        _testing = false;
        _utmResult = 'Укажите адрес компьютера с УТМ';
      });
      return;
    }
    final service = EgaisUtmService(utmHost: host, fsrarId: _fsrarIdCtrl.text.trim());
    final status = await service.checkConnection();
    List<EgaisIncomingDoc>? docs;
    if (status.ok) {
      try {
        docs = await service.incomingDocuments();
      } catch (_) {}
    }
    if (!mounted) return;
    setState(() {
      _testing = false;
      _utmResult = status.message;
      if (kSaasMode && _fsrarIdCtrl.text.trim().isEmpty && status.fsrarId.isNotEmpty) {
        _fsrarIdCtrl.text = status.fsrarId;
        _utmResult = '${status.message} ФСРАР ИД взяли с ключа.';
      }
      _egaisDocs = docs;
    });
  }

  Future<void> _testKassa() async {
    setState(() {
      _testing = true;
      _kassaResult = null;
    });
    _applyActiveKassa();
    final local = kassaService;
    if (local is KassaStatusCheck) {
      // Регистратору не шлём тестовый чек — он был бы настоящим
      // фискальным документом. Спрашиваем только состояние.
      final status = (await local.checkStatus()).full;
      if (!mounted) return;
      setState(() {
        _testing = false;
        _kassaResult = status;
      });
      return;
    }
    if (!kassaService.isAvailable) {
      setState(() {
        _testing = false;
        _kassaResult = _kassaType == 'orange_data'
            ? 'Заполните ИНН, клиентский сертификат и его ключ'
            : 'Заполните логин, пароль, group code и ИНН';
      });
      return;
    }
    final result = await kassaService.sendReceipt(FiscalReceipt(
      receiptId: 'test-${DateTime.now().millisecondsSinceEpoch}',
      items: const [FiscalReceiptItem(name: 'Тестовая позиция', price: 1, quantity: 1)],
      payments: const [FiscalPayment('cash', 1)],
    ));
    if (!mounted) return;
    setState(() {
      _testing = false;
      _kassaResult =
          result.success ? 'Чек принят, ФД: ${result.fiscalDocumentNumber ?? '—'}' : 'Ошибка: ${result.errorMessage}';
    });
  }

  /// Какие поля показывать под выбранным провайдером терминала — у каждого
  /// банка свои названия учётных данных, а у ручного терминала их нет
  /// вовсе. null/null — полей не показываем.
  ({String? first, String? second}) _terminalFields(TerminalProvider p) {
    switch (p) {
      case TerminalProvider.manual:
      case TerminalProvider.onlineQr:
      case TerminalProvider.cli:
      case TerminalProvider.network:
      case TerminalProvider.phone:
        return (first: null, second: null);
      case TerminalProvider.tinkoffSbp:
        return (first: 'TerminalKey', second: 'Пароль терминала');
      case TerminalProvider.sberUpos:
        return (first: r'Папка UPOS с sb_pilot.exe (пусто — C:\sc552)', second: null);
    }
  }

  /// Пробный платёж на 1 ₽ — QR через банк (тестовых сумм в боевом контуре
  /// не бывает, зато рубль не жалко; не оплатили — платёж отменяется).
  /// Ручной терминал ничего не запрашивает у банка — проверять нечего.
  Future<void> _testTerminal() async {
    if (_terminalProvider == TerminalProvider.manual) {
      final names = [for (final id in _terminalBanks) TerminalBank.label(id, other: _terminalBankOtherCtrl.text)];
      setState(() => _terminalTestResult = names.length > 1
          ? '✓ При оплате касса спросит, на каком терминале оплатили (${names.join(', ')}), и запишет банк в чек.'
          : names.length == 1
              ? '✓ При оплате касса спросит, прошла ли оплата на терминале ${names.first}, и запишет банк в чек.'
              : '✓ При оплате касса спросит, прошла ли оплата на терминале. Отметьте банк — он попадёт в чек и отчёт.');
      return;
    }
    if (_terminalProvider == TerminalProvider.onlineQr && !_onlineBankReady) {
      setState(() => _terminalTestResult = 'Ошибка: банк для QR не подключён. Подключите и проверьте его ниже, '
          'в разделе «Онлайн-оплата гостей» — после этого QR заработает.');
      return;
    }
    setState(() {
      _terminalTesting = true;
      _terminalTestResult = null;
    });
    _applyActiveTerminal();
    if (!paymentTerminalService.isAvailable) {
      setState(() {
        _terminalTesting = false;
        _terminalTestResult = _terminalProvider == TerminalProvider.sberUpos
            ? 'Терминал через UPOS подключается к Windows-кассе — проверьте с неё'
            : _terminalProvider == TerminalProvider.cli
                ? (isWindowsApp
                    ? 'Ошибка: укажите путь к программе банка'
                    : 'Терминал по кабелю подключается к Windows-кассе — проверьте с неё')
                : _terminalProvider == TerminalProvider.network
                    ? 'Сначала найдите терминал или впишите его адрес'
                    : _terminalProvider == TerminalProvider.phone
                    ? 'Сначала выберите приложение банка'
                    : 'Заполните логин/пароль терминала';
      });
      return;
    }
    GatewayQrTerminalService.checkId = null;
    final result = await paymentTerminalService.pay(1, context: mounted ? context : null);
    if (!mounted) return;
    setState(() {
      _terminalTesting = false;
      _terminalTestResult =
          result.success ? 'Готово: ${result.operationId ?? 'оплата подтверждена'}' : 'Ошибка: ${result.errorMessage}';
    });
  }

  /// Настройки разделов, с которыми работает касса: поменяли поле — живой
  /// статус прежнего устройства уже не про него.
  Map<String, String> _liveOf = const {};
  Map<String, String> get _fieldsNow => {
        IntegrationHealth.printer:
            '$_printerType|$_btMac|${_networkIpCtrl.text.trim()}|$_devType|${_devNameCtrl.text.trim()}|$_printHub|$_kitchenTickets|${_kitchenIpCtrl.text.trim()}|${_barIpCtrl.text.trim()}|${_hookahIpCtrl.text.trim()}',
        IntegrationHealth.kassa: '$_kassaType',
        IntegrationHealth.terminal: '$_terminalProvider|$_netTid|${_phone?.id}|$_terminalBanks',
        IntegrationHealth.online: _onlineSignature,
        IntegrationHealth.egais: '$_egaisEnabled|${_utmHostCtrl.text.trim()}|${_fsrarIdCtrl.text.trim()}',
        IntegrationHealth.marking: '$_czMode|${_piotUrlCtrl.text.trim()}|${_czTokenCtrl.text.trim()}|$_kassaType',
      };

  LinkState? _live(String id) {
    if (!kSaasMode || kIsWeb) return null;
    if (_liveOf.containsKey(id) && _liveOf[id] != _fieldsNow[id]) return null;
    return IntegrationHealth.of(id);
  }

  void _checkLive() {
    if (!kSaasMode || kIsWeb) return;
    _liveOf = _fieldsNow;
    unawaited(IntegrationHealth.check());
  }

  void _liveChanged() {
    if (mounted) setState(() {});
  }

  /// Отвечает ли компьютер с ТС ПИоТ: null — ещё не спрашивали. Раньше
  /// «Честный знак» светился зелёным от одного вписанного адреса.
  bool? _piotAlive;
  Future<void> _pingPiot() async {
    final p = kSaasMode ? piotFromSettings(_piotSettings) : null;
    if (p == null || kIsWeb) return;
    final ok = await p.alive();
    if (mounted) setState(() => _piotAlive = ok);
  }

  /// Проверяет один код через реальный метод `codes/check` выбранного
  /// контура «Честного знака» — удобно, чтобы прямо из настроек убедиться,
  /// что токен и контур подобраны верно, до того как проверка заработает
  /// на кассе при сканировании.
  Future<void> _testChestnyZnak() async {
    final code = _czTestCodeCtrl.text.trim();
    if (code.isEmpty) {
      setState(() => _czTestResult = 'Вставьте отсканированный код для проверки');
      return;
    }
    final piot = kSaasMode ? piotFromSettings(_piotSettings) : null;
    final token = _czTokenCtrl.text.trim();
    if (piot == null && token.isEmpty) {
      setState(() => _czTestResult = 'Укажите токен «Честного знака»');
      return;
    }
    setState(() {
      _czTesting = true;
      _czTestResult = null;
    });
    try {
      final results = piot != null
          ? await piot.checkCodes([code])
          : await ChestnyZnakApiService(token: token, isPilot: _czCircuit != 'prod').checkCodes([code]);
      if (!mounted) return;
      if (results.isEmpty) {
        setState(() => _czTestResult = 'Пустой ответ от «Честного знака»');
      } else {
        final r = results.first;
        final via = piot != null ? 'ТС ПИоТ: ' : '';
        final off = r.offline ? ' (проверено без связи, по локальному модулю)' : '';
        setState(() => _czTestResult = !r.valid
            ? '$via${r.errorMessage ?? 'Код не найден в системе (возможна подделка)'}$off'
            : r.alreadyRetired
                ? '$via' 'Код найден, но уже выведен из оборота ранее$off'
                : '$via'
                    'Код найден и не продан — можно продавать$off${r.reqId.isNotEmpty ? '\nИдентификатор проверки для чека: ${r.reqId}' : ''}');
      }
    } catch (e) {
      if (mounted) setState(() => _czTestResult = 'Ошибка: ${humanError(e, lower: true)}');
    } finally {
      if (mounted) setState(() => _czTesting = false);
    }
  }

  /// Открывает камеру и подставляет отсканированный код в поле проверки —
  /// чтобы не набирать длинную строку DataMatrix руками. HID-сканер тоже
  /// работает сразу в это поле (можно просто кликнуть в поле и отсканировать
  /// "пистолетом" — он печатает как клавиатура), кнопка нужна именно для
  /// сканирования камерой телефона/планшета.
  Future<void> _scanTestCode() async {
    final code = await showCompactCameraScanner(context, title: 'Сканирование кода');
    if (code != null && mounted) {
      setState(() => _czTestCodeCtrl.text = code);
    }
  }

  void _showSnack(String text) {
    if (!mounted) return;
    ScaffoldMessenger.of(context).showSnackBar(SnackBar(content: Text(text)));
  }

  @override
  void dispose() {
    IntegrationHealth.states.removeListener(_liveChanged);
    for (final c in _aggCommissionCtrl.values) {
      c.dispose();
    }
    _aggNameCtrl.dispose();
    _onlineLoginCtrl.dispose();
    _onlinePasswordCtrl.dispose();
    _onlinePassword2Ctrl.dispose();
    _onlineUrlCtrl.dispose();
    _kitchenIpCtrl.dispose();
    _barIpCtrl.dispose();
    _hookahIpCtrl.dispose();
    _networkIpCtrl.dispose();
    _utmHostCtrl.dispose();
    _fsrarIdCtrl.dispose();
    _kassaBaseUrlCtrl.dispose();
    _kassaOrangeKeyPassCtrl.dispose();
    _kassaOrangeSignKeyPemCtrl.dispose();
    _kassaOrangeCaPemCtrl.dispose();
    _kassaGroupCodeCtrl.dispose();
    _kassaLoginCtrl.dispose();
    _kassaPasswordCtrl.dispose();
    _kassaInnCtrl.dispose();
    _kassaEmailCtrl.dispose();
    _kassaPaymentAddressCtrl.dispose();
    _kassaCashierCtrl.dispose();
    _kassaCashierInnCtrl.dispose();
    _kassaDeviceCtrl.dispose();
    _kassaOrangeKeyNameCtrl.dispose();
    _kassaOrangeCertPemCtrl.dispose();
    _kassaOrangeKeyPemCtrl.dispose();
    _czTokenCtrl.dispose();
    _piotUrlCtrl.dispose();
    _piotIdCtrl.dispose();
    _piotTokenCtrl.dispose();
    _piotLoginCtrl.dispose();
    _piotPassCtrl.dispose();
    _czTestCodeCtrl.dispose();
    _terminalLoginCtrl.dispose();
    _terminalBankOtherCtrl.dispose();
    _phoneNameCtrl.dispose();
    _phoneLinkCtrl.dispose();
    _netCtrl.dispose();
    _cliExeCtrl.dispose();
    _cliArgsCtrl.dispose();
    _cliResultCtrl.dispose();
    _cliApproveCtrl.dispose();
    _terminalPasswordCtrl.dispose();
    _scroll.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    if (_loadError != null) {
      return LoadFailedScaffold(
        title: 'Интеграции',
        error: _loadError!,
        onRetry: () {
          setState(() => _loadError = null);
          _load();
        },
      );
    }
    if (_loading) {
      return const Scaffold(body: Center(child: CircularProgressIndicator()));
    }
    return Scaffold(
      appBar: AppBar(title: const Text('Интеграции')),
      body: CenteredBody(
        maxWidth: Breakpoints.form,
        child: ListView(
          controller: _scroll,
          padding: const EdgeInsets.fromLTRB(16, 12, 16, 24),
          children: [
            const Padding(
              padding: EdgeInsets.only(bottom: 12),
              child: _Hint('Нажмите на раздел, чтобы открыть настройки. Они общие для всех касс заведения.'),
            ),
            if (kIsWeb)
              const Padding(
                padding: EdgeInsets.only(bottom: 12),
                child: _Hint('Принтеры, онлайн-кассу, терминал, весы, ящик, ЕГАИС и «Честный ЗНАК» подключают на кассе с Android или '
                    'Windows. Айфон работает с ними через неё, поэтому она должна быть включена.'),
              ),
            if (kSaasMode && !kIsWeb) _hardwareTile(),
            // Пришли из «Подключения оборудования» за одним разделом — он
            // первый и уже открыт.
            if (_focus.isNotEmpty) KeyedSubtree(key: ValueKey('focus-$_focus'), child: _sectionOf(_focus)),
            if (_focus != 'printer' && !kIsWeb) _printerSection(),
            if (kSaasMode && !kIsWeb) _scaleTile(),
            if (kSaasMode && !kIsWeb) _drawerTile(),
            if (UiScale.supported) _uiScaleTile(),
            if (WinTouchKeyboard.supported) _oskTile(),
            if (_focus != 'kassa' && !kIsWeb) _kassaSection(),
            if (_focus != 'terminal' && !kIsWeb) _terminalSection(),
            _onlinePaySection(),
            _aggregatorSection(),
            if (_focus != 'egais' && !kIsWeb) _egaisSection(),
            if (_focus != 'marking' && !kIsWeb) _czSection(),
          ],
        ),
      ),
      bottomNavigationBar: SafeArea(
        child: Padding(
          padding: const EdgeInsets.fromLTRB(16, 8, 16, 12),
          child: Center(
            heightFactor: 1,
            child: ConstrainedBox(
              constraints: const BoxConstraints(maxWidth: Breakpoints.form - 32),
              child: SizedBox(
                width: double.infinity,
                child: FilledButton(
                  onPressed: _save,
                  child: const Padding(
                    padding: EdgeInsets.symmetric(vertical: 12),
                    child: Text('Сохранить'),
                  ),
                ),
              ),
            ),
          ),
        ),
      ),
    );
  }

  Widget _sectionOf(String id) => switch (id) {
        'kassa' => _kassaSection(),
        'terminal' => _terminalSection(),
        'egais' => _egaisSection(),
        'marking' => _czSection(),
        _ => _printerSection(),
      };

  /// Всё оборудование одним списком: что подключено, что проверено (SaaS).
  Widget _hardwareTile() => Padding(
        padding: const EdgeInsets.only(bottom: 12),
        child: Material(
          color: AppColors.surface,
          clipBehavior: Clip.antiAlias,
          shape: RoundedRectangleBorder(
            borderRadius: BorderRadius.circular(20),
            side: BorderSide(color: AppColors.accent.withValues(alpha: 0.5)),
          ),
          child: ListTile(
            key: const ValueKey('hardware-tile'),
            contentPadding: const EdgeInsets.symmetric(horizontal: 14, vertical: 6),
            horizontalTitleGap: 12,
            leading: const _SectionIcon(Icons.checklist_rounded),
            title: const Text('Подключение оборудования', style: TextStyle(fontSize: 16, fontWeight: FontWeight.w600)),
            subtitle: const Text('По шагам, с проверкой: принтер, ящик, касса, сканер, весы'),
            trailing: const Icon(Icons.chevron_right),
            onTap: () async {
              // Проверяем то, что сейчас вписано, — даже если ещё не сохранили.
              _applyActivePrinter();
              _applyActiveKassa();
              _applyActiveTerminal();
              _applyActiveEgais();
              _applyActiveChestnyZnak();
              final id = await Navigator.of(context)
                  .push<String>(MaterialPageRoute(builder: (_) => HardwareScreen(egaisOn: _egaisEnabled)));
              if (!mounted) return;
              setState(() => _focus = id ?? '');
              if (id != null && _scroll.hasClients) _scroll.jumpTo(0);
            },
          ),
        ),
      );

  /// Размер кнопок и текста на этом компьютере (SaaS, Windows).
  Widget _uiScaleTile() => Padding(
        padding: const EdgeInsets.only(bottom: 12),
        child: Material(
          color: AppColors.surface,
          clipBehavior: Clip.antiAlias,
          shape: RoundedRectangleBorder(
            borderRadius: BorderRadius.circular(18),
            side: BorderSide(color: AppColors.border),
          ),
          child: Padding(
            padding: const EdgeInsets.fromLTRB(16, 12, 16, 12),
            child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
              const Row(children: [
                Icon(Icons.zoom_in),
                SizedBox(width: 12),
                Expanded(child: Text('Размер кнопок и текста', style: TextStyle(fontWeight: FontWeight.w700))),
              ]),
              const SizedBox(height: 4),
              const Text('На этом компьютере. Если на моноблоке всё мелко и трудно попасть пальцем — выберите крупнее.'),
              const SizedBox(height: 8),
              Wrap(spacing: 8, runSpacing: 8, children: [
                for (final o in UiScale.options.entries)
                  ChoiceChip(
                    key: ValueKey('ui-scale-${o.key}'),
                    label: Text(o.value),
                    selected: UiScale.value.value == o.key,
                    onSelected: (_) async {
                      await UiScale.set(o.key);
                      if (mounted) setState(() {});
                    },
                  ),
              ]),
            ]),
          ),
        ),
      );

  /// Экранная клавиатура Windows на этом устройстве (SaaS, Windows).
  Widget _oskTile() => Padding(
        padding: const EdgeInsets.only(bottom: 12),
        child: Material(
          color: AppColors.surface,
          clipBehavior: Clip.antiAlias,
          shape: RoundedRectangleBorder(
            borderRadius: BorderRadius.circular(18),
            side: BorderSide(color: AppColors.border),
          ),
          child: Padding(
            padding: const EdgeInsets.fromLTRB(16, 12, 16, 12),
            child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
              const Row(children: [
                Icon(Icons.keyboard_outlined),
                SizedBox(width: 12),
                Expanded(child: Text('Экранная клавиатура', style: TextStyle(fontWeight: FontWeight.w700))),
              ]),
              const SizedBox(height: 4),
              const Text(
                  'Для сенсорного моноблока без клавиатуры: нажали на поле ввода — открылась клавиатура Windows. '
                  'Если экран не открывает её касанием, выберите «При любом поле ввода».'),
              const SizedBox(height: 8),
              SegmentedButton<String>(
                key: const Key('osk-mode'),
                segments: const [
                  ButtonSegment(value: 'auto', label: Text('По касанию')),
                  ButtonSegment(value: 'always', label: Text('При любом поле ввода')),
                  ButtonSegment(value: 'off', label: Text('Выключена')),
                ],
                selected: {WinTouchKeyboard.mode},
                onSelectionChanged: (v) async {
                  await WinTouchKeyboard.setMode(v.first);
                  if (mounted) setState(() {});
                },
              ),
            ]),
          ),
        ),
      );

  /// Денежный ящик (SaaS): подключить и проверить.
  Widget _drawerTile() => Padding(
        padding: const EdgeInsets.only(bottom: 12),
        child: Material(
          color: AppColors.surface,
          clipBehavior: Clip.antiAlias,
          shape: RoundedRectangleBorder(
            borderRadius: BorderRadius.circular(20),
            side: BorderSide(color: AppColors.border),
          ),
          child: ListTile(
            key: const ValueKey('drawer-tile'),
            contentPadding: const EdgeInsets.symmetric(horizontal: 14, vertical: 6),
            horizontalTitleGap: 12,
            leading: const _SectionIcon(Icons.point_of_sale),
            title: const Text('Денежный ящик', style: TextStyle(fontSize: 16, fontWeight: FontWeight.w600)),
            subtitle: _liveText(IntegrationHealth.drawer, drawerOnCash ? 'Открывается при оплате наличными' : 'Не подключён, подключить и проверить'),
            trailing: const Icon(Icons.chevron_right),
            onTap: () async {
              _applyActivePrinter();
              await Navigator.of(context).push(MaterialPageRoute(builder: (_) => const CashDrawerSettingsScreen()));
              _checkLive();
              if (mounted) setState(() {});
            },
          ),
        ),
      );

  Widget _liveText(String id, String setting) {
    final s = id.isEmpty ? null : _live(id);
    return s == null || s.link == Link.off ? Text(setting) : Text(s.text, style: TextStyle(color: linkColor(s.link)));
  }

  /// Весы этого устройства (SaaS) — для товара на вес.
  Widget _scaleTile() => Padding(
        padding: const EdgeInsets.only(bottom: 12),
        child: Material(
          color: AppColors.surface,
          clipBehavior: Clip.antiAlias,
          shape: RoundedRectangleBorder(
            borderRadius: BorderRadius.circular(20),
            side: BorderSide(color: AppColors.border),
          ),
          child: ListTile(
            contentPadding: const EdgeInsets.symmetric(horizontal: 14, vertical: 6),
            horizontalTitleGap: 12,
            leading: const _SectionIcon(Icons.scale_outlined),
            title: const Text('Весы', style: TextStyle(fontSize: 16, fontWeight: FontWeight.w600)),
            subtitle: _liveText(ScalePrefs.configured ? IntegrationHealth.scale : '', switch (ScalePrefs.type) {
              'massak' => '«Масса-К» · ${ScalePrefs.host}',
              'tcp' => 'Весы по сети · ${ScalePrefs.host}:${ScalePrefs.port}',
              'com' => 'COM-порт · ${ScalePrefs.com}',
              _ => 'Для товара на вес · на этом устройстве',
            }),
            trailing: const Icon(Icons.chevron_right),
            onTap: () async {
              await Navigator.of(context).push(MaterialPageRoute(builder: (_) => const ScaleSettingsScreen()));
              _checkLive();
              if (mounted) setState(() {});
            },
          ),
        ),
      );

  Widget _printerSection() {
    final ip = _networkIpCtrl.text.trim();
    return _Section(
      open: _focus == 'printer',
      icon: Icons.print_outlined,
      title: 'Чековый принтер',
        live: _live(IntegrationHealth.printer),
      status: switch (_printerType) {
        'bluetooth' => _btMac.isEmpty ? 'Bluetooth · устройство не выбрано' : 'Bluetooth · $_btMac',
        'network' => 'Wi-Fi / LAN · ${ip.isEmpty ? 'IP не указан' : ip}',
        _ => 'Не подключён',
      },
      active: _printerType != 'none',
      children: [
        const _Hint('Печатает предчек и бегунки — это не фискальный чек. '
            'Чек по 54-ФЗ — в разделе «Онлайн-касса».'),
        // На Windows Bluetooth нет: print_bluetooth_thermal там работает
        // через BLE, а дешёвые принтеры — через classic SPP, и
        // «подключённый» принтер не печатал бы.
        _Choice<String>(
          value: _printerType,
          options: [
            const _Opt('none', 'Не подключён'),
            if (!isWindowsApp) _Opt('bluetooth', 'Bluetooth', _btMac.isEmpty ? 'Устройство не выбрано' : _btMac),
            const _Opt('network', 'Wi-Fi / LAN', 'Сетевой принтер, порт 9100'),
          ],
          onChanged: (v) => setState(() => _printerType = v),
        ),
        if (_printerType == 'bluetooth' && !isWindowsApp)
          OutlinedButton.icon(
            onPressed: _pickBluetoothDevice,
            icon: const Icon(Icons.bluetooth_searching, size: 18),
            label: const Text('Выбрать устройство'),
          ),
        if (_printerType == 'network')
          TextField(
            controller: _networkIpCtrl,
            onChanged: (_) => setState(() {}),
            decoration: InputDecoration(
              labelText: 'IP-адрес принтера',
              hintText: '192.168.1.100',
              suffixIcon: kSaasMode && !kIsWeb ? _findButton(_networkIpCtrl) : null,
            ),
          ),
        if (kSaasMode) ..._saasPrinterExtras(),
        if (_hookah)
          SwitchListTile(
            contentPadding: EdgeInsets.zero,
            value: _splitHookah,
            onChanged: (v) => setState(() => _splitHookah = v),
            title: const Text('Кальяны — отдельным чеком'),
            subtitle: const Text('Два чека: «Кальяны» и «Кухня и бар». Кассир может переключить при оплате. '
                'Что считается кальяном — по категории в «Меню».'),
          ),
        SwitchListTile(
          contentPadding: EdgeInsets.zero,
          value: _kitchenTickets,
          onChanged: (v) => setState(() => _kitchenTickets = v),
          title: const Text('Бегунки на кухню и бар'),
          subtitle: Text('Кнопка «На кухню» в счёте печатает новые позиции отдельно '
              '${_hookah ? 'для кухни, бара и кальянов' : 'для кухни и бара'}. '
              'Не нужны, если на кухне есть экран «Кухня и бар».'),
        ),
        if (kSaasMode)
          SwitchListTile(
            key: const ValueKey('kitchen-by-button'),
            contentPadding: EdgeInsets.zero,
            value: _kitchenByButton,
            onChanged: (v) => setState(() => _kitchenByButton = v),
            title: const Text('В цеха — только по кнопке официанта'),
            subtitle: Text('Официант набирает заказ, проверяет и нажимает кнопку отправки («На кухню», «В бар»'
                '${_hookah ? ', «Кальянщику»' : ''}): только тогда позиции видит нужный цех и его принтер печатает бон. До этого позицию '
                'можно убрать без отмены.'),
          ),
        if (_kitchenTickets) ...[
          if (!(kSaasMode && _kitchenByButton))
            SwitchListTile(
              contentPadding: EdgeInsets.zero,
              value: _kitchenAuto,
              onChanged: (v) => setState(() => _kitchenAuto = v),
              title: const Text('Отправлять сразу'),
              subtitle: const Text('Бегунок печатается сам, когда официант вернулся из меню в счёт.'),
            ),
          TextField(
            controller: _kitchenIpCtrl,
            decoration: InputDecoration(
              suffixIcon: kSaasMode && !kIsWeb ? _findButton(_kitchenIpCtrl) : null,
              labelText: 'Принтер кухни — IP (необязательно)',
              hintText: '192.168.1.101',
              helperText: 'Пусто — бегунки кухни печатает чековый принтер',
              helperMaxLines: 2,
            ),
          ),
          TextField(
            controller: _barIpCtrl,
            decoration: InputDecoration(
              suffixIcon: kSaasMode && !kIsWeb ? _findButton(_barIpCtrl) : null,
              labelText: 'Принтер бара — IP (необязательно)',
              hintText: '192.168.1.102',
              helperText: 'Пусто — печатает чековый принтер',
              helperMaxLines: 2,
            ),
          ),
          if (_hookah)
            TextField(
              controller: _hookahIpCtrl,
              decoration: InputDecoration(
                suffixIcon: kSaasMode && !kIsWeb ? _findButton(_hookahIpCtrl) : null,
                labelText: 'Принтер кальянщика — IP (необязательно)',
                hintText: '192.168.1.103',
                helperText: 'Пусто — кальяны печатает принтер бара',
                helperMaxLines: 2,
              ),
            ),
          Padding(
            padding: const EdgeInsets.only(top: 6),
            child: Text(
              'Чеки гостям печатает чековый принтер выше — его ставят в зале. Что куда уходит, решает '
              'категория блюда в «Меню»: ${_hookah ? 'кухня, бар или кальяны' : 'кухня или бар'}.',
              style: const TextStyle(fontSize: 12.5),
            ),
          ),
          Align(
            alignment: Alignment.centerLeft,
            child: OutlinedButton.icon(
              onPressed: _testing ? null : _testStations,
              icon: const Icon(Icons.receipt_long, size: 18),
              label: const Text('Проверить принтеры цехов'),
            ),
          ),
        ],
        OutlinedButton.icon(
          onPressed: _testing ? null : _testPrinter,
          icon: const Icon(Icons.print),
          label: const Text('Тестовая печать'),
        ),
        if (_printerResult != null) _Result(_printerResult!),
      ],
    );
  }

  static const _kassaNames = {
    'atol_local': 'АТОЛ в заведении',
    'atol_cloud': 'Облачная · АТОЛ Онлайн',
    'orange_data': 'Облачная · OrangeData',
    'kkmserver': 'В заведении · kkmserver',
    'cloudkassir': 'Облачная · CloudKassir',
    'dreamkas': 'Дримкас · через кабинет',
    'evotor': 'Эвотор · встроенная касса',
  };

  Widget _kassaSection() => _Section(
        open: _focus == 'kassa',
        icon: Icons.receipt_long_outlined,
        title: 'Онлайн-касса (54-ФЗ)',
        live: _live(IntegrationHealth.kassa),
        status: _kassaNames[_kassaType] ?? 'Не подключена',
        active: _kassaType != 'none',
        children: [
          const _Hint('Чек по 54-ФЗ нужен при каждой оплате: нужны договор с ОФД и ККТ, '
              'зарегистрированная в налоговой. Пока касса не подключена, пробивайте чеки на своей ККТ.'),
          _Choice<String>(
            value: _kassaType,
            options: const [
              _Opt('none', 'Не подключена', 'Чек пробиваете на своей ККТ отдельно'),
              _Opt('atol_local', 'Регистратор АТОЛ в заведении',
                  'Работает без интернета: «Веб-сервер ККТ» из драйвера АТОЛ 10 в локальной сети'),
              _Opt('atol_cloud', 'Облачная касса — АТОЛ Онлайн',
                  'Тот же протокол у Ferma, OFD.ru и других — со своим адресом API'),
              _Opt('orange_data', 'Облачная касса — OrangeData', 'ФФД 1.2, подходит для маркированных товаров'),
              if (kSaasMode) ...const [
                _Opt('kkmserver', 'ШТРИХ-М, РР-Электро, Дримкас-Ф, Эвотор — через kkmserver',
                    'Регистратор в заведении через программу kkmserver на компьютере; работает без интернета'),
                _Opt('cloudkassir', 'Облачная касса — CloudKassir', 'Касса в облаке CloudPayments, ФФД 1.2'),
                _Opt('dreamkas', 'Касса Дримкас через Кабинет Дримкас',
                    'Чек уходит в облако Дримкас, касса печатает его сама'),
                _Opt('evotor', 'Эвотор — встроенная касса',
                    'Касса ZalPOS стоит на самом смарт-терминале Эвотор; чек пробивает его ККТ, работает без интернета'),
              ],
            ],
            onChanged: (v) => setState(() => _kassaType = v),
          ),
          if (_kassaType == 'atol_local') ...[
            TextField(
              controller: _kassaBaseUrlCtrl,
              decoration: const InputDecoration(
                labelText: 'Адрес веб-сервера АТОЛ',
                hintText: '192.168.1.50',
                helperText: 'IP компьютера или смарт-кассы с драйвером АТОЛ; порт по умолчанию 16732',
                helperMaxLines: 2,
              ),
            ),
            const _Label('Формат документов'),
            _Choice<String>(
              compact: true,
              value: _kassaApiVersion,
              options: const [_Opt('v5', 'ФФД 1.2 — рекомендуется'), _Opt('v4', 'ФФД 1.05')],
              onChanged: (v) => setState(() => _kassaApiVersion = v),
            ),
            TextField(
              controller: _kassaCashierCtrl,
              decoration: const InputDecoration(
                labelText: 'Кассир в чеке (необязательно)',
                helperText: 'Пусто — кассир из настроек регистратора',
              ),
            ),
            TextField(
              controller: _kassaCashierInnCtrl,
              decoration: const InputDecoration(labelText: 'ИНН кассира (необязательно)'),
              keyboardType: TextInputType.number,
            ),
          ],
          if (_kassaType == 'evotor')
            const _Hint('Касса ZalPOS должна стоять на самом терминале Эвотор (из Эвотор.Маркета). Чек продажи и '
                'возврата пробивает встроенная касса Эвотора, Z-отчёт закрывает её смену. На Эвоторе должен быть '
                'вход сотрудника, смена открыта не дольше 24 часов. Нажмите «Проверить связь с регистратором».'),
          if (_kassaType == 'kkmserver') ...[
            const _Hint('Поставьте kkmserver (kkmserver.ru) на компьютер в зале и подключите в нём регистратор: '
                'ШТРИХ-М, РР-Электро, Дримкас-Ф, Эвотор, Меркурий и другие. Касса шлёт чеки на этот компьютер по Wi-Fi '
                'заведения — интернет для печати не нужен.'),
            TextField(
              controller: _kassaBaseUrlCtrl,
              decoration: const InputDecoration(
                labelText: 'Адрес kkmserver',
                hintText: '192.168.1.20',
                helperText: 'IP компьютера с kkmserver; порт по умолчанию 5893',
                helperMaxLines: 2,
              ),
            ),
            TextField(
                controller: _kassaLoginCtrl,
                decoration: const InputDecoration(labelText: 'Логин kkmserver (если задан)')),
            TextField(
              controller: _kassaPasswordCtrl,
              decoration: const InputDecoration(labelText: 'Пароль kkmserver (если задан)'),
              obscureText: true,
            ),
            TextField(
              controller: _kassaDeviceCtrl,
              decoration: const InputDecoration(
                labelText: 'Номер устройства в kkmserver (необязательно)',
                helperText: 'Пусто или 0 — первое устройство',
              ),
              keyboardType: TextInputType.number,
            ),
            TextField(
              controller: _kassaCashierCtrl,
              decoration: const InputDecoration(
                labelText: 'Кассир в чеке (необязательно)',
                helperText: 'Пусто — кто провёл расчёт',
              ),
            ),
            TextField(
              controller: _kassaCashierInnCtrl,
              decoration: const InputDecoration(labelText: 'ИНН кассира (необязательно)'),
              keyboardType: TextInputType.number,
            ),
          ],
          if (_kassaType == 'cloudkassir') ...[
            TextField(controller: _kassaLoginCtrl, decoration: const InputDecoration(labelText: 'Public ID')),
            TextField(
              controller: _kassaPasswordCtrl,
              decoration: const InputDecoration(
                labelText: 'Пароль для API',
                helperText: 'Личный кабинет CloudKassir → Настройки → Доступ к API',
                helperMaxLines: 2,
              ),
              obscureText: true,
            ),
          ],
          if (_kassaType == 'dreamkas') ...[
            const _Hint('Касса Дримкас должна быть подключена к Кабинету Дримкас. Чеки аванса, предоплаты и в долг '
                'пробивайте на самой кассе.'),
            TextField(
              controller: _kassaPasswordCtrl,
              decoration: const InputDecoration(
                labelText: 'Токен Кабинета Дримкас',
                helperText: 'Кабинет Дримкас → Настройки → Токен для API',
                helperMaxLines: 2,
              ),
              obscureText: true,
            ),
            TextField(
              controller: _kassaDeviceCtrl,
              decoration: const InputDecoration(
                labelText: 'Номер кассы в кабинете',
                helperText: 'Кабинет Дримкас → Кассы → номер (ID) кассы',
              ),
              keyboardType: TextInputType.number,
            ),
          ],
          if (_kassaType == 'atol_cloud') ...[
            TextField(
              controller: _kassaBaseUrlCtrl,
              decoration: const InputDecoration(
                labelText: 'Адрес API провайдера (необязательно)',
                hintText: 'https://online.atol.ru',
                helperText: 'Пусто — АТОЛ Онлайн. Тестовый контур: https://testonline.atol.ru',
                helperMaxLines: 2,
              ),
            ),
            TextField(controller: _kassaGroupCodeCtrl, decoration: const InputDecoration(labelText: 'Group code')),
            TextField(controller: _kassaLoginCtrl, decoration: const InputDecoration(labelText: 'Логин')),
            TextField(
              controller: _kassaPasswordCtrl,
              decoration: const InputDecoration(labelText: 'Пароль'),
              obscureText: true,
            ),
            const _Label('Протокол'),
            _Choice<String>(
              compact: true,
              value: _kassaApiVersion,
              options: const [_Opt('v5', 'v5 · ФФД 1.2 — рекомендуется'), _Opt('v4', 'v4 · ФФД 1.05')],
              onChanged: (v) => setState(() => _kassaApiVersion = v),
            ),
            TextField(
              controller: _kassaEmailCtrl,
              decoration: const InputDecoration(
                labelText: 'E-mail продавца (для чека)',
                helperText: 'Если гость не оставил контакт, электронный чек уйдёт на этот адрес',
                helperMaxLines: 2,
              ),
            ),
            TextField(
              controller: _kassaPaymentAddressCtrl,
              decoration: const InputDecoration(labelText: 'Место расчётов', hintText: 'г. Москва, ул. …'),
            ),
          ],
          if (_kassaType == 'orange_data') ...[
            TextField(
              controller: _kassaBaseUrlCtrl,
              decoration: const InputDecoration(
                labelText: 'Адрес API (необязательно)',
                hintText: OrangeDataKassaService.defaultBaseUrl,
                helperText: 'Пусто — боевой контур. Тестовый: ${OrangeDataKassaService.testBaseUrl}',
                helperMaxLines: 2,
              ),
            ),
            TextField(
              controller: _kassaGroupCodeCtrl,
              decoration: const InputDecoration(labelText: 'Группа устройств (group)'),
            ),
            TextField(
              controller: _kassaOrangeKeyNameCtrl,
              decoration: const InputDecoration(labelText: 'Имя ключа подписи (key, необязательно)'),
            ),
            TextField(
              controller: _kassaOrangeCertPemCtrl,
              decoration: const InputDecoration(labelText: 'Клиентский сертификат (client.crt)'),
              maxLines: 4,
            ),
            TextField(
              controller: _kassaOrangeKeyPemCtrl,
              decoration: const InputDecoration(labelText: 'Ключ сертификата (client.key)'),
              maxLines: 4,
            ),
            TextField(
              controller: _kassaOrangeKeyPassCtrl,
              decoration: const InputDecoration(labelText: 'Пароль ключа сертификата (если есть)'),
              obscureText: true,
            ),
            TextField(
              controller: _kassaOrangeSignKeyPemCtrl,
              decoration: const InputDecoration(
                labelText: 'Ключ подписи запросов (private_key.pem)',
                helperText: 'Отдельный от client.key; его открытую часть загружают в ЛК OrangeData',
                helperMaxLines: 2,
              ),
              maxLines: 4,
            ),
            TextField(
              controller: _kassaOrangeCaPemCtrl,
              decoration: const InputDecoration(labelText: 'Корневой сертификат OrangeData (cacert.pem)'),
              maxLines: 4,
            ),
          ],
          if (_kassaType != 'none') ...[
            if (const ['atol_cloud', 'orange_data', 'cloudkassir'].contains(_kassaType))
              TextField(controller: _kassaInnCtrl, decoration: const InputDecoration(labelText: 'ИНН организации')),
            const _Label('Система налогообложения'),
            _Choice<String>(
              compact: true,
              value: _kassaSno,
              options: [
                const _Opt('osn', 'ОСН'),
                const _Opt('usn_income', 'УСН доход'),
                const _Opt('usn_income_outcome', 'УСН доход − расход'),
                // Отменён с 2021 года: виден только там, где его когда-то выбрали.
                if (_kassaSno == 'envd') const _Opt('envd', 'ЕНВД (отменён)'),
                const _Opt('esn', 'ЕСХН'),
                const _Opt('patent', 'Патент'),
              ],
              onChanged: (v) => setState(() => _kassaSno = v),
            ),
            const _Label('Ставка НДС по умолчанию — для позиций меню без своей ставки'),
            _Choice<String>(
              compact: true,
              value: _kassaVat,
              options: [for (final v in FiscalVatRate.values) _Opt(v.id, v.label)],
              onChanged: (v) => setState(() => _kassaVat = v),
            ),
            if (kSaasMode)
              SwitchListTile(
                key: const Key('kassa-bill-first'),
                contentPadding: EdgeInsets.zero,
                value: _billFirst,
                onChanged: (v) => setState(() => _billFirst = v),
                title: const Text('Кассовый чек до оплаты'),
                subtitle: const Text('С 1 марта 2025 года общепит выдаёт гостю кассовый чек до расчёта (54-ФЗ, ст. 1.2, '
                    'п. 5.11), предчек его не заменяет. В оплате появится «Чек гостю», а «Оплатить» сначала пробивает чек, '
                    'потом берёт деньги. Гость поменял блюда или способ оплаты — касса исправит чек сама.'),
              ),
            if (kSaasMode)
              SwitchListTile(
                contentPadding: EdgeInsets.zero,
                value: _deliveryAutoFiscal,
                onChanged: (v) => setState(() => _deliveryAutoFiscal = v),
                title: const Text('Чеки доставки автоматически'),
                subtitle: const Text('Оплата онлайн — чек предоплаты сразу; курьер вручил заказ — чек полного расчёта. '
                    'Гостю чек приходит по телефону. Работает, пока открыта хотя бы одна касса.'),
              ),
            if (kSaasMode)
              ListTile(
                contentPadding: EdgeInsets.zero,
                leading: const Icon(Icons.account_balance_outlined),
                title: const Text('Второе юрлицо'),
                subtitle: Text(kassa2Active
                    ? '${kassa2Name.isEmpty ? 'Включено' : kassa2Name} · ${kassa2Kinds.map(SaleKind.label).join(', ')}'
                    : 'Например, ${_hookah ? 'кальяны' : 'бар'} на другое ИП — чек разделится на две кассы'),
                trailing: const Icon(Icons.chevron_right),
                onTap: () async {
                  await Navigator.of(context).push(MaterialPageRoute(builder: (_) => const SecondLegalEntityScreen()));
                  if (mounted) setState(() {});
                },
              ),
          ],
          OutlinedButton.icon(
            onPressed: _testing ? null : _testKassa,
            icon: const Icon(Icons.receipt_long),
            label: Text(const ['atol_local', 'kkmserver', 'evotor'].contains(_kassaType)
                ? 'Проверить связь с регистратором'
                : const ['cloudkassir', 'dreamkas'].contains(_kassaType)
                    ? 'Проверить подключение'
                    : 'Тестовый чек'),
          ),
          if (_kassaResult != null) _Result(_kassaResult!),
        ],
      );

  /// Банк онлайн-оплаты подключён и подтверждён — без него QR не показать.
  bool get _onlineBankReady =>
      OnlinePayProvider.byId(_onlineProvider) != null && _onlineVerified && _onlineSignature == _onlineSaved;

  /// Какой банк покажет QR на кассе — тот, что подключён к онлайн-оплате.
  String _onlineBankForQr() {
    final p = OnlinePayProvider.byId(_onlineProvider);
    if (p == null) return 'Через банк из «Онлайн-оплаты гостей» — сначала подключите его ниже';
    return 'Через ${_bankName(p)}${_onlineBankReady ? '' : ' — проверьте подключение банка ниже'}';
  }

  String get _terminalBanksText =>
      [for (final id in _terminalBanks) TerminalBank.label(id, other: _terminalBankOtherCtrl.text)].join(', ');

  /// Строка под заголовком раздела: что выбрано и готово ли.
  ({String text, bool ok}) get _terminalStatus {
    switch (_terminalProvider) {
      case TerminalProvider.manual:
        return (text: _terminalBanks.isEmpty ? 'Не связан с кассой' : 'Не связан с кассой: $_terminalBanksText', ok: false);
      case TerminalProvider.onlineQr:
        return _onlineBankReady
            ? (text: 'QR на экране кассы · ${_bankName(OnlinePayProvider.byId(_onlineProvider)!)}', ok: true)
            : (text: 'QR на экране — сначала подключите банк ниже', ok: false);
      case TerminalProvider.phone:
        return _phone == null ? (text: 'В телефоне: выберите приложение', ok: false) : (text: 'В телефоне: ${_phone!.name}', ok: true);
      case TerminalProvider.network:
        return _netTid.isEmpty
            ? (text: 'В сети: терминал ещё не подключён', ok: false)
            : (text: 'Связан с кассой: терминал № $_netTid', ok: _netOk ?? true);
      case TerminalProvider.sberUpos:
        return (text: 'Сбер · UPOS на Windows-кассе', ok: true);
      case TerminalProvider.cli:
        return _cliExeCtrl.text.trim().isEmpty
            ? (text: 'По кабелю — укажите программу банка', ok: false)
            : (text: 'По кабелю${_terminalBanks.isEmpty ? '' : ' · $_terminalBanksText'}', ok: true);
      case TerminalProvider.tinkoffSbp:
        return (text: _terminalProvider.label, ok: true);
    }
  }

  /// Какие терминалы стоят в заведении — несколько можно отметить: касса
  /// спросит при оплате, на каком оплатили, и разложит выручку по банкам.
  Widget _bankPicker({required bool multi}) {
    final ids = [for (final b in TerminalBank.all) b.id, TerminalBank.otherId];
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        _Label(multi ? 'Терминалы каких банков стоят в заведении' : 'Чей терминал'),
        const SizedBox(height: 4),
        _Hint(multi
            ? 'Можно отметить несколько: при оплате касса спросит, на каком терминале оплатили, а в чеке и X-отчёте '
                'выручка будет разложена по банкам — так проще сверить поступления.'
            : 'Банк попадёт в чек и X-отчёт.'),
        const SizedBox(height: 10),
        Wrap(
          spacing: 8,
          runSpacing: 8,
          children: [
            for (final id in ids)
              FilterChip(
                label: Text(TerminalBank.label(id)),
                selected: _terminalBanks.contains(id),
                onSelected: (on) => setState(() {
                  if (!multi) _terminalBanks = on ? [id] : [];
                  if (multi && on) _terminalBanks = [..._terminalBanks, id];
                  if (multi && !on) _terminalBanks = _terminalBanks.where((x) => x != id).toList();
                }),
              ),
          ],
        ),
        if (_terminalBanks.contains(TerminalBank.otherId)) ...[
          const SizedBox(height: 10),
          TextField(
            controller: _terminalBankOtherCtrl,
            onChanged: (_) => setState(() {}),
            decoration: const InputDecoration(labelText: 'Название банка', hintText: 'Например, Хлынов'),
          ),
        ],
      ],
    );
  }

  /// Открыли настройки: отвечает ли подключённый терминал прямо сейчас.
  Future<void> _reachTerminal() async {
    final t = buildTerminalService(_terminalSettings);
    if (t is! NetworkTerminalService || !t.isAvailable) return;
    final ok = await t.reach();
    if (!mounted || _netBusy || _netText.isNotEmpty) return;
    setState(() {
      _netOk = ok;
      if (!ok) _netText = 'По адресу ${_netCtrl.text} никто не отвечает. Включите терминал и проверьте, что он в той же сети, что касса.';
    });
  }

  /// Найти терминал в сети ([search]) или проверить вписанный адрес.
  Future<void> _linkTerminal({bool search = false}) async {
    final address = InpasAddress.parse(_netCtrl.text);
    if (!search && address == null) {
      setState(() {
        _netOk = false;
        _netText = 'Впишите адрес терминала так: 192.168.1.50:27015. Он есть в его меню, в настройках связи с кассой.';
      });
      return;
    }
    setState(() {
      _netBusy = true;
      _netText = search ? 'Ищу терминал в сети заведения…' : 'Проверяю связь…';
      _netOk = null;
    });
    ({InpasLink link, InpasReply reply})? found;
    var many = 0;
    if (search) {
      final all = await InpasLink.scan();
      many = all.length;
      found = all.length < 2 || !mounted ? all.firstOrNull : await _pickTerminal(all);
    } else {
      found = await InpasLink.detect(address!);
    }
    if (!mounted) return;
    if (found == null) {
      setState(() {
        _netBusy = false;
        _netOk = false;
        _netText = many > 1
            ? 'Терминал не выбран.'
            : search
                ? 'Терминал в сети не нашёлся. Он должен быть включён и в той же сети, что эта касса, а банк должен включить на нём связь с кассой по сети (INPAS SmartSale).'
                : 'По этому адресу терминал не отвечает. Проверьте адрес и порт в его меню и что он в той же сети, что касса.';
      });
      return;
    }
    final l = found.link;
    setState(() {
      _netCtrl.text = l.address;
      _netKind = l.kind.name;
      if (l.tid.isNotEmpty) _netTid = l.tid;
      _netText = 'Терминал ответил, проверяю его связь с банком…';
    });
    // Терминал отвечает. Дальше — сам ли он достаёт до банка.
    var bank = '';
    try {
      final r = await l.bank();
      bank = r.outcome == InpasOutcome.approved ? 'Банк на связи.' : 'Банк ответил: ${r[InpasField.text].isEmpty ? 'нет связи' : r[InpasField.text]}.';
    } catch (e) {
      bank = 'Банк пока не отвечает: $e.';
    }
    if (!mounted) return;
    _applyActiveTerminal();
    setState(() {
      _netBusy = false;
      _netOk = true;
      _netText = '${l.kind == InpasKind.connector ? 'Через программу банка на компьютере' : 'Напрямую'}, ${l.address}. $bank '
          'Нажмите «Сохранить» — сумма будет уходить на терминал сама.';
    });
  }

  Future<({InpasLink link, InpasReply reply})?> _pickTerminal(List<({InpasLink link, InpasReply reply})> all) =>
      showDialog<({InpasLink link, InpasReply reply})>(
        context: context,
        builder: (ctx) => SimpleDialog(title: const Text('Какой терминал у этой кассы?'), children: [
          for (final f in all)
            SimpleDialogOption(
              onPressed: () => Navigator.pop(ctx, f),
              child: Padding(
                padding: const EdgeInsets.symmetric(vertical: 8),
                child: Text('${f.link.tid.isEmpty ? 'Терминал' : '№ ${f.link.tid}'}, ${f.link.address}', style: const TextStyle(fontSize: 16)),
              ),
            ),
        ]),
      );

  /// Связан ли терминал с кассой — одной карточкой для любого способа.
  Widget _linkCard() {
    switch (_terminalProvider) {
      case TerminalProvider.manual:
        return TerminalLinkCard(
          ok: null,
          title: 'Терминал с кассой не связан',
          text: 'Сумму на терминале набирает кассир, а касса спрашивает, прошла ли оплата. Так работает терминал любого банка. '
              'Карты принимаете телефоном? Выберите ниже «Терминал в телефоне».',
          action: 'Связать с кассой',
          onAction: () => setState(() {
            _terminalProvider = TerminalProvider.network;
            if (_terminalBanks.length > 1) _terminalBanks = [_terminalBanks.first];
          }),
        );
      case TerminalProvider.phone:
        final a = _phone;
        return TerminalLinkCard(
          ok: a == null ? null : true,
          title: a == null ? 'Выберите приложение банка' : 'Касса открывает ${a.name}',
          text: a == null
              ? 'Гость прикладывает карту прямо к телефону. Касса откроет приложение банка и покажет сумму.'
              : 'При оплате касса откроет ${a.name}, покажет и скопирует сумму, а потом спросит, прошла ли оплата. '
                  'Сумму в приложении набирает кассир: без договора с банком передать её туда нельзя.',
        );
      case TerminalProvider.network:
        final ready = _netTid.isNotEmpty || _netOk == true;
        return TerminalLinkCard(
          ok: _netOk,
          title: _netBusy
              ? 'Подключаю терминал'
              : _netOk == false
                  ? 'Терминал не отвечает'
                  : ready
                      ? 'Терминал связан с кассой${_netTid.isEmpty ? '' : ', № $_netTid'}'
                      : 'Терминал ещё не подключён',
          text: _netText.isNotEmpty
              ? _netText
              : ready
                  ? _netOk == null
                      ? 'Проверяю, отвечает ли он…'
                      : 'Сейчас на связи, адрес ${_netCtrl.text}. Сумма уходит на терминал сама, ответ банка приходит в кассу.'
                  : 'Включите терминал в ту же сеть, что и касса, и нажмите «Найти терминал».',
          busy: _netBusy,
          action: ready || InpasAddress.parse(_netCtrl.text) != null ? 'Проверить связь' : 'Найти терминал',
          onAction: () => _linkTerminal(search: InpasAddress.parse(_netCtrl.text) == null),
        );
      case TerminalProvider.sberUpos:
      case TerminalProvider.cli:
        final ready = _terminalStatus.ok;
        return TerminalLinkCard(
          ok: ready ? true : null,
          title: !ready ? 'Терминал ещё не подключён' : 'Сумма уходит на терминал сама',
          text: isWindowsApp
              ? 'Терминал подключён кабелем к этому компьютеру. Проверьте его оплатой на 1 ₽.'
              : 'Терминал подключён кабелем к кассе с Windows. С этого устройства сумму отправит она: держите её включённой.',
        );
      case TerminalProvider.onlineQr:
      case TerminalProvider.tinkoffSbp:
        return TerminalLinkCard(
          ok: _terminalStatus.ok ? true : null,
          title: _terminalStatus.ok ? 'Терминал не нужен' : 'Сначала подключите банк',
          text: 'Касса показывает QR, гость платит телефоном, ответ банка приходит в кассу сам.',
        );
    }
  }

  List<Widget> _netFields() => [
        TextField(
          key: const Key('terminal-address'),
          controller: _netCtrl,
          keyboardType: TextInputType.url,
          onChanged: (_) => setState(() {
            _netTid = _netKind = _netText = '';
            _netOk = null;
          }),
          decoration: const InputDecoration(labelText: 'Адрес терминала', hintText: '192.168.1.50:27015', helperText: 'Из меню терминала, раздел связи с кассой'),
        ),
        if (_netCtrl.text.trim().isNotEmpty)
          OutlinedButton.icon(
            key: const Key('terminal-find'),
            onPressed: _netBusy ? null : () => _linkTerminal(search: true),
            icon: const Icon(Icons.wifi_find_rounded),
            label: const Text('Найти терминал заново'),
          ),
        const _Hint('Подходят терминалы с программой INPAS SmartSale: PAX, Verifone, Ingenico разных банков. '
            'Скажите банку: «Нужен терминал с интеграцией в кассу по протоколу INPAS, связь по сети». Если терминал '
            'подключён кабелем к компьютеру с программой DualConnector, впишите адрес этого компьютера.'),
      ];

  List<Widget> _phoneFields() => [
        const _Label('Приложение банка'),
        Wrap(
          spacing: 8,
          runSpacing: 8,
          children: [
            for (final (id, label) in [for (final a in PhoneTerminalApp.all) (a.id, a.chip), (PhoneTerminalApp.otherId, 'Другое приложение')])
              ChoiceChip(
                key: Key('phone-app-$id'),
                label: Text(label),
                selected: _phoneApp == id,
                onSelected: (_) => setState(() => _phoneApp = id),
              ),
          ],
        ),
        if (_phoneApp == PhoneTerminalApp.otherId) ...[
          TextField(
            key: const Key('phone-name'),
            controller: _phoneNameCtrl,
            onChanged: (_) => setState(() {}),
            decoration: const InputDecoration(labelText: 'Название приложения', hintText: 'Как оно подписано на телефоне'),
          ),
          TextField(
            controller: _phoneLinkCtrl,
            keyboardType: TextInputType.url,
            onChanged: (_) => setState(() {}),
            decoration: InputDecoration(
              labelText: 'Ссылка на него в RuStore',
              hintText: 'https://www.rustore.ru/catalog/app/…',
              helperText: 'По ней касса откроет приложение сама. Без ссылки его открывает кассир',
              helperMaxLines: 3,
              errorText: _phoneLinkCtrl.text.trim().isEmpty || PhoneTerminalApp.packageOf(_phoneLinkCtrl.text) != null
                  ? null
                  : 'Откройте приложение в RuStore, «Поделиться», и вставьте ссылку сюда',
              errorMaxLines: 3,
            ),
          ),
        ],
        if (PhoneTerminalService.canOpen)
          SwitchListTile(
            key: const Key('phone-here'),
            contentPadding: EdgeInsets.zero,
            value: PhoneTerminalService.here,
            onChanged: (v) async {
              await PhoneTerminalService.setMode(v ? 'here' : '');
              if (mounted) setState(() {});
            },
            title: const Text('Этот телефон принимает карты'),
            subtitle: const Text('Оплата с моноблока, планшета или айфона придёт сюда: нажмите «Принять». Касса на телефоне должна быть открыта'),
          )
        else
          const _Hint('С этого устройства сумма уйдёт на телефон с приложением банка. На нём откройте кассу и в этом же '
              'разделе включите «Этот телефон принимает карты».'),
      ];

  /// Программа банка для терминала по кабелю — шаблон ARCUS 2 подставляется
  /// одной кнопкой, остальное заполняет инженер банка.
  List<Widget> _cliFields() => [
        const _Hint('Терминал, подключённый к Windows-кассе кабелем: касса сама передаёт сумму программе банка '
            '(ARCUS 2 или другой, которую установил банк). Оплата засчитывается сама, только если в файле '
            'итога есть строка «одобрено» из поля ниже; иначе касса спросит кассира, что показал терминал — '
            'двойного списания не будет. Параметры уточните у банка и проверьте тестом на 1 ₽.'),
        OutlinedButton.icon(
          onPressed: () => setState(() {
            _cliExeCtrl.text = CliTerminalService.arcusExe;
            _cliArgsCtrl.text = CliTerminalService.arcusArgs;
            _cliResultCtrl.text = CliTerminalService.arcusResult;
          }),
          icon: const Icon(Icons.auto_fix_high, size: 18),
          label: const Text('Подставить шаблон ARCUS 2'),
        ),
        TextField(
          controller: _cliExeCtrl,
          onChanged: (_) => setState(() {}),
          decoration: const InputDecoration(
              labelText: 'Программа банка (.exe)', hintText: r'C:\Arcus2\CommandLineTool\bin\CommandLineTool.exe'),
        ),
        TextField(
          controller: _cliArgsCtrl,
          decoration: const InputDecoration(
              labelText: 'Параметры оплаты',
              hintText: '/o1 /a{kop} /c643',
              helperText: '{kop} — сумма в копейках, {rub} — в рублях'),
        ),
        TextField(
          controller: _cliResultCtrl,
          decoration: const InputDecoration(labelText: 'Файл итога (необязательно)', hintText: r'C:\Arcus2\rc.out'),
        ),
        TextField(
          controller: _cliApproveCtrl,
          decoration: const InputDecoration(
              labelText: 'Строка «одобрено» в файле итога (необязательно)',
              helperText: 'Целиком, например 000. Пусто — касса каждый раз спросит кассира'),
        ),
        _bankPicker(multi: false),
      ];

  Widget _terminalSection() {
    final fields = _terminalFields(_terminalProvider);
    final status = _terminalStatus;
    final qr = _terminalProvider == TerminalProvider.tinkoffSbp || _terminalProvider == TerminalProvider.onlineQr;
    return _Section(
      open: _focus == 'terminal',
      icon: Icons.credit_card,
      title: 'Терминал оплаты',
      live: _live(IntegrationHealth.terminal),
      status: status.text,
      active: status.ok,
      children: [
        _linkCard(),
        if (_terminalProvider == TerminalProvider.network) ..._netFields(),
        if (_terminalProvider == TerminalProvider.phone) ..._phoneFields(),
        const _Label('Как терминал работает с кассой'),
        _Choice<TerminalProvider>(
          value: _terminalProvider,
          options: [
            const _Opt(TerminalProvider.network, 'Связан с кассой по Wi-Fi или сети',
                'Сумма уходит на терминал сама, ответ банка приходит в кассу. Работает и на Android. Терминалы INPAS: PAX, Verifone, Ingenico'),
            const _Opt(TerminalProvider.phone, 'Терминал в телефоне: приложение банка',
                'Pay to phone Т-Банка, ВТБ SoftPos, AlfaPOS и другие. Касса открывает приложение с суммой на виду и спрашивает итог'),
            const _Opt(TerminalProvider.sberUpos, 'Сбер, кабелем к кассе с Windows',
                'Сумма уходит сама через программу Сбера UPOS. С телефона и планшета тоже, через эту кассу'),
            const _Opt(TerminalProvider.cli, 'Другой банк, кабелем к кассе с Windows',
                'Сумма уходит сама через программу банка: ARCUS 2 и другие. С телефона и планшета тоже'),
            const _Opt(
                TerminalProvider.manual,
                'Не связан: сумму набирает кассир',
                'Терминал любого банка, табличка с QR СБП. Касса спросит, прошла ли оплата'),
            _Opt(TerminalProvider.onlineQr, 'QR на экране кассы, без терминала',
                '${_onlineBankForQr()}. Гость платит телефоном: по СБП или на странице банка картой'),
            if (_terminalProvider == TerminalProvider.tinkoffSbp)
              const _Opt(TerminalProvider.tinkoffSbp, 'Т-Банк — QR СБП (прежний способ)',
                  'Лучше выбрать «QR на экране кассы» — ключи Т-Банка тогда хранятся только на сервере'),
          ],
          onChanged: (v) => setState(() {
            _terminalProvider = v;
            _terminalTestResult = null;
            // У связанного терминала банк один — оставляем первый из отмеченных.
            if ((v == TerminalProvider.cli || v == TerminalProvider.network) && _terminalBanks.length > 1) _terminalBanks = [_terminalBanks.first];
          }),
        ),
        if (_terminalProvider == TerminalProvider.manual) _bankPicker(multi: true),
        if (_terminalProvider == TerminalProvider.network) _bankPicker(multi: false),
        if (_terminalProvider == TerminalProvider.cli) ..._cliFields(),
        if (_terminalProvider == TerminalProvider.onlineQr && !_onlineBankReady)
          const _Result('Сначала подключите банк ниже, в разделе «Онлайн-оплата гостей», и нажмите «Проверить '
              'подключение» — после этого касса сможет показывать QR.'),
        if (fields.first != null)
          TextField(controller: _terminalLoginCtrl, decoration: InputDecoration(labelText: fields.first)),
        if (fields.second != null)
          TextField(
            controller: _terminalPasswordCtrl,
            decoration: InputDecoration(labelText: fields.second),
            obscureText: true,
          ),
        OutlinedButton.icon(
          onPressed: _terminalTesting || (_terminalProvider == TerminalProvider.onlineQr && !_onlineBankReady)
              ? null
              : _testTerminal,
          icon: const Icon(Icons.point_of_sale),
          label: Text(qr
              ? 'Тест: показать QR на 1 ₽'
              : _terminalProvider == TerminalProvider.manual
                  ? 'Проверить'
                  : _terminalProvider == TerminalProvider.phone
                  ? 'Тест: оплата 1 ₽ телефоном'
                  : 'Тест: оплата 1 ₽ на терминале'),
        ),
        if (_terminalTestResult != null) _Result(_terminalTestResult!),
        if (_terminalProvider == TerminalProvider.network && _netTid.isNotEmpty) const TerminalSettleButton(),
      ],
    );
  }

  Widget _egaisSection() => _Section(
        open: _focus == 'egais',
        icon: Icons.liquor_outlined,
        title: 'ЕГАИС (алкоголь)',
        live: _live(IntegrationHealth.egais),
        status: !_egaisEnabled
            ? 'Не подключён'
            : _utmHostCtrl.text.trim().isEmpty
                ? 'Включён · не указан УТМ'
                : 'Включён · УТМ ${_utmHostCtrl.text.trim()}',
        active: _egaisEnabled && _utmHostCtrl.text.trim().isNotEmpty,
        children: [
          SwitchListTile(
            contentPadding: EdgeInsets.zero,
            value: _egaisEnabled,
            onChanged: (v) => setState(() => _egaisEnabled = v),
            title: const Text('В заведении продаётся алкоголь (включая пиво)'),
            subtitle: const Text('Без алкоголя ЕГАИС не нужен — оставьте выключенным.'),
          ),
          if (_egaisEnabled) ...[
            const _Hint('Общепит не отправляет в ЕГАИС каждую продажу: принимает накладные поставщиков, '
                'переводит продукцию в зал и в день вскрытия бутылки крепкого алкоголя отмечает её. '
                'Документы подписываются в УТМ на компьютере заведения. Здесь — связь с УТМ и '
                'входящие документы: касса покажет, что пришла новая накладная'
                '${kSaasMode ? ', и на неё можно ответить — принять, принять с расхождениями или отказать' : ''}.'),
            TextField(
              controller: _fsrarIdCtrl,
              keyboardType: TextInputType.number,
              decoration: const InputDecoration(labelText: 'ФСРАР ИД организации', hintText: '030000000000'),
            ),
            TextField(
              controller: _utmHostCtrl,
              onChanged: (_) => setState(() {}),
              decoration: InputDecoration(
                labelText: 'IP компьютера с УТМ',
                hintText: '192.168.1.50',
                suffixIcon: !kSaasMode
                    ? null
                    : TextButton(onPressed: _testing ? null : _findUtm, child: const Text('Найти')),
              ),
            ),
            if (kSaasMode)
              const _Hint('Рутокен (или JaCarta) с подписью организации держите вставленным в тот компьютер, где '
                  'работает УТМ, — хоть в этот моноблок. Всем кассам достаточно его адреса.'),
            OutlinedButton.icon(
              onPressed: _testing ? null : _testUtm,
              icon: const Icon(Icons.wifi_tethering),
              label: const Text('Проверить связь и входящие документы'),
            ),
            if (_utmResult != null) _Result(_utmResult!),
            if (kSaasMode && _egaisDocs != null && _egaisDocs!.any((d) => d.isWaybill))
              FilledButton.tonalIcon(
                onPressed: () => Navigator.of(context).push(MaterialPageRoute(
                  builder: (_) => EgaisWaybillsScreen(
                    service: EgaisUtmService(utmHost: _utmHostCtrl.text.trim(), fsrarId: _fsrarIdCtrl.text.trim()),
                    docs: _egaisDocs,
                  ),
                )),
                icon: const Icon(Icons.fact_check_outlined),
                label: const Text('Накладные поставщиков: принять или отказать'),
              ),
            if (kSaasMode && _utmHostCtrl.text.trim().isNotEmpty && _fsrarIdCtrl.text.trim().isNotEmpty)
              OutlinedButton.icon(
                onPressed: () => Navigator.of(context).push(MaterialPageRoute(
                  builder: (_) => EgaisBottlesScreen(
                    service: EgaisUtmService(utmHost: _utmHostCtrl.text.trim(), fsrarId: _fsrarIdCtrl.text.trim()),
                    employeeName: 'Администратор',
                  ),
                )),
                icon: const Icon(Icons.liquor_outlined),
                label: const Text('Вскрытие бутылок: списать по акцизной марке'),
              ),
            if (kSaasMode && _utmHostCtrl.text.trim().isNotEmpty && _fsrarIdCtrl.text.trim().isNotEmpty)
              OutlinedButton.icon(
                onPressed: () => Navigator.of(context).push(MaterialPageRoute(
                  builder: (_) => EgaisStockScreen(
                    service: EgaisUtmService(utmHost: _utmHostCtrl.text.trim(), fsrarId: _fsrarIdCtrl.text.trim()),
                  ),
                )),
                icon: const Icon(Icons.inventory_outlined),
                label: const Text('Остатки: склад, торговый зал, справки'),
              ),
            if (_egaisDocs != null && _egaisDocs!.isNotEmpty)
              Column(
                children: [
                  for (final d in _egaisDocs!.take(20))
                    ListTile(
                      dense: true,
                      contentPadding: EdgeInsets.zero,
                      leading: Icon(d.isWaybill ? Icons.local_shipping_outlined : Icons.description_outlined,
                          color: d.isWaybill ? AppColors.warning : null),
                      title: Text(d.label),
                      subtitle: Text(d.type, style: const TextStyle(fontSize: 11)),
                    ),
                ],
              ),
          ],
        ],
      );

  Widget _czSection() {
    final token = _czTokenCtrl.text.trim().isNotEmpty;
    final piot = kSaasMode && _czMode == 'piot';
    final horeca = kSaasMode && _czMode == 'horeca';
    return _Section(
      open: _focus == 'marking',
      icon: Icons.qr_code_scanner,
      title: kSaasMode ? 'Честный ЗНАК и ТС ПИоТ (маркировка)' : 'Честный ЗНАК (маркировка)',
        live: _live(IntegrationHealth.marking),
      status: horeca
          ? (_kassaType == 'none' ? 'Общепит: нужна онлайн-касса' : 'Общепит: код товара уходит в чек сам')
          : piot
          ? 'ТС ПИоТ ${_piotAlive == null ? 'ещё не проверен' : _piotAlive! ? 'на связи' : 'не отвечает'}'
          : !token
              ? 'Онлайн-проверка выключена'
              : _czCircuit == 'prod'
                  ? 'Боевой контур'
                  : 'Пилот (тестовый контур)',
      active: horeca ? _kassaType != 'none' : piot ? _piotAlive == true : token,
      children: [
        if (horeca)
          const _Hint('Вода, соки, пиво и другой маркированный товар, который вы подаёте в заведении. Код с каждой бутылки '
              'сканировать не нужно: в чек уходит код товара и отметка «mode=horeca» (54-ФЗ, ст. 4.3, п. 3.2).\n\n'
              'Что нужно от вас:\n'
              '1. У продукта на складе — штрихкод и отметка «Честный знак». Касса сама спросит код, если его нет.\n'
              '2. Товар спишите в «Честном знаке» при приёмке: причина «Производственные цели», срок — 3 рабочих дня, '
              'пиво — на следующий день.\n'
              '3. Касса с ФФД 1.2. У ШТРИХ-М и «Ритейл» включите в её настройках «Общественное питание».\n\n'
              'Сигареты и другой табак сканируются всегда.')
        else
          const _Hint('Онлайн-проверка кода при сканировании: подлинность и выбытие — в ИС МП. '
              'Защита от повторной продажи работает и без токена. Списание кода при продаже — '
              'через онлайн-кассу (тег 1162).'),
        if (kSaasMode)
          const _Hint('Разливное пиво: меню сотрудника → «Кеги на кране» — кега с кодом ставится на кран, '
              'каждая порция уходит в чек с объёмом в литрах.'),
        if (kSaasMode)
          _Choice<String>(
            value: _czMode,
            options: const [
              _Opt('horeca', 'Общепит: без сканирования', 'Кафе, бары, рестораны. В чек идёт код товара'),
              _Opt('piot', 'Магазин: через ТС ПИоТ',
                  'Каждую упаковку сканируют и проверяют. Нужен модуль «Честного знака» на компьютере кассы'),
              _Opt('token', 'Токен для ККТ (старый способ)', 'Отключается «Честным знаком» с 1 октября 2026 г.'),
            ],
            onChanged: (v) {
              setState(() => _czMode = v);
              _pingPiot();
            },
          ),
        if (piot) ...[
          const _Hint('ТС ПИоТ ставится на компьютер у кассы от оператора из реестра «Честного знака» '
              '(вместе с локальным модулем ЧЗ для работы без связи). Касса на Windows обращается к нему как '
              'localhost, планшет или телефон — по адресу компьютера в сети (например, https://192.168.1.10:51401). '
              'Вторая касса на том же компьютере — порт 51402. Результат проверки касса сама пишет в чек '
              '(разрешительный режим). В договоре с ОФД должна быть передача данных в «Честный знак».'),
          TextField(
            controller: _piotUrlCtrl,
            onChanged: (_) => setState(() {}),
            keyboardType: TextInputType.url,
            decoration: const InputDecoration(
              labelText: 'Адрес ТС ПИоТ',
              hintText: 'https://localhost:51401',
              helperText: 'Можно указать полный путь проверки из инструкции, например …/api/v2/codes/check',
            ),
          ),
          TextField(
            controller: _piotIdCtrl,
            decoration: const InputDecoration(
              labelText: 'Идентификатор кассовой программы (если требует ТС ПИоТ)',
              hintText: 'из личного кабинета «Честного знака» или от поставщика ТС ПИоТ',
            ),
          ),
          TextField(
            controller: _piotTokenCtrl,
            obscureText: true,
            decoration: const InputDecoration(labelText: 'Ключ кассовой программы (если требует ТС ПИоТ)'),
          ),
          Row(children: [
            Expanded(
              child: TextField(
                controller: _piotLoginCtrl,
                decoration: const InputDecoration(labelText: 'Логин ТС ПИоТ', hintText: 'обычно пусто'),
              ),
            ),
            const SizedBox(width: 12),
            Expanded(
              child: TextField(
                controller: _piotPassCtrl,
                obscureText: true,
                decoration: const InputDecoration(labelText: 'Пароль', hintText: 'обычно пусто'),
              ),
            ),
          ]),
        ],
        if (!piot && !horeca)
          _Choice<String>(
            value: _czCircuit,
            options: const [
              _Opt('pilot', 'Пилот (тестовый контур)', 'markirovka.sandbox.crptech.ru — начните с него'),
              _Opt('prod', 'Боевой контур', 'markirovka.crpt.ru'),
            ],
            onChanged: (v) => setState(() => _czCircuit = v),
          ),
        if (!piot && !horeca)
          TextField(
            controller: _czTokenCtrl,
            onChanged: (_) => setState(() {}),
            decoration: const InputDecoration(
              labelText: 'Токен для ККТ',
              hintText: 'честныйзнак.рф → профиль',
            ),
            obscureText: true,
          ),
        if (!horeca) ...[
        TextField(
          controller: _czTestCodeCtrl,
          decoration: InputDecoration(
            labelText: 'Код для проверки (необязательно)',
            hintText: 'отсканированный DataMatrix целиком',
            // На Windows нет камеры для сканера — поле по-прежнему
            // принимает HID-сканер ("пистолет") и ручной ввод, см.
            // комментарий у _scanTestCode.
            suffixIcon: isWindowsApp
                ? null
                : IconButton(
                    icon: const Icon(Icons.camera_alt),
                    tooltip: 'Сканировать камерой',
                    onPressed: _scanTestCode,
                  ),
          ),
        ),
        OutlinedButton.icon(
          onPressed: _czTesting ? null : _testChestnyZnak,
          icon: const Icon(Icons.qr_code_scanner),
          label: const Text('Проверить код'),
        ),
        if (_czTestResult != null) _Result(_czTestResult!),
        ],
      ],
    );
  }
}

/// Значок раздела — латунь на мягкой подложке, один вид у всех строк.
class _SectionIcon extends StatelessWidget {
  final IconData icon;
  const _SectionIcon(this.icon);

  @override
  Widget build(BuildContext context) => Container(
        width: 40,
        height: 40,
        decoration: BoxDecoration(color: AppColors.selection, borderRadius: BorderRadius.circular(16)),
        child: Icon(icon, color: AppColors.brass, size: 22),
      );
}

/// Раздел экрана: карточка с иконкой, названием и строкой состояния.
/// Свёрнута, пока её не открыли, — экран читается как список подключений,
/// а не как простыня из полей.
/// Цвет живого статуса.
Color linkColor(Link l) => switch (l) {
      Link.ok => AppColors.success,
      Link.warn => AppColors.warning,
      Link.down => AppColors.danger,
      _ => AppColors.textMuted,
    };

class _Section extends StatefulWidget {
  final IconData icon;
  final String title;
  final String status;
  final bool active;
  final List<Widget> children;
  final bool open;

  /// Что ответило само устройство ([IntegrationHealth]); null — не спрашивали
  /// или настройку поменяли и ещё не сохранили.
  final LinkState? live;

  const _Section({
    this.open = false,
    this.live,
    required this.icon,
    required this.title,
    required this.status,
    required this.active,
    required this.children,
  });

  @override
  State<_Section> createState() => _SectionState();
}

class _SectionState extends State<_Section> {
  late bool _open = widget.open;

  @override
  Widget build(BuildContext context) {
    final live = widget.live;
    final color = live == null ? (widget.active ? AppColors.success : AppColors.textMuted) : linkColor(live.link);
    return Container(
      margin: const EdgeInsets.only(bottom: 12),
      clipBehavior: Clip.antiAlias,
      decoration: BoxDecoration(
        color: AppColors.surface,
        borderRadius: BorderRadius.circular(20),
        border: Border.all(color: _open ? AppColors.accent.withValues(alpha: 0.5) : AppColors.border),
      ),
      // SaaS: прозрачный Material под переключателями — их нажатие видно
      // на фоне карточки (иначе ListTile рисует отклик под ней).
      child: _material(Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          InkWell(
            onTap: () => setState(() => _open = !_open),
            child: Padding(
              padding: const EdgeInsets.all(14),
              child: Row(
                children: [
                  _SectionIcon(widget.icon),
                  const SizedBox(width: 12),
                  Expanded(
                    child: Column(
                      crossAxisAlignment: CrossAxisAlignment.start,
                      children: [
                        Text(widget.title,
                            style: TextStyle(color: AppColors.textPrimary, fontSize: 16, fontWeight: FontWeight.w600)),
                        const SizedBox(height: 3),
                        Row(
                          children: [
                            Container(
                              width: 7,
                              height: 7,
                              decoration: BoxDecoration(
                                shape: BoxShape.circle,
                                color: color == AppColors.textMuted ? AppColors.disabledText : color,
                              ),
                            ),
                            const SizedBox(width: 6),
                            Expanded(
                              child: Text(
                                live == null || live.link == Link.unknown || live.link == Link.off ? widget.status : live.text,
                                // Причину видно целиком, а не «УТМ не отв…».
                                maxLines: live == null ? 1 : 3,
                                overflow: TextOverflow.ellipsis,
                                style: TextStyle(color: color, fontSize: 13),
                              ),
                            ),
                          ],
                        ),
                      ],
                    ),
                  ),
                  AnimatedRotation(
                    turns: _open ? 0.5 : 0,
                    duration: const Duration(milliseconds: 200),
                    child: Icon(Icons.expand_more, color: AppColors.textMuted),
                  ),
                ],
              ),
            ),
          ),
          AnimatedSize(
            duration: const Duration(milliseconds: 220),
            curve: Curves.easeOutCubic,
            alignment: Alignment.topCenter,
            child: !_open
                ? const SizedBox(width: double.infinity)
                : Padding(
                    padding: const EdgeInsets.fromLTRB(14, 0, 14, 16),
                    child: Column(
                      crossAxisAlignment: CrossAxisAlignment.stretch,
                      children: [
                        const Divider(height: 1),
                        const SizedBox(height: 14),
                        for (var i = 0; i < widget.children.length; i++) ...[
                          if (i > 0) const SizedBox(height: 12),
                          widget.children[i],
                        ],
                      ],
                    ),
                  ),
          ),
        ],
      )),
    );
  }

  static Widget _material(Widget child) => kSaasMode ? Material(type: MaterialType.transparency, child: child) : child;
}

class _Opt<T> {
  final T value;
  final String title;
  final String subtitle;
  const _Opt(this.value, this.title, [this.subtitle = '']);
}

/// Выбор одного варианта карточками. Выпадающий список на планшете
/// раскрывался поверх всего экрана и выглядел чужеродно; карточки видно
/// сразу, и выбранная выделена. [compact] — короткие подписи в строку.
class _Choice<T> extends StatelessWidget {
  final T value;
  final List<_Opt<T>> options;
  final ValueChanged<T> onChanged;
  final bool compact;

  const _Choice({required this.value, required this.options, required this.onChanged, this.compact = false});

  @override
  Widget build(BuildContext context) {
    if (compact) {
      return Wrap(spacing: 8, runSpacing: 8, children: [for (final o in options) _chip(o)]);
    }
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        for (var i = 0; i < options.length; i++) ...[
          if (i > 0) const SizedBox(height: 8),
          _tile(options[i]),
        ],
      ],
    );
  }

  BoxDecoration _box(bool on, double radius) => BoxDecoration(
        color: on ? AppColors.selection : AppColors.surfaceElevated,
        borderRadius: BorderRadius.circular(radius),
        border: Border.all(color: on ? AppColors.accent : AppColors.border, width: on ? 1.5 : 1),
      );

  Widget _tile(_Opt<T> o) {
    final on = o.value == value;
    return Semantics(
      inMutuallyExclusiveGroup: true,
      checked: on,
      child: InkWell(
        borderRadius: BorderRadius.circular(16),
        onTap: () => onChanged(o.value),
        child: AnimatedContainer(
          duration: const Duration(milliseconds: 160),
          padding: const EdgeInsets.all(12),
          decoration: _box(on, 12),
          child: Row(
            children: [
              Icon(on ? Icons.radio_button_checked : Icons.radio_button_off,
                  size: 20, color: on ? AppColors.accent : AppColors.textMuted),
              const SizedBox(width: 12),
              Expanded(
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Text(o.title,
                        style: TextStyle(
                            color: AppColors.textPrimary, fontWeight: on ? FontWeight.w600 : FontWeight.w500)),
                    if (o.subtitle.isNotEmpty) ...[
                      const SizedBox(height: 2),
                      Text(o.subtitle, style: TextStyle(color: AppColors.textMuted, fontSize: 12.5, height: 1.3)),
                    ],
                  ],
                ),
              ),
            ],
          ),
        ),
      ),
    );
  }

  Widget _chip(_Opt<T> o) {
    final on = o.value == value;
    return Semantics(
      inMutuallyExclusiveGroup: true,
      checked: on,
      child: InkWell(
        borderRadius: BorderRadius.circular(14),
        onTap: () => onChanged(o.value),
        child: AnimatedContainer(
          duration: const Duration(milliseconds: 160),
          padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 9),
          decoration: _box(on, 10),
          child: Text(o.title,
              style: TextStyle(
                  color: on ? AppColors.textPrimary : AppColors.textMuted,
                  fontWeight: on ? FontWeight.w600 : FontWeight.w500,
                  fontSize: 13.5)),
        ),
      ),
    );
  }
}

class _Hint extends StatelessWidget {
  final String text;
  const _Hint(this.text);

  @override
  Widget build(BuildContext context) =>
      Text(text, style: TextStyle(color: AppColors.textMuted, fontSize: 13, height: 1.4));
}

class _Label extends StatelessWidget {
  final String text;
  const _Label(this.text);

  @override
  Widget build(BuildContext context) =>
      Text(text, style: TextStyle(color: AppColors.textPrimary, fontSize: 13, fontWeight: FontWeight.w600));
}

/// Адреса и значения, которые переписывают в кабинет банка, — моноширинно
/// и с возможностью выделить и скопировать.
class _CodeBox extends StatelessWidget {
  final String text;
  const _CodeBox(this.text);

  @override
  Widget build(BuildContext context) => Container(
        padding: const EdgeInsets.all(12),
        decoration: BoxDecoration(
          color: AppColors.background,
          borderRadius: BorderRadius.circular(14),
          border: Border.all(color: AppColors.border),
        ),
        child: SelectableText(text,
            style: TextStyle(color: AppColors.textPrimary, fontSize: 12.5, height: 1.5, fontFamily: 'monospace')),
      );
}

/// Итог проверки подключения — рамкой зелёной при успехе и красной при ошибке.
class _Result extends StatelessWidget {
  final String text;
  const _Result(this.text);

  @override
  Widget build(BuildContext context) {
    final bad = text.startsWith('✗') || text.startsWith('Ошибка');
    final good = text.startsWith('✓');
    return Container(
      padding: const EdgeInsets.all(12),
      decoration: BoxDecoration(
        color: AppColors.background,
        borderRadius: BorderRadius.circular(14),
        border: Border.all(
            color: bad
                ? AppColors.danger
                : good
                    ? AppColors.success
                    : AppColors.border),
      ),
      child: SelectableText(text, style: TextStyle(color: AppColors.textPrimary, height: 1.4)),
    );
  }
}
