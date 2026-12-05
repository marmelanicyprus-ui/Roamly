// Распределение людей (п. 5): машины, лодки, яхты, палатки, номера, команды — что угодно.
// Всё свободным текстом с подсказками; гид и помощники правят, остальные смотрят «где я».
import 'dart:convert';

import 'package:flutter/material.dart';

import '../app_state.dart';
import '../data.dart';
import '../i18n.dart';
import '../screens/trip.dart' show RepoListener;
import '../theme.dart';
import 'common_ui.dart';
import 'org.dart';

class AllocListScreen extends StatefulWidget {
  const AllocListScreen({super.key, required this.b});
  final TripBundle b;
  @override
  State<AllocListScreen> createState() => _AllocListScreenState();
}

class _AllocListScreenState extends State<AllocListScreen> with RepoListener<AllocListScreen> {
  List<Alloc> _list = [];
  bool _staff = false;

  @override
  Future<void> reload() async {
    final org = App.read(context).org;
    final l = await org.allocs(widget.b.trip.id);
    final r = await org.roles(widget.b.trip.id);
    if (mounted) {
      setState(() {
        _list = l;
        _staff = amStaff(r, App.read(context).repo);
      });
    }
  }

  Future<void> _add() async {
    final s = App.read(context);
    if (!s.features.check(context, 'org.alloc')) return;
    final mine = await s.org.templates(kAlloc);
    if (!mounted) return;
    final t = await pickTemplate(context, mine, [for (final a in starterAllocs()) (a.name, a.toJson())],
        onDelete: (n) => s.org.deleteTemplate(kAlloc, n), emptyTitle: tr('Пустое распределение'));
    if (t == null || !mounted) return;
    final a = t.isEmpty ? Alloc(name: '') : Alloc.fromJson(t);
    a
      ..name = tr(a.name)
      ..type = tr(a.type)
      ..leaderLabel = tr(a.leaderLabel)
      ..leaderDocs = [for (final d in a.leaderDocs) tr(d)]
      ..fieldNames = [for (final f in a.fieldNames) tr(f)];
    for (final u in a.units) {
      u.name = tr(u.name);
    }
    Navigator.push(context, MaterialPageRoute(builder: (_) => AllocEditScreen(b: widget.b, alloc: a, isNew: true)));
  }

  @override
  Widget build(BuildContext context) {
    final b = widget.b;
    final me = b.me?.id;
    return Scaffold(
      appBar: AppBar(title: Text(tr('Распределение'))),
      floatingActionButton: _staff ? FloatingActionButton.extended(onPressed: _add, icon: const Icon(Icons.add), label: Text(tr('Распределение'))) : null,
      body: _list.isEmpty
          ? emptyHint(context, _staff
              ? tr('Разделите людей: машины, лодки, палатки, номера, команды — что угодно. Каждый увидит, где он.')
              : tr('Гид ещё не распределил людей'))
          : ListView(padding: const EdgeInsets.only(bottom: 90), children: [
              for (final a in _list)
                Card(
                  margin: const EdgeInsets.fromLTRB(12, 8, 12, 0),
                  child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
                    ListTile(
                      title: Text(a.name, style: const TextStyle(fontWeight: FontWeight.w600)),
                      subtitle: Text(_periodLabel(a)),
                      trailing: _staff ? const Icon(Icons.edit_outlined) : null,
                      onTap: _staff ? () => Navigator.push(context, MaterialPageRoute(builder: (_) => AllocEditScreen(b: b, alloc: a))) : null,
                    ),
                    if (me != null && a.unitOf(me) != null)
                      Padding(
                        padding: const EdgeInsets.fromLTRB(16, 0, 16, 8),
                        child: Text(trf('Вы: {0}', [unitLabel(b, a, a.unitOf(me)!)]), style: TextStyle(color: Theme.of(context).colorScheme.primary, fontWeight: FontWeight.w600)),
                      ),
                    for (final u in a.units)
                      ListTile(
                        dense: true,
                        title: Text([u.name, if (u.kind.isNotEmpty) u.kind].join(' · ')),
                        subtitle: Text([
                          if (u.leader != null) '${a.leaderLabel.isEmpty ? tr('Старший') : a.leaderLabel}: ${b.member(u.leader)?.name ?? '—'}',
                          [for (final m in u.members) if (m != u.leader) b.member(m)?.name ?? '—'].join(', '),
                          for (final f in u.fields.entries) if (f.value.isNotEmpty) '${f.key}: ${f.value}',
                        ].where((x) => x.isNotEmpty).join('\n')),
                        trailing: Text(u.cap > 0 ? '${_count(u)}/${u.cap}' : '${_count(u)}'),
                      ),
                  ]),
                ),
            ]),
    );
  }
}

int _count(Unit u) => {...u.members, if (u.leader != null) u.leader!}.length;

String _periodLabel(Alloc a) => switch (a.period) {
      'nightly' => tr('на каждую ночь'),
      'days' => trf('{0} — {1}', [fmtMs(a.from, time: false), fmtMs(a.to, time: false)]),
      _ => tr('на всю поездку'),
    };

/// «Машина 2 (Водитель Анна)».
String unitLabel(TripBundle b, Alloc a, Unit u) {
  final lead = u.leader == null ? '' : ' (${a.leaderLabel.isEmpty ? tr('старший') : a.leaderLabel.toLowerCase()} ${b.member(u.leader)?.name ?? ''})';
  return '${u.name}${u.kind.isNotEmpty ? ' · ${u.kind}' : ''}$lead';
}

class AllocEditScreen extends StatefulWidget {
  const AllocEditScreen({super.key, required this.b, required this.alloc, this.isNew = false});
  final TripBundle b;
  final Alloc alloc;
  final bool isNew;
  @override
  State<AllocEditScreen> createState() => _AllocEditScreenState();
}

class _AllocEditScreenState extends State<AllocEditScreen> {
  late final Alloc a = widget.alloc.copy();
  late final Alloc? _before = widget.isNew ? null : widget.alloc.copy();
  late final String _initial = _snapshot();
  bool _saving = false;
  bool _forceExit = false;

  String _snapshot() => '${jsonEncode(a.toJson())}|${_name.text}|${_type.text}|${_leader.text}';
  bool get _dirty => _snapshot() != _initial;
  late final _name = TextEditingController(text: a.name);
  late final _type = TextEditingController(text: a.type);
  late final _leader = TextEditingController(text: a.leaderLabel);

  TripBundle get b => widget.b;

  List<Member> get _unassigned {
    final inside = {for (final u in a.units) ...u.members, for (final u in a.units) if (u.leader != null) u.leader!};
    return b.members.where((m) => !inside.contains(m.id)).toList();
  }

  Future<void> _save() async {
    final s = App.read(context);
    if (_saving) return;
    a.name = _name.text.trim().isEmpty ? (_type.text.trim().isEmpty ? tr('Распределение') : _type.text.trim()) : _name.text.trim();
    a.type = _type.text.trim();
    a.leaderLabel = _leader.text.trim();
    if (_before != null) {
      final clash = await s.org.allocConflicts(b.trip.id, _before, a);
      if (clash.isNotEmpty && mounted) {
        final go = await showDialog<bool>(
          context: context,
          builder: (ctx) => AlertDialog(
            title: Text(tr('Изменено другим')),
            content: Text(trf('Пока вы правили, кто-то изменил: {0}. Перезаписать вашей версией?', [clash.join(', ')])),
            actions: [
              TextButton(onPressed: () => Navigator.pop(ctx, false), child: Text(tr('Отмена'))),
              FilledButton(onPressed: () => Navigator.pop(ctx, true), child: Text(tr('Перезаписать'))),
            ],
          ),
        );
        if (go != true) return;
      }
    }
    _saving = true;
    final changed = _before == null || _snapshot() != _initial;
    await s.org.saveAlloc(b.trip.id, a, before: _before);
    // документы для старших — в анкету: смена старшего = запрос новому человеку; нет старших — запрос снимается
    final leaders = {for (final u in a.units) if (u.leader != null) u.leader!}.toList();
    if (a.leaderDocs.isEmpty || leaders.isEmpty) {
      if (await s.repo.obj('lf:${a.id}') != null) await s.org.deleteForm(b.trip.id, 'lf:${a.id}');
    } else {
      final f = FormDef(
        id: 'lf:${a.id}',
        title: trf('Документы — {0}', [a.leaderLabel.isEmpty ? a.name : a.leaderLabel]),
        to: 'some',
        some: leaders,
        fields: [for (final d in a.leaderDocs) QField(id: 'd${d.hashCode.abs()}', label: d, type: FieldType.doc, required: true)],
      );
      final cur = await s.repo.obj(f.id);
      if (cur == null || jsonEncode(FormDef.fromObj(cur).toJson()) != jsonEncode(f.toJson())) await s.repo.putObj(b.trip.id, kForm, f.id, f.toJson());
    }
    final me = b.me?.name ?? s.myName;
    if (changed) {
      await s.repo.addMessage(Message(
        id: newId(), tripId: b.trip.id, kind: MsgKind.system, created: DateTime.now(), channel: 1,
        text: widget.isNew ? '$me сделал(а) распределение «${a.name}»' : '$me изменил(а) распределение «${a.name}»'));
    }
    _saving = false;
    if (mounted) {
      _forceExit = true;
      Navigator.pop(context);
    }
  }

  Future<void> _editUnit(Unit u) async {
    final name = TextEditingController(text: u.name);
    final kind = TextEditingController(text: u.kind);
    final cap = TextEditingController(text: u.cap > 0 ? '${u.cap}' : '');
    final fields = {for (final f in a.fieldNames) f: TextEditingController(text: u.fields[f] ?? '')};
    final del = await showModalBottomSheet<bool>(
      context: context,
      isScrollControlled: true,
      showDragHandle: true,
      builder: (ctx) => Padding(
        padding: EdgeInsets.only(bottom: MediaQuery.of(ctx).viewInsets.bottom),
        child: SafeArea(
          child: SingleChildScrollView(
            padding: const EdgeInsets.fromLTRB(16, 0, 16, 16),
            child: Column(mainAxisSize: MainAxisSize.min, children: [
              TextField(controller: name, decoration: InputDecoration(labelText: tr('Название'))),
              HintField(controller: kind, label: tr('Вид (не обязательно)'), hints: [for (final h in unitKindHints) tr(h)]),
              TextField(controller: cap, keyboardType: TextInputType.number, decoration: InputDecoration(labelText: tr('Мест (пусто — без ограничения)'))),
              for (final f in fields.entries) TextField(controller: f.value, decoration: InputDecoration(labelText: f.key)),
              const SizedBox(height: 12),
              Row(children: [
                TextButton.icon(onPressed: () => Navigator.pop(ctx, true), icon: const Icon(Icons.delete_outline), label: Text(tr('Удалить'))),
                const Spacer(),
                FilledButton(onPressed: () => Navigator.pop(ctx, false), child: Text(tr('Готово'))),
              ]),
            ]),
          ),
        ),
      ),
    );
    if (del == null) return;
    setState(() {
      if (del) {
        a.units.remove(u);
      } else {
        u.name = name.text.trim().isEmpty ? u.name : name.text.trim();
        u.kind = kind.text.trim();
        u.cap = int.tryParse(cap.text.trim()) ?? 0;
        u.fields = {for (final f in fields.entries) if (f.value.text.trim().isNotEmpty) f.key: f.value.text.trim()};
      }
    });
  }

  Future<void> _people(Unit u) async {
    final r = await pickMembers(context, b, selected: u.members, title: u.name);
    if (r == null) return;
    setState(() {
      // человек в одной единице этого распределения
      for (final x in a.units) {
        if (x != u) x.members.removeWhere(r.contains);
      }
      u.members = r;
    });
  }

  Future<void> _lead(Unit u) async {
    final r = await pickMember(context, b, title: a.leaderLabel.isEmpty ? tr('Старший') : a.leaderLabel, allowNone: true);
    if (r == null) return;
    setState(() {
      u.leader = r.isEmpty ? null : r;
      if (u.leader != null) {
        // старший — только в одной единице распределения
        for (final x in a.units) {
          if (x != u && x.leader == u.leader) x.leader = null;
        }
      }
      if (u.leader != null && !u.members.contains(u.leader)) {
        for (final x in a.units) {
          x.members.remove(u.leader);
        }
        u.members.insert(0, u.leader!);
      }
    });
  }

  Future<void> _period() async {
    final v = await showModalBottomSheet<String>(
      context: context,
      showDragHandle: true,
      builder: (ctx) => SafeArea(
        child: Column(mainAxisSize: MainAxisSize.min, children: [
          ListTile(title: Text(tr('На всю поездку')), onTap: () => Navigator.pop(ctx, 'trip')),
          ListTile(title: Text(tr('На дни (отрезок)')), onTap: () => Navigator.pop(ctx, 'days')),
        ]),
      ),
    );
    if (v == null || !mounted) return;
    if (v == 'days') {
      final f = await pickDateTime(context, initial: a.from > 0 ? a.from : b.trip.start.millisecondsSinceEpoch, time: false);
      if (f == null || !mounted) return;
      final t = await pickDateTime(context, initial: a.to > 0 ? a.to : f, time: false);
      if (t == null) return;
      setState(() {
        a.from = f;
        a.to = t;
      });
    }
    setState(() => a.period = v);
  }

  @override
  Widget build(BuildContext context) {
    final cs = Theme.of(context).colorScheme;
    final places = a.units.fold<int>(0, (x, u) => x + u.cap);
    final unlimited = a.units.any((u) => u.cap == 0);
    final people = b.members.length;
    final left = _unassigned;
    return PopScope(
      canPop: _forceExit || !_dirty,
      onPopInvokedWithResult: (didPop, _) async {
        if (didPop) return;
        final ok = await confirm(context, tr('Выйти без сохранения?'), text: tr('Изменения не сохранятся.'), ok: tr('Выйти'));
        if (ok && mounted) {
          setState(() => _forceExit = true);
          if (mounted) Navigator.pop(context);
        }
      },
      child: Scaffold(
      appBar: AppBar(
        title: Text(widget.isNew ? tr('Новое распределение') : tr('Распределение')),
        actions: [
          PopupMenuButton<String>(
            onSelected: (v) async {
              final s = App.read(context);
              if (v == 'tpl') {
                final n = await askText(context, tr('Название шаблона'), initial: _name.text);
                if (n == null || n.isEmpty) return;
                final t = Alloc.fromJson(a.toJson());
                for (final u in t.units) {
                  u.members = [];
                  u.leader = null;
                }
                t.name = _name.text.trim();
                t.type = _type.text.trim();
                t.leaderLabel = _leader.text.trim();
                await s.org.saveTemplate(kAlloc, n, t.toJson());
                if (context.mounted) ScaffoldMessenger.of(context).showSnackBar(SnackBar(content: Text(tr('Сохранено в «Мои шаблоны»'))));
              } else if (v == 'del') {
                if (!await confirm(context, tr('Удалить распределение у всех?'), ok: 'Удалить')) return;
                await s.org.deleteAlloc(b.trip.id, a);
                if (context.mounted) {
                  _forceExit = true;
                  Navigator.pop(context);
                }
              }
            },
            itemBuilder: (_) => [
              PopupMenuItem(value: 'tpl', child: Text(tr('Сохранить как шаблон'))),
              if (!widget.isNew) PopupMenuItem(value: 'del', child: Text(tr('Удалить у всех'))),
            ],
          ),
          TextButton(onPressed: _save, child: Text(tr('Сохранить'))),
        ],
      ),
      body: ListView(padding: const EdgeInsets.fromLTRB(16, 8, 16, 96), children: [
        HintField(controller: _type, label: tr('Во что делим людей'), hints: [for (final h in allocTypeHints) tr(h)], hint: tr('Машины, лодки, палатки, номера…')),
        TextField(controller: _name, decoration: InputDecoration(labelText: tr('Название (не обязательно)'))),
        HintField(controller: _leader, label: tr('Как называется старший'), hints: [for (final h in leaderHints) tr(h)], hint: tr('Водитель, шкипер… или пусто')),
        ListTile(contentPadding: EdgeInsets.zero, leading: const Icon(Icons.date_range), title: Text(_periodLabel(a)), subtitle: Text(tr('Когда действует')), onTap: _period),
        ListTile(
          contentPadding: EdgeInsets.zero,
          leading: const Icon(Icons.badge_outlined),
          title: Text(a.leaderDocs.isEmpty ? tr('Документы старшего — не нужны') : trf('Документы старшего: {0}', [a.leaderDocs.join(', ')])),
          subtitle: Text(tr('Попадут в анкету старшему; сменится старший — запрос перейдёт новому')),
          onTap: () async {
            final v = await askText(context, tr('Какие документы нужны старшему (через запятую)'),
                initial: a.leaderDocs.join(', '), hints: [tr('Водительские права'), tr('Шкиперская лицензия'), tr('Страховка')]);
            if (v != null) setState(() => a.leaderDocs = [for (final x in v.split(',')) if (x.trim().isNotEmpty) x.trim()]);
          },
        ),
        ListTile(
          contentPadding: EdgeInsets.zero,
          leading: const Icon(Icons.list_alt),
          title: Text(a.fieldNames.isEmpty ? tr('Свои поля — нет') : trf('Свои поля: {0}', [a.fieldNames.join(', ')])),
          subtitle: Text(tr('Номер авто, залог, этаж, код от двери…')),
          onTap: () async {
            final v = await askText(context, tr('Свои поля (через запятую)'), initial: a.fieldNames.join(', '));
            if (v != null) setState(() => a.fieldNames = [for (final x in v.split(',')) if (x.trim().isNotEmpty) x.trim()]);
          },
        ),
        const Divider(),
        Text(
          unlimited ? trf('{0} человек', [people]) : trf('{0} человек, мест {1}{2}', [people, places, places < people ? trf(' — не хватает {0}', [people - places]) : '']),
          style: TextStyle(fontWeight: FontWeight.w600, color: !unlimited && places < people ? cs.error : cs.onSurface),
        ),
        for (final u in a.units)
          Card(
            margin: const EdgeInsets.only(top: 8),
            child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
              ListTile(
                title: Text([u.name, if (u.kind.isNotEmpty) u.kind].join(' · '), style: const TextStyle(fontWeight: FontWeight.w600)),
                subtitle: u.fields.isEmpty ? null : Text([for (final f in u.fields.entries) '${f.key}: ${f.value}'].join(' · ')),
                trailing: Text(u.cap > 0 ? '${_count(u)}/${u.cap}' : '${_count(u)}', style: TextStyle(color: u.cap > 0 && _count(u) > u.cap ? cs.error : null)),
                onTap: () => _editUnit(u),
              ),
              ListTile(
                dense: true,
                leading: const Icon(Icons.star_outline),
                title: Text('${a.leaderLabel.isEmpty ? tr('Старший') : a.leaderLabel}: ${u.leader == null ? '—' : b.member(u.leader)?.name ?? '—'}'),
                onTap: () => _lead(u),
              ),
              Padding(
                padding: const EdgeInsets.fromLTRB(12, 0, 12, 8),
                child: Wrap(spacing: 6, runSpacing: 4, children: [
                  for (final m in u.members) Chip(avatar: Avatar(b.member(m)?.name ?? '?', size: 22), label: Text(b.member(m)?.name ?? '—')),
                  ActionChip(avatar: const Icon(Icons.group_add_outlined, size: 18), label: Text(tr('Люди')), onPressed: () => _people(u)),
                ]),
              ),
            ]),
          ),
        const SizedBox(height: 8),
        OutlinedButton.icon(
          icon: const Icon(Icons.add),
          label: Text(trf('Добавить: {0}', [_type.text.trim().isEmpty ? tr('единицу') : _type.text.trim().toLowerCase()])),
          onPressed: () => setState(() {
            final n = a.units.length + 1;
            final last = a.units.lastOrNull;
            a.units.add(Unit(name: last == null ? '$n' : last.name.replaceAll(RegExp(r'\d+$'), '$n'), kind: last?.kind ?? '', cap: last?.cap ?? 0));
          }),
        ),
        if (left.isNotEmpty) ...[
          const SizedBox(height: 16),
          Text(trf('Не распределены: {0}', [left.length]), style: const TextStyle(fontWeight: FontWeight.w600)),
          Wrap(spacing: 6, children: [for (final m in left) Chip(label: Text(m.name))]),
        ],
      ]),
    ));
  }
}
