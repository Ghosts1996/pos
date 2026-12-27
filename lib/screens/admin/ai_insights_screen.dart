import 'dart:async';

import 'package:cloud_firestore/cloud_firestore.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:url_launcher/url_launcher.dart';

import '../../build_info.dart';
import '../../services/ai/ai_agents.dart';
import '../../services/ai/ai_context_service.dart';
import '../../services/ai/ai_settings.dart';
import '../../services/app_scope.dart';
import '../../services/gateway_api.dart';
import '../../services/people_directory.dart';
import '../../theme/app_colors.dart';
import '../../utils/adaptive.dart';
import '../../utils/human_error.dart';
import '../../widgets/ai_assistant_sheet.dart';
import '../../widgets/ai_rich_text.dart';
import 'purchase_screen.dart';
import '../../utils/ask_date.dart';

/// Вид разбора: что считает ИИ, подпись, значок.
class _Kind {
  final String id;
  final String title;
  final String hint;
  final IconData icon;
  final Color Function() color;
  final bool usesPeriod;
  const _Kind(this.id, this.title, this.hint, this.icon, this.color, {this.usesPeriod = false});
}

final _kinds = <_Kind>[
  _Kind('sales', 'Разбор выручки', 'Что выросло и что просело, план на неделю', Icons.trending_up_rounded,
      () => AppColors.copper, usesPeriod: true),
  _Kind('restock', 'Заявка на закупку', 'Что заказать на 7 дней по расходу', Icons.local_shipping_outlined,
      () => AppColors.warning),
  if (kSaasMode) ...[
    _Kind('menu', 'Разбор меню', 'Звёзды и балласт, где поднять цену', Icons.restaurant_menu_rounded, () => AppColors.brass, usesPeriod: true),
    _Kind('forecast', 'Прогноз на неделю', 'Пики по дням и часам с учётом броней', Icons.insights_rounded,
        () => AppColors.palette.tableOccupied),
    _Kind('shift', 'Контроль смен', 'Возвраты, скидки, закрытия без оплаты', Icons.fact_check_outlined, () => AppColors.danger, usesPeriod: true),
  ],
  _Kind('reviews', 'Отзывы гостей', 'Что хвалят и что чинить первым', Icons.reviews_outlined, () => AppColors.success),
  _Kind('marketing', 'Идеи акций', 'Акции под тихие часы и залежавшееся', Icons.campaign_outlined,
      () => AppColors.brass),
  _Kind('hostess', 'Брони на смену', 'Кого ждать и как рассадить', Icons.event_seat_outlined,
      () => AppColors.palette.tableOccupied),
  // SaaS: события видеоконтроля и «матрицу сговора» собирает сервер (vision.js).
  if (kSaasMode)
    _Kind('vision', 'Видеоконтроль и касса', 'Риски, сговор, что посмотреть на записи', Icons.videocam_outlined, () => AppColors.danger),
];

/// «ИИ-разборы» для администратора. В SaaS разбор считает сервер
/// (saas-gateway/ai-reports.js): касса собирает данные и отдаёт задание —
/// экран можно закрыть, готовый разбор будет ждать здесь. Хранятся в
/// tenants/{t}/aiReports, свежий разбор каждого вида — сверху.
class AiInsightsScreen extends StatefulWidget {
  const AiInsightsScreen({super.key});

  @override
  State<AiInsightsScreen> createState() => _AiInsightsScreenState();
}

class _AiInsightsScreenState extends State<AiInsightsScreen> {
  final _ai = AiService.instance;
  String _selected = 'sales';
  String? _preparing; // вид, для которого касса сейчас собирает данные
  String? _error;
  String? _errorKind;

  /// Разбор не вышел, потому что этот помощник выключен.
  String? _offAgent;
  StreamSubscription<QuerySnapshot<Map<String, dynamic>>>? _sub;
  List<Map<String, dynamic>> _reports = const [];
  bool _loaded = false;

  // Без SaaS (или без сервера) — как раньше, прямо с кассы.
  String _localText = '';
  bool _localBusy = false;

  DateTimeRange _range = DateTimeRange(
    start: DateTime.now().subtract(const Duration(days: 7)),
    end: DateTime.now(),
  );

  bool get _server => kSaasMode && kSaasGatewayUrl.isNotEmpty;

  @override
  void initState() {
    super.initState();
    if (_server) {
      _sub = AppScope.col('aiReports').orderBy('createdAt', descending: true).limit(40).snapshots().listen((s) {
        if (!mounted) return;
        setState(() {
          _loaded = true;
          _reports = [for (final d in s.docs) {...d.data(), 'id': d.id}];
          if (!_reports.any((r) => r['kind'] == _selected) && _reports.isNotEmpty && _preparing == null) {
            _selected = '${_reports.first['kind']}';
          }
        });
      }, onError: (_) {
        if (mounted) setState(() => _loaded = true);
      });
    }
  }

  @override
  void dispose() {
    _sub?.cancel();
    super.dispose();
  }

  Map<String, dynamic>? _latest(String kind) {
    for (final r in _reports) {
      if (r['kind'] == kind) return r;
    }
    return null;
  }

  /// Видеоконтроль: вопрос владельца — данные (события, сговор) сервер берёт сам.
  Future<void> _createVision(_Kind kind) async {
    final ctrl = TextEditingController(text: 'Что проверить на записях камер в первую очередь и почему?');
    final q = await showDialog<String>(
      context: context,
      builder: (ctx) => AlertDialog(
        scrollable: true,
        title: const Text('Вопрос по кассе и камерам'),
        content: TextField(controller: ctrl, maxLines: 3, maxLength: 400, decoration: const InputDecoration(hintText: 'Например: кто чаще отменяет после предчека?')),
        actions: [
          TextButton(onPressed: () => Navigator.pop(ctx), child: const Text('Отмена')),
          FilledButton(onPressed: () => Navigator.pop(ctx, ctrl.text.trim()), child: const Text('Спросить')),
        ],
      ),
    );
    if (q == null || q.isEmpty) return;
    setState(() {
      _selected = kind.id;
      _preparing = kind.id;
      _error = null;
    });
    try {
      await GatewayApi.post('aiReport', {
        'action': 'start',
        'kind': 'vision',
        'title': kind.title,
        'days': 30,
        'system': [
          'Ты — аналитик кассы и видеоконтроля заведения. Отвечай по-русски, коротко, по делу, без разметки. '
              'Опирайся только на записи ниже. Когда говоришь о событии, ставь его метку в квадратных скобках, например [E2] — '
              'у метки появится кнопка «Смотреть момент». Не обвиняй людей: предлагай проверить запись.',
        ],
        'user': q,
      });
    } catch (e) {
      if (mounted) setState(() { _error = humanError(e); _errorKind = kind.id; });
    } finally {
      if (mounted) setState(() => _preparing = null);
    }
  }

  Future<void> _create(_Kind kind) async {
    if (kSaasMode && !AiSettingsStore.instance.current.isReady) {
      // Без ИИ заявку на закупку считает сама касса.
      if (kind.id == 'restock') return _openPlan();
      setState(() {
        _selected = kind.id;
        _error = 'ИИ не подключён: Админ → «Настройки ИИ» → вставьте ключ.';
        _errorKind = kind.id;
        _offAgent = null;
      });
      return;
    }
    if (kind.id == 'vision') return _createVision(kind);
    setState(() {
      _selected = kind.id;
      _preparing = kind.id;
      _error = null;
      _offAgent = null;
    });
    try {
      // Сбор данных за период — не дольше минуты (без связи база отвечала
      // долго, и плитка «готовится» крутилась вечно).
      final p = await _ai.reportPrompt(kind.id, from: _range.start, to: _range.end).timeout(
          const Duration(seconds: 60),
          onTimeout: () => throw StateError('Данные за период собираются слишком долго — проверьте связь и попробуйте ещё раз'));
      if (!p.agentEnabled) {
        if (mounted) setState(() => _offAgent = p.agentId);
        throw StateError('Помощник «${p.agentTitle}» выключен');
      }
      if (_server) {
        final res = await GatewayApi.post('aiReport', {
          'action': 'start',
          'kind': kind.id,
          'title': kind.title,
          if (kind.usesPeriod) 'period': {'from': _range.start.toIso8601String(), 'to': _range.end.toIso8601String()},
          'system': p.system,
          'user': p.user,
          'heavy': p.heavy,
          'aliases': p.aliases,
        });
        if (res['same'] == true && mounted) {
          ScaffoldMessenger.of(context)
              .showSnackBar(const SnackBar(content: Text('Данные с прошлого раза не изменились — разбор тот же')));
        }
      } else {
        setState(() => _localBusy = true);
        final text = await _runLocal(kind.id);
        if (mounted) setState(() => _localText = text);
      }
    } catch (e) {
      if (mounted) setState(() { _error = e is StateError ? e.message : humanError(e); _errorKind = kind.id; });
    } finally {
      if (mounted) setState(() => _preparing = null);
      if (mounted) setState(() => _localBusy = false);
    }
  }

  Future<void> _openPlan() =>
      Navigator.of(context).push(MaterialPageRoute<void>(builder: (_) => const PurchaseScreen()));

  /// Включить помощника и сразу сделать разбор — не искать его в настройках.
  Future<void> _enableAgent(_Kind kind) async {
    final id = _offAgent;
    if (id == null) return;
    try {
      final store = AiSettingsStore.instance, now = store.current;
      await store.save(now.copyWith(agents: {...now.agents, id: true}));
    } catch (e) {
      if (mounted) setState(() => _error = humanError(e));
      return;
    }
    if (mounted) await _create(kind);
  }

  Future<String> _runLocal(String kind) => switch (kind) {
        'sales' => _ai.analyzeSales(from: _range.start, to: _range.end),
        'restock' => _ai.restockPlan(),
        'reviews' => _ai.reviewDigest(),
        'marketing' => _ai.marketingIdeas(),
        _ => _ai.hostessBriefing(),
      };

  Future<void> _pickRange() async {
    final picked = await askDays(
      context: context,
      firstDate: DateTime(2023),
      lastDate: DateTime.now().add(const Duration(days: 1)),
      initialDateRange: _range,
    );
    if (picked != null) setState(() => _range = picked);
  }

  @override
  Widget build(BuildContext context) {
    final ready = AiSettingsStore.instance.current.isReady;
    return Scaffold(
      appBar: AppBar(
        title: const Text('ИИ-разборы'),
        actions: [
          IconButton(
            tooltip: 'Спросить аналитика',
            icon: const Icon(Icons.chat_bubble_outline),
            onPressed: () => AiAssistantSheet.show(
              context,
              agent: AiAgents.analyst,
              asyncContextBuilder: AiService.instance.analystContext,
              quickPrompts: const ['Почему упал средний чек?', 'Какие позиции убрать из меню?', 'Когда ставить вторую смену?'],
            ),
          ),
        ],
      ),
      body: CenteredBody(
        maxWidth: 760,
        child: ListView(
          padding: const EdgeInsets.fromLTRB(16, 12, 16, 32),
          children: [
            if (!ready)
              Container(
                margin: const EdgeInsets.only(bottom: 12),
                padding: const EdgeInsets.all(14),
                decoration: BoxDecoration(
                  color: AppColors.wash(AppColors.warning, 0.12),
                  borderRadius: BorderRadius.circular(18),
                ),
                child: Text('ИИ не подключён — откройте «Настройки ИИ» и вставьте ключ.',
                    style: TextStyle(color: AppColors.warning)),
              ),
            Text(
              _server
                  ? 'Нажмите на разбор — он готовится на сервере. Экран можно закрыть: готовый разбор будет ждать здесь.'
                  : 'Нажмите на разбор — ИИ посчитает его по данным заведения.',
              style: TextStyle(color: AppColors.textMuted, height: 1.35),
            ),
            const SizedBox(height: 14),
            for (final k in _kinds) _kindTile(k),
            const SizedBox(height: 8),
            _resultCard(),
          ],
        ),
      ),
    );
  }

  Widget _kindTile(_Kind k) {
    final r = _server ? _latest(k.id) : null;
    final status = '${r?['status'] ?? ''}';
    final selected = _selected == k.id;
    final busy = _preparing == k.id || status == 'running';
    String sub;
    if (busy) {
      sub = 'Готовится…';
    } else if (status == 'done') {
      sub = 'Готов · ${_when(r!['doneAt'] ?? r['createdAt'])}';
    } else if (status == 'failed') {
      sub = 'Не удался — нажмите, чтобы повторить';
    } else {
      sub = k.hint;
    }
    final color = k.color();
    return Padding(
      padding: const EdgeInsets.only(bottom: 10),
      child: Material(
        color: selected ? AppColors.wash(color, 0.10) : AppColors.surface,
        borderRadius: BorderRadius.circular(20),
        child: InkWell(
          borderRadius: BorderRadius.circular(20),
          onTap: () {
            if (_server && r != null && status != 'failed') {
              setState(() { _selected = k.id; if (_errorKind != k.id) _error = null; });
            } else if (!busy) {
              _create(k);
            }
          },
          child: Container(
            padding: const EdgeInsets.fromLTRB(14, 12, 12, 12),
            decoration: BoxDecoration(
              borderRadius: BorderRadius.circular(20),
              border: Border.all(color: selected ? color.withValues(alpha: 0.55) : AppColors.border),
            ),
            child: Row(
              children: [
                Container(
                  width: 40,
                  height: 40,
                  decoration: BoxDecoration(
                      color: selected && AppColors.isLight ? AppColors.surface : AppColors.wash(color, 0.14),
                      borderRadius: BorderRadius.circular(16)),
                  child: Icon(k.icon, color: color, size: 22),
                ),
                const SizedBox(width: 12),
                Expanded(
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      Text(k.title, style: TextStyle(fontWeight: FontWeight.w700, color: AppColors.textPrimary)),
                      const SizedBox(height: 2),
                      Text(sub,
                          maxLines: 2,
                          overflow: TextOverflow.ellipsis,
                          style: TextStyle(
                              fontSize: 12.5,
                              color: status == 'failed' ? AppColors.danger : AppColors.textMuted)),
                    ],
                  ),
                ),
                if (busy)
                  const SizedBox(width: 20, height: 20, child: CircularProgressIndicator(strokeWidth: 2))
                else
                  Icon(status == 'done' ? Icons.check_circle_rounded : Icons.chevron_right_rounded,
                      color: status == 'done' ? AppColors.success : AppColors.textMuted),
              ],
            ),
          ),
        ),
      ),
    );
  }

  Widget _resultCard() {
    final kind = _kinds.firstWhere((k) => k.id == _selected, orElse: () => _kinds.first);
    if (_error != null && _errorKind == kind.id) {
      return _panel(
          kind,
          Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
            Text(_error!, style: TextStyle(color: AppColors.danger)),
            if (_offAgent != null) ...[
              const SizedBox(height: 12),
              FilledButton(
                  key: const Key('ai-agent-on'), onPressed: () => _enableAgent(kind), child: const Text('Включить и сделать разбор')),
            ],
          ]),
          action: _offAgent != null ? null : 'Попробовать снова');
    }
    if (!_server) {
      if (_localBusy) return _panel(kind, _waiting('Считаю и анализирую…'));
      if (_localText.isEmpty) return const SizedBox.shrink();
      return _panel(kind, AiRichText(_localText, style: TextStyle(color: AppColors.textPrimary, height: 1.45)),
          action: 'Обновить разбор');
    }
    if (!_loaded) return const Padding(padding: EdgeInsets.all(24), child: Center(child: CircularProgressIndicator()));
    final r = _latest(kind.id);
    if (_preparing == kind.id) return _panel(kind, _waiting('Собираю данные заведения…'));
    if (r == null) return const SizedBox.shrink();
    final status = '${r['status']}';
    if (status == 'running') {
      return _panel(kind, _waiting('Готовлю разбор. Можно закрыть экран — он сохранится и будет ждать здесь.'));
    }
    if (status == 'failed') {
      return _panel(kind, Text('${r['error'] ?? 'Разбор не удался'}', style: TextStyle(color: AppColors.danger)),
          action: 'Создать заново');
    }
    // Видеоконтроль: сервер подставляет номера сотрудников вида staff:<id> — имя из справочника.
    final aliases = (r['aliases'] is Map)
        ? Map<String, String>.from((r['aliases'] as Map).map((k, v) => MapEntry('$k', '$v'.startsWith('staff:') ? Pd.whoName('$v') : '$v')))
        : <String, String>{};
    final text = AiPseudonyms.restoreWith('${r['text'] ?? ''}', aliases);
    final refs = r['refs'] is Map ? Map<String, dynamic>.from(r['refs'] as Map) : const <String, dynamic>{};
    final period = r['period'] is Map ? r['period'] as Map : null;
    return _panel(
      kind,
      Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Text(
            [
              if (period != null) 'Период ${_day(period['from'])} — ${_day(period['to'])}',
              'готов ${_when(r['doneAt'] ?? r['createdAt'])}',
            ].join(' · '),
            style: TextStyle(color: AppColors.textMuted, fontSize: 12.5),
          ),
          const SizedBox(height: 12),
          AiRichText(text, style: TextStyle(color: AppColors.textPrimary, height: 1.45)),
          if (refs.isNotEmpty) VisionMomentButtons(text: text, refs: refs),
        ],
      ),
      action: kind.id == 'vision' ? 'Задать вопрос' : 'Обновить разбор',
    );
  }

  Widget _waiting(String text) => Padding(
        padding: const EdgeInsets.symmetric(vertical: 18),
        child: Row(
          children: [
            const SizedBox(width: 22, height: 22, child: CircularProgressIndicator(strokeWidth: 2.4)),
            const SizedBox(width: 14),
            Expanded(child: Text(text, style: TextStyle(color: AppColors.textMuted, height: 1.35))),
          ],
        ),
      );

  Widget _panel(_Kind kind, Widget child, {String? action}) => Container(
        margin: const EdgeInsets.only(top: 6),
        padding: const EdgeInsets.fromLTRB(16, 14, 16, 12),
        decoration: BoxDecoration(
          color: AppColors.surface,
          borderRadius: BorderRadius.circular(22),
          border: Border.all(color: AppColors.border),
        ),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Row(
              children: [
                Expanded(
                  child: Text(kind.title,
                      style: TextStyle(fontSize: 18, fontWeight: FontWeight.w800, color: AppColors.textPrimary)),
                ),
                if (kind.usesPeriod)
                  TextButton.icon(
                    onPressed: _pickRange,
                    icon: const Icon(Icons.date_range, size: 18),
                    label: Text('${_fmt(_range.start)} — ${_fmt(_range.end)}'),
                  ),
              ],
            ),
            const SizedBox(height: 8),
            child,
            if (kSaasMode && kind.id == 'restock') ...[
              const SizedBox(height: 10),
              TextButton.icon(
                key: const Key('ai-plan-plain'),
                onPressed: _openPlan,
                icon: const Icon(Icons.checklist_rounded, size: 18),
                label: const Text('Открыть список «Что заказать»'),
              ),
            ],
            if (action != null) ...[
              const SizedBox(height: 12),
              OutlinedButton.icon(
                onPressed: _preparing != null ? null : () => _create(kind),
                icon: const Icon(Icons.refresh_rounded, size: 18),
                label: Text(action),
              ),
            ],
          ],
        ),
      );

  static String _fmt(DateTime d) => '${d.day.toString().padLeft(2, '0')}.${d.month.toString().padLeft(2, '0')}';

  static String _day(Object? iso) {
    final d = DateTime.tryParse('${iso ?? ''}');
    return d == null ? '' : _fmt(d);
  }

  static String _when(Object? v) {
    final d = v is Timestamp ? v.toDate() : (v is DateTime ? v : null);
    if (d == null) return '';
    final now = DateTime.now();
    final hm = '${d.hour.toString().padLeft(2, '0')}:${d.minute.toString().padLeft(2, '0')}';
    if (d.year == now.year && d.month == now.month && d.day == now.day) return 'сегодня в $hm';
    return '${_fmt(d)} в $hm';
  }
}

/// Кнопки «Смотреть момент (−7 с)» под ответом ИИ: по меткам [E1], [E2]…,
/// которые ИИ упомянул в тексте. Ссылка — из облака/регистратора заведения
/// (сервер построил её с прероллом 7 секунд); без ссылки — точное время.
class VisionMomentButtons extends StatelessWidget {
  final String text;
  final Map<String, dynamic> refs;
  const VisionMomentButtons({super.key, required this.text, required this.refs});

  static List<String> mentioned(String text, Iterable<String> keys) {
    final seen = <String>[];
    for (final m in RegExp(r'\[(E\d{1,3})\]').allMatches(text)) {
      final k = m.group(1)!;
      if (keys.contains(k) && !seen.contains(k)) seen.add(k);
    }
    return seen.take(8).toList();
  }

  Future<void> _open(BuildContext context, Map ref) async {
    final links = (ref['video_deep_links'] as List? ?? const []).whereType<Map>().toList();
    final exact = links.where((l) => l['exact'] == true && '${l['url']}'.isNotEmpty).toList();
    final link = exact.isNotEmpty ? exact.first : (links.isNotEmpty ? links.first : null);
    final url = link == null ? '' : '${link['url']}';
    if (link != null && link['exact'] == true && url.isNotEmpty) {
      final ok = await launchUrl(Uri.parse(url), mode: LaunchMode.externalApplication).catchError((Object _) => false);
      if (ok) return;
    }
    if (!context.mounted) return;
    await showDialog<void>(
      context: context,
      builder: (ctx) => AlertDialog(
        title: Text('${ref['label'] ?? 'Событие'}'),
        content: SelectableText([
          if (link != null) 'Камера: ${link['camera']}',
          if (link != null) 'Запись с ${link['local_time']} (за ${link['preroll_sec'] ?? 7} секунд до события)',
          if (url.isNotEmpty) url,
          if (link == null) 'Камеры не подключены: Админ → «Настройки» → «Камеры».',
        ].join('\n')),
        actions: [
          if (url.isNotEmpty)
            TextButton(
                onPressed: () {
                  Clipboard.setData(ClipboardData(text: url));
                  Navigator.pop(ctx);
                },
                child: const Text('Скопировать')),
          FilledButton(onPressed: () => Navigator.pop(ctx), child: const Text('Понятно')),
        ],
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    final keys = mentioned(text, refs.keys);
    if (keys.isEmpty) return const SizedBox.shrink();
    return Padding(
      padding: const EdgeInsets.only(top: 12),
      child: Wrap(spacing: 8, runSpacing: 8, children: [
        for (final k in keys)
          if (refs[k] is Map)
            OutlinedButton.icon(
              style: OutlinedButton.styleFrom(minimumSize: const Size(0, 44)),
              onPressed: () => _open(context, refs[k] as Map),
              icon: const Icon(Icons.play_circle_outline, size: 18),
              label: Text('$k · Смотреть момент', maxLines: 1, overflow: TextOverflow.ellipsis),
            ),
      ]),
    );
  }
}
