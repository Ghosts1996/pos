import 'package:cloud_firestore/cloud_firestore.dart';
import 'app_scope.dart';

/// Дни рождения гостей.
///
/// Гость указывает дату в профиле (год не обязателен). За [daysBefore] дней
/// уходит push с подарком — это самый дешёвый и самый работающий повод
/// вернуть гостя, но только один раз в год на человека.
class BirthdayService {
  BirthdayService._();
  static final BirthdayService instance = BirthdayService._();


  /// Подарок имениннику — бонусы на счёт. Сумму и сам подарок включает
  /// заведение (settings/loyalty.birthdayBonus); 0 — подарка нет.
  static double giftBonus = 0;
  static const double maxBonus = 10000;

  /// Сколько дней действует подарок; 0 — не сгорает. Сжигает сервер
  /// (saas-gateway/bonus-expiry.js) по полю birthdayGift гостя.
  static int giftDays = 0;

  static void apply(Map<String, dynamic>? loyalty) {
    final v = loyalty?['birthdayBonus'];
    giftBonus = v is num && v.isFinite ? v.toDouble().clamp(0, maxBonus).roundToDouble() : 0;
    final d = loyalty?['birthdayDays'];
    giftDays = d is num && d.isFinite ? d.toInt().clamp(0, 365) : 0;
  }

  /// Есть ли в месяце такой день (29 февраля — есть).
  static bool valid(int day, int month) =>
      month >= 1 && month <= 12 && day >= 1 && day <= DateTime(2000, month + 1, 0).day;

  static const months = [
    'январь', 'февраль', 'март', 'апрель', 'май', 'июнь', 'июль', 'август', 'сентябрь', 'октябрь', 'ноябрь', 'декабрь' //
  ];
  static const int daysBefore = 3;

  // loyaltyCol, а не col — профиль гостя в сети заведений общий на все точки
  // (chains/{chainId}/clients), а не свой на каждой; собственный
  // (tenant-scoped) документ гостя сети не существует вовсе.
  //
  // День и месяц храним отдельно: поиск именинников — обычный запрос по двум
  // полям, а год рождения заведению не нужен.
  Future<void> setBirthday(String uid, int day, int month) =>
      AppScope.loyaltyCol('clients').doc(uid).update({'birthdayDay': day, 'birthdayMonth': month});

  Future<void> clearBirthday(String uid) => AppScope.loyaltyCol('clients')
      .doc(uid)
      .update({'birthdayDay': FieldValue.delete(), 'birthdayMonth': FieldValue.delete()});
}
