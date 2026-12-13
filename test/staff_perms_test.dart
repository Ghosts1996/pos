import 'package:flutter_test/flutter_test.dart';
import 'package:hookah_pos/build_info.dart';
import 'package:hookah_pos/services/staff_perms.dart';

void main() {
  test('права: в документе только запреты; администратору можно всё', () {
    expect(StaffPerms.parse({'remove': false, 'add': true, 'чужое': false}), {'remove': false});
    if (!kSaasMode) {
      expect(StaffPerms.can('x', StaffPerms.remove, perms: {'remove': false}), isTrue, reason: 'hookah-pos — как раньше');
      return;
    }
    expect(StaffPerms.can('w', StaffPerms.remove, role: 'employee', perms: {'remove': false}), isFalse);
    expect(StaffPerms.can('w', StaffPerms.add, role: 'employee', perms: {'remove': false}), isTrue);
    expect(StaffPerms.can('a', StaffPerms.remove, role: 'admin', perms: {'remove': false}), isTrue);
    StaffPerms.debugSet('w2', perms: {'discount': false});
    expect(StaffPerms.can('w2', StaffPerms.discount), isFalse);
    expect(StaffPerms.can('нет-такого', StaffPerms.discount), isTrue, reason: 'нет данных — не блокируем работу');
  });
}
