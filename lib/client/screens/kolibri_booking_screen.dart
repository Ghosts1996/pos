import 'package:flutter/material.dart' hide Text;
import '../../build_info.dart';
import '../widgets/booking_soon_card.dart';
import '../../utils/phone_utils.dart';
import '../../models/reservation_model.dart';
import '../../models/session_model.dart';
import '../../models/table_model.dart';
import '../../services/firestore_service.dart';
import '../../services/guest_link_service.dart';
import '../../services/reservation_service.dart';
import '../services/kolibri_auth_service.dart';
import '../../models/venue_models.dart';
import '../../services/venue_service.dart';
import '../../widgets/table_picker_map.dart';
import '../../services/app_scope.dart';
import '../services/chain_venue_switch.dart';
import '../theme/kolibri_theme.dart';
import '../services/guest_consent.dart';
import '../widgets/guest_consent_checks.dart';
import 'kolibri_menu_screen.dart';
import '../../utils/human_error.dart';
import '../../utils/table_label.dart';
import '../../utils/money.dart';
import '../i18n/tr_text.dart';
import '../i18n/guest_lang.dart';

/// Бронирование стола гостем. Слоты считаются по реальной занятости:
/// учитываются и другие брони, и открытые прямо сейчас чеки на POS,
/// поэтому «двойной посадки» не происходит.
class KolibriBookingScreen extends StatefulWidget {
  const KolibriBookingScreen({super.key});

  @override
  State<KolibriBookingScreen> createState() => _KolibriBookingScreenState();
}

class _KolibriBookingScreenState extends State<KolibriBookingScreen> {
  final _service = ReservationService();
  final _link = GuestLinkService();
  final _auth = KolibriAuthService();
  final _fs = FirestoreService();

  final _nameCtrl = TextEditingController();
  final _phoneCtrl = TextEditingController();
  final _commentCtrl = TextEditingController();
  // Поле телефона: к нему прокручиваем, если гость жмёт «Забронировать»
  // без номера (если поле ещё построено — кнопка на экран ниже).
  final _phoneKey = GlobalKey();
  String? _phoneError;

  DateTime _day = DateTime.now();
  /// Первый день в списке дат: после полуночи, пока идёт ночная смена, —
  /// вчерашний (SaaS, [_initFirstDay]).
  DateTime _firstDay = DateTime.now();
  int _guests = 2;
  int _duration = 90;
  DateTime? _slot;
  List<DateTime> _slots = const [];
  List<OrderItem> _preOrder = const [];
  TableModel? _pickedTable;

  bool _loadingSlots = false;
  bool _sending = false;
  VenueProfile? _venue;

  /// Профиль загружен, но часы работы не заданы ни на один день.
  bool get _hoursUnknown => _venue != null && VenueService.hoursNotConfigured(_venue!);

  // Стрим создаём один раз: если создавать его прямо в build() (как было),
  // каждый setState на этом экране — а их тут много (выбор даты, гостей,
  // длительности, загрузка слотов) — пересоздаёт Firestore-подписку.
  // StreamBuilder отписывается от старой и на миг до первого снэпшота новой
  // показывает null, из-за чего бронь в списке «мигала» и пропадала.
  late final Stream<List<ReservationModel>> _myReservations =
      _service.clientStream(_auth.uid);

  @override
  void initState() {
    super.initState();
    _prefill();
    _loadVenue();
    _loadSlots();
    if (kSaasMode) _initFirstDay();
  }

  /// В 00:30 пятницы при работе 16:00–02:00 ещё идёт ночь четверга: первым
  /// днём показываем четверг, и бронь на 01:00 возможна.
  Future<void> _initFirstDay() async {
    try {
      final d = await _service.currentWorkDay();
      final now = DateTime.now();
      if (!mounted || d.day == now.day) return;
      final untouched = _day.day == now.day && _day.month == now.month;
      setState(() {
        _firstDay = d;
        if (untouched) _day = d;
      });
      if (untouched) _loadSlots();
    } catch (_) {
      // Не узнали часы работы — список с сегодняшнего дня, как раньше.
    }
  }

  @override
  void dispose() {
    _nameCtrl.dispose();
    _phoneCtrl.dispose();
    _commentCtrl.dispose();
    _consent.dispose();
    super.dispose();
  }

  Future<void> _loadVenue() async {
    final v = await VenueService.instance.load();
    if (mounted) setState(() => _venue = v);
  }

  /// Номер уже привязан к профилю — менять его гость не может: к номеру
  /// привязаны бонусы. Правила тоже не пустят, а отказ уронил бы всю бронь.
  bool _phoneLocked = false;

  /// Сводка по выбранному времени: сколько столов свободно, сколько броней
  /// уже стоит и сколько столов может не освободиться из-за перезабивки.
  SlotStats? _stats;
  bool _loadingStats = false;
  // Номер последнего запроса сводки. Гость успевает потыкать несколько
  // времён подряд, ответы приходят не по порядку — без этого счётчика
  // на экране оседала сводка по времени, которое уже не выбрано.
  int _statsRequest = 0;

  final _consent = GuestConsent();

  Future<void> _prefill() async {
    final p = await _link.profileStream(_auth.uid).first;
    await _consent.load(_auth.uid, p);
    if (p != null && mounted) {
      _nameCtrl.text = p.name;
      _phoneCtrl.text = p.phone;
      setState(() => _phoneLocked = p.phone.isNotEmpty);
    }
  }

  /// Плашка «что на это время»: сколько столов свободно, сколько броней
  /// уже стоит и сколько столов может не освободиться из-за перезабивки.
  ///
  /// Гостю это отвечает на вопрос «стоит ли вообще пытаться», а заодно
  /// объясняет, почему подходящих столов меньше, чем он видит в зале.
  Widget _slotSummary() {
    if (_loadingStats) {
      return const Padding(
        padding: EdgeInsets.symmetric(vertical: 8),
        child: LinearProgressIndicator(),
      );
    }
    final st = _stats;
    if (st == null || st.isEmpty) return const SizedBox.shrink();

    final lines = <String>[
      st.freeTables > 0
          ? 'Свободных подходящих столов: ${st.freeTables}'
          : 'Подходящих свободных столов нет — попробуйте другое время',
      if (st.bookingsAtTime > 0)
        'На это время уже ${st.bookingsAtTime} ${pluralRu(st.bookingsAtTime, 'бронь', 'брони', 'броней')}',
      if (st.occupiedNow > 0)
        'Сейчас в зале занято ${st.occupiedNow} из ${st.tablesTotal}',
      if (st.riskyTables > 0)
        'Ещё ${st.riskyTables} ${pluralRu(st.riskyTables, 'стол освободится', 'стола освободятся', 'столов освободятся')} '
            'незадолго до брони — гости могут взять перезабивку и остаться',
    ];

    return Container(
      padding: const EdgeInsets.all(14),
      decoration: BoxDecoration(
        color: KolibriColors.surface,
        borderRadius: BorderRadius.circular(14),
        border: Border.all(
          color: st.freeTables > 0 ? KolibriColors.border : KolibriColors.warning,
        ),
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          for (final l in lines)
            Padding(
              padding: const EdgeInsets.only(bottom: 4),
              child: Row(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Text('· ', style: TextStyle(color: KolibriColors.textMuted)),
                  Expanded(
                    child: Text(l,
                        style: TextStyle(
                            color: KolibriColors.textMuted, fontSize: 13, height: 1.4)),
                  ),
                ],
              ),
            ),
        ],
      ),
    );
  }

  /// Сводка по выбранному времени. Только числа: имён и телефонов других
  /// гостей здесь нет и быть не должно.
  Future<void> _loadStats() async {
    final slot = _slot;
    if (slot == null) return;
    final request = ++_statsRequest;
    setState(() => _loadingStats = true);
    try {
      final stats = await _service.slotStats(
        start: slot,
        durationMinutes: _duration,
        guestsCount: _guests,
      );
      if (mounted && request == _statsRequest) setState(() => _stats = stats);
    } catch (_) {
      if (mounted && request == _statsRequest) setState(() => _stats = null);
    } finally {
      if (mounted && request == _statsRequest) {
        setState(() => _loadingStats = false);
      }
    }
  }

  Future<void> _loadSlots() async {
    setState(() {
      _loadingSlots = true;
      _slot = null;
      _stats = null;
      _loadingStats = false;
      _statsRequest++; // ответ на прошлое время уже не нужен
      _pickedTable = null; // выбор стола привязан к конкретному времени
    });
    try {
      final slots = await _service.availableSlots(
        day: _day,
        durationMinutes: _duration,
        guestsCount: _guests,
      );
      if (mounted) setState(() => _slots = slots);
    } catch (_) {
      if (mounted) setState(() => _slots = const []);
    }
    if (mounted) setState(() => _loadingSlots = false);
  }

  @override
  Widget build(BuildContext context) {
    return ListView(
      padding: const EdgeInsets.fromLTRB(20, 16, 20, 120),
      children: [
        // Плашка «придёте?» — дубль уведомления за 20 минут. Уведомление
        // могут не заметить или отключить, а это видно всякому, кто
        // открыл приложение.
        BookingSoonCard(clientUid: _auth.uid),
        Text('Бронь стола', style: KolibriFonts.display(34)),
        const SizedBox(height: 4),
        Text('Подтверждение придёт в приложение — обычно в течение 15 минут',
            style: TextStyle(color: KolibriColors.textMuted, fontSize: 13)),
        // Сеть заведений: бронь — в выбранном заведении; забронировать в
        // другом — выбор заведения и сразу сюда же.
        if (AppScope.chainId != null)
          Padding(
            padding: const EdgeInsets.only(top: 10),
            child: Material(
              color: KolibriColors.surface,
              borderRadius: BorderRadius.circular(14),
              child: Padding(
                padding: const EdgeInsets.fromLTRB(14, 10, 6, 10),
                child: Row(children: [
                  Icon(Icons.storefront_rounded, color: KolibriColors.primary, size: 22),
                  const SizedBox(width: 10),
                  Expanded(
                    child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
                      Text('Бронь в заведении', style: TextStyle(color: KolibriColors.textMuted, fontSize: 12)),
                      Text((_venue?.name ?? '').isNotEmpty ? _venue!.name : 'текущее заведение сети',
                          maxLines: 2,
                          overflow: TextOverflow.ellipsis,
                          style: const TextStyle(fontSize: 15, fontWeight: FontWeight.w700)),
                    ]),
                  ),
                  TextButton(
                    onPressed: () => ChainVenueSwitch.ask(openTab: ChainVenueSwitch.bookingTab),
                    child: const Text('Другое'),
                  ),
                ]),
              ),
            ),
          ),
        if (_venue != null && !_hoursUnknown)
          Padding(
            padding: const EdgeInsets.only(top: 6),
            child: Text(
              'Работаем ${_venue!.workingHours[_day.weekday]?.isNotEmpty == true ? _venue!.workingHours[_day.weekday]! : 'в этот день — выходной'}',
              style: TextStyle(color: KolibriColors.gold, fontSize: 13),
            ),
          ),
        const SizedBox(height: 20),

        _label('Дата'),
        SizedBox(
          height: 84,
          child: ListView.separated(
            scrollDirection: Axis.horizontal,
            itemCount: 14,
            separatorBuilder: (_, __) => const SizedBox(width: 10),
            itemBuilder: (_, i) {
              final d = DateTime(_firstDay.year, _firstDay.month, _firstDay.day + i, 12);
              final selected = d.day == _day.day && d.month == _day.month;
              return InkWell(
                onTap: () {
                  setState(() => _day = d);
                  _loadSlots();
                },
                borderRadius: BorderRadius.circular(14),
                child: Container(
                  width: 64,
                  decoration: BoxDecoration(
                    color: selected ? KolibriColors.primary : KolibriColors.surface,
                    borderRadius: BorderRadius.circular(14),
                    border: Border.all(color: KolibriColors.border),
                  ),
                  child: Column(
                    mainAxisAlignment: MainAxisAlignment.center,
                    children: [
                      Text(_weekday(d),
                          style: TextStyle(
                              fontSize: 12,
                              color: selected ? KolibriColors.onPrimary.withValues(alpha: 0.7) : KolibriColors.textMuted)),
                      const SizedBox(height: 4),
                      Text('${d.day}',
                          style: TextStyle(
                              fontSize: 20,
                              fontWeight: FontWeight.w700,
                              color: selected ? KolibriColors.onPrimary : KolibriColors.textPrimary)),
                    ],
                  ),
                ),
              );
            },
          ),
        ),

        const SizedBox(height: 20),
        _label('Гостей'),
        Wrap(
          spacing: 8,
          children: [1, 2, 3, 4, 5, 6, 8, 10]
              .map((n) => ChoiceChip(
                    label: Text('$n'),
                    selected: _guests == n,
                    onSelected: (_) {
                      setState(() => _guests = n);
                      _loadSlots();
                    },
                    backgroundColor: KolibriColors.surface,
                    selectedColor: KolibriColors.primary.withValues(alpha: 0.22),
                    side: BorderSide(color: KolibriColors.border),
                  ))
              .toList(),
        ),

        const SizedBox(height: 20),
        _label('Продолжительность'),
        Wrap(
          spacing: 8,
          // Шаг длительности под кальянный сеанс: час, полтора, три и
          // «на весь вечер». Двухчасовой вариант убран — им не пользовались.
          children: [60, 90, 180, 270]
              .map((m) => ChoiceChip(
                    label: Text(_durationLabel(m)),
                    selected: _duration == m,
                    onSelected: (_) {
                      setState(() => _duration = m);
                      _loadSlots();
                    },
                    backgroundColor: KolibriColors.surface,
                    selectedColor: KolibriColors.primary.withValues(alpha: 0.22),
                    side: BorderSide(color: KolibriColors.border),
                  ))
              .toList(),
        ),

        const SizedBox(height: 20),
        _label('Свободное время'),
        if (_loadingSlots)
          const Padding(
            padding: EdgeInsets.symmetric(vertical: 16),
            child: LinearProgressIndicator(),
          )
        else if (_slots.isEmpty)
          Padding(
            padding: const EdgeInsets.symmetric(vertical: 12),
            child: Text(
              _hoursUnknown
                  // Часы работы не заполнены вовсе — это не «закрыто
                  // каждый день», и гостю нужен рабочий путь, а не тупик.
                  ? 'Онлайн-бронь пока недоступна — заведение ещё не указало часы работы. '
                      '${(_venue?.phone ?? '').isNotEmpty ? 'Забронируйте по телефону ${_venue!.phone}.' : 'Забронируйте по телефону или у сотрудника.'}'
                  : _venue?.workingHours[_day.weekday]?.isNotEmpty == true
                      ? 'На этот день свободного времени нет — выберите другую дату'
                      : 'В этот день мы закрыты — выберите другую дату',
              style: TextStyle(color: KolibriColors.warning),
            ),
          )
        else
          Wrap(
            spacing: 8,
            runSpacing: 8,
            children: _slots
                .map((s) => ChoiceChip(
                      label: Text(_fmtTime(s)),
                      selected: _slot == s,
                      onSelected: (_) {
                        setState(() {
                          _slot = s;
                          _pickedTable = null;
                          _stats = null;
                        });
                        _loadStats();
                      },
                      backgroundColor: KolibriColors.surface,
                      selectedColor: KolibriColors.primary.withValues(alpha: 0.22),
                      side: BorderSide(color: KolibriColors.border),
                    ))
                .toList(),
          ),

        if (_slot != null) ...[
          const SizedBox(height: 16),
          _slotSummary(),
          const SizedBox(height: 20),
          _label('Стол'),
          OutlinedButton.icon(
            onPressed: _pickTable,
            icon: const Icon(Icons.table_restaurant),
            label: Text(_pickedTable == null
                ? 'Стол подберём автоматически — выбрать на карте'
                : 'Выбран: ${_pickedTable!.name} (${seatsLabel(_pickedTable!.seats)})'),
          ),
        ],

        const SizedBox(height: 24),
        _label('Контакты'),
        TextField(
          controller: _nameCtrl,
          decoration: InputDecoration(labelText: tr(context, 'Имя')),
        ),
        const SizedBox(height: 12),
        TextField(
          key: _phoneKey,
          controller: _phoneCtrl,
          keyboardType: TextInputType.phone,
          readOnly: _phoneLocked,
          onChanged: (_) {
            if (_phoneError != null) setState(() => _phoneError = null);
          },
          decoration: InputDecoration(
            labelText: tr(context, 'Телефон (обязательно)'),
            helperText: tr(context, _phoneLocked
                ? 'Сменить номер можно только через администратора'
                : 'По нему подтвердим бронь. Можно +7, 8 или просто 9…'),
            helperMaxLines: 2,
            errorText: _phoneError == null ? null : tr(context, _phoneError!),
            errorMaxLines: 2,
            suffixIcon: _phoneLocked
                ? Icon(Icons.lock_outline, size: 18, color: KolibriColors.textMuted)
                : null,
          ),
        ),
        const SizedBox(height: 12),
        TextField(
          controller: _commentCtrl,
          maxLines: 2,
          decoration: InputDecoration(
            labelText: tr(context, 'Пожелания'),
            hintText: tr(context, 'Диван у окна, день рождения, без музыки…'),
          ),
        ),

        const SizedBox(height: 20),
        OutlinedButton.icon(
          onPressed: () async {
            final items = await pickPreOrder(context);
            if (items != null && mounted) setState(() => _preOrder = items);
          },
          icon: const Icon(Icons.restaurant_menu),
          label: Text(_preOrder.isEmpty
              ? 'Добавить предзаказ (необязательно)'
              : 'Предзаказ: ${_preOrder.length} поз. на '
                  '${rub(_preOrder.fold<double>(0, (s, i) => s + i.total))}'),
        ),

        if ((_venue?.rules ?? '').isNotEmpty) ...[
          const SizedBox(height: 20),
          Container(
            padding: const EdgeInsets.all(14),
            decoration: BoxDecoration(
              color: KolibriColors.surface,
              borderRadius: BorderRadius.circular(14),
              border: Border.all(color: KolibriColors.border),
            ),
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                const Text('Правила заведения',
                    style: TextStyle(fontWeight: FontWeight.w600)),
                const SizedBox(height: 6),
                Text(_venue!.rules,
                    style: TextStyle(
                        color: KolibriColors.textMuted, fontSize: 13, height: 1.4)),
              ],
            ),
          ),
        ],

        const SizedBox(height: 24),
        // Поле телефона на экран выше — ошибку дублируем у самой кнопки.
        if (_phoneError != null) ...[
          const Text('Укажите номер телефона в «Контактах» — без него бронь не принимаем',
              style: TextStyle(color: KolibriColors.danger, fontSize: 13, height: 1.4)),
          const SizedBox(height: 10),
        ],
        ListenableBuilder(
          listenable: _consent,
          builder: (context, _) => Column(
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              if (!_consent.given) GuestConsentChecks(consent: _consent),
              FilledButton(
                onPressed: _slot == null || _sending || !_consent.ready ? null : _submit,
                child: _sending
                    ? const SizedBox(height: 20, width: 20, child: CircularProgressIndicator(strokeWidth: 2))
                    : Text(_slot == null
                        ? 'Выберите время'
                        : 'Забронировать на ${_fmtTime(_slot!)}'),
              ),
              if (_consent.given) GuestConsentChecks(consent: _consent),
            ],
          ),
        ),

        const SizedBox(height: 32),
        const Text('Мои брони', style: TextStyle(fontSize: 16, fontWeight: FontWeight.w600)),
        const SizedBox(height: 12),
        StreamBuilder<List<ReservationModel>>(
          stream: _myReservations,
          builder: (context, snap) {
            final list = snap.data ?? const <ReservationModel>[];
            if (list.isEmpty) {
              return Text('Пока броней нет',
                  style: TextStyle(color: KolibriColors.textMuted));
            }
            return Column(
              children: list.take(10).map(_reservationTile).toList(),
            );
          },
        ),
      ],
    );
  }

  Widget _reservationTile(ReservationModel r) {
    final active = r.status.blocksTable && r.endTime.isAfter(DateTime.now());
    return Card(
      margin: const EdgeInsets.only(bottom: 10),
      child: ListTile(
        leading: Icon(
          active ? Icons.event_available : Icons.history,
          color: active ? KolibriColors.primary : KolibriColors.textMuted,
        ),
        title: Text('${_fmtDate(r.startTime)} в ${_fmtTime(r.startTime)}'),
        subtitle: Text(
          '${r.guestsCount} чел. · ${r.tableName.isEmpty ? 'стол подберём' : r.tableName} · '
          '${r.status.label}',
          style: const TextStyle(fontSize: 12),
        ),
        trailing: active
            ? TextButton(
                onPressed: () => _cancel(r),
                child: const Text('Отменить',
                    style: TextStyle(color: KolibriColors.danger)),
              )
            : null,
      ),
    );
  }

  Future<void> _cancel(ReservationModel r) async {
    final ok = await showDialog<bool>(
      context: context,
      builder: (ctx) => AlertDialog(
        scrollable: true,
        title: const Text('Отменить бронь?'),
        content: Text('${_fmtDate(r.startTime)} в ${_fmtTime(r.startTime)}'),
        actions: [
          TextButton(onPressed: () => Navigator.pop(ctx, false), child: const Text('Нет')),
          FilledButton(onPressed: () => Navigator.pop(ctx, true), child: const Text('Отменить')),
        ],
      ),
    );
    if (ok == true) {
      await _service.cancel(r.id, by: 'guest');
      _loadSlots();
    }
  }

  /// Карта зала для выбора конкретного стола. Гостю не показываем, кто
  /// именно занимает другие столы (только время занятости) — это чужие
  /// личные данные, в отличие от карты на POS.
  Future<void> _pickTable() async {
    if (_slot == null) return;
    // Занятость — из обезличенного зеркала: чужие брони (имя, телефон)
    // приложению гостя читать нельзя.
    final allTables = await _fs.tablesStream().first;
    final free = await _service.availableTables(
      start: _slot!,
      durationMinutes: _duration,
      guestsCount: _guests,
    );
    final busy = await _service.dayBusySlots(_slot!);
    if (!mounted) return;

    final freeIds = free.map((t) => t.id).toSet();
    final busyIntervals = busy
        .map((b) => TableBusyInterval(tableId: b.tableId, startTime: b.start, endTime: b.end))
        .toList();

    final picked = await showModalBottomSheet<TableModel>(
      context: context,
      useSafeArea: true, isScrollControlled: true,
      backgroundColor: KolibriColors.surface,
      builder: (ctx) => DraggableScrollableSheet(
        initialChildSize: 0.75,
        minChildSize: 0.5,
        maxChildSize: 0.95,
        expand: false,
        builder: (ctx, scrollController) => Padding(
          padding: const EdgeInsets.all(12),
          child: Column(
            children: [
              const Padding(
                padding: EdgeInsets.only(bottom: 8),
                child: Text('Выберите стол', style: TextStyle(fontWeight: FontWeight.w600, fontSize: 16)),
              ),
              Expanded(
                child: TablePickerMap(
                  tables: allTables,
                  freeTableIds: freeIds,
                  busyIntervals: busyIntervals,
                  start: _slot!,
                  durationMinutes: _duration,
                  onSelect: (t) => Navigator.pop(ctx, t),
                ),
              ),
            ],
          ),
        ),
      ),
    );
    if (picked != null && mounted) setState(() => _pickedTable = picked);
  }

  /// Без номера бронь не отправляем: по нему заведение подтверждает бронь
  /// и ищет гостя, если тот опаздывает. Показываем ошибку у самого поля и
  /// прокручиваем к нему.
  bool _phoneOk(String phone) {
    final ok = isValidRuPhone(phone) ||
        // Номер из профиля менять нельзя — если он старого вида, но
        // похож на настоящий, принимаем как есть.
        (_phoneLocked && ReservationService.phoneLooksValid(phone));
    if (ok) return true;
    setState(() => _phoneError = _phoneCtrl.text.trim().isEmpty
        ? 'Укажите номер — без него бронь не принимаем'
        : phoneProblem(_phoneCtrl.text) ?? 'Проверьте номер: нужно 10 цифр после +7');
    final field = _phoneKey.currentContext;
    if (field != null) {
      Scrollable.ensureVisible(field,
          alignment: 0.3, duration: const Duration(milliseconds: 300));
    }
    return false;
  }

  Future<void> _submit() async {
    if (_slot == null) return;
    final phone = normalizePhone(_phoneCtrl.text.trim());
    if (!_phoneOk(phone)) return;
    setState(() => _sending = true);

    // Номер уже закреплён за другим профилем (гость сменил телефон или
    // переустановил приложение). Бронь всё равно принимаем — с этим
    // номером, но к профилю его не привязываем: иначе касса по номеру
    // нашла бы не того гостя и бонусы уехали бы не туда.
    var takenByOther = false;
    if (!_phoneLocked) {
      try {
        takenByOther = await _link.isPhoneTakenByOther(phone, _auth.uid);
      } catch (_) {
        // Не проверили — привяжем как обычно.
      }
    }

    try {
      await _consent.commit(_auth.uid);
      final profile = await _link.registerGuestProfile(
        _auth.uid,
        name: _nameCtrl.text.trim(),
        // Номер отправляем, только если он ещё не привязан: попытка
        // изменить привязанный отклоняется правилами базы и уронила бы
        // всю отправку брони — она идёт следующим шагом.
        phone: (!_phoneLocked && !takenByOther) ? phone : null,
      );

      await _service.create(ReservationModel(
        id: '',
        clientUid: profile.uid,
        guestName: _nameCtrl.text.trim().isEmpty ? 'Гость' : _nameCtrl.text.trim(),
        phone: phone,
        guestsCount: _guests,
        tableId: _pickedTable?.id ?? '',
        tableName: _pickedTable?.name ?? '',
        startTime: _slot!,
        durationMinutes: _duration,
        comment: _commentCtrl.text.trim(),
        preOrder: _preOrder,
        source: 'kolibri',
        createdAt: DateTime.now(),
      ));

      if (!mounted) return;
      setState(() {
        _preOrder = const [];
        _commentCtrl.clear();
        _pickedTable = null;
        // Номер теперь в профиле — дальше его меняет только администратор.
        _phoneLocked = profile.phone.isNotEmpty;
        if (_phoneLocked) _phoneCtrl.text = profile.phone;
      });
      await _loadSlots();
      if (!mounted) return;
      showDialog(
        context: context,
        builder: (ctx) => AlertDialog(
          scrollable: true,
          title: const Text('Бронь отправлена'),
          content: Text(
              'Мы придержим стол и подтвердим бронь в приложении. '
              'Если планы поменяются — отмените её здесь же.'
              '${takenByOther ? '\n\nНа этот номер уже есть другой профиль. Чтобы '
                  'бонусы копились в одном месте, назовите '
                  'сотруднику номер и «ID устройства» '
                  'из профиля — он объединит профили.' : ''}'),
          actions: [
            FilledButton(onPressed: () => Navigator.pop(ctx), child: const Text('Хорошо')),
          ],
        ),
      );
    } on ReservationTimeException catch (e) {
      if (mounted) {
        ScaffoldMessenger.of(context).showSnackBar(SnackBar(content: Text(humanError(e))));
        _loadSlots();
      }
    } on NoTablesAvailableException {
      if (mounted) {
        ScaffoldMessenger.of(context).showSnackBar(
          const SnackBar(content: Text('Это время только что заняли — выберите другое')),
        );
        _loadSlots();
      }
    } catch (e) {
      if (mounted) {
        ScaffoldMessenger.of(context).showSnackBar(SnackBar(content: Text(humanError(e))));
      }
    }
    if (mounted) setState(() => _sending = false);
  }

  /// «1 ч», «1 ч 30 м», «4 ч 30 м» — без ручных склеек в нескольких местах.
  String _durationLabel(int minutes) {
    final h = minutes ~/ 60;
    final m = minutes % 60;
    return m == 0 ? '$h ч' : '$h ч $m м';
  }

  Widget _label(String text) => Padding(
        padding: const EdgeInsets.only(bottom: 10),
        child: Text(text,
            style: TextStyle(
                fontSize: 15, fontWeight: FontWeight.w600, color: KolibriColors.textPrimary)),
      );

  String _weekday(DateTime d) =>
      const ['Пн', 'Вт', 'Ср', 'Чт', 'Пт', 'Сб', 'Вс'][d.weekday - 1];

  String _fmtDate(DateTime d) =>
      '${d.day.toString().padLeft(2, '0')}.${d.month.toString().padLeft(2, '0')}';

  String _fmtTime(DateTime d) =>
      '${d.hour.toString().padLeft(2, '0')}:${d.minute.toString().padLeft(2, '0')}';
}
