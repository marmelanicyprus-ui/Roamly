// Список вещей поездки (ТЗ 6.6): общий для всех.
// «Каждому» — у каждого своя галочка «положил»; «На группу» — одна вещь, кто-то её берёт («Я возьму»).
import 'package:roamly/i18n.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';

import '../app_state.dart';
import '../data.dart';
import 'trip.dart' show RepoListener;

/// Список вещей из текста (организатор прислал в чат): строка — вещь; маркеры «-», «•», «1.», «☐» убираются.
List<String> parsePackLines(String text) {
  final out = <String>[];
  for (var l in text.split(RegExp(r'[\n;]'))) {
    l = l.trim().replaceFirst(RegExp(r'^([-–—•*·▪✓✔☐☑✅⬜🔲]|\d{1,3}[.)])\s*'), '').trim();
    if (l.length < 2 || l.length > 80 || l.endsWith(':')) continue; // заголовки вида «Одежда:» пропускаем
    if (!out.any((x) => x.toLowerCase() == l.toLowerCase())) out.add(l);
  }
  return out;
}

/// Вставить список вещей текстом (из сообщения организатора) — с выбором «каждому / на группу».
Future<int> pastePackList(BuildContext context, TripBundle b, [String? initial]) async {
  final s = App.read(context);
  final c = TextEditingController(text: initial ?? (await Clipboard.getData(Clipboard.kTextPlain))?.text ?? '');
  if (!context.mounted) return 0;
  var each = true;
  final ok = await showDialog<bool>(
    context: context,
    builder: (ctx) => StatefulBuilder(
      builder: (ctx, set) => AlertDialog(
        title: Text(tr('Список вещей текстом')),
        content: SingleChildScrollView(
          child: Column(mainAxisSize: MainAxisSize.min, children: [
            TextField(controller: c, maxLines: 10, minLines: 4, decoration: InputDecoration(hintText: tr('Каждая вещь — с новой строки'))),
            const SizedBox(height: 12),
            SegmentedButton<bool>(
              segments: [ButtonSegment(value: true, label: Text(tr('Каждому'))), ButtonSegment(value: false, label: Text(tr('На группу')))],
              selected: {each},
              onSelectionChanged: (v) => set(() => each = v.first),
            ),
          ]),
        ),
        actions: [
          TextButton(onPressed: () => Navigator.pop(ctx), child: Text(tr('Отмена'))),
          FilledButton(onPressed: () => Navigator.pop(ctx, true), child: Text(tr('Добавить'))),
        ],
      ),
    ),
  );
  if (ok != true) return 0;
  final items = parsePackLines(c.text);
  final have = {for (final i in await s.repo.packItems(b.trip.id)) i.text.toLowerCase()};
  final fresh = [for (final i in items) if (!have.contains(i.toLowerCase())) i];
  await s.repo.addPackItems(b.trip.id, fresh, each: each, authorId: b.me?.id);
  return fresh.length;
}

/// Готовые наборы — добавить одним нажатием.
final packTemplates = {
  tr('Документы'): [tr('Паспорт'), tr('Виза'), tr('Страховка'), tr('Билеты'), tr('Права'), tr('Банковская карта'), tr('Наличные')],
  tr('Техника'): [tr('Зарядка'), tr('Пауэрбанк'), tr('Переходник для розетки'), tr('Наушники')],
  tr('Одежда'): [tr('Куртка'), tr('Обувь удобная'), tr('Носки'), tr('Бельё'), tr('Купальник'), tr('Головной убор')],
  tr('Гигиена'): [tr('Зубная щётка'), tr('Солнцезащитный крем'), tr('Средство от комаров')],
  tr('На группу'): [tr('Аптечка'), tr('Удлинитель'), tr('Нож'), tr('Термос'), tr('Игры')],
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
          title: Text(tr('Вещь')),
          content: Column(mainAxisSize: MainAxisSize.min, children: [
            TextField(controller: c, autofocus: true, textCapitalization: TextCapitalization.sentences, decoration: InputDecoration(hintText: tr('Например, «Зарядка»'))),
            const SizedBox(height: 12),
            SegmentedButton<bool>(
              segments: [
                ButtonSegment(value: true, label: Text(tr('Каждому'))),
                ButtonSegment(value: false, label: Text(tr('На группу'))),
              ],
              selected: {each},
              onSelectionChanged: (v) => set(() => each = v.first),
            ),
            const SizedBox(height: 6),
            Text(each ? tr('Каждый отмечает у себя') : tr('Одна на всех — кто-то берёт'), style: const TextStyle(fontSize: 12)),
          ]),
          actions: [
            TextButton(onPressed: () => Navigator.pop(ctx), child: Text(tr('Отмена'))),
            FilledButton(onPressed: () => Navigator.pop(ctx, (c.text, each)), child: Text(tr('Добавить'))),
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
                child: FilledButton(onPressed: () => Navigator.pop(ctx, true), child: Text(tr('Добавить выбранное'))),
              ),
            ]),
          ),
        ),
      ),
    );
    if (ok != true) return;
    for (final e in pick.entries) {
      if (e.value.isEmpty) continue;
      await repo.addPackItems(widget.b.trip.id, e.value.toList(), each: e.key != tr('На группу'), authorId: _me);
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
          subtitle: GestureDetector(
            onTap: () => _who(i),
            child: Text(trf('положили: {0} из {1}', [n, people]), style: TextStyle(color: cs.primary, fontSize: 12)),
          ),
          secondary: _del(i),
        );
      }
      final takers = i.takers;
      final iTake = i.doneBy(me);
      return ListTile(
        leading: Icon(takers.isEmpty ? Icons.radio_button_unchecked : Icons.check_circle, color: takers.isEmpty ? cs.onSurfaceVariant : cs.primary),
        title: Text(i.text),
        subtitle: Text(takers.isEmpty ? tr('никто не берёт') : trf('берёт: {0}', [_names(takers)])),
        trailing: Row(mainAxisSize: MainAxisSize.min, children: [
          TextButton(
            onPressed: me == null ? null : () => repo.checkPack(widget.b.trip.id, i.id, me, !iTake),
            child: Text(iTake ? tr('Не беру') : tr('Я возьму')),
          ),
          _del(i),
        ]),
      );
    }

    return Scaffold(
      appBar: AppBar(title: Text(tr('Список вещей')), actions: [
        IconButton(
          icon: const Icon(Icons.content_paste),
          tooltip: tr('Вставить списком'),
          onPressed: () async {
            final messenger = ScaffoldMessenger.of(context);
            final n = await pastePackList(context, widget.b);
            if (n > 0) messenger.showSnackBar(SnackBar(content: Text(trf('Добавлено вещей: {0}', [n]))));
          },
        ),
        IconButton(icon: const Icon(Icons.playlist_add), tooltip: tr('Готовые наборы'), onPressed: _templates),
      ]),
      floatingActionButton: FloatingActionButton.extended(onPressed: _add, icon: const Icon(Icons.add), label: Text(tr('Вещь'))),
      body: _items.isEmpty
          ? Center(
              child: Column(mainAxisSize: MainAxisSize.min, children: [
                Padding(padding: EdgeInsets.all(24), child: Text(tr('Общий список: что взять каждому и что одно на группу'), textAlign: TextAlign.center)),
                OutlinedButton.icon(onPressed: _templates, icon: const Icon(Icons.playlist_add), label: Text(tr('Готовые наборы'))),
                const SizedBox(height: 8),
                OutlinedButton.icon(onPressed: () => pastePackList(context, widget.b), icon: const Icon(Icons.content_paste), label: Text(tr('Вставить списком'))),
              ]),
            )
          : ListView(padding: const EdgeInsets.only(bottom: 90), children: [
              if (mine.isNotEmpty) ListTile(dense: true, title: Text(trf('Каждому · у меня {0} из {1}', [packed, mine.length]), style: const TextStyle(fontWeight: FontWeight.w600))),
              for (final i in mine) item(i),
              if (group.isNotEmpty) ListTile(dense: true, title: Text(tr('На группу'), style: TextStyle(fontWeight: FontWeight.w600))),
              for (final i in group) item(i),
            ]),
    );
  }

  /// Кто положил, кто ещё нет — организатору видно, кому напомнить.
  void _who(PackItem i) {
    final people = widget.b.members.where((m) => !m.isChild || m.device != null).toList();
    final yes = people.where((m) => i.doneBy(m.id)).toList();
    final no = people.where((m) => !i.doneBy(m.id)).toList();
    showModalBottomSheet(
      context: context,
      showDragHandle: true,
      builder: (ctx) => SafeArea(
        child: ListView(shrinkWrap: true, children: [
          ListTile(title: Text(i.text, style: const TextStyle(fontWeight: FontWeight.w600))),
          if (no.isNotEmpty) ListTile(dense: true, title: Text(trf('Ещё не положили: {0}', [no.length]))),
          for (final m in no) ListTile(leading: const Icon(Icons.radio_button_unchecked), title: Text(m.name)),
          if (yes.isNotEmpty) ListTile(dense: true, title: Text(trf('Положили: {0}', [yes.length]))),
          for (final m in yes) ListTile(leading: const Icon(Icons.check_circle, color: Colors.green), title: Text(m.name)),
        ]),
      ),
    );
  }

  Widget _del(PackItem i) => IconButton(
        icon: const Icon(Icons.close, size: 18),
        tooltip: tr('Убрать из списка'),
        onPressed: () => repo.deletePack(widget.b.trip.id, i.id),
      );
}
