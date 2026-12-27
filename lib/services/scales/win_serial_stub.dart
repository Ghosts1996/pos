/// В браузере COM-порта нет.
Future<List<int>> readComPort(String port, int baud, {List<int> request = const [], int ms = 700}) async =>
    throw StateError('Весы через COM-порт — только на кассе с Windows');
