import 'package:flutter_test/flutter_test.dart';
import 'package:hookah_pos/utils/camera_human.dart';

// Ошибки камеры — понятным языком, без адресов и кодов (23.12.2026).
void main() {
  test('коды камеры и сети — человеческим языком', () {
    expect(cameraHumanError('Касса заведения на связи, но видео не пошло (камера ответила «RTSP/1.0 401 Unauthorized»)'),
        contains('логин или пароль'));
    expect(cameraHumanError('камера ответила «RTSP/1.0 404 Not Found»'), contains('нет видео по этой ссылке'));
    expect(
        cameraHumanError('Не удалось соединиться с устройством в заведении напрямую — сеть (часто мобильный оператор) '
            'не пропускает прямое соединение.\nУстройство заведения на связи сейчас'),
        contains('Как смотреть из дома'));
    expect(
        cameraHumanError('Не удалось соединиться\nУстройство заведения на связи, но оно в другой сети (192.168.10.x), '
            'а камера — в 192.168.0.x (192.168.0.154).'),
        contains('не к тому Wi-Fi'));
    expect(cameraHumanError('просьбу видело, но камеру 192.168.0.154:554 не достаёт из своей сети'), contains('не видит камеру'));
  });

  test('в тексте не остаётся адресов и портов', () {
    final h = cameraHumanError('Что-то новое с 192.168.0.154:554 и сетью 192.168.10.x');
    expect(h, isNot(contains('192.168')));
    expect(h, isNot(contains(':554')));
  });
}
