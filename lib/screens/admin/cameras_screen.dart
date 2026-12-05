import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:url_launcher/url_launcher.dart';

import '../../models/employee.dart';
import '../../services/gateway_api.dart';
import '../../theme/app_colors.dart';
import '../../utils/adaptive.dart';
import '../../utils/camera_links.dart';

/// Камеры заведения (касса, только SaaS): Админ → «Камеры». Те же камеры,
/// что в кабинете («Команда» → «Подозрительные действия»): марка
/// регистратора, адрес в сети заведения и канал — или свой шаблон ссылки,
/// или «только время». По ним «Журнал действий» открывает запись момента
/// события. Хранит сервер (/antifraud cameras/saveCameras), каждое изменение
/// попадает в журнал действий. Логин и пароль регистратора не храним —
/// программа просмотра спросит их сама. Видео в облако не уходит.
class CamerasScreen extends StatefulWidget {
  final Employee employee;
  const CamerasScreen({super.key, required this.employee});

  /// Запрос к серверу (тесты подменяют).
  static Future<Map<String, dynamic>> Function(String path, Map<String, dynamic> body) gatewayPost =
      (path, body) => GatewayApi.post(path, body);

  @override
  State<CamerasScreen> createState() => _CamerasScreenState();
}

class _Cam {
  String name, vendor, host, channel, template;
  _Cam({this.name = '', this.vendor = 'hikvision', this.host = '', this.channel = '1', this.template = ''});
  factory _Cam.from(Map m) => _Cam(
        name: (m['name'] ?? '').toString(),
        vendor: (m['vendor'] ?? 'hikvision').toString(),
        host: (m['host'] ?? '').toString(),
        channel: (m['channel'] ?? '1').toString(),
        template: (m['template'] ?? '').toString(),
      );
  _Cam copy() => _Cam(name: name, vendor: vendor, host: host, channel: channel, template: template);
  Map<String, dynamic> toMap() => {
        'name': name.trim().isEmpty ? 'Камера' : name.trim(),
        'vendor': vendor,
        if (vendor != 'template' && vendor != 'timeonly') 'host': cleanCameraHost(host),
        'channel': channel.trim().isEmpty ? '1' : channel.trim(),
        if (vendor == 'template') 'template': template.trim(),
      };
  String get pattern => cameraPattern(vendor: vendor, host: host, channel: channel, template: template);
  String? get problem => cameraProblem(vendor: vendor, host: host, channel: channel, template: template);
}

class _CamerasScreenState extends State<CamerasScreen> {
  List<_Cam>? _cams;
  String? _error;
  bool _saving = false;

  @override
  void initState() {
    super.initState();
    _load();
  }

  Future<void> _load() async {
    setState(() => _error = null);
    try {
      final r = await CamerasScreen.gatewayPost('antifraud', {'action': 'cameras'});
      if (!mounted) return;
      setState(() => _cams = [for (final c in (r['cameras'] as List? ?? const [])) if (c is Map) _Cam.from(c)]);
    } on GatewayException catch (e) {
      if (mounted) setState(() => _error = e.message);
    } catch (e) {
      if (mounted) setState(() => _error = 'Не загрузилось: $e');
    }
  }

  Future<void> _save(List<_Cam> next, String done) async {
    setState(() => _saving = true);
    try {
      final r = await CamerasScreen.gatewayPost('antifraud', {
        'action': 'saveCameras',
        'employeeName': widget.employee.name,
        'cameras': [for (final c in next) c.toMap()],
      });
      if (!mounted) return;
      setState(() => _cams = [for (final c in (r['cameras'] as List? ?? const [])) if (c is Map) _Cam.from(c)]);
      ScaffoldMessenger.of(context).showSnackBar(SnackBar(content: Text(done)));
    } on GatewayException catch (e) {
      if (mounted) ScaffoldMessenger.of(context).showSnackBar(SnackBar(content: Text(e.message)));
    } finally {
      if (mounted) setState(() => _saving = false);
    }
  }

  Future<void> _edit([int? index]) async {
    final cams = _cams ?? [];
    final cam = index == null ? _Cam(name: 'Камера ${cams.length + 1}') : cams[index].copy();
    final ok = await showModalBottomSheet<bool>(
      context: context,
      isScrollControlled: true,
      useSafeArea: true,
      builder: (ctx) => _CameraSheet(cam: cam, isNew: index == null),
    );
    if (ok != true) return;
    final next = [...cams];
    if (index == null) {
      next.add(cam);
    } else {
      next[index] = cam;
    }
    await _save(next, index == null ? 'Камера добавлена' : 'Камера сохранена');
  }

  Future<void> _remove(int index) async {
    final cams = _cams ?? [];
    final yes = await showDialog<bool>(
      context: context,
      builder: (ctx) => AlertDialog(
        title: Text('Убрать «${cams[index].name}»?'),
        content: const Text('Кнопка записи с этой камеры пропадёт из журнала действий. Изменение запишется в журнал.'),
        actions: [
          TextButton(onPressed: () => Navigator.pop(ctx, false), child: const Text('Отмена')),
          FilledButton(onPressed: () => Navigator.pop(ctx, true), child: const Text('Убрать')),
        ],
      ),
    );
    if (yes != true) return;
    await _save([...cams]..removeAt(index), 'Камера убрана');
  }

  @override
  Widget build(BuildContext context) {
    final muted = TextStyle(color: AppColors.textMuted, fontSize: 13.5, height: 1.4);
    final cams = _cams;
    return Scaffold(
      appBar: AppBar(title: const Text('Камеры')),
      floatingActionButton: cams == null || cams.length >= 32
          ? null
          : FloatingActionButton.extended(
              onPressed: _saving ? null : () => _edit(),
              icon: const Icon(Icons.add),
              label: const Text('Камера'),
            ),
      body: CenteredBody(
        maxWidth: 760,
        child: cams == null
            ? Center(
                child: _error == null
                    ? const CircularProgressIndicator()
                    : Padding(
                        padding: const EdgeInsets.all(24),
                        child: Column(mainAxisSize: MainAxisSize.min, children: [
                          Text(_error!, textAlign: TextAlign.center),
                          const SizedBox(height: 12),
                          OutlinedButton(onPressed: _load, child: const Text('Повторить')),
                        ]),
                      ),
              )
            : ListView(
                padding: const EdgeInsets.fromLTRB(16, 12, 16, 96),
                children: [
                  Text('У событий в «Активности и журнале» появится кнопка записи: касса откроет запись с камеры '
                      'за минуту до события и две после — в VLC или программе вашего регистратора. Видео остаётся '
                      'в заведении. Логин и пароль регистратора сюда не вписывайте — программа спросит их сама.',
                      style: muted),
                  const SizedBox(height: 12),
                  if (cams.isEmpty)
                    Card(
                      child: Padding(
                        padding: const EdgeInsets.all(16),
                        child: Text('Камер пока нет. Нажмите «＋ Камера» и выберите марку регистратора.', style: muted),
                      ),
                    ),
                  for (var i = 0; i < cams.length; i++)
                    Card(
                      margin: const EdgeInsets.only(bottom: 10),
                      child: ListTile(
                        minVerticalPadding: 12,
                        leading: CircleAvatar(
                          backgroundColor: AppColors.brass.withValues(alpha: .16),
                          child: Icon(Icons.videocam_outlined, color: AppColors.brass),
                        ),
                        title: Text(cams[i].name, style: const TextStyle(fontWeight: FontWeight.w600)),
                        subtitle: Text(
                          cams[i].vendor == 'timeonly'
                              ? 'Только время события'
                              : cams[i].vendor == 'template'
                                  ? 'Свой шаблон ссылки'
                                  : '${cameraVendor(cams[i].vendor).label.split(',').first} · ${cams[i].host} · канал ${cams[i].channel}',
                          maxLines: 2,
                          overflow: TextOverflow.ellipsis,
                        ),
                        onTap: _saving ? null : () => _edit(i),
                        trailing: IconButton(
                          tooltip: 'Убрать',
                          constraints: const BoxConstraints(minWidth: 48, minHeight: 48),
                          onPressed: _saving ? null : () => _remove(i),
                          icon: Icon(Icons.close, color: AppColors.textMuted),
                        ),
                      ),
                    ),
                  if (_saving) const Padding(padding: EdgeInsets.only(top: 8), child: LinearProgressIndicator()),
                ],
              ),
      ),
    );
  }
}

/// Окно камеры: название, марка, адрес и канал (или шаблон), проверка ссылки.
class _CameraSheet extends StatefulWidget {
  final _Cam cam;
  final bool isNew;
  const _CameraSheet({required this.cam, required this.isNew});

  @override
  State<_CameraSheet> createState() => _CameraSheetState();
}

class _CameraSheetState extends State<_CameraSheet> {
  String? _problem;

  _Cam get c => widget.cam;

  Future<void> _check() async {
    final p = c.problem;
    setState(() => _problem = p);
    if (p != null) return;
    final at = DateTime.now().subtract(const Duration(minutes: 5));
    final url = cameraRecordUrl(c.pattern, at);
    if (url.isEmpty) {
      setState(() => _problem = null);
      ScaffoldMessenger.of(context).showSnackBar(const SnackBar(content: Text('У этой камеры только время — запись ищут в программе регистратора')));
      return;
    }
    await showDialog<void>(
      context: context,
      builder: (ctx) => AlertDialog(
        title: const Text('Запись 5 минут назад'),
        content: SelectableText(url, style: const TextStyle(fontSize: 13)),
        actions: [
          TextButton(
            onPressed: () {
              Clipboard.setData(ClipboardData(text: url));
              Navigator.pop(ctx);
            },
            child: const Text('Скопировать'),
          ),
          FilledButton(
            onPressed: () async {
              Navigator.pop(ctx);
              final ok = await launchUrl(Uri.parse(url), mode: LaunchMode.externalApplication).catchError((Object _) => false);
              if (!ok && mounted) {
                ScaffoldMessenger.of(context).showSnackBar(
                    const SnackBar(content: Text('Нет программы для такой ссылки — поставьте VLC или приложение регистратора')));
              }
            },
            child: const Text('Открыть'),
          ),
        ],
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    final needsHost = c.vendor != 'template' && c.vendor != 'timeonly';
    return Padding(
      padding: EdgeInsets.only(bottom: MediaQuery.viewInsetsOf(context).bottom),
      child: ListView(
        shrinkWrap: true,
        padding: const EdgeInsets.fromLTRB(20, 16, 20, 20),
        children: [
          Text(widget.isNew ? 'Новая камера' : 'Камера', style: Theme.of(context).textTheme.titleLarge),
          const SizedBox(height: 12),
          TextFormField(
            initialValue: c.name,
            maxLength: 40,
            textCapitalization: TextCapitalization.sentences,
            decoration: const InputDecoration(labelText: 'Название', hintText: 'Касса, Бар, Вход'),
            onChanged: (v) => c.name = v,
          ),
          DropdownButtonFormField<String>(
            initialValue: cameraVendor(c.vendor).id,
            isExpanded: true,
            decoration: const InputDecoration(labelText: 'Марка регистратора'),
            items: [for (final v in kCameraVendors) DropdownMenuItem(value: v.id, child: Text(v.label, overflow: TextOverflow.ellipsis))],
            onChanged: (v) => setState(() {
              c.vendor = v ?? 'hikvision';
              _problem = null;
            }),
          ),
          if (needsHost) ...[
            const SizedBox(height: 8),
            TextFormField(
              initialValue: c.host,
              keyboardType: TextInputType.url,
              decoration: const InputDecoration(
                labelText: 'Адрес регистратора в сети заведения',
                hintText: '192.168.1.64',
                helperText: 'Без логина и пароля; порт можно через двоеточие',
              ),
              onChanged: (v) => c.host = v,
            ),
            const SizedBox(height: 8),
            TextFormField(
              initialValue: c.channel,
              decoration: const InputDecoration(labelText: 'Канал (номер камеры в регистраторе)', hintText: '1'),
              onChanged: (v) => c.channel = v,
            ),
          ],
          if (c.vendor == 'template') ...[
            const SizedBox(height: 8),
            TextFormField(
              initialValue: c.template,
              maxLines: 3,
              keyboardType: TextInputType.url,
              decoration: const InputDecoration(
                labelText: 'Шаблон ссылки на запись',
                hintText: 'rtsp://192.168.1.10/playback?start={start:iso}&end={end:iso}',
                helperText: 'Из инструкции регистратора. Время: {start:формат}, {end:формат} — '
                    'hik, dahua, compact, iso, unix, ru, date, time',
                helperMaxLines: 3,
              ),
              onChanged: (v) => c.template = v,
            ),
          ],
          if (_problem != null)
            Padding(
              padding: const EdgeInsets.only(top: 10),
              child: Text(_problem!, style: TextStyle(color: AppColors.danger)),
            ),
          const SizedBox(height: 16),
          Row(children: [
            Expanded(
              child: OutlinedButton.icon(
                style: OutlinedButton.styleFrom(minimumSize: const Size.fromHeight(48)),
                onPressed: _check,
                icon: const Icon(Icons.play_circle_outline),
                label: const Text('Проверить ссылку'),
              ),
            ),
            const SizedBox(width: 10),
            Expanded(
              child: FilledButton(
                style: FilledButton.styleFrom(minimumSize: const Size.fromHeight(48)),
                onPressed: () {
                  final p = c.problem;
                  if (p != null) {
                    setState(() => _problem = p);
                    return;
                  }
                  Navigator.pop(context, true);
                },
                child: const Text('Сохранить'),
              ),
            ),
          ]),
        ],
      ),
    );
  }
}
