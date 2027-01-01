import 'package:flutter_test/flutter_test.dart';
import 'package:hookah_pos/build_info.dart';
import 'package:hookah_pos/services/kassa_more.dart';
import 'package:hookah_pos/services/kassa_service.dart';
import 'package:hookah_pos/services/live_integrations.dart';
import 'package:hookah_pos/services/payment_terminal_service.dart';
import 'package:hookah_pos/services/egais_service.dart';

/// Онлайн-кассу подключили на одном устройстве — остальные работают с ней
/// сразу, без перезапуска: иначе они закрывали бы счета без кассового чека.
void main() {
  tearDown(() {
    LiveIntegrations.stop();
    kassaService = NoKassaService();
    applySecondEntity(null);
  });

  test('кассу подключили на другом устройстве', () {
    LiveIntegrations.apply({'printerType': 'none'});
    expect(kassaService.isAvailable, isFalse);
    final before = LiveIntegrations.changes.value;
    LiveIntegrations.apply({'printerType': 'none', 'kassaType': 'kkmserver', 'kassaBaseUrl': 'http://192.168.0.5:5893'});
    expect(kassaService, isA<KkmServerKassaService>());
    expect(kassaService.isAvailable, isTrue);
    expect(LiveIntegrations.changes.value, before + 1);
    LiveIntegrations.apply({'printerType': 'none', 'kassaType': 'none'});
    expect(kassaService.isAvailable, isFalse, reason: 'отключили — тоже сразу');
  });

  test('поправили принтер — касса и терминал остаются теми же', () {
    final d = {'kassaType': 'kkmserver', 'kassaBaseUrl': 'http://192.168.0.5:5893', 'terminalProvider': 'manual', 'utmHost': '192.168.0.9', 'at': DateTime(2027)};
    LiveIntegrations.apply(d);
    final k = kassaService, t = paymentTerminalService, e = activeEgaisService, n = LiveIntegrations.changes.value;
    expect(e, isNotNull);
    LiveIntegrations.apply({...d, 'printerPaper': '80', 'kassaPrints': true});
    expect(identical(kassaService, k), isTrue);
    expect(identical(paymentTerminalService, t), isTrue);
    expect(identical(activeEgaisService, e), isTrue);
    expect(LiveIntegrations.changes.value, n);
  });

  test('второе юрлицо сняли с настроек', () {
    LiveIntegrations.apply({'kassa2': {'enabled': true, 'kinds': ['hookah'], 'kassaType': 'kkmserver', 'kassaBaseUrl': 'http://192.168.0.6:5893'}});
    expect(kassa2Active, kSaasMode);
    LiveIntegrations.apply({'kassaType': 'none'});
    expect(kassa2Active, isFalse);
  });
}
