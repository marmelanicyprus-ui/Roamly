// Список вещей поездки (ТЗ 6.6): общий для всех.
// «Каждому» — у каждого своя галочка «положил»; «На группу» — одна вещь, кто-то её берёт («Я возьму»).
import 'package:flutter/material.dart';

import '../app_state.dart';
import '../data.dart';
import 'trip.dart' show RepoListener;

/// Готовые наборы — добавить одним нажатием.
const packTemplates = {
  'Документы': ['Паспорт', 'Виза', 'Страховка', 'Билеты', 'Права', 'Банковская карта', 'Наличные'],
  'Техника': ['Зарядка', 'Пауэрбанк', 'Переходник для розетки', 'Наушники'],
  'Одежда': ['Куртка', 'Обувь удобная', 'Носки', 'Бельё', 'Купальник', 'Головной убор'],
  'Гигиена': ['Зубная щётка', 'Солнцезащитный крем', 'Средство от комаров'],
  'На группу': ['Аптечка', 'Удлинитель', 'Нож', 'Термос', 'Игры'],
};

class PackListScreen extends StatefulWidget {
  const PackListScreen({super.key, required this.b});
  final TripBundle b;
  @override
  State<PackListScreen> createState() => _PackListScreenState();
}

class _PackListScreenState extends State<PackListScreen> with RepoListener<PackListScreen> {
  List<PackItem> _items = [];

  @override
  Future<void> reload() async {
    final l = await repo.packItems(widget.b.trip.id);
    if (mounted) setState(() => _items = l);
  }

  String? get _me => widget.b.me?.id;

  Future<void> _add() async {
    if (!App.read(context).features.check(context, 'pack.list')) return;
    final c = TextEditingController();
    var each = true;
    final r = await showDialog<(String, bool)>(
      context: context,
      builder: (ctx) => StatefulBuilder(
        builder: (ctx, set) => AlertDialog(
          title: const Text('Вещь'),
          content: Column(mainAxisSize: MainAxisSize.min, children: [
            TextField(controller: c, autofocus: true, textCapitalization: TextCapitalization.sentences, decoration: const InputDecoration(hintText: 'Например, «Зарядка»')),
            const SizedBox(height: 12),
            SegmentedButton<bool>(
              segments: const [
                ButtonSegment(value: true, label: Text('Каждому')),
                ButtonSegment(value: false, label: Text('На группу')),
              ],
              selected: {each},
              onSelectionChanged: (v) => set(() => each = v.first),
            ),
            const SizedBox(height: 6),
            Text(each ? 'Каждый отмечает у себя' : 'Одна на всех — кто-то берёт', style: const TextStyle(fontSize: 12)),
          ]),
          actions: [
            TextButton(onPressed: () => Navigator.pop(ctx), child: const Text('Отмена')),
            FilledButton(onPressed: () => Navigator.pop(ctx, (c.text, each)), child: const Text('Добавить')),
          ],
        ),
      ),
    );
    if (r == null || r.$1.trim().isEmpty) return;
    await repo.addPackItems(widget.b.trip.id, r.$1.split(',').toList(), each: r.$2, authorId: _me);
  }

  Future<void> _templates() async {
    final have = _items.map((i) => i.text.toLowerCase()).toSet();
    final pick = <String, Set<String>>{};
    final ok = await showModalBottomSheet<bool>(
      context: context,
      isScrollControlled: true,
      showDragHandle: true,
      builder: (ctx) => StatefulBuilder(
        builder: (ctx, set) => SafeArea(
          child: SizedBox(
            height: MediaQuery.of(ctx).size.height * 0.7,
            child: Column(children: [
              Expanded(
                child: ListView(children: [
                  for (final g in packTemplates.entries) ...[
                    ListTile(dense: true, title: Text(g.key, style: const TextStyle(fontWeight: FontWeight.w600))),
                    Padding(
                      padding: const EdgeInsets.symmetric(horizontal: 12),
                      child: Wrap(spacing: 6, runSpacing: 6, children: [
                        for (final t in g.value)
                          FilterChip(
                            label: Text(t),
                            selected: pick[g.key]?.contains(t) ?? false,
                            onSelected: have.contains(t.toLowerCase())
                                ? null
                                : (v) => set(() => v ? (pick[g.key] ??= {}).add(t) : pick[g.key]?.remove(t)),
                          ),
                      ]),
                    ),
                  ],
                ]),
              ),
              Padding(
                padding: const EdgeInsets.all(12),
                child: FilledButton(onPressed: () => Navigator.pop(ctx, true), child: const Text('Добавить выбранное')),
              ),
            ]),
          ),
        ),
      ),
    );
    if (ok != true) return;
    for (final e in pick.entries) {
      if (e.value.isEmpty) continue;
      await repo.addPackItems(widget.b.trip.id, e.value.toList(), each: e.key != 'На группу', authorId: _me);
    }
  }

  String _names(List<String> ids) => ids.map((id) => widget.b.member(id)?.name ?? '?').join(', ');

  @override
  Widget build(BuildContext context) {
    final cs = Theme.of(context).colorScheme;
    final mine = _items.where((i) => i.each).toList();
    final group = _items.where((i) => !i.each).toList();
    final packed = mine.where((i) => i.doneBy(_me)).length;
    final people = widget.b.members.where((m) => !m.isChild).length;
    Widget item(PackItem i) {
      final me = _me;
      if (i.each) {
        final n = i.takers.length;
        return CheckboxListTile(
          value: i.doneBy(me),
          onChanged: me == null ? null : (v) => repo.checkPack(widget.b.trip.id, i.id, me, v == true),
          controlAffinity: ListTileControlAffinity.leading,
          title: Text(i.text, style: TextStyle(decoration: i.doneBy(me) ? TextDecoration.lineThrough : null)),
          subtitle: n == 0 ? null : Text('положили: $n из $people', style: TextStyle(color: cs.onSurfaceVariant, fontSize: 12)),
          secondary: _del(i),
        );
      }
      final takers = i.takers;
      final iTake = i.doneBy(me);
      return ListTile(
        leading: Icon(takers.isEmpty ? Icons.radio_button_unchecked : Icons.check_circle, color: takers.isEmpty ? cs.onSurfaceVariant : cs.primary),
        title: Text(i.text),
        subtitle: Text(takers.isEmpty ? 'никто не берёт' : 'берёт: ${_names(takers)}'),
        trailing: Row(mainAxisSize: MainAxisSize.min, children: [
          TextButton(
            onPressed: me == null ? null : () => repo.checkPack(widget.b.trip.id, i.id, me, !iTake),
            child: Text(iTake ? 'Не беру' : 'Я возьму'),
          ),
          _del(i),
        ]),
      );
    }

    return Scaffold(
      appBar: AppBar(title: const Text('Список вещей'), actions: [
        IconButton(icon: const Icon(Icons.playlist_add), tooltip: 'Готовые наборы', onPressed: _templates),
      ]),
      floatingActionButton: FloatingActionButton.extended(onPressed: _add, icon: const Icon(Icons.add), label: const Text('Вещь')),
      body: _items.isEmpty
          ? Center(
              child: Column(mainAxisSize: MainAxisSize.min, children: [
                const Padding(padding: EdgeInsets.all(24), child: Text('Общий список: что взять каждому и что одно на группу', textAlign: TextAlign.center)),
                OutlinedButton.icon(onPressed: _templates, icon: const Icon(Icons.playlist_add), label: const Text('Готовые наборы')),
              ]),
            )
          : ListView(padding: const EdgeInsets.only(bottom: 90), children: [
              if (mine.isNotEmpty) ListTile(dense: true, title: Text('Каждому · у меня $packed из ${mine.length}', style: const TextStyle(fontWeight: FontWeight.w600))),
              for (final i in mine) item(i),
              if (group.isNotEmpty) const ListTile(dense: true, title: Text('На группу', style: TextStyle(fontWeight: FontWeight.w600))),
              for (final i in group) item(i),
            ]),
    );
  }

  Widget _del(PackItem i) => IconButton(
        icon: const Icon(Icons.close, size: 18),
        tooltip: 'Убрать из списка',
        onPressed: () => repo.deletePack(widget.b.trip.id, i.id),
      );
}
