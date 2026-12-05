// Памятки гида (п. 12): «Одежда», «Погода», «Деньги и связь»… — видны всем без интернета.
import 'package:flutter/material.dart';

import '../app_state.dart';
import '../data.dart';
import '../i18n.dart';
import '../screens/trip.dart' show RepoListener;
import 'common_ui.dart';
import 'org.dart';

class MemosScreen extends StatefulWidget {
  const MemosScreen({super.key, required this.b});
  final TripBundle b;
  @override
  State<MemosScreen> createState() => _MemosScreenState();
}

class _MemosScreenState extends State<MemosScreen> with RepoListener<MemosScreen> {
  List<Obj> _list = [];
  bool _staff = false;
  Map<String, dynamic> _wx = {};

  @override
  Future<void> reload() async {
    final org = App.read(context).org;
    final l = await repo.objs(widget.b.trip.id, kMemo);
    final r = await org.roles(widget.b.trip.id);
    final wx = await org.weather(widget.b.trip.id);
    if (mounted) {
      setState(() {
        _list = l;
        _staff = amStaff(r, App.read(context).repo);
        _wx = wx;
      });
    }
  }

  Future<void> _edit([Obj? o]) async {
    final s = App.read(context);
    if (o == null && !s.features.check(context, 'org.memos')) return;
    var title = '${o?.data['title'] ?? ''}', text = '${o?.data['text'] ?? ''}';
    if (o == null) {
      final mine = await s.org.templates(kMemo);
      if (!mounted) return;
      final t = await pickTemplate(context, mine, [
        ('Одежда', {'title': tr('Одежда'), 'text': tr('• Одевайтесь слоями: тёплый слой, ветровка или дождевик.\n• Удобная закрытая обувь, в которой уже ходили.\n• Головной убор, очки и солнцезащитный крем.\n• Смена одежды в рюкзак на случай дождя.')}),
        ('Деньги и связь', {'title': tr('Деньги и связь'), 'text': tr('• Валюта и наличные: возьмите немного наличными, карты принимают не везде.\n• Связь: проверьте роуминг или купите местную SIM заранее.\n• Roamly работает без интернета: сообщения и места дойдут, когда телефоны окажутся рядом.\n• Если потерялись — SOS в приложении, номера служб — по стране.')}),
        ('Правила в парке', {'title': tr('Правила в парке'), 'text': tr('• Держитесь тропы и не оставляйте мусор.\n• Не кормите и не трогайте животных.\n• Огонь — только в разрешённых местах.\n• Слушайтесь гида и не отходите от группы без предупреждения.')}),
      ], onDelete: (n) => s.org.deleteTemplate(kMemo, n), emptyTitle: tr('Пустая памятка'));
      if (t == null || !mounted) return;
      title = '${t['title'] ?? ''}';
      text = '${t['text'] ?? ''}';
    }
    final tc = TextEditingController(text: title), xc = TextEditingController(text: text);
    final v = await Navigator.push<String>(
      context,
      MaterialPageRoute(
        builder: (ctx) => Scaffold(
          appBar: AppBar(title: Text(tr('Памятка')), actions: [
            PopupMenuButton<String>(
              onSelected: (v) => Navigator.pop(ctx, v),
              itemBuilder: (_) => [
                PopupMenuItem(value: 'tpl', child: Text(tr('Сохранить как шаблон'))),
                if (o != null) PopupMenuItem(value: 'del', child: Text(tr('Удалить у всех'))),
              ],
            ),
            TextButton(onPressed: () => Navigator.pop(ctx, 'ok'), child: Text(tr('Сохранить'))),
          ]),
          body: ListView(padding: const EdgeInsets.all(16), children: [
            TextField(controller: tc, decoration: InputDecoration(labelText: tr('Название'))),
            TextField(controller: xc, maxLines: 20, minLines: 8, decoration: InputDecoration(labelText: tr('Текст'), alignLabelWithHint: true)),
          ]),
        ),
      ),
    );
    if (v == null) return;
    final b = widget.b;
    if (v == 'del') {
      if (!await confirm(context, tr('Удалить памятку у всех?'), ok: 'Удалить')) return;
      await s.repo.delObj(b.trip.id, kMemo, o!.id);
      return;
    }
    if (v == 'tpl') {
      await s.org.saveTemplate(kMemo, tc.text.trim().isEmpty ? tr('Памятка') : tc.text.trim(), {'title': tc.text.trim(), 'text': xc.text.trim()});
      if (mounted) ScaffoldMessenger.of(context).showSnackBar(SnackBar(content: Text(tr('Сохранено в «Мои шаблоны»'))));
      return;
    }
    final t = tc.text.trim().isEmpty ? tr('Памятка') : tc.text.trim();
    if (o != null && '${o.data['title']}' == t && '${o.data['text']}' == xc.text.trim()) return; // ничего не менялось
    await s.repo.putObj(b.trip.id, kMemo, o?.id ?? newId(), {'title': t, 'text': xc.text.trim()});
    final me = b.me?.name ?? s.myName;
    await s.repo.addMessage(Message(
        id: newId(), tripId: b.trip.id, kind: MsgKind.system, created: DateTime.now(), channel: 1,
        text: o == null ? '📌 Новая памятка «$t»' : '📌 $me обновил(а) памятку «$t»'));
  }

  @override
  Widget build(BuildContext context) {
    final cs = Theme.of(context).colorScheme;
    final days = (_wx['days'] as Map?) ?? const {};
    final t = widget.b.trip;
    final tripDays = [for (var d = DateTime(t.start.year, t.start.month, t.start.day); !d.isAfter(t.end); d = DateTime(d.year, d.month, d.day + 1)) d];
    final at = (_wx['at'] as num?)?.toInt() ?? 0;
    return Scaffold(
      appBar: AppBar(title: Text(tr('Памятки и погода'))),
      floatingActionButton: _staff ? FloatingActionButton.extended(onPressed: () => _edit(), icon: const Icon(Icons.add), label: Text(tr('Памятка'))) : null,
      body: ListView(padding: const EdgeInsets.only(bottom: 90), children: [
        if (_list.isEmpty && !_staff) emptyHint(context, tr('Гид пока не написал памяток')),
        for (final o in _list)
          Card(
            margin: const EdgeInsets.fromLTRB(12, 8, 12, 0),
            child: ExpansionTile(
              leading: const Icon(Icons.push_pin_outlined),
              title: Text('${o.data['title']}', style: const TextStyle(fontWeight: FontWeight.w600)),
              childrenPadding: const EdgeInsets.fromLTRB(16, 0, 16, 12),
              expandedCrossAxisAlignment: CrossAxisAlignment.start,
              children: [
                SelectableText('${o.data['text']}'),
                if (_staff) Align(alignment: Alignment.centerRight, child: TextButton(onPressed: () => _edit(o), child: Text(tr('Изменить')))),
              ],
            ),
          ),
        sectionTitle(context, tr('Погода по дням'),
            trailing: IconButton(
              icon: const Icon(Icons.refresh),
              onPressed: () async {
                final org = App.read(context).org;
                final messenger = ScaffoldMessenger.of(context);
                final before = ((await org.weather(widget.b.trip.id))['at'] as num?)?.toInt() ?? 0;
                await org.refreshWeather(widget.b, force: true);
                final after = ((await org.weather(widget.b.trip.id))['at'] as num?)?.toInt() ?? 0;
                if (after == before) messenger.showSnackBar(SnackBar(content: Text(tr('Не удалось обновить погоду: нужен интернет'))));
                reload();
              },
            )),
        if (at > 0)
          Padding(
            padding: const EdgeInsets.symmetric(horizontal: 16),
            child: Text(trf('обновлено {0}', [fmtMs(at)]), style: TextStyle(fontSize: 12, color: cs.onSurfaceVariant)),
          ),
        if (_wx['climate'] is Map) Padding(padding: const EdgeInsets.fromLTRB(16, 4, 16, 4), child: Text(climateLine(_wx['climate'] as Map))),
        for (final d in tripDays)
          if (days[dayKey(d)] is Map) ListTile(dense: true, title: Text(fmtMs(d.millisecondsSinceEpoch, time: false)), trailing: Text(weatherLine(days[dayKey(d)] as Map))),
        if (days.isEmpty && _wx['climate'] == null)
          Padding(
            padding: const EdgeInsets.all(16),
            child: Text(tr('Прогноза пока нет: нужен интернет и место хотя бы у одного пункта плана (или точка сбора). Прогноз — на 16 дней вперёд.'),
                style: TextStyle(color: cs.onSurfaceVariant)),
          ),
      ]),
    );
  }
}
