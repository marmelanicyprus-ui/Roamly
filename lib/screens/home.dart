import 'dart:async';

import 'package:roamly/i18n.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:intl/intl.dart';

import '../app_state.dart';
import '../data.dart';
import '../sync/sync_badge.dart';
import '../theme.dart';
import '../update/updater.dart';
import 'contacts.dart';
import 'create_trip.dart';
import 'join.dart';
import 'people.dart' show CreateGroupScreen;
import 'pick_chat.dart' show chatIcon;
import '../docs/docs_screens.dart' show MyDocsScreen;
import '../backup/backup_screen.dart' show BackupScreen;
import 'avatar_edit.dart';
import 'roaming_prep.dart';
import 'trip.dart';

const appVersion = '0.19.0';

class HomeScreen extends StatefulWidget {
  const HomeScreen({super.key});
  @override
  State<HomeScreen> createState() => _HomeScreenState();
}

class _Row {
  final Trip trip;
  final Message? last;
  final int members;
  final String? peer; // для личного чата — имя собеседника
  final String? peerDevice;
  final int unread;
  _Row(this.trip, this.last, this.members, this.peer, this.peerDevice, this.unread);

  String get title => trip.isDirect ? (peer ?? trip.name) : trip.name;
  DateTime get when => last?.created ?? trip.created;
}

/// Своя папка на главной (видит только владелец).
class _Folder {
  String id;
  String name;
  Set<String> trips;
  _Folder(this.id, this.name, this.trips);
  Map<String, Object?> toJson() => {'id': id, 'name': name, 'trips': trips.toList()};
  static _Folder fromJson(Map m) => _Folder('${m['id']}', '${m['name']}', {for (final t in (m['trips'] as List? ?? const [])) '$t'});
}

class _HomeScreenState extends State<HomeScreen> {
  String _tab = 'all';
  List<_Row> _rows = [];
  Set<String> _muted = {};
  List<String> _pins = []; // закреплённые, по порядку
  List<String> _favs = []; // ряд «Избранное»
  List<_Folder> _folders = [];
  Set<String> _requests = {}; // личные чаты, которые начал другой и которые ещё не приняты
  Map<String, Map> _invites = {}; // приглашения в группы и поездки, ждут ответа
  String? _search; // строка поиска (null — поиск закрыт)
  bool _netHintClosed = false;
  bool _loaded = false;
  Repo? _repoRef;
  Repo get _repo => _repoRef!;

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    if (_repoRef == null) {
      _repoRef = App.read(context).repo;
      _repo.addListener(_load);
      _load();
    }
  }

  @override
  void dispose() {
    _debounce?.cancel();
    _repo.removeListener(_load);
    super.dispose();
  }

  Timer? _debounce;

  /// Изменения приходят пачками (отметки доставки, записи соседей) — пересчитываем не чаще раза в 300 мс.
  void _load() {
    _debounce?.cancel();
    _debounce = Timer(const Duration(milliseconds: 300), _reload);
  }

  Future<void> _reload() async {
    final rows = [for (final r in await _repo.homeRows()) _Row(r.trip, r.last, r.members, r.peer, r.peerDevice, r.unread)];
    final muted = await _repo.mutedTrips();
    final ids = {for (final r in rows) r.trip.id};
    final pins = [for (final x in (await _repo.getJson('home_pins') as List? ?? const [])) '$x'].where(ids.contains).toList();
    final favs = [for (final x in (await _repo.getJson('home_favs') as List? ?? const [])) '$x'].where(ids.contains).toList();
    final folders = [for (final f in (await _repo.getJson('home_folders') as List? ?? const [])) if (f is Map) _Folder.fromJson(f)];
    final requests = await _repo.requests();
    final invites = await _repo.pendingInvites();
    if (mounted) {
      setState(() {
        _rows = rows;
        _muted = muted;
        _pins = pins;
        _favs = favs;
        _folders = folders;
        _requests = requests;
        _invites = invites;
        _loaded = true;
        if (_tab.startsWith('f:') && !folders.any((f) => 'f:${f.id}' == _tab)) _tab = 'all';
      });
    }
  }

  Future<void> _savePins() => _repo.setJson('home_pins', _pins);
  Future<void> _saveFavs() => _repo.setJson('home_favs', _favs);
  Future<void> _saveFolders() => _repo.setJson('home_folders', [for (final f in _folders) f.toJson()]);

  bool _inTab(_Row r, String tab) {
    final t = r.trip;
    if (tab == 'requests') return _requests.contains(t.id);
    if (_requests.contains(t.id)) return false;
    if (tab == 'archive') return t.archived;
    if (t.archived) return false;
    return switch (tab) {
      'all' => true,
      'trips' => t.isTrip,
      'groups' => t.isGroup,
      'direct' => t.isDirect,
      _ => tab.startsWith('f:') && (_folders.where((f) => 'f:${f.id}' == tab).firstOrNull?.trips.contains(t.id) ?? false),
    };
  }

  /// Видимые беседы: сначала закреплённые (в своём порядке), потом по последнему сообщению.
  List<_Row> get _visible {
    final q = _search?.trim().toLowerCase() ?? '';
    final list = _rows
        .where((r) => q.isEmpty ? _inTab(r, _tab) : (!_requests.contains(r.trip.id)))
        .where((r) => q.isEmpty || r.title.toLowerCase().contains(q) || (r.last?.text.toLowerCase().contains(q) ?? false))
        .toList();
    final pinned = [for (final id in _pins) ...list.where((r) => r.trip.id == id)];
    final rest = list.where((r) => !_pins.contains(r.trip.id)).toList()..sort((a, b) => b.when.compareTo(a.when));
    return [...pinned, ...rest];
  }

  List<(String, String)> get _tabs {
    final base = <(String, String)>[
      ('all', tr('Все')),
      ('trips', tr('Поездки')),
      ('groups', tr('Группы')),
      ('direct', tr('Личные')),
      for (final f in _folders) ('f:${f.id}', f.name),
      ('requests', tr('Запросы')),
      ('archive', tr('Архив')),
    ];
    // пустые вкладки прячутся (кроме «Все», выбранной и своих папок — их видно всегда, даже пустые)
    return base.where((t) => t.$1 == 'all' || t.$1 == _tab || t.$1.startsWith('f:') || _rows.any((r) => _inTab(r, t.$1))).toList();
  }

  int _tabUnread(String tab) => _rows.where((r) => _inTab(r, tab) && !_muted.contains(r.trip.id)).fold(0, (a, r) => a + r.unread);

  void _open(String tripId) => Navigator.push(context, MaterialPageRoute(builder: (_) => TripScreen(tripId: tripId)));

  Future<void> _openNotes() async {
    final s = App.read(context);
    if (!s.features.check(context, 'notes')) return;
    final id = await s.repo.ensureNotes(s.myName);
    if (mounted) _open(id);
  }

  // ---------------- папки ----------------

  Future<String?> _askName(String title, [String initial = '']) {
    final c = TextEditingController(text: initial);
    return showDialog<String>(
      context: context,
      builder: (ctx) => AlertDialog(
        title: Text(title),
        content: TextField(controller: c, autofocus: true, textCapitalization: TextCapitalization.sentences, decoration: InputDecoration(hintText: tr('Например, Семья'))),
        actions: [
          TextButton(onPressed: () => Navigator.pop(ctx), child: Text(tr('Отмена'))),
          FilledButton(onPressed: () => Navigator.pop(ctx, c.text.trim()), child: Text(tr('Сохранить'))),
        ],
      ),
    );
  }

  Future<void> _newFolder() async {
    if (!App.read(context).features.check(context, 'home.folders')) return;
    final name = await _askName(tr('Новая папка'));
    if (name == null || name.isEmpty) return;
    final f = _Folder(newId().substring(0, 8), name, {});
    setState(() {
      _folders.add(f);
      _tab = 'f:${f.id}';
    });
    await _saveFolders();
    if (mounted) await _fillFolder(f); // сразу выбрать, какие чаты в папке
  }

  /// Какие чаты в папке: список всех с галочками (поездки, группы, личные).
  Future<void> _fillFolder(_Folder f) async {
    final rows = _rows.where((r) => !r.trip.archived && !_requests.contains(r.trip.id)).toList()
      ..sort((a, b) => b.when.compareTo(a.when));
    final sel = {...f.trips};
    final ok = await showModalBottomSheet<bool>(
      context: context,
      showDragHandle: true,
      isScrollControlled: true,
      builder: (ctx) => StatefulBuilder(
        builder: (ctx, set) => DraggableScrollableSheet(
          expand: false,
          initialChildSize: 0.75,
          builder: (ctx, sc) => Column(children: [
            ListTile(
              title: Text(trf('Чаты в папке «{0}»', [f.name]), style: const TextStyle(fontWeight: FontWeight.w600)),
              subtitle: Text(tr('Один чат может быть в нескольких папках')),
              trailing: FilledButton(onPressed: () => Navigator.pop(ctx, true), child: Text(trf('Готово ({0})', [sel.length]))),
            ),
            Expanded(
              child: ListView(controller: sc, children: [
                for (final r in rows)
                  CheckboxListTile(
                    value: sel.contains(r.trip.id),
                    onChanged: (v) => set(() => v == true ? sel.add(r.trip.id) : sel.remove(r.trip.id)),
                    secondary: chatIcon(r.trip, r.title, device: r.peerDevice, size: 40),
                    title: Text(r.title, overflow: TextOverflow.ellipsis),
                    subtitle: Text(switch (r.trip.kind) { 1 => tr('личный чат'), 2 => tr('группа'), 3 => tr('заметки'), _ => tr('поездка') }),
                  ),
                if (rows.isEmpty) ListTile(title: Text(tr('Чатов пока нет'))),
              ]),
            ),
          ]),
        ),
      ),
    );
    if (ok != true) return;
    setState(() => f.trips = sel);
    await _saveFolders();
  }

  void _folderMenu(_Folder f) {
    final i = _folders.indexOf(f);
    showModalBottomSheet(
      context: context,
      showDragHandle: true,
      builder: (ctx) => SafeArea(
        child: Column(mainAxisSize: MainAxisSize.min, children: [
          ListTile(title: Text(trf('Папка «{0}»', [f.name]), style: const TextStyle(fontWeight: FontWeight.w600))),
          ListTile(
            leading: const Icon(Icons.playlist_add_check),
            title: Text(tr('Добавить или убрать чаты')),
            onTap: () {
              Navigator.pop(ctx);
              _fillFolder(f);
            },
          ),
          ListTile(
            leading: const Icon(Icons.edit_outlined),
            title: Text(tr('Переименовать')),
            onTap: () async {
              Navigator.pop(ctx);
              final n = await _askName(tr('Название папки'), f.name);
              if (n == null || n.isEmpty) return;
              setState(() => f.name = n);
              _saveFolders();
            },
          ),
          if (i > 0)
            ListTile(
              leading: const Icon(Icons.arrow_back),
              title: Text(tr('Сдвинуть левее')),
              onTap: () {
                Navigator.pop(ctx);
                setState(() => _folders.insert(i - 1, _folders.removeAt(i)));
                _saveFolders();
              },
            ),
          if (i < _folders.length - 1)
            ListTile(
              leading: const Icon(Icons.arrow_forward),
              title: Text(tr('Сдвинуть правее')),
              onTap: () {
                Navigator.pop(ctx);
                setState(() => _folders.insert(i + 1, _folders.removeAt(i)));
                _saveFolders();
              },
            ),
          ListTile(
            leading: const Icon(Icons.delete_outline),
            title: Text(tr('Удалить папку')),
            subtitle: Text(tr('Беседы останутся во «Все»')),
            onTap: () {
              Navigator.pop(ctx);
              setState(() {
                _folders.remove(f);
                _tab = 'all';
              });
              _saveFolders();
            },
          ),
        ]),
      ),
    );
  }

  Future<void> _pickFolders(_Row r) async {
    final id = r.trip.id;
    await showDialog<void>(
      context: context,
      builder: (ctx) => StatefulBuilder(
        builder: (ctx, set) => AlertDialog(
          title: Text(tr('В папки')),
          content: Column(mainAxisSize: MainAxisSize.min, children: [
            for (final f in _folders)
              CheckboxListTile(
                contentPadding: EdgeInsets.zero,
                value: f.trips.contains(id),
                title: Text(f.name),
                onChanged: (v) {
                  set(() => v == true ? f.trips.add(id) : f.trips.remove(id));
                  setState(() {});
                },
              ),
            TextButton.icon(
              onPressed: () async {
                final n = await _askName(tr('Новая папка'));
                if (n == null || n.isEmpty) return;
                set(() => _folders.add(_Folder(newId().substring(0, 8), n, {id})));
                setState(() {});
              },
              icon: const Icon(Icons.create_new_folder_outlined),
              label: Text(tr('Новая папка')),
            ),
          ]),
          actions: [FilledButton(onPressed: () => Navigator.pop(ctx), child: Text(tr('Готово')))],
        ),
      ),
    );
    await _saveFolders();
  }

  // ---------------- долгое нажатие на беседу ----------------

  void _rowMenu(_Row r) {
    final s = App.read(context);
    final id = r.trip.id;
    final pinned = _pins.contains(id);
    final fav = _favs.contains(id);
    final muted = _muted.contains(id);
    showModalBottomSheet(
      context: context,
      showDragHandle: true,
      builder: (ctx) => SafeArea(
        child: SingleChildScrollView(
          child: Column(mainAxisSize: MainAxisSize.min, children: [
            ListTile(title: Text(r.title, style: const TextStyle(fontWeight: FontWeight.w600))),
            ListTile(
              leading: Icon(pinned ? Icons.push_pin : Icons.push_pin_outlined),
              title: Text(pinned ? tr('Открепить') : tr('Закрепить наверху')),
              onTap: () {
                Navigator.pop(ctx);
                if (!pinned && !s.features.check(context, 'home.favorites')) return;
                setState(() => pinned ? _pins.remove(id) : _pins.add(id));
                _savePins();
              },
            ),
            ListTile(
              leading: Icon(fav ? Icons.star : Icons.star_outline),
              title: Text(fav ? tr('Убрать из избранного') : tr('В избранное (кружок сверху)')),
              onTap: () {
                Navigator.pop(ctx);
                if (!fav && !s.features.check(context, 'home.favorites')) return;
                setState(() => fav ? _favs.remove(id) : _favs.add(id));
                _saveFavs();
              },
            ),
            ListTile(
              leading: const Icon(Icons.folder_outlined),
              title: Text(_folders.isEmpty ? tr('В папку…') : trf('Папки: {0}', [_folders.where((f) => f.trips.contains(id)).map((f) => f.name).join(', ').ifEmpty('нет')])),
              onTap: () {
                Navigator.pop(ctx);
                if (!s.features.check(context, 'home.folders')) return;
                _pickFolders(r);
              },
            ),
            if (!r.trip.isNotes)
              ListTile(
                leading: Icon(muted ? Icons.notifications_outlined : Icons.notifications_off_outlined),
                title: Text(muted ? tr('Включить звук') : tr('Без звука')),
                onTap: () async {
                  Navigator.pop(ctx);
                  await _repo.setMuted(id, !muted);
                  s.server.poke();
                },
              ),
            ListTile(
              leading: Icon(r.trip.archived ? Icons.unarchive_outlined : Icons.archive_outlined),
              title: Text(r.trip.archived ? tr('Вернуть из архива') : tr('В архив')),
              onTap: () {
                Navigator.pop(ctx);
                r.trip.archived = !r.trip.archived;
                _repo.updateTrip(r.trip);
              },
            ),
            ListTile(
              leading: Icon(Icons.delete_outline, color: Theme.of(ctx).colorScheme.error),
              title: Text(r.trip.isNotes ? tr('Очистить заметки') : tr('Удалить'), style: TextStyle(color: Theme.of(ctx).colorScheme.error)),
              onTap: () {
                Navigator.pop(ctx);
                _delete(r);
              },
            ),
          ]),
        ),
      ),
    );
  }

  /// Удалить чат с этого телефона (у остальных всё остаётся); «Мои заметки» — очистить.
  Future<void> _delete(_Row r) async {
    final notes = r.trip.isNotes;
    final ok = await showDialog<bool>(
      context: context,
      builder: (ctx) => AlertDialog(
        title: Text(notes ? tr('Очистить «Мои заметки»?') : trf('Удалить «{0}»?', [r.title])),
        content: Text(notes
            ? tr('Все заметки, фото и файлы в них удалятся с этого телефона.')
            : tr('Переписка, фото и файлы удалятся с этого телефона. У остальных участников всё останется.')),
        actions: [
          TextButton(onPressed: () => Navigator.pop(ctx, false), child: Text(tr('Отмена'))),
          FilledButton(
            style: FilledButton.styleFrom(backgroundColor: Theme.of(ctx).colorScheme.error),
            onPressed: () => Navigator.pop(ctx, true),
            child: Text(notes ? tr('Очистить') : tr('Удалить')),
          ),
        ],
      ),
    );
    if (ok != true) return;
    final id = r.trip.id;
    setState(() {
      _pins.remove(id);
      _favs.remove(id);
      for (final f in _folders) {
        f.trips.remove(id);
      }
    });
    await _savePins();
    await _saveFavs();
    await _saveFolders();
    await _repo.deleteTrip(id);
    if (notes) await _repo.setSetting('notes_trip', '');
  }

  /// Создать чат (поездку, группу, личный); если открыта папка — он сразу в ней.
  Future<void> _createHere(Future<void> Function() action) async {
    final before = (await _repo.tripIds()).toSet();
    await action();
    if (!_tab.startsWith('f:')) return;
    final f = _folders.where((x) => 'f:${x.id}' == _tab).firstOrNull;
    if (f == null) return;
    final added = (await _repo.tripIds()).where((id) => !before.contains(id)).toList();
    if (added.isEmpty) return;
    setState(() => f.trips.addAll(added));
    await _saveFolders();
  }

  Widget _invitesCard(ColorScheme cs) {
    final d = App.read(context).direct;
    return Card(
      margin: const EdgeInsets.fromLTRB(12, 0, 12, 8),
      color: cs.primaryContainer,
      child: Column(children: [
        for (final e in _invites.entries)
          ListTile(
            leading: Icon(e.value['kind'] == 2 ? Icons.groups_2_outlined : Icons.luggage_outlined, color: cs.onPrimaryContainer),
            title: Text(trf('{0} приглашает в «{1}»', [e.value['from'] ?? '', e.value['name'] ?? '']),
                style: TextStyle(color: cs.onPrimaryContainer, fontWeight: FontWeight.w600)),
            subtitle: Text(trf('{0} · {1} участников', [e.value['kind'] == 2 ? 'группа' : 'поездка', e.value['count'] ?? '?']),
                style: TextStyle(color: cs.onPrimaryContainer)),
            trailing: Wrap(spacing: 2, children: [
              IconButton(
                tooltip: tr('Отклонить'),
                icon: Icon(Icons.close, color: cs.error),
                onPressed: () => d.declineInvite(e.key),
              ),
              IconButton.filled(
                tooltip: tr('Принять'),
                icon: const Icon(Icons.check),
                onPressed: () async {
                  final id = await d.acceptInvite(e.key);
                  if (id != null && mounted) _open(id);
                },
              ),
            ]),
          ),
      ]),
    );
  }

  // ---------------- экран ----------------

  @override
  Widget build(BuildContext context) {
    final s = App.of(context);
    final cs = Theme.of(context).colorScheme;
    final visible = _visible;
    final favRows = [for (final id in _favs) ..._rows.where((r) => r.trip.id == id)];
    return Scaffold(
      backgroundColor: cs.surface,
      drawer: const _Menu(),
      appBar: AppBar(
        titleSpacing: 0,
        title: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            const Text('Roamly offline', style: TextStyle(fontWeight: FontWeight.w700, fontSize: 20)),
            SyncBadge(suffix: ' · ${s.trafficLabel}'),
          ],
        ),
        actions: [
          IconButton(tooltip: tr('Поиск'), icon: Icon(_search == null ? Icons.search : Icons.search_off), onPressed: () => setState(() => _search = _search == null ? '' : null)),
          IconButton(tooltip: tr('Мои заметки'), icon: const Icon(Icons.bookmark_outline), onPressed: _openNotes),
          IconButton(
            tooltip: tr('Контакты'),
            icon: const Icon(Icons.people_outline),
            onPressed: () => Navigator.push(context, MaterialPageRoute(builder: (_) => const ContactsScreen())),
          ),
          IconButton(tooltip: tr('Присоединиться по QR'), icon: const Icon(Icons.qr_code_scanner), onPressed: _join),
        ],
      ),
      body: Column(
        children: [
          if (s.features.blocked || s.server.blocked) _ForceBanner(blocked: s.features.blocked || s.server.blocked, updater: s.updater),
          _UpdateBanner(updater: s.updater),
          if (_search != null)
            Padding(
              padding: const EdgeInsets.fromLTRB(12, 6, 12, 2),
              child: TextField(
                autofocus: true,
                decoration: InputDecoration(
                  hintText: tr('Поиск по чатам и сообщениям'),
                  prefixIcon: const Icon(Icons.search),
                  filled: true,
                  fillColor: cs.surfaceContainerHighest,
                  border: OutlineInputBorder(borderRadius: BorderRadius.circular(24), borderSide: BorderSide.none),
                ),
                onChanged: (v) => setState(() => _search = v),
              ),
            ),
          if (_invites.isNotEmpty) _invitesCard(cs),
          if (s.traffic == TrafficMode.normal && (s.net.roaming || s.net.hotspot) && !_netHintClosed)
            Material(
              color: cs.secondaryContainer,
              child: ListTile(
                dense: true,
                leading: Icon(s.net.roaming ? Icons.public : Icons.wifi_tethering, color: cs.onSecondaryContainer),
                title: Text(s.net.roaming ? tr('Вы в роуминге. Включить «Экономный»?') : tr('Вы раздаёте интернет. Включить «Экономный»?'),
                    style: TextStyle(color: cs.onSecondaryContainer)),
                subtitle: s.net.hotspot ? Text(tr('У подключённых к вам Roamly экономит сам'), style: TextStyle(color: cs.onSecondaryContainer)) : null,
                trailing: Wrap(children: [
                  TextButton(onPressed: () => setState(() => _netHintClosed = true), child: Text(tr('Нет'))),
                  FilledButton(onPressed: () => s.setTraffic(TrafficMode.economy), child: Text(tr('Включить'))),
                ]),
              ),
            ),
          if (s.features.notice.isNotEmpty)
            Material(
              color: cs.tertiaryContainer,
              child: ListTile(dense: true, leading: const Icon(Icons.campaign_outlined), title: Text(s.features.notice)),
            ),
          if (favRows.isNotEmpty)
            SizedBox(
              height: 92,
              child: ListView(
                scrollDirection: Axis.horizontal,
                padding: const EdgeInsets.fromLTRB(12, 8, 12, 0),
                children: [for (final r in favRows) _FavCircle(row: r, muted: _muted.contains(r.trip.id), onTap: () => _open(r.trip.id), onLong: () => _rowMenu(r))],
              ),
            ),
          SingleChildScrollView(
            scrollDirection: Axis.horizontal,
            padding: const EdgeInsets.fromLTRB(16, 6, 16, 10),
            child: Row(
              children: [
                for (final t in _tabs)
                  Padding(
                    padding: const EdgeInsets.only(right: 8),
                    child: GestureDetector(
                      onLongPress: t.$1.startsWith('f:') ? () => _folderMenu(_folders.firstWhere((f) => 'f:${f.id}' == t.$1)) : null,
                      child: ChoiceChip(
                        label: Row(mainAxisSize: MainAxisSize.min, children: [
                          Text(t.$2),
                          if (_tabUnread(t.$1) > 0 && t.$1 != 'all') ...[
                            const SizedBox(width: 6),
                            Badge(label: Text('${_tabUnread(t.$1)}'), backgroundColor: cs.primary, textColor: cs.onPrimary),
                          ],
                        ]),
                        selected: _tab == t.$1,
                        showCheckmark: false,
                        onSelected: (_) => setState(() => _tab = t.$1),
                      ),
                    ),
                  ),
                if (_tab.startsWith('f:') && _folders.any((f) => 'f:${f.id}' == _tab))
                  Padding(
                    padding: const EdgeInsets.only(right: 8),
                    child: ActionChip(
                      avatar: const Icon(Icons.playlist_add_check, size: 18),
                      label: Text(tr('Чаты в папке')),
                      onPressed: () => _fillFolder(_folders.firstWhere((f) => 'f:${f.id}' == _tab)),
                    ),
                  ),
                ActionChip(avatar: const Icon(Icons.create_new_folder_outlined, size: 18), label: Text(tr('Папка')), onPressed: _newFolder),
              ],
            ),
          ),
          Expanded(
            child: !_loaded
                ? const SizedBox.shrink()
                : visible.isEmpty
                    ? (_rows.isEmpty
                        ? _Empty(onCreate: _create, onJoin: _join)
                        : _tab.startsWith('f:')
                            ? Center(
                                child: Column(mainAxisSize: MainAxisSize.min, children: [
                                  Icon(Icons.folder_open_outlined, size: 48, color: cs.onSurfaceVariant),
                                  const SizedBox(height: 8),
                                  Text(tr('В папке пока нет чатов'), style: TextStyle(color: cs.onSurfaceVariant)),
                                  const SizedBox(height: 12),
                                  FilledButton.icon(
                                    onPressed: () => _fillFolder(_folders.firstWhere((f) => 'f:${f.id}' == _tab)),
                                    icon: const Icon(Icons.add),
                                    label: Text(tr('Добавить чаты')),
                                  ),
                                  const SizedBox(height: 6),
                                  OutlinedButton.icon(onPressed: _choose, icon: const Icon(Icons.edit_outlined), label: Text(tr('Создать чат здесь'))),
                                  const SizedBox(height: 8),
                                  Text(tr('Долгое нажатие на папку — переименовать, удалить, порядок'),
                                      style: TextStyle(fontSize: 12, color: cs.onSurfaceVariant)),
                                ]),
                              )
                            : Center(child: Text(tr('Здесь пусто'), style: TextStyle(color: cs.onSurfaceVariant))))
                    : ReorderableListView.builder(
                        buildDefaultDragHandles: false,
                        padding: const EdgeInsets.only(bottom: 96),
                        itemCount: visible.length,
                        onReorder: (from, to) {
                          // перетаскиваются только закреплённые, внутри своей части списка
                          final pinnedCount = visible.where((r) => _pins.contains(r.trip.id)).length;
                          if (from >= pinnedCount) return;
                          if (to > from) to--;
                          to = to.clamp(0, pinnedCount - 1);
                          final ids = [for (final r in visible.take(pinnedCount)) r.trip.id];
                          final id = ids.removeAt(from);
                          ids.insert(to, id);
                          // порядок видимых закреплённых переносим в общий список
                          final others = _pins.where((p) => !ids.contains(p)).toList();
                          setState(() => _pins = [...ids, ...others]);
                          _savePins();
                        },
                        itemBuilder: (_, i) {
                          final r = visible[i];
                          final pinned = _pins.contains(r.trip.id);
                          return Column(
                            key: ValueKey(r.trip.id),
                            mainAxisSize: MainAxisSize.min,
                            children: [
                              Dismissible(
                                key: ValueKey('sw-${r.trip.id}'),
                                direction: r.trip.isNotes ? DismissDirection.none : DismissDirection.endToStart,
                                background: Container(
                                  color: cs.primary,
                                  alignment: Alignment.centerRight,
                                  padding: const EdgeInsets.only(right: 24),
                                  child: Row(mainAxisSize: MainAxisSize.min, children: [
                                    Icon(r.trip.archived ? Icons.unarchive_outlined : Icons.archive_outlined, color: cs.onPrimary),
                                    const SizedBox(width: 8),
                                    Text(r.trip.archived ? tr('Из архива') : tr('В архив'), style: TextStyle(color: cs.onPrimary)),
                                  ]),
                                ),
                                confirmDismiss: (_) async {
                                  // свайп — в архив (или обратно); строка уйдёт сама при обновлении списка
                                  r.trip.archived = !r.trip.archived;
                                  await _repo.updateTrip(r.trip);
                                  return false;
                                },
                                child: _TripTile(
                                  row: r,
                                  muted: _muted.contains(r.trip.id),
                                  pinned: pinned,
                                  nearby: s.sync.peersFor(r.trip.id),
                                  dragHandle: pinned ? ReorderableDragStartListener(index: i, child: Icon(Icons.drag_handle, color: cs.onSurfaceVariant)) : null,
                                  onLong: () => _rowMenu(r),
                                ),
                              ),
                              const Divider(height: 1, indent: 82),
                            ],
                          );
                        },
                      ),
          ),
        ],
      ),
      floatingActionButton: _rows.isEmpty
          ? null
          : FloatingActionButton(
              onPressed: _choose,
              tooltip: tr('Новая беседа'),
              child: const Icon(Icons.edit_outlined),
            ),
    );
  }

  void _create() => _createHere(() => Navigator.push(context, MaterialPageRoute(builder: (_) => const CreateTripScreen())));
  void _join() => Navigator.push(context, MaterialPageRoute(builder: (_) => const ScanScreen()));

  Future<void> _newGroup() async {
    if (!App.read(context).features.check(context, 'groups')) return;
    String? id;
    await _createHere(() async => id = await Navigator.push<String>(context, MaterialPageRoute(builder: (_) => const CreateGroupScreen())));
    if (id != null && mounted) _open(id!);
  }

  void _choose() {
    showModalBottomSheet(
      context: context,
      showDragHandle: true,
      builder: (ctx) => SafeArea(
        child: Column(mainAxisSize: MainAxisSize.min, children: [
          ListTile(
            leading: const Icon(Icons.luggage_outlined),
            title: Text(tr('Новая поездка')),
            subtitle: Text(tr('Даты, маршрут, карта, траты; люди — из групп, контактов или по QR')),
            onTap: () {
              Navigator.pop(ctx);
              _create();
            },
          ),
          ListTile(
            leading: const Icon(Icons.groups_2_outlined),
            title: Text(tr('Новая группа')),
            subtitle: Text(tr('Постоянная: семья, друзья, команда — чат, фото, звонки')),
            onTap: () {
              Navigator.pop(ctx);
              _newGroup();
            },
          ),
          ListTile(
            leading: const Icon(Icons.person_outline),
            title: Text(tr('Написать лично')),
            subtitle: Text(tr('Из контактов или пригласить в Roamly')),
            onTap: () {
              Navigator.pop(ctx);
              _createHere(() => Navigator.push(context, MaterialPageRoute(builder: (_) => const ContactsScreen())));
            },
          ),
          ListTile(
            leading: const Icon(Icons.qr_code_scanner),
            title: Text(tr('Присоединиться по QR')),
            onTap: () {
              Navigator.pop(ctx);
              _join();
            },
          ),
          const SizedBox(height: 8),
        ]),
      ),
    );
  }
}

extension _IfEmpty on String {
  String ifEmpty(String v) => isEmpty ? v : this;
}

/// Кружок в ряду «Избранное».
class _FavCircle extends StatelessWidget {
  const _FavCircle({required this.row, required this.muted, required this.onTap, required this.onLong});
  final _Row row;
  final bool muted;
  final VoidCallback onTap;
  final VoidCallback onLong;
  @override
  Widget build(BuildContext context) {
    final cs = Theme.of(context).colorScheme;
    return GestureDetector(
      onTap: onTap,
      onLongPress: onLong,
      child: SizedBox(
        width: 68,
        child: Column(children: [
          Badge(
            isLabelVisible: row.unread > 0,
            label: Text('${row.unread}'),
            backgroundColor: muted ? cs.onSurfaceVariant : cs.primary,
            textColor: cs.onPrimary,
            child: chatIcon(row.trip, row.title, device: row.peerDevice, size: 54),
          ),
          const SizedBox(height: 4),
          Text(row.title, maxLines: 1, overflow: TextOverflow.ellipsis, style: const TextStyle(fontSize: 12)),
        ]),
      ),
    );
  }
}

/// Приложение устарело (минимальная версия в админке) или телефон заблокирован.
class _ForceBanner extends StatelessWidget {
  const _ForceBanner({required this.blocked, required this.updater});
  final bool blocked;
  final Updater updater;
  @override
  Widget build(BuildContext context) {
    final cs = Theme.of(context).colorScheme;
    return Material(
      color: cs.errorContainer,
      child: ListTile(
        leading: Icon(blocked ? Icons.block : Icons.system_update, color: cs.onErrorContainer),
        title: Text(blocked ? tr('Телефон заблокирован администрацией Roamly') : tr('Эта версия устарела — обновите приложение'),
            style: TextStyle(color: cs.onErrorContainer, fontWeight: FontWeight.w600)),
        subtitle: blocked ? Text(tr('Связь через сервер отключена. Рядом по-прежнему работает.'), style: TextStyle(color: cs.onErrorContainer)) : null,
        trailing: blocked
            ? null
            : FilledButton(
                onPressed: () async {
                  if (await updater.check(force: true)) updater.install();
                },
                child: Text(tr('Обновить')),
              ),
      ),
    );
  }
}

class _Empty extends StatelessWidget {
  const _Empty({required this.onCreate, required this.onJoin});
  final VoidCallback onCreate;
  final VoidCallback onJoin;
  @override
  Widget build(BuildContext context) {
    final cs = Theme.of(context).colorScheme;
    return Center(
      child: Padding(
        padding: const EdgeInsets.all(32),
        child: Column(mainAxisSize: MainAxisSize.min, children: [
          Icon(Icons.luggage_outlined, size: 56, color: cs.onSurfaceVariant),
          const SizedBox(height: 12),
          Text(tr('Поездок пока нет'), style: TextStyle(fontSize: 17, fontWeight: FontWeight.w600)),
          const SizedBox(height: 6),
          Text(tr('Создайте свою или присоединитесь к поездке друзей — всё работает и без интернета.'),
              textAlign: TextAlign.center, style: TextStyle(color: cs.onSurfaceVariant)),
          const SizedBox(height: 24),
          FilledButton.icon(
            style: FilledButton.styleFrom(minimumSize: const Size(260, 50)),
            onPressed: onCreate,
            icon: const Icon(Icons.add),
            label: Text(tr('Создать поездку')),
          ),
          const SizedBox(height: 12),
          OutlinedButton.icon(
            style: OutlinedButton.styleFrom(minimumSize: const Size(260, 50)),
            onPressed: onJoin,
            icon: const Icon(Icons.qr_code_scanner),
            label: Text(tr('Присоединиться по QR')),
          ),
        ]),
      ),
    );
  }
}

String dateRange(DateTime a, DateTime b) {
  final d = DateFormat('d', lang);
  final dm = DateFormat('d MMM', lang);
  if (a.year == b.year && a.month == b.month) return '${d.format(a)}–${dm.format(b)}';
  return '${dm.format(a)} – ${dm.format(b)}';
}

class _TripTile extends StatelessWidget {
  const _TripTile({required this.row, this.muted = false, this.pinned = false, this.dragHandle, required this.onLong, this.nearby = 0});
  final int nearby; // сколько телефонов этой беседы рядом
  final _Row row;
  final bool muted;
  final bool pinned;
  final Widget? dragHandle;
  final VoidCallback onLong;

  @override
  Widget build(BuildContext context) {
    final cs = Theme.of(context).colorScheme;
    final t = row.trip;
    final last = row.last;
    final when = last == null
        ? ''
        : DateUtils.isSameDay(last.created, DateTime.now())
            ? DateFormat('HH:mm').format(last.created)
            : DateFormat('d MMM', lang).format(last.created);
    final String? info = switch (t.kind) {
      0 => trf('{0} · {1} · {2} уч.', [dateRange(t.start, t.end), switch (t.phase) {
          'active' => 'идёт',
          'upcoming' => 'через ${t.start.difference(DateTime.now()).inDays + 1} дн.',
          'past' => 'завершена',
          _ => 'в архиве',
        }, row.members]),
      2 => trf('группа · {0} уч.', [row.members]),
      _ => null,
    };
    final near = nearby > 0 ? trf('рядом {0}', [nearby]) : null;
    final infoLine = [if (info != null) info, if (near != null) near].join(' · ');
    return ListTile(
      contentPadding: const EdgeInsets.symmetric(horizontal: 16, vertical: 4),
      leading: chatIcon(t, row.title, device: row.peerDevice, size: 54),
      title: Row(children: [
        Expanded(child: Text(row.title, style: const TextStyle(fontWeight: FontWeight.w600), overflow: TextOverflow.ellipsis)),
        if (muted) Padding(padding: const EdgeInsets.only(right: 4), child: Icon(Icons.notifications_off_outlined, size: 16, color: cs.onSurfaceVariant)),
        Text(when, style: TextStyle(fontSize: 13, color: row.unread > 0 && !muted ? cs.primary : cs.onSurfaceVariant)),
      ]),
      subtitle: Row(children: [
        Expanded(
          child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
            if (infoLine.isNotEmpty) Text(infoLine, style: TextStyle(fontSize: 13, color: cs.onSurfaceVariant)),
            Text(last?.text ?? (t.isDirect ? tr('Личный чат') : ''), maxLines: 1, overflow: TextOverflow.ellipsis,
                style: TextStyle(color: cs.onSurface.withValues(alpha: 0.75))),
          ]),
        ),
        if (row.unread > 0)
          Container(
            margin: const EdgeInsets.only(left: 6),
            padding: const EdgeInsets.symmetric(horizontal: 7, vertical: 2),
            decoration: BoxDecoration(color: muted ? cs.onSurfaceVariant : cs.primary, borderRadius: BorderRadius.circular(12)),
            child: Text('${row.unread}', style: TextStyle(color: cs.onPrimary, fontSize: 12, fontWeight: FontWeight.w600)),
          )
        else if (pinned)
          Padding(padding: const EdgeInsets.only(left: 6), child: Icon(Icons.push_pin, size: 16, color: cs.onSurfaceVariant)),
      ]),
      trailing: dragHandle,
      onTap: () => Navigator.push(context, MaterialPageRoute(builder: (_) => TripScreen(tripId: t.id))),
      onLongPress: onLong,
    );
  }
}

class _Menu extends StatelessWidget {
  const _Menu();
  @override
  Widget build(BuildContext context) {
    final s = App.of(context);
    final cs = Theme.of(context).colorScheme;
    return Drawer(
      child: ListView(
        padding: EdgeInsets.zero,
        children: [
          Container(
            color: cs.primary,
            padding: EdgeInsets.fromLTRB(20, MediaQuery.of(context).padding.top + 24, 20, 18),
            child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
              GestureDetector(
                onTap: () => editAvatar(context),
                child: Stack(children: [
                  Avatar(s.myName, size: 56, device: s.repo.deviceId),
                  Positioned(
                    right: 0,
                    bottom: 0,
                    child: CircleAvatar(radius: 10, backgroundColor: cs.onPrimary, child: Icon(Icons.photo_camera, size: 12, color: cs.primary)),
                  ),
                ]),
              ),
              const SizedBox(height: 12),
              Text(s.myName, style: TextStyle(color: cs.onPrimary, fontSize: 17, fontWeight: FontWeight.w600)),
              Text(s.features.mePremium ? 'Premium' : tr('Free · тестовая сборка'), style: TextStyle(color: cs.onPrimary.withValues(alpha: 0.8), fontSize: 13)),
            ]),
          ),
          Padding(
            padding: const EdgeInsets.fromLTRB(20, 16, 20, 8),
            child: Text(tr('Режим трафика'), style: TextStyle(fontSize: 13, fontWeight: FontWeight.w600, color: cs.onSurfaceVariant)),
          ),
          Padding(
            padding: const EdgeInsets.symmetric(horizontal: 16),
            child: Wrap(spacing: 6, runSpacing: 6, children: [
              for (final m in TrafficMode.values)
                ChoiceChip(
                  label: Text(m.label),
                  selected: s.traffic == m,
                  showCheckmark: false,
                  onSelected: (_) => s.setTraffic(m),
                ),
            ]),
          ),
          Padding(
            padding: const EdgeInsets.fromLTRB(20, 8, 20, 4),
            child: Text(
              switch (s.traffic) {
                TrafficMode.normal => tr('Всё приходит само.'),
                TrafficMode.economy => tr('Само — сообщения, траты, места, голосовые, превью. Фото в хорошем качестве, видео и файлы — по нажатию. Карты и обновления — только в бесплатном Wi‑Fi.'),
                TrafficMode.offline => tr('Интернет не тратится совсем: только телефоны рядом.'),
              },
              style: TextStyle(fontSize: 12, color: cs.onSurfaceVariant),
            ),
          ),
          if (s.traffic == TrafficMode.normal)
            SwitchListTile(
              dense: true,
              value: s.saveOnMetered,
              onChanged: s.setSaveOnMetered,
              title: Text(tr('Экономить в мобильной сети и на раздаче')),
              subtitle: Text(s.economyNow ? trf('Сейчас экономим: {0}', [s.trafficLabel.replaceFirst('Экономный · ', '')]) : tr('Сейчас бесплатная сеть')),
            ),
          if (s.net.wifi && s.net.ssid != null)
            CheckboxListTile(
              dense: true,
              value: s.meteredSsids.contains(s.net.ssid),
              onChanged: (v) => s.markSsid(s.net.ssid!, v ?? false),
              title: Text(trf('«{0}» — раздача с телефона', [s.net.ssid])),
              subtitle: Text(tr('Отметьте, если телефон не понял сам')),
            ),
          Padding(
            padding: const EdgeInsets.fromLTRB(20, 4, 20, 4),
            child: Text(trf('Roamly за сегодня: {0} МБ (без карт и звонков)', [(TrafficMeter.today / 1048576).toStringAsFixed(1)]),
                style: TextStyle(fontSize: 12, color: cs.onSurfaceVariant)),
          ),
          const Divider(height: 24),
          ListTile(
            leading: const Icon(Icons.download_for_offline_outlined),
            title: Text(tr('Подготовить к роумингу')),
            onTap: () {
              Navigator.pop(context);
              Navigator.push(context, MaterialPageRoute(builder: (_) => const RoamingPrepScreen()));
            },
          ),
          ListenableBuilder(
            listenable: s.updater,
            builder: (context, _) {
              final u = s.updater;
              return ListTile(
                leading: const Icon(Icons.system_update_outlined),
                title: Text(tr('Проверить обновления')),
                subtitle: Text(u.error ??
                    (u.available != null
                        ? trf('Есть версия {0}', [u.available!.version])
                        : (u.current.isEmpty ? trf('Установлена {0}', [appVersion]) : trf('Установлена {0} — последняя', [u.current])))),
                onTap: () async {
                  final has = await u.check(force: true);
                  if (has) {
                    u.dismissed = false;
                    u.install();
                  }
                },
              );
            },
          ),
          ListTile(
            leading: const Icon(Icons.dark_mode_outlined),
            title: Text(tr('Тема')),
            subtitle: Text(switch (s.themeMode) {
              ThemeMode.light => tr('Светлая'),
              ThemeMode.dark => tr('Тёмная'),
              ThemeMode.system => tr('Как в системе'),
            }),
            onTap: () {
              final next = ThemeMode.values[(s.themeMode.index + 1) % 3];
              s.setTheme(next);
            },
          ),
          ListTile(
            leading: const Icon(Icons.language),
            title: const Text('Язык · Language'),
            subtitle: Text(languages[lang] ?? lang),
            onTap: () async {
              final v = await showDialog<String>(
                context: context,
                builder: (ctx) => SimpleDialog(
                  title: const Text('Язык · Language'),
                  children: [
                    for (final e in languages.entries)
                      SimpleDialogOption(
                        onPressed: () => Navigator.pop(ctx, e.key),
                        child: Row(children: [
                          Expanded(child: Text(e.value)),
                          if (e.key == lang) const Icon(Icons.check, size: 18),
                        ]),
                      ),
                  ],
                ),
              );
              if (v != null) await s.setLang(v);
            },
          ),
          ListTile(
            leading: const Icon(Icons.person_outline),
            title: Text(tr('Моё имя')),
            subtitle: Text(s.myName),
            onTap: () async {
              final c = TextEditingController(text: s.myName);
              final v = await showDialog<String>(
                context: context,
                builder: (ctx) => AlertDialog(
                  title: Text(tr('Моё имя')),
                  content: TextField(controller: c, autofocus: true),
                  actions: [
                    TextButton(onPressed: () => Navigator.pop(ctx), child: Text(tr('Отмена'))),
                    FilledButton(onPressed: () => Navigator.pop(ctx, c.text), child: Text(tr('Сохранить'))),
                  ],
                ),
              );
              if (v != null && v.trim().isNotEmpty) s.setName(v);
            },
          ),
          ListTile(
            leading: const Icon(Icons.account_circle_outlined),
            title: Text(tr('Аватарка')),
            onTap: () => editAvatar(context),
          ),
          ListTile(
            leading: const Icon(Icons.backup_outlined),
            title: Text(tr('Копия и перенос')),
            subtitle: Text(tr('Резервная копия, новый телефон')),
            onTap: () {
              Navigator.pop(context);
              Navigator.push(context, MaterialPageRoute(builder: (_) => const BackupScreen()));
            },
          ),
          ListTile(
            leading: const Icon(Icons.folder_shared_outlined),
            title: Text(tr('Мои документы')),
            subtitle: Text(tr('Только на этом телефоне')),
            onTap: () {
              Navigator.pop(context);
              Navigator.push(context, MaterialPageRoute(builder: (_) => const MyDocsScreen()));
            },
          ),
          ListTile(
            leading: const Icon(Icons.badge_outlined),
            title: Text(tr('Мой ID')),
            subtitle: Text(s.repo.deviceId, style: const TextStyle(fontSize: 12)),
            trailing: const Icon(Icons.copy, size: 18),
            onTap: () {
              Clipboard.setData(ClipboardData(text: s.repo.deviceId));
              ScaffoldMessenger.of(context).showSnackBar(SnackBar(content: Text(tr('ID скопирован — его спросит поддержка'))));
            },
          ),
          const Divider(height: 24),
          Padding(
            padding: const EdgeInsets.fromLTRB(20, 0, 20, 24),
            child: Text(trf('Roamly offline {0} · данные на телефонах, сервер только передаёт', [appVersion]),
                style: TextStyle(fontSize: 12, color: cs.onSurfaceVariant)),
          ),
        ],
      ),
    );
  }
}

/// Полоска «Доступна новая версия» на главном экране.
class _UpdateBanner extends StatelessWidget {
  const _UpdateBanner({required this.updater});
  final Updater updater;
  @override
  Widget build(BuildContext context) {
    return ListenableBuilder(
      listenable: updater,
      builder: (context, _) {
        final u = updater.available;
        if (u == null || (updater.dismissed && updater.progress == null)) return const SizedBox.shrink();
        final cs = Theme.of(context).colorScheme;
        final p = updater.progress;
        return Material(
          color: cs.primaryContainer,
          child: Padding(
            padding: const EdgeInsets.fromLTRB(16, 10, 8, 10),
            child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
              Row(children: [
                Icon(Icons.system_update, color: cs.onPrimaryContainer),
                const SizedBox(width: 10),
                Expanded(
                  child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
                    Text(trf('Доступна версия {0}{1}', [u.version, u.size > 0 ? ' · ${(u.size / 1024 / 1024).round()} МБ' : '']),
                        style: TextStyle(fontWeight: FontWeight.w600, color: cs.onPrimaryContainer)),
                    if (u.notes.isNotEmpty)
                      Text(u.notes, maxLines: 2, overflow: TextOverflow.ellipsis,
                          style: TextStyle(fontSize: 12, color: cs.onPrimaryContainer)),
                    if (updater.error != null)
                      Text(updater.error!, style: TextStyle(fontSize: 12, color: cs.error)),
                  ]),
                ),
                if (p == null && !updater.installing) ...[
                  TextButton(onPressed: updater.later, child: Text(tr('Позже'))),
                  FilledButton(onPressed: updater.install, child: Text(tr('Обновить'))),
                ],
              ]),
              if (p != null) ...[
                const SizedBox(height: 8),
                LinearProgressIndicator(value: p == 0 ? null : p),
                const SizedBox(height: 4),
                Text(trf('Скачивается {0}% — потом Android спросит «Установить?»', [(p * 100).round()]),
                    style: TextStyle(fontSize: 12, color: cs.onPrimaryContainer)),
              ],
            ]),
          ),
        );
      },
    );
  }
}
