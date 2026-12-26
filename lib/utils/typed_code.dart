import 'package:cloud_firestore/cloud_firestore.dart';

const _ru = 'АВЕКМНОРСТУХ', _en = 'ABEKMHOPCTYX';

/// Коды в системе — латинские, а набирают их с русской клавиатуры: «ТЕЕАН6» и
/// «TEEAH6» на вид одинаковы. Русские буквы-близнецы — те же самые буквы,
/// регистр и пробелы не важны.
String typedCode(String raw) => raw
    .toUpperCase()
    .replaceAll(RegExp(r'\s'), '')
    .replaceAll(RegExp('[‐-―−]'), '-')
    .split('')
    .map((c) {
      final i = _ru.indexOf(c);
      return i < 0 ? c : _en[i];
    })
    .join();

/// Код-адрес заведения или демо: «kafe-leto» — маленькими буквами.
String typedSlug(String raw) => typedCode(raw).toLowerCase();

/// Поиск, у которого «пусто» означает «такого нет». Без связи касса ищет в
/// своей памяти, и пустой ответ оттуда ничего не значит — спрашиваем сам
/// сервер: ответил — верим, связи нет — это ошибка «нет связи».
extension SureQuery on Query<Map<String, dynamic>> {
  Future<QuerySnapshot<Map<String, dynamic>>> getSure() async {
    final s = await get();
    return s.docs.isEmpty && s.metadata.isFromCache ? await get(const GetOptions(source: Source.server)) : s;
  }
}

extension SureDoc on DocumentReference<Map<String, dynamic>> {
  Future<DocumentSnapshot<Map<String, dynamic>>> getSure() async {
    final s = await get();
    return !s.exists && s.metadata.isFromCache ? await get(const GetOptions(source: Source.server)) : s;
  }
}
