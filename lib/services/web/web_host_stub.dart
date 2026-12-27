String device() => '';

String venue() => '';
Future<bool> takeOver() async => true;
void onUpdate(void Function() done) {}
Future<void> checkUpdate() async {}
void applyUpdate() {}

void beep(bool urgent) {}

Future<void> saveFile(String name, String text, String type) async {}
