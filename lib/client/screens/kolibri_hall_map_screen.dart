import 'package:flutter/material.dart' hide Text;
import '../../models/table_model.dart';
import '../../services/app_scope.dart';
import '../../services/firestore_service.dart';
import '../theme/kolibri_theme.dart';
import '../../utils/hall_layout.dart';
import '../../widgets/hall_drawing_builder.dart';
import '../../widgets/hall_plan_view.dart';
import '../../widgets/hall_table_art.dart';
import '../../widgets/table_tile.dart';
import '../i18n/tr_text.dart';

/// Карта зала для гостя: схема столов с кассы в реальном времени, только
/// просмотр. Свободный стол — вместимость, занятый — подсказка про QR.
/// Сесть за стол можно только по QR на самом столе, чтобы счёт не
/// занимали удалённо.
class KolibriHallMapScreen extends StatefulWidget {
  /// true — режим выбора стола (для брони): возвращает выбранный стол.
  final bool pickMode;

  const KolibriHallMapScreen({super.key, this.pickMode = false});

  @override
  State<KolibriHallMapScreen> createState() => _KolibriHallMapScreenState();
}

class _KolibriHallMapScreenState extends State<KolibriHallMapScreen> {
  late final Stream<List<TableModel>> _tables = FirestoreService().tablesStream();

  /// Выбранная зона зала (терраса, VIP…): у каждой зоны своя схема.
  String? _zone;

  bool get pickMode => widget.pickMode;

  @override
  Widget build(BuildContext context) {
    return Scaffold(
      appBar: AppBar(title: Text(pickMode ? 'Выберите стол' : 'Карта зала')),
      body: StreamBuilder<List<TableModel>>(
        stream: _tables,
        builder: (context, snap) {
          if (snap.hasError) {
            return Center(
              child: Padding(
                padding: const EdgeInsets.all(32),
                child: Text('Не удалось загрузить карту зала',
                    style: TextStyle(color: KolibriColors.textMuted)),
              ),
            );
          }
          if (!snap.hasData) {
            return const Center(child: CircularProgressIndicator());
          }

          final all = snap.data!;
          if (all.isEmpty) {
            return Center(
              child: Text('Столы ещё не добавлены',
                  style: TextStyle(color: KolibriColors.textMuted)),
            );
          }

          final zones = hallZones(all);
          final zoneKeys = [...zones, if (zones.isNotEmpty && all.any((t) => t.zone.isEmpty)) ''];
          final zone = zoneKeys.isEmpty ? null : (zoneKeys.contains(_zone) ? _zone! : zoneKeys.first);
          final tables = zone == null ? all : all.where((t) => t.zone == zone).toList();
          final free = tables.where((t) => t.activeSessionIds.isEmpty).length;

          return Column(
            children: [
              if (zoneKeys.isNotEmpty)
                SizedBox(
                  height: 50,
                  child: ListView(
                    scrollDirection: Axis.horizontal,
                    padding: const EdgeInsets.fromLTRB(12, 8, 12, 0),
                    children: [
                      for (final z in zoneKeys)
                        Padding(
                          padding: const EdgeInsets.only(right: 8),
                          child: ChoiceChip(
                            label: Text(z.isEmpty ? kNoZoneLabel : z),
                            selected: z == zone,
                            onSelected: (_) => setState(() => _zone = z),
                          ),
                        ),
                    ],
                  ),
                ),
              Padding(
                padding: const EdgeInsets.fromLTRB(16, 12, 16, 10),
                child: Row(
                  children: [
                    _legend(busy: false, 'Свободно: $free'),
                    const SizedBox(width: 20),
                    _legend(busy: true, 'Занято: ${tables.length - free}'),
                  ],
                ),
              ),
              Expanded(
                // Та же схема, что расставил администратор на кассе, — на
                // одном логическом холсте для всех экранов (см.
                // hall_layout.dart): на телефоне её можно двигать пальцем.
                // По столам, а не по всей площадке: площадка теперь
                // больше, и целиком столы на ней были бы мелкими. Стены и
                // подписи — как нарисовал администратор.
                child: Container(
                  clipBehavior: Clip.antiAlias,
                  margin: const EdgeInsets.fromLTRB(12, 4, 12, 12),
                  decoration: BoxDecoration(
                    color: HallArt.now.ground,
                    borderRadius: BorderRadius.circular(22),
                    border: Border.all(color: KolibriColors.border),
                  ),
                  child: HallDrawingBuilder(
                    zone: zone ?? '',
                    builder: (context, walls, labels) => HallPlanView(
                      tables: tables,
                      walls: walls,
                      labels: labels,
                      fitToTables: true,
                      frameKey: 'zone:$zone',
                      lockId: '${AppScope.tenantId}/${zone ?? ''}',
                      tileBuilder: (t) => TableTile(
                        table: t,
                        guestView: true,
                        onTap: () => _onTap(context, t, t.activeSessionIds.isNotEmpty),
                      ),
                    ),
                  ),
                ),
              ),
            ],
          );
        },
      ),
    );
  }

  Widget _legend(String text, {required bool busy}) => Row(
        children: [
          Container(
            width: 20,
            height: 15,
            decoration: BoxDecoration(
              color: busy ? HallArt.now.wood : HallArt.now.idle,
              borderRadius: BorderRadius.circular(5),
              border: Border.all(color: busy ? HallArt.now.ring : KolibriColors.border, width: busy ? 2 : 1),
            ),
          ),
          const SizedBox(width: 8),
          Text(text, style: TextStyle(color: KolibriColors.textMuted, fontSize: 13)),
        ],
      );

  /// Только просмотр: открыть счёт можно лишь по QR на самом столе.
  void _onTap(BuildContext context, TableModel table, bool busy) {
    if (pickMode) {
      Navigator.pop(context, table);
      return;
    }

    if (!busy) {
      ScaffoldMessenger.of(context).showSnackBar(
        SnackBar(content: Text('${table.name} свободен — забронируйте его на вкладке «Бронь»')),
      );
      return;
    }

    ScaffoldMessenger.of(context).showSnackBar(
      SnackBar(content: Text(
          'Это ваш стол? Отсканируйте QR-код на столе «${table.name}», чтобы открыть свой счёт.')),
    );
  }
}
