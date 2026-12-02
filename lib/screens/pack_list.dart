// Список вещей поездки (ТЗ 6.6): общий для всех.
// «Каждому» — у каждого своя галочка «положил», она только на этом телефоне (гиду и другим не видна);
// «На группу» — одна вещь, кто-то её берёт («Я возьму»), это видят все — чтобы не взяли дважды.
// «Только мне» — свои вещи участника, другим не видны. Гид — «Мои шаблоны» списков (п. 12).
import 'package:roamly/i18n.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';

import '../app_state.dart';
import '../data.dart';
import 'trip.dart' show RepoListener;

/// Мои галочки «положил» (только на телефоне).
Future<Set<String>> myPacked(Repo repo, String tripId) async => {for (final x in (await repo.getJson('pack_mine:$tripId') as List? ?? const [])) '$x'};
Future<void> setMyPacked(Repo repo, String tripId, String itemId, bool on) async {
  final s = await myPacked(repo, tripId);
  on ? s.add(itemId) : s.remove(itemId);
  await repo.setJson('pack_mine:$tripId', s.toList(), notify: true);
}

/// Мои вещи «только мне»: [{t: текст, d: положил}].
Future<List<Map<String, dynamic>>> myOwnPack(Repo repo, String tripId) async =>
    [for (final x in (await repo.getJson('pack_own:$tripId') as List? ?? const [])) Map<String, dynamic>.from(x as Map)];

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
Map<String, List<String>> get packTemplates => {
  tr('Документы'): [tr('Паспорт'), tr('Виза'), tr('Страховка'), tr('Билеты'), tr('Права'), tr('Банковская карта'), tr('Наличные')],
  tr('Техника'): [tr('Зарядка'), tr('Пауэрбанк'), tr('Переходник для розетки'), tr('Наушники')],
  tr('Одежда'): [tr('Куртка'), tr('Обувь удобная'), tr('Носки'), tr('Бельё'), tr('Купальник'), tr('Головной убор')],
  tr('Гигиена'): [tr('Зубная щётка'), tr('Солнцезащитный крем'), tr('Средство от комаров')],
  tr('На группу'): [tr('Аптечка'), tr('Удлинитель'), tr('Нож'), tr('Термос'), tr('Игры')],
};

/// Набор «на группу» — по нему видно, какие вещи брать одной на всех.
String get packGroupName => tr('На группу');

class PackListScreen extends StatefulWidget {
  const PackListScreen({super.key, required this.b});
  final TripBundle b;
  @override
  State<PackListScreen> createState() => _PackListScreenState();
}

class _PackListScreenState extends State<PackListScreen> with RepoListener<PackListScreen> {
  List<PackItem> _items = [];
  Set<String> _packed = {};
  List<Map<String, dynamic>> _own = [];
  bool _staff = false;
  bool _done = false; // поездка завершена — только чтение

  @override
  Future<void> reload() async {
    _done = await repo.isFinished(widget.b.trip.id);
    final l = await repo.packItems(widget.b.trip.id);
    final packed = await myPacked(repo, widget.b.trip.id);
    final own = await myOwnPack(repo, widget.b.trip.id);
    final staff = await repo.isPrivileged(widget.b.trip.id);
    if (mounted) {
      setState(() {
        _items = l;
        _packed = packed;
        _own = own;
        _staff = staff;
      });
    }
  }

  Future<void> _saveOwn() => repo.setJson('pack_own:${widget.b.trip.id}', _own, notify: true);

  /// Гид: применить свой шаблон списка (у всех) или сохранить текущий как шаблон.
  Future<void> _guideTemplates() async {
    final s = App.read(context);
    final mine = await s.org.templates('pack');
    if (!mounted) return;
    final v = await showModalBottomSheet<String>(
      context: context,
      showDragHandle: true,
      builder: (ctx) => SafeArea(
        child: ListView(shrinkWrap: true, children: [
          ListTile(leading: const Icon(Icons.bookmark_add_outlined), title: Text(tr('Сохранить список как шаблон')), onTap: () => Navigator.pop(ctx, '+')),
          if (mine.isNotEmpty) ListTile(dense: true, title: Text(tr('Применить шаблон — у всех'), style: const TextStyle(fontWeight: FontWeight.w600))),
          for (final t in mine)
            ListTile(
              leading: const Icon(Icons.bookmark_outline),
              title: Text('${t['name']}'),
              onTap: () => Navigator.pop(ctx, '${t['name']}'),
              trailing: IconButton(icon: const Icon(Icons.delete_outline), onPressed: () => Navigator.pop(ctx, '-${t['name']}')),
            ),
        ]),
      ),
    );
    if (v == null || !mounted) return;
    if (v == '+') {
      final c = TextEditingController(text: widget.b.trip.name);
      final n = await showDialog<String>(
        context: context,
        builder: (ctx) => AlertDialog(
          title: Text(tr('Название шаблона')),
          content: TextField(controller: c, autofocus: true, decoration: InputDecoration(hintText: tr('Патагония, холодно'))),
          actions: [FilledButton(onPressed: () => Navigator.pop(ctx, c.text.trim()), child: Text(tr('Сохранить')))],
        ),
      );
      if (n == null || n.isEmpty) return;
      await s.org.saveTemplate('pack', n, {
        'items': [for (final i in _items) {'t': i.text, 'e': i.each}],
      });
      if (mounted) ScaffoldMessenger.of(context).showSnackBar(SnackBar(content: Text(tr('Сохранено в «Мои шаблоны»'))));
    } else if (v.startsWith('-')) {
      await s.org.deleteTemplate('pack', v.substring(1));
    } else {
      final t = mine.firstWhere((x) => x['name'] == v);
      final have = {for (final i in _items) i.text.toLowerCase()};
      final items = [for (final x in ((t['data'] as Map)['items'] as List? ?? const [])) x as Map];
      for (final each in [true, false]) {
        final texts = [for (final x in items) if ((x['e'] != false) == each && !have.contains('${x['t']}'.toLowerCase())) '${x['t']}'];
        if (texts.isNotEmpty) await repo.addPackItems(widget.b.trip.id, texts, each: each, authorId: _me);
      }
    }
  }

  String? get _me => widget.b.me?.id;

  Future<void> _add() async {
    if (!App.read(context).features.check(context, 'pack.list')) return;
    final c = TextEditingController();
    var each = 1; // 1 — каждому, 0 — на группу, 2 — только мне
    final r = await showDialog<(String, int)>(
      context: context,
      builder: (ctx) => StatefulBuilder(
        builder: (ctx, set) => AlertDialog(
          title: Text(tr('Вещь')),
          content: Column(mainAxisSize: MainAxisSize.min, children: [
            TextField(controller: c, autofocus: true, minLines: 1, maxLines: 4, textCapitalization: TextCapitalization.sentences, decoration: InputDecoration(hintText: tr('Например, «Зарядка». Одна вещь — одна строка'))),
            const SizedBox(height: 12),
            SegmentedButton<int>(
              segments: [
                ButtonSegment(value: 1, label: Text(tr('Каждому'))),
                ButtonSegment(value: 0, label: Text(tr('На группу'))),
                ButtonSegment(value: 2, label: Text(tr('Только мне'))),
              ],
              selected: {each},
              onSelectionChanged: (v) => set(() => each = v.first),
            ),
            const SizedBox(height: 6),
            Text(switch (each) { 1 => tr('Каждый отмечает у себя'), 0 => tr('Одна на всех — кто-то берёт'), _ => tr('Видно только вам') }, style: const TextStyle(fontSize: 12)),
          ]),
          actions: [
            TextButton(onPressed: () => Navigator.pop(ctx), child: Text(tr('Отмена'))),
            FilledButton(onPressed: () => Navigator.pop(ctx, (c.text, each)), child: Text(tr('Добавить'))),
          ],
        ),
      ),
    );
    if (r == null || r.$1.trim().isEmpty) return;
    if (r.$2 == 2) {
      for (final t in r.$1.split('\n')) {
        if (t.trim().isNotEmpty) _own.add({'t': t.trim(), 'd': false});
      }
      await _saveOwn();
      return;
    }
    await repo.addPackItems(widget.b.trip.id, r.$1.split('\n').toList(), each: r.$2 == 1, authorId: _me);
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
      await repo.addPackItems(widget.b.trip.id, e.value.toList(), each: e.key != packGroupName, authorId: _me);
    }
  }

  Widget _held(PackItem i, Widget w) => !_canDel(i)
      ? w
      : GestureDetector(
          behavior: HitTestBehavior.opaque,
          onLongPress: () async {
            final v = await showModalBottomSheet<bool>(
              context: context,
              showDragHandle: true,
              builder: (ctx) => SafeArea(
                child: Column(mainAxisSize: MainAxisSize.min, children: [
                  ListTile(title: Text(i.text, style: const TextStyle(fontWeight: FontWeight.w600))),
                  ListTile(leading: const Icon(Icons.delete_outline), title: Text(tr('Убрать из списка у всех')), onTap: () => Navigator.pop(ctx, true)),
                ]),
              ),
            );
            if (v == true) await _remove(i);
          },
          child: w,
        );

  String _names(List<String> ids) => ids.map((id) => widget.b.member(id)?.name ?? '?').join(', ');

  @override
  Widget build(BuildContext context) {
    final cs = Theme.of(context).colorScheme;
    final mine = _items.where((i) => i.each).toList();
    final group = _items.where((i) => !i.each).toList();
    final packed = mine.where((i) => _packed.contains(i.id)).length + _own.where((x) => x['d'] == true).length;
    Widget item(PackItem i) {
      final me = _me;
      if (i.each) {
        final done = _packed.contains(i.id);
        return CheckboxListTile(
          value: done,
          onChanged: (v) => setMyPacked(repo, widget.b.trip.id, i.id, v == true),
          controlAffinity: ListTileControlAffinity.leading,
          title: Text(i.text, style: TextStyle(decoration: done ? TextDecoration.lineThrough : null)),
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
            onPressed: me == null || _done ? null : () => repo.checkPack(widget.b.trip.id, i.id, me, !iTake),
            child: Text(iTake ? tr('Не беру') : tr('Я возьму')),
          ),
        ]),
      );
    }

    return Scaffold(
      appBar: AppBar(title: Text(tr('Список вещей')), actions: _done ? const [] : [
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
        if (_staff) IconButton(icon: const Icon(Icons.bookmarks_outlined), tooltip: tr('Мои шаблоны'), onPressed: _guideTemplates),
      ]),
      floatingActionButton: _done ? null : FloatingActionButton.extended(onPressed: _add, icon: const Icon(Icons.add), label: Text(tr('Вещь'))),
      body: _items.isEmpty && _own.isEmpty
          ? Center(
              child: Column(mainAxisSize: MainAxisSize.min, children: [
                Padding(padding: EdgeInsets.all(24), child: Text(tr('Общий список: что взять каждому и что одно на группу'), textAlign: TextAlign.center)),
                OutlinedButton.icon(onPressed: _templates, icon: const Icon(Icons.playlist_add), label: Text(tr('Готовые наборы'))),
                const SizedBox(height: 8),
                OutlinedButton.icon(onPressed: () => pastePackList(context, widget.b), icon: const Icon(Icons.content_paste), label: Text(tr('Вставить списком'))),
              ]),
            )
          : ListView(padding: const EdgeInsets.only(bottom: 90), children: [
              if (mine.isNotEmpty || _own.isNotEmpty)
                ListTile(
                  dense: true,
                  title: Text(trf('Каждому · у меня {0} из {1}', [packed, mine.length + _own.length]), style: const TextStyle(fontWeight: FontWeight.w600)),
                  subtitle: Text(tr('Ваши галочки видите только вы')),
                ),
              for (final i in mine) _held(i, item(i)),
              for (final x in _own)
                CheckboxListTile(
                  value: x['d'] == true,
                  onChanged: (v) {
                    x['d'] = v == true;
                    _saveOwn();
                  },
                  controlAffinity: ListTileControlAffinity.leading,
                  title: Text('${x['t']}', style: TextStyle(decoration: x['d'] == true ? TextDecoration.lineThrough : null)),
                  subtitle: Text(tr('только мне'), style: const TextStyle(fontSize: 12)),
                  secondary: IconButton(
                    icon: const Icon(Icons.close, size: 18),
                    onPressed: () {
                      _own.remove(x);
                      _saveOwn();
                    },
                  ),
                ),
              if (group.isNotEmpty) ListTile(dense: true, title: Text(tr('На группу'), style: TextStyle(fontWeight: FontWeight.w600))),
              for (final i in group) _held(i, item(i)),
            ]),
    );
  }

  /// Убрать вещь могут автор, гид и помощники; можно отменить.
  bool _canDel(PackItem i) => !_done && (_staff || (i.authorId != null && i.authorId == _me));

  Future<void> _remove(PackItem i) async {
    final messenger = ScaffoldMessenger.of(context);
    await repo.deletePack(widget.b.trip.id, i.id);
    messenger.showSnackBar(SnackBar(
      content: Text(trf('«{0}» убрана из списка', [i.text])),
      action: SnackBarAction(label: tr('Отменить'), onPressed: () => repo.addPackItems(widget.b.trip.id, [i.text], each: i.each, authorId: i.authorId)),
    ));
  }
}
