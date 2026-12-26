import 'package:flutter/material.dart';

import '../../models/reservation_model.dart';
import '../../models/table_model.dart';
import '../../services/reservation_service.dart';
import '../../theme/app_colors.dart';
import '../../utils/human_error.dart';
import '../../widgets/editor_parts.dart';
import '../../widgets/save_bar.dart';
import '../../utils/ask_date.dart';

/// Перенос и правка брони: гость позвонил — «давайте на час позже и нас уже
/// шестеро». Раньше бронь приходилось отменять и заводить заново.
class ReservationEditScreen extends StatefulWidget {
  final ReservationModel reservation;

  /// Выбор стола на карте зала (карта — у экрана броней).
  final Future<TableModel?> Function(DateTime start, int minutes, int guests) pickTable;
  final Future<ReservationModel> Function(ReservationModel r)? save;
  const ReservationEditScreen({super.key, required this.reservation, required this.pickTable, this.save});

  @override
  State<ReservationEditScreen> createState() => _ReservationEditScreenState();
}

class _ReservationEditScreenState extends State<ReservationEditScreen> {
  static const _months = ['января', 'февраля', 'марта', 'апреля', 'мая', 'июня', 'июля', 'августа', 'сентября', 'октября', 'ноября', 'декабря'];
  static const _week = ['понедельник', 'вторник', 'среда', 'четверг', 'пятница', 'суббота', 'воскресенье'];

  late DateTime _start = widget.reservation.startTime;
  late int _guests = widget.reservation.guestsCount;
  late String _tableId = widget.reservation.tableId, _tableName = widget.reservation.tableName;
  late final _comment = TextEditingController(text: widget.reservation.comment);
  String? _error;
  bool _saving = false;

  @override
  void dispose() {
    _comment.dispose();
    super.dispose();
  }

  Future<void> _pickDate() async {
    final now = DateTime.now();
    final d = await askDay(
      context: context,
      initialDate: _start.isBefore(now) ? now : _start,
      firstDate: DateTime(now.year, now.month, now.day),
      lastDate: now.add(const Duration(days: 180)),
    );
    if (d != null) setState(() => _start = DateTime(d.year, d.month, d.day, _start.hour, _start.minute));
  }

  Future<void> _pickTime() async {
    final t = await showTimePicker(
      context: context,
      initialTime: TimeOfDay.fromDateTime(_start),
      builder: (c, child) => MediaQuery(data: MediaQuery.of(c).copyWith(alwaysUse24HourFormat: true), child: child!),
    );
    if (t != null) setState(() => _start = DateTime(_start.year, _start.month, _start.day, t.hour, t.minute));
  }

  Future<void> _pickTable() async {
    final t = await widget.pickTable(_start, widget.reservation.durationMinutes, _guests);
    if (t != null && mounted) {
      setState(() {
        _tableId = t.id;
        _tableName = t.name;
      });
    }
  }

  Future<void> _save() async {
    setState(() {
      _saving = true;
      _error = null;
    });
    try {
      final saved = await (widget.save ?? ReservationService().change)(widget.reservation.copyWith(
        startTime: _start,
        guestsCount: _guests,
        tableId: _tableId,
        tableName: _tableName,
        comment: _comment.text.trim(),
      ));
      if (mounted) Navigator.pop(context, saved);
    } catch (e) {
      if (mounted) {
        setState(() {
          _saving = false;
          _error = humanError(e);
        });
      }
    }
  }

  @override
  Widget build(BuildContext context) {
    String two(int v) => v.toString().padLeft(2, '0');
    return Scaffold(
      appBar: AppBar(title: Text('Бронь · ${widget.reservation.guestName}')),
      bottomNavigationBar: SaveBar(onPressed: _saving ? null : _save, saving: _saving),
      body: Center(
        child: ConstrainedBox(
          constraints: const BoxConstraints(maxWidth: 640),
          child: ListView(padding: const EdgeInsets.fromLTRB(16, 16, 16, 24), children: [
            EditorSection(title: 'Когда', padding: const EdgeInsets.fromLTRB(16, 4, 16, 4), children: [
              EditorRow(
                  key: const Key('res-date'),
                  label: 'День',
                  value: '${_start.day} ${_months[_start.month - 1]}, ${_week[_start.weekday - 1]}',
                  onTap: _pickDate),
              EditorRow(key: const Key('res-time'), label: 'Время', value: '${two(_start.hour)}:${two(_start.minute)}', onTap: _pickTime, last: true),
            ]),
            EditorSection(title: 'Гости и стол', padding: const EdgeInsets.fromLTRB(16, 8, 16, 4), children: [
              Row(children: [
                Expanded(child: Text('Гостей', style: TextStyle(fontSize: 15.5, color: AppColors.textPrimary))),
                IconButton(
                    key: const Key('res-guests-minus'),
                    tooltip: 'Меньше гостей',
                    onPressed: _guests > 1 ? () => setState(() => _guests--) : null,
                    icon: const Icon(Icons.remove_circle_outline)),
                SizedBox(width: 36, child: Text('$_guests', textAlign: TextAlign.center, style: const TextStyle(fontSize: 18, fontWeight: FontWeight.w700))),
                IconButton(
                    key: const Key('res-guests-plus'),
                    tooltip: 'Больше гостей',
                    onPressed: _guests < 99 ? () => setState(() => _guests++) : null,
                    icon: const Icon(Icons.add_circle_outline)),
              ]),
              EditorRow(key: const Key('res-table'), label: 'Стол', value: _tableName.isEmpty ? 'Подберём сами' : _tableName, onTap: _pickTable, last: true),
            ]),
            EditorSection(title: 'Пожелание', children: [
              TextField(controller: _comment, maxLength: 300, maxLines: 3, minLines: 1, decoration: const InputDecoration(labelText: 'Комментарий', counterText: '')),
            ]),
            if (_error != null) Text(_error!, key: const Key('res-error'), style: TextStyle(color: AppColors.danger, fontSize: 14.5)),
            const EditorHint('Стол занят на новое время — касса сама подберёт другой свободный и покажет его. Гость увидит изменения в приложении.'),
          ]),
        ),
      ),
    );
  }
}
