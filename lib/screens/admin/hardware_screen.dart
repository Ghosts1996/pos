import 'package:flutter/material.dart';

import '../../services/hardware_check.dart';
import '../../services/kassa_service.dart';
import '../../services/payment_terminal_service.dart';
import '../../services/printer_service.dart';
import '../../services/scales/scale.dart';
import '../../services/scanner_service.dart';
import '../../theme/app_colors.dart';
import '../../theme/app_theme.dart';
import '../../utils/adaptive.dart';
import 'cash_drawer_settings_screen.dart';
import 'scale_settings_screen.dart';

/// Подключение оборудования по шагам (SaaS): Касса · Админ · «Интеграции» →
/// «Подключение оборудования». Каждое устройство — карточка: что сделать,
/// «Проверить», а не вышло — что проверить руками. Настройки общие и лежат
/// в «Интеграциях»: экран возвращает туда номер нужного раздела.
class HardwareScreen extends StatefulWidget {
  /// Заведение продаёт алкоголь — без этого ЕГАИС не нужен.
  final bool egaisOn;
  const HardwareScreen({super.key, this.egaisOn = false});

  @override
  State<HardwareScreen> createState() => _HardwareScreenState();
}

class _Device {
  final String id;
  final IconData icon;
  final String title;

  /// Настроено ли на этой кассе; null — настраивать нечего (сканер).
  final bool? connected;

  /// Что написать, пока такое устройство не проверяли.
  final String idle;
  final List<String> steps;
  final List<String> trouble;

  /// Вопрос, на который ответит только человек («Чек вышел?»).
  final String? ask;
  final Future<HwResult> Function()? check;

  const _Device({
    required this.id,
    required this.icon,
    required this.title,
    required this.connected,
    required this.steps,
    required this.trouble,
    this.idle = 'Отсканируйте любой товар',
    this.ask,
    this.check,
  });
}

class _HardwareScreenState extends State<HardwareScreen> {
  final Map<String, HwResult> _results = {};

  /// Ждём ответа «да / нет» по этому устройству.
  final Set<String> _asking = {};
  String _busy = '';
  String? _open;

  @override
  void initState() {
    super.initState();
    Future.wait([HardwareMemory.load(), ScalePrefs.load()]).then((_) {
      if (mounted) setState(() {});
    });
  }

  List<_Device> get _devices => [
        _Device(
          id: 'printer',
          icon: Icons.print_outlined,
          title: 'Чековый принтер',
          connected: activeReceiptPrinter != null,
          steps: const [
            'Включите принтер и вставьте чековую ленту.',
            'Соедините его с роутером (кабель или Wi-Fi), с планшетом по Bluetooth или с этим компьютером по USB.',
            'Нажмите «Настроить» → «Найти в сети» и сохраните.',
          ],
          trouble: const [
            'Вышла пустая лента — переверните рулон: печатает только одна сторона.',
            'Вместо букв непонятные знаки — в настройках принтера нажмите «Подобрать кодировку».',
            'Не печатает совсем — касса и принтер должны быть в одной сети Wi-Fi.',
          ],
          ask: 'Чек вышел и читается?',
          check: HardwareCheck.printer,
        ),
        _Device(
          id: 'drawer',
          icon: Icons.point_of_sale,
          title: 'Денежный ящик',
          connected: activeReceiptPrinter != null && drawerOnCash,
          steps: const [
            'Сначала подключите чековый принтер: ящик открывает он.',
            'Воткните кабель ящика в разъём «DK» на принтере — он похож на телефонный.',
            'Нажмите «Настроить», включите ящик и сохраните.',
          ],
          trouble: const [
            'Ящик закрыт на ключ — поверните ключ в среднее положение.',
            'Кабель стоит в разъёме «DK», а не в сетевом.',
            'В настройках ящика попробуйте другой контакт и «Длинный импульс».',
          ],
          ask: 'Ящик открылся?',
          check: HardwareCheck.drawer,
        ),
        _Device(
          id: 'kassa',
          icon: Icons.receipt_long_outlined,
          title: 'Онлайн-касса (54-ФЗ)',
          connected: kassaService.isAvailable,
          steps: const [
            'Касса зарегистрирована в налоговой, договор с ОФД действует.',
            'Нажмите «Настроить» и выберите свою кассу — в зале или облачную.',
            'Впишите её данные и сохраните.',
          ],
          trouble: const [
            'Касса в зале: включена, рядом работает её программа, адрес вписан без ошибок.',
            'Облачная касса: логин и пароль — из личного кабинета кассы, а не почта.',
            'Смена на кассе открыта дольше 24 часов — закройте её Z-отчётом.',
          ],
          check: HardwareCheck.kassa,
        ),
        _Device(
          id: 'terminal',
          icon: Icons.credit_card,
          title: 'Терминал оплаты',
          connected: paymentTerminalService.isAvailable,
          steps: const [
            'Терминал банка включён и на связи.',
            'Нажмите «Настроить» → «Связать с кассой» → «Найти терминал в сети».',
            'Терминал не умеет связь с кассой — сумму набирает кассир, касса спросит, прошла ли оплата.',
          ],
          trouble: const [
            'Терминал должен быть в той же сети, что касса, а банк — включить на нём связь с кассой (INPAS).',
            'Терминал по кабелю подключают к кассе с Windows: телефоны и планшеты отправляют сумму через неё.',
            'Программа банка должна быть установлена на этом же компьютере.',
          ],
          check: HardwareCheck.terminal,
        ),
        const _Device(
          id: 'scanner',
          icon: Icons.barcode_reader,
          title: 'Сканер штрихкодов',
          connected: null,
          steps: [
            'Воткните сканер в USB или соедините по Bluetooth, как клавиатуру.',
            'Не закрывая этот экран, отсканируйте любой товар — касса ответит сама.',
          ],
          trouble: [
            'Сканер пищит, а касса молчит — включите в нём окончание «Enter» (код есть в его инструкции).',
            'Для «Честного знака» нужен 2D-сканер: он читает квадратный код.',
          ],
        ),
        _Device(
          id: 'scale',
          icon: Icons.scale_outlined,
          title: 'Весы',
          connected: ScalePrefs.configured,
          steps: const [
            'Весы нужны, если продаёте на вес.',
            'Соедините их с роутером кабелем или с компьютером через COM-порт.',
            'Нажмите «Настроить» → «Найти в сети» и сохраните.',
          ],
          trouble: const [
            'Весы включены, на платформе ничего не качается.',
            'Весы и касса в одной сети; для COM-порта скорость в весах и в кассе одинаковая.',
          ],
          check: HardwareCheck.scale,
        ),
        if (widget.egaisOn)
          _Device(
            id: 'egais',
            icon: Icons.liquor_outlined,
            title: 'ЕГАИС',
            connected: HardwareCheck.egaisOn,
            steps: const [
              'На компьютере установлена программа УТМ, в него вставлен Рутокен или JaCarta. Подойдёт и этот моноблок.',
              'Нажмите «Настроить» → «Найти»: касса сама найдёт УТМ и возьмёт ФСРАР ИД с ключа.',
            ],
            trouble: const [
              'Компьютер с УТМ включён и в той же сети, ключ вставлен.',
              'Порт 8080 не закрыт защитой Windows.',
            ],
            check: HardwareCheck.egais,
          ),
        if (isWindowsApp)
          const _Device(
            id: 'signature',
            icon: Icons.key_outlined,
            title: 'Рутокен',
            connected: null,
            idle: 'Электронная подпись организации',
            steps: [
              'Вставьте Рутокен в USB этого компьютера.',
              'Для ЕГАИС держите его вставленным всегда: УТМ подписывает им накладные и списания.',
              'Для «Честного знака» он нужен, чтобы войти в личный кабинет и подписать документы. '
                  'Продавать можно и без него: коды проверяет ТС ПИоТ.',
            ],
            trouble: [
              'На Рутокене горит огонёк. Не горит — вставьте в другой USB, лучше сзади корпуса, без удлинителя.',
              'Установлены «Драйверы Рутокен» с сайта rutoken.ru.',
              'Подпись закончилась — новую бесплатно выдаёт налоговая.',
            ],
            check: HardwareCheck.signature,
          ),
        _Device(
          id: 'marking',
          icon: Icons.qr_code_2,
          title: 'Честный знак',
          connected: HardwareCheck.markingOn,
          steps: const [
            'Нужен, если продаёте воду, пиво, табак и другие товары с маркировкой.',
            'Нажмите «Настроить» и впишите адрес ТС ПИоТ — программы, которую вы получили для проверки кодов.',
            'Вернитесь сюда и отсканируйте квадратный код на упаковке.',
          ],
          trouble: const [
            'Код читается только 2D-сканером или камерой.',
            'Программа ТС ПИоТ запущена, адрес вписан без ошибок.',
          ],
        ),
      ];

  Future<void> _check(_Device d) async {
    setState(() {
      _busy = d.id;
      _results.remove(d.id);
      _asking.remove(d.id);
    });
    final r = await d.check!();
    if (!mounted) return;
    setState(() {
      _busy = '';
      _results[d.id] = r;
      if (r.ok && d.ask != null) _asking.add(d.id);
    });
    if (!r.ok || d.ask == null) await _remember(d.id, r.ok);
  }

  Future<void> _answer(_Device d, bool yes) async {
    setState(() {
      _asking.remove(d.id);
      _results[d.id] = yes ? const HwResult(true, 'Работает') : const HwResult(false, 'Что проверить:');
    });
    await _remember(d.id, yes);
  }

  Future<void> _remember(String id, bool ok) async {
    await HardwareMemory.set(id, ok);
    if (mounted) setState(() {});
  }

  Future<void> _onCode(String code) async {
    setState(() {
      _open = 'scanner';
      _busy = HardwareCheck.markingOn ? 'marking' : '';
    });
    final r = await HardwareCheck.scan(code);
    if (!mounted) return;
    setState(() {
      _busy = '';
      _results['scanner'] = r.scan;
      if (r.marking != null) {
        _results['marking'] = r.marking!;
        _open = 'marking';
      }
    });
    await _remember('scanner', r.scan.ok);
    if (r.marking != null) await _remember('marking', r.marking!.ok);
  }

  Future<void> _setup(_Device d) async {
    final Widget? own = switch (d.id) {
      'drawer' => const CashDrawerSettingsScreen(),
      'scale' => const ScaleSettingsScreen(),
      _ => null,
    };
    if (own == null) {
      Navigator.of(context).pop(d.id);
      return;
    }
    await Navigator.of(context).push(MaterialPageRoute(builder: (_) => own));
    if (mounted) setState(() {});
  }

  @override
  Widget build(BuildContext context) {
    final list = _devices;
    final on = list.where((d) => d.connected ?? HardwareMemory.marks.containsKey(d.id)).toList();
    final done = on.where((d) => HardwareMemory.marks[d.id]?.ok ?? false).length;
    return HidScannerListener(
      onCode: _onCode,
      child: Scaffold(
        appBar: AppBar(title: const Text('Оборудование')),
        body: CenteredBody(
          maxWidth: Breakpoints.form,
          child: ListView(
            padding: const EdgeInsets.fromLTRB(16, 8, 16, 32),
            children: [
              Text(
                on.isEmpty ? 'Начнём с принтера' : 'Проверено $done из ${on.length}',
                key: const Key('hw-progress'),
                style: AppFonts.display(28),
              ),
              const SizedBox(height: 6),
              Text(
                'Подключайте только то, что у вас есть: касса работает и без оборудования. '
                'Проверка не пробивает чеков и не списывает денег.',
                style: TextStyle(color: AppColors.textMuted, height: 1.4),
              ),
              const SizedBox(height: 18),
              for (final d in list) _card(d),
            ],
          ),
        ),
      ),
    );
  }

  Widget _card(_Device d) {
    final open = _open == d.id;
    final mark = HardwareMemory.marks[d.id];
    final off = d.connected == false;
    final (String status, Color color) = off
        ? ('Не подключено', AppColors.textMuted)
        : mark == null
            ? (d.connected == null ? d.idle : 'Подключено — проверьте', AppColors.warning)
            : mark.ok
                ? ('Работает · ${_when(mark.at)}', AppColors.success)
                : ('Не работает · ${_when(mark.at)}', AppColors.danger);
    final r = _results[d.id];
    final busy = _busy == d.id;
    return Container(
      key: Key('hw-${d.id}'),
      margin: const EdgeInsets.only(bottom: 12),
      clipBehavior: Clip.antiAlias,
      decoration: BoxDecoration(
        color: AppColors.surface,
        borderRadius: BorderRadius.circular(20),
        border: Border.all(color: open ? AppColors.accent.withValues(alpha: 0.5) : AppColors.border),
      ),
      child: Material(
        type: MaterialType.transparency,
        child: Column(crossAxisAlignment: CrossAxisAlignment.stretch, children: [
          InkWell(
            onTap: () => setState(() => _open = open ? null : d.id),
            child: Padding(
              padding: const EdgeInsets.fromLTRB(16, 14, 12, 14),
              child: Row(children: [
                Icon(d.icon, color: off ? AppColors.textMuted : AppColors.accent),
                const SizedBox(width: 14),
                Expanded(
                  child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
                    Text(d.title, style: TextStyle(color: AppColors.textPrimary, fontSize: 16, fontWeight: FontWeight.w600)),
                    const SizedBox(height: 3),
                    Row(children: [
                      Container(width: 7, height: 7, decoration: BoxDecoration(color: color, shape: BoxShape.circle)),
                      const SizedBox(width: 7),
                      Expanded(child: Text(status, style: TextStyle(color: color, fontSize: 13))),
                    ]),
                  ]),
                ),
                Icon(open ? Icons.expand_less : Icons.expand_more, color: AppColors.textMuted),
              ]),
            ),
          ),
          if (open)
            Padding(
              padding: const EdgeInsets.fromLTRB(16, 0, 16, 16),
              child: Column(crossAxisAlignment: CrossAxisAlignment.stretch, children: [
                Divider(height: 1, color: AppColors.border),
                const SizedBox(height: 14),
                // Работает — шаги уже не нужны, остаётся проверка.
                if (off || d.check == null || (d.connected == null && mark == null)) ...[_numbered(d.steps), const SizedBox(height: 14)],
                if (busy) const LinearProgressIndicator(minHeight: 2),
                if (r != null) ...[_result(d, r), const SizedBox(height: 12)],
                if (_asking.contains(d.id)) ...[
                  Text(d.ask!, style: TextStyle(color: AppColors.textPrimary, fontSize: 16, fontWeight: FontWeight.w600)),
                  const SizedBox(height: 10),
                  Row(children: [
                    Expanded(
                      child: FilledButton(
                          key: Key('hw-${d.id}-yes'), onPressed: () => _answer(d, true), child: const Text('Да')),
                    ),
                    const SizedBox(width: 10),
                    Expanded(
                      child: OutlinedButton(
                          key: Key('hw-${d.id}-no'), onPressed: () => _answer(d, false), child: const Text('Нет')),
                    ),
                  ]),
                ] else
                  _buttons(d, off, busy),
              ]),
            ),
        ]),
      ),
    );
  }

  Widget _buttons(_Device d, bool off, bool busy) {
    final setup = d.connected == null
        ? null
        : off
            ? FilledButton(key: Key('hw-${d.id}-setup'), onPressed: () => _setup(d), child: const Text('Настроить'))
            : OutlinedButton(key: Key('hw-${d.id}-setup'), onPressed: () => _setup(d), child: const Text('Настроить'));
    final check = d.check == null || off
        ? null
        : FilledButton(
            key: Key('hw-${d.id}-check'), onPressed: busy || _busy.isNotEmpty ? null : () => _check(d), child: const Text('Проверить'));
    return Row(children: [
      if (check != null) Expanded(child: check),
      if (check != null && setup != null) const SizedBox(width: 10),
      if (setup != null) Expanded(child: setup),
    ]);
  }

  Widget _result(_Device d, HwResult r) => Container(
        width: double.infinity,
        padding: const EdgeInsets.all(12),
        decoration: BoxDecoration(
          color: AppColors.wash(r.ok ? AppColors.success : AppColors.danger, 0.10),
          borderRadius: BorderRadius.circular(16),
        ),
        child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
          Text(r.text, style: TextStyle(color: AppColors.textPrimary, height: 1.4, fontWeight: FontWeight.w600)),
          if (!r.ok) ...[const SizedBox(height: 10), _numbered(d.trouble)],
        ]),
      );

  Widget _numbered(List<String> items) => Column(children: [
        for (final (i, s) in items.indexed)
          Padding(
            padding: EdgeInsets.only(top: i == 0 ? 0 : 8),
            child: Row(crossAxisAlignment: CrossAxisAlignment.start, children: [
              SizedBox(
                width: 24,
                child: Text('${i + 1}', style: TextStyle(color: AppColors.accent, fontWeight: FontWeight.w700, height: 1.4)),
              ),
              Expanded(child: Text(s, style: TextStyle(color: AppColors.textPrimary, height: 1.4))),
            ]),
          ),
      ]);

  static String _when(DateTime t) {
    final n = DateTime.now();
    String two(int v) => v.toString().padLeft(2, '0');
    final day = t.year == n.year && t.month == n.month && t.day == n.day ? 'сегодня' : '${two(t.day)}.${two(t.month)}';
    return '$day в ${two(t.hour)}:${two(t.minute)}';
  }
}
