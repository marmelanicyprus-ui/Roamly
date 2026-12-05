import 'dart:async';

import 'package:flutter/material.dart';
import 'package:roamly/i18n.dart';
import 'package:intl/intl.dart';

import '../app_state.dart';
import '../calls/call_screen.dart';
import '../data.dart';
import '../sync/sync_badge.dart';
import '../theme.dart';
import 'chat.dart';
import 'home.dart' show dateRange;
import 'invite.dart';
import 'live_map.dart';
import 'photos.dart';
import 'sos.dart';
import '../trip_end/trip_end.dart';
import 'pick_chat.dart' show chatIcon;
import 'people.dart' show addPeopleTo;
import 'avatar_edit.dart' show editTripAvatar;
import '../docs/docs_screens.dart' show GuideDocsScreen, ShareDocsScreen;
import 'expenses_tab.dart';
import 'plan_tab.dart';
import '../org/guide_tab.dart';
import 'package:url_launcher/url_launcher.dart';
import '../org/roles_ui.dart';
import '../org/common_ui.dart' show amStaff;
import '../org/org.dart' show utcLabel;

/// Подписка экрана на изменения хранилища. Журнал меняется на каждое сообщение (пачка из соседей — десятки
/// записей подряд), поэтому перечитывание — не чаще раза в [reloadDelay] и никогда не два сразу.
/// После тишины первое изменение перечитывается сразу (своё сообщение или галочка видны без задержки),
/// а в потоке изменений экран обновляется раз в [reloadDelay], не дожидаясь его конца.
mixin RepoListener<T extends StatefulWidget> on State<T> {
  Repo? _r;
  Repo get repo => _r!;
  Future<void> reload();

  /// Пауза между изменением и перечитыванием.
  static const reloadDelay = Duration(milliseconds: 200);

  Timer? _reloadTimer;
  bool _reloading = false;
  bool _reloadAgain = false;

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    if (_r == null) {
      _r = App.read(context).repo;
      _r!.addListener(_onChange);
      _runReload();
    }
  }

  DateTime _reloadedAt = DateTime(2000);

  void _onChange() {
    if (_reloadTimer?.isActive ?? false) return; // уже запланировано — дальше не откладываем
    final since = DateTime.now().difference(_reloadedAt);
    if (!_reloading && since >= reloadDelay) {
      _runReload();
      return;
    }
    _reloadTimer = Timer(since >= reloadDelay || since.isNegative ? reloadDelay : reloadDelay - since, _runReload);
  }

  /// Один reload за раз: пришло изменение, пока идёт загрузка, — после неё перечитаем ещё раз.
  Future<void> _runReload() async {
    if (!mounted) return;
    if (_reloading) {
      _reloadAgain = true;
      return;
    }
    _reloading = true;
    _reloadAgain = false;
    try {
      await reload();
    } catch (e) {
      debugPrint('reload ${T.toString()}: $e');
    } finally {
      _reloading = false;
      _reloadedAt = DateTime.now();
      if (_reloadAgain && mounted) {
        _reloadAgain = false;
        _onChange();
      }
    }
  }

  @override
  void dispose() {
    _reloadTimer?.cancel();
    _r?.removeListener(_onChange);
    super.dispose();
  }
}

class TripScreen extends StatefulWidget {
  TripScreen({super.key, required this.tripId, this.channel});
  final String tripId;

  /// Из уведомления: 1 — открыть «Важное», 0 — «Чат» (по умолчанию «Чат»).
  final int? channel;
  @override
  State<TripScreen> createState() => _TripScreenState();
}

class _TripScreenState extends State<TripScreen> with RepoListener<TripScreen>, WidgetsBindingObserver {
  TripBundle? _b;
  int _unreadImp = 0;
  bool _muted = false;
  bool _hideMedia = false;
  bool _searching = false;
  bool _staff = false; // гид или помощник: видит вкладку «Гид»
  final _search = ValueNotifier<String>('');

  @override
  Future<void> reload() async {
    try {
      final b = await repo.bundle(widget.tripId);
      final unread = await repo.unreadImportant(widget.tripId);
      final muted = await repo.isMuted(widget.tripId);
      final hide = await repo.hideMedia(widget.tripId);
      final staff = b.trip.isTrip && amStaff(await App.read(context).org.roles(widget.tripId), repo);
      if (b.trip.isDirect && mounted) {
        final peer = b.members.where((m) => !m.isMe && m.device != null).firstOrNull;
        if (peer != null) App.read(context).server.askSeen([peer.device!]);
      }
      if (mounted) {
        setState(() {
          _b = b;
          _unreadImp = unread;
          _muted = muted;
          _hideMedia = hide;
          _staff = staff;
        });
      }
      if (staff && mounted && _tzCheck) unawaited(_offerTzMove(b));
    } catch (_) {
      // поездку удалили
    }
  }

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addObserver(this);
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    if (state != AppLifecycleState.resumed) return;
    // вернулись в приложение — телефон мог сменить пояс
    _tzCheck = true;
    final b = _b;
    if (b != null && _staff) unawaited(_offerTzMove(b));
  }

  /// Пора проверить пояс: один раз при открытии поездки и при возврате приложения на экран (не на каждом reload).
  bool _tzCheck = true;
  bool _tzAsking = false;

  /// Гид выехал из часового пояса поездки — спросить, обновить ли пояс у всех [Решено 05.12.2026].
  /// Закрыли мимо кнопок — спросим при следующем открытии поездки (или возврате в приложение).
  Future<void> _offerTzMove(TripBundle b) async {
    if (!_tzCheck || _tzAsking) return;
    // вопрос — только когда экран поездки верхний: не поверх звонка, тревоги или другого экрана
    // (проверка останется на потом — на следующее обновление экрана)
    if (ModalRoute.of(context)?.isCurrent != true) return;
    _tzCheck = false;
    _tzAsking = true;
    try {
      await _askTzMove(b);
    } finally {
      _tzAsking = false;
    }
  }

  Future<void> _askTzMove(TripBundle b) async {
    final s = App.read(context);
    final off = await s.org.tzMoveOffer(b);
    if (off == null || !mounted) return;
    final tz = await s.org.tripTz(b.trip.id);
    if (!mounted) return;
    if (ModalRoute.of(context)?.isCurrent != true) {
      _tzCheck = true; // пока проверяли, поверх открылся другой экран — спросим позже
      return;
    }
    final ok = await showDialog<bool>(
      context: context,
      builder: (ctx) => AlertDialog(
        title: Text(tr('Обновить часовой пояс поездки?')),
        content: Text(trf('Ваш телефон сейчас в поясе {0}, а поездка идёт по поясу {1}. Обновить пояс поездки у всех участников? Время в плане («09:00») останется прежним.', [utcLabel(off), tz.label()])),
        actions: [
          TextButton(onPressed: () => Navigator.pop(ctx, false), child: Text(tr('Не менять'))),
          FilledButton(onPressed: () => Navigator.pop(ctx, true), child: Text(tr('Обновить'))),
        ],
      ),
    );
    if (ok == null) return; // закрыли мимо кнопок — спросим при следующем открытии
    if (!ok) {
      await s.org.declineTzMove(b.trip.id);
      return;
    }
    final me = s.location.me;
    final now = await s.org.moveTzHere(b, lat: me?.latitude, lng: me?.longitude);
    if (mounted) ScaffoldMessenger.of(context).showSnackBar(SnackBar(content: Text(trf('Пояс поездки: {0}', [now.label()]))));
  }

  @override
  void dispose() {
    WidgetsBinding.instance.removeObserver(this);
    _search.dispose();
    super.dispose();
  }

  PreferredSizeWidget _searchBar() => AppBar(
        leading: IconButton(
          icon: Icon(Icons.arrow_back),
          onPressed: () => setState(() {
            _searching = false;
            _search.value = '';
          }),
        ),
        title: TextField(
          autofocus: true,
          decoration: InputDecoration(hintText: tr('Поиск по переписке'), border: InputBorder.none),
          onChanged: (v) => _search.value = v,
        ),
      );

  Future<void> _toggleMute() async {
    final s = App.read(context);
    await repo.setMuted(widget.tripId, !_muted);
    s.server.poke(); // сообщить серверу: push только для звонков и упоминаний
    if (mounted) {
      ScaffoldMessenger.of(context).showSnackBar(SnackBar(
        content: Text(_muted ? tr('Звук включён') : tr('Без звука: уведомления только о звонках и @упоминаниях')),
      ));
    }
  }

  List<PopupMenuEntry<String>> _chatMenuItems() => [
        PopupMenuItem(value: 'search', child: Text(tr('Поиск по переписке'))),
        if (!(_b?.trip.isNotes ?? false)) PopupMenuItem(value: 'mute', child: Text(_muted ? tr('Включить звук') : tr('Выключить звук'))),
        PopupMenuItem(value: 'hide', child: Text(_hideMedia ? tr('Показать фото в чате') : tr('Скрыть фото в чате'))),
      ];

  /// Меню поездки коротко: поиск и «фото в чате» — только на вкладках переписки.
  List<PopupMenuEntry<String>> _tripMenuItems(TripBundle b, int tab) => [
        if (tab <= 1) PopupMenuItem(value: 'search', child: Text(tr('Поиск по переписке'))),
        PopupMenuItem(value: 'mute', child: Text(_muted ? tr('Включить звук') : tr('Выключить звук'))),
        if (tab <= 1) PopupMenuItem(value: 'hide', child: Text(_hideMedia ? tr('Показать фото в чате') : tr('Скрыть фото в чате'))),
        PopupMenuItem(value: 'members', child: Text(tr('Участники · написать лично'))),
        if (_staff) PopupMenuItem(value: 'invite', child: Text(tr('Пригласить: QR или ссылка'))),
        if (!_staff) PopupMenuItem(value: 'docs', child: Text(tr('Документы для гида'))),
        PopupMenuItem(value: 'archive', child: Text(b.trip.archived ? tr('Вернуть из архива') : tr('В архив'))),
        PopupMenuItem(value: 'delete', child: Text(tr('Удалить поездку'))),
      ];

  bool _chatMenu(String v) {
    if (v == 'search') {
      setState(() => _searching = true);
      return true;
    }
    if (v == 'mute') {
      _toggleMute();
      return true;
    }
    if (v == 'hide') {
      if (!_hideMedia && !App.read(context).features.check(context, 'chat.hide_photos')) return true;
      repo.setHideMedia(widget.tripId, !_hideMedia);
      return true;
    }
    return false;
  }

  Widget _callButton(TripBundle b, {String? tip}) => App.of(context).traffic == TrafficMode.offline
      ? const SizedBox.shrink() // без интернета звонка нет
      : PopupMenuButton<bool>(
        icon: const Icon(Icons.call_outlined),
        tooltip: tip ?? tr('Позвонить группе'),
        onSelected: (video) => startTripCall(context, b, video: video),
        itemBuilder: (_) => [
          PopupMenuItem(value: false, child: ListTile(leading: Icon(Icons.call), title: Text(tr('Звонок')))),
          PopupMenuItem(value: true, child: ListTile(leading: Icon(Icons.videocam), title: Text(tr('Видеозвонок')))),
        ],
      );

  Widget _hideButton() => IconButton(
        tooltip: _hideMedia ? tr('Показать фото в чате') : tr('Скрыть фото в чате'),
        icon: Icon(_hideMedia ? Icons.image_outlined : Icons.hide_image_outlined),
        onPressed: () => _chatMenu('hide'),
      );

  /// «Мои заметки»: только я, переписка с собой и вложения.
  Widget _notes(TripBundle b) => DefaultTabController(
        length: 2,
        child: Scaffold(
          appBar: _searching
              ? _searchBar()
              : AppBar(
                  titleSpacing: 0,
                  title: Row(children: [
                    GestureDetector(onTap: () => editTripAvatar(context, b.trip, b.me?.name ?? App.read(context).myName), child: chatIcon(b.trip, b.trip.name)),
                    const SizedBox(width: 10),
                    Expanded(
                      child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
                        Text(tr('Мои заметки'), style: TextStyle(fontSize: 16, fontWeight: FontWeight.w600)),
                        Text(tr('видно только вам'), style: TextStyle(fontSize: 12)),
                      ]),
                    ),
                  ]),
                  actions: [
                    _hideButton(),
                    PopupMenuButton<String>(onSelected: _chatMenu, itemBuilder: (_) => _chatMenuItems()),
                  ],
                  bottom: TabBar(tabs: [Tab(text: tr('Заметки')), Tab(text: tr('Фото и файлы'))]),
                ),
          body: TabBarView(children: [ChatTab(b: b, search: _search), PhotosTab(b: b)]),
        ),
      );

  /// Постоянная группа: чат, «Важное», фото, звонки — без дат и маршрута.
  Widget _group(TripBundle b) {
    final sos = sosColor(context);
    return DefaultTabController(
      length: 3,
      initialIndex: widget.channel == 1 ? 0 : 1,
      child: Scaffold(
        appBar: _searching
            ? _searchBar()
            : AppBar(
                titleSpacing: 0,
                title: Row(children: [
                  GestureDetector(onTap: () => editTripAvatar(context, b.trip, b.me?.name ?? App.read(context).myName), child: chatIcon(b.trip, b.trip.name)),
                  const SizedBox(width: 10),
                  Expanded(
                    child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
                      Text(b.trip.name, style: const TextStyle(fontSize: 16, fontWeight: FontWeight.w600), overflow: TextOverflow.ellipsis),
                      Text(trf('группа · {0} участников', [b.members.length]), style: TextStyle(fontSize: 12, color: Theme.of(context).colorScheme.onSurfaceVariant)),
                      SyncBadge(tripId: b.trip.id),
                    ]),
                  ),
                ]),
                actions: [
                  _callButton(b),
                  PopupMenuButton<String>(
                    onSelected: (v) => _tripMenu(v, b),
                    itemBuilder: (_) => [
                      ..._chatMenuItems(),
                      PopupMenuItem(value: 'members', child: Text(tr('Участники · написать лично'))),
                      PopupMenuItem(value: 'invite', child: Text(tr('Пригласить: QR или ссылка'))),
                      PopupMenuItem(value: 'archive', child: Text(b.trip.archived ? tr('Вернуть из архива') : tr('В архив'))),
                      PopupMenuItem(value: 'delete', child: Text(tr('Удалить группу с этого телефона'))),
                    ],
                  ),
                ],
                bottom: TabBar(tabs: [
                  Tab(
                    child: Row(mainAxisSize: MainAxisSize.min, children: [
                      Text(tr('Важное')),
                      if (_unreadImp > 0) ...[const SizedBox(width: 6), Badge(label: Text('$_unreadImp'), backgroundColor: sos)],
                    ]),
                  ),
                  Tab(text: tr('Чат')),
                  Tab(text: tr('Фото')),
                ]),
              ),
        body: TabBarView(children: [
          ChatTab(b: b, channel: 1, search: _search),
          ChatTab(b: b, search: _search),
          PhotosTab(b: b),
        ]),
      ),
    );
  }

  Future<void> _tripMenu(String v, TripBundle b) async {
    if (_chatMenu(v)) return;
    if (v == 'invite') {
      Navigator.push(context, MaterialPageRoute(builder: (_) => InviteScreen(tripId: b.trip.id)));
    } else if (v == 'members') {
      showMembers(context, b);
    } else if (v == 'avatar') {
      editTripAvatar(context, b.trip, b.me?.name ?? App.read(context).myName);
    } else if (v == 'docs') {
      final guide = await repo.isPrivileged(b.trip.id);
      if (!mounted) return;
      Navigator.push(context, MaterialPageRoute(builder: (_) => guide ? GuideDocsScreen(b: b) : ShareDocsScreen(b: b)));
    } else if (v == 'archive') {
      b.trip.archived = !b.trip.archived;
      await repo.updateTrip(b.trip);
    } else if (v == 'delete') {
      final ok = await showDialog<bool>(
        context: context,
        builder: (ctx) => AlertDialog(
          title: Text(b.trip.isGroup ? tr('Удалить группу?') : tr('Удалить поездку?')),
          content: Text(tr('Переписка, фото и траты удалятся с этого телефона. У остальных всё останется.')),
          actions: [
            TextButton(onPressed: () => Navigator.pop(ctx, false), child: Text(tr('Отмена'))),
            FilledButton(onPressed: () => Navigator.pop(ctx, true), child: Text(tr('Удалить'))),
          ],
        ),
      );
      if (ok == true) {
        await repo.deleteTrip(b.trip.id);
        if (mounted) Navigator.pop(context);
      }
    }
  }

  /// Личный чат: только переписка и звонки.
  Widget _direct(TripBundle b) {
    final peer = b.members.where((m) => !m.isMe).firstOrNull;
    final name = peer?.name ?? b.trip.name;
    return Scaffold(
      appBar: _searching ? _searchBar() : AppBar(
        titleSpacing: 0,
        title: Row(children: [
          Avatar(name, size: 40, device: peer?.device),
          const SizedBox(width: 10),
          Expanded(
            child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
              Text(name, style: const TextStyle(fontSize: 16, fontWeight: FontWeight.w600), overflow: TextOverflow.ellipsis),
              peer?.device == null
                  ? Text(tr('ещё не принял(а) приглашение'), style: TextStyle(fontSize: 12, color: Theme.of(context).colorScheme.onSurfaceVariant))
                  : ListenableBuilder(
                      listenable: App.of(context).server,
                      builder: (context, _) {
                        final srv = App.read(context).server;
                        if (srv.typingIn(b.trip.id).contains(peer!.device)) {
                          return Text(tr('печатает…'), style: TextStyle(fontSize: 12, color: Theme.of(context).colorScheme.primary));
                        }
                        final seen = srv.seen[peer.device];
                        if (seen == null) return SyncBadge(tripId: b.trip.id);
                        final t = DateTime.fromMillisecondsSinceEpoch(seen);
                        final text = seen == 0
                            ? tr('в сети')
                            : trf('был(а) {0}', [DateUtils.isSameDay(t, DateTime.now()) ? 'в ${DateFormat('HH:mm').format(t)}' : DateFormat('d MMM в HH:mm', lang).format(t)]);
                        return Text(text, style: TextStyle(fontSize: 12, color: seen == 0 ? Theme.of(context).colorScheme.primary : Theme.of(context).colorScheme.onSurfaceVariant));
                      },
                    ),
            ]),
          ),
        ]),
        actions: [
          _callButton(b, tip: tr('Позвонить')),
          _hideButton(),
          PopupMenuButton<String>(
            onSelected: (v) async {
              if (_chatMenu(v)) return;
              if (v == 'delete') {
                await repo.deleteTrip(b.trip.id);
                if (mounted) Navigator.pop(context);
              }
            },
            itemBuilder: (_) => [
              ..._chatMenuItems(),
              PopupMenuItem(value: 'delete', child: Text(tr('Удалить чат с этого телефона'))),
            ],
          ),
        ],
      ),
      body: ChatTab(b: b, search: _search),
    );
  }

  @override
  Widget build(BuildContext context) {
    final b = _b;
    if (b == null) return const Scaffold(body: Center(child: CircularProgressIndicator()));
    if (b.trip.isDirect) return _direct(b);
    if (b.trip.isNotes) return _notes(b);
    if (b.trip.isGroup) return _group(b);
    final cs = Theme.of(context).colorScheme;
    final sos = sosColor(context);
    // вкладка «Гид» появляется и пропадает без пересоздания контроллера: остальные вкладки остаются как были
    return DefaultTabController(
      length: _staff ? 7 : 6,
      initialIndex: widget.channel == 1 ? 0 : 1,
      child: Scaffold(
        appBar: _searching ? _searchBar() : AppBar(
          titleSpacing: 0,
          title: Row(children: [
            GestureDetector(onTap: () => editTripAvatar(context, b.trip, b.me?.name ?? App.read(context).myName), child: chatIcon(b.trip, b.trip.name)),
            const SizedBox(width: 10),
            Expanded(
              child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
                Text(b.trip.name, style: const TextStyle(fontSize: 16, fontWeight: FontWeight.w600), overflow: TextOverflow.ellipsis),
                Text(trf('{0} · {1} участников', [dateRange(b.trip.start, b.trip.end), b.members.length]),
                    maxLines: 1, overflow: TextOverflow.ellipsis, style: TextStyle(fontSize: 12, color: cs.onSurfaceVariant)),
                SyncBadge(tripId: b.trip.id),
              ]),
            ),
          ]),
          actions: [
            _callButton(b),
            ValueListenableBuilder<Set<String>>(
              valueListenable: App.read(context).location.sosActive,
              builder: (_, active, __) {
                final on = active.contains(b.trip.id); // моя тревога поднята
                return OutlinedButton(
                  style: OutlinedButton.styleFrom(
                    foregroundColor: on ? Colors.white : sos,
                    backgroundColor: on ? sos : null,
                    side: BorderSide(color: sos, width: 2),
                    padding: const EdgeInsets.symmetric(horizontal: 12),
                    minimumSize: const Size(0, 36),
                  ),
                  onPressed: () => Navigator.push(context, MaterialPageRoute(builder: (_) => SosScreen(tripId: b.trip.id))),
                  child: Text(on ? 'SOS!' : 'SOS', style: const TextStyle(fontWeight: FontWeight.w700)),
                );
              },
            ),
            Builder(
              builder: (ctx) => PopupMenuButton<String>(
                onSelected: (v) => _tripMenu(v, b),
                itemBuilder: (_) => _tripMenuItems(b, DefaultTabController.of(ctx).index),
              ),
            ),
          ],
          bottom: TabBar(
            isScrollable: true,
            tabAlignment: TabAlignment.start,
            tabs: [
              Tab(
                child: Row(mainAxisSize: MainAxisSize.min, children: [
                  Text(tr('Важное')),
                  if (_unreadImp > 0) ...[
                    const SizedBox(width: 6),
                    Badge(label: Text('$_unreadImp'), backgroundColor: sos),
                  ],
                ]),
              ),
              Tab(text: tr('Чат')),
              Tab(text: tr('Карта')),
              Tab(text: tr('Расходы')),
              Tab(text: tr('Фото')),
              Tab(text: tr('План')),
              if (_staff) Tab(text: tr('Гид')),
            ],
          ),
        ),
        body: Column(children: [
          TripEndBanner(b: b),
          Expanded(
            child: TabBarView(children: [
              ChatTab(b: b, channel: 1, search: _search),
              ChatTab(b: b, search: _search),
              LiveMapTab(b: b),
              ExpensesTab(b: b),
              PhotosTab(b: b),
              PlanTab(b: b),
              if (_staff) GuideTab(b: b),
            ]),
          ),
        ]),
      ),
    );
  }
}

/// Участники поездки: написать лично или позвонить.
Future<void> showMembers(BuildContext context, TripBundle b) async {
  final others = b.members.where((m) => !m.isMe).toList();
  final st = App.read(context);
  final invited = await st.repo.invitedMembers(b.trip.id);
  final roles = await st.org.roles(b.trip.id);
  final staff = amStaff(roles, st.repo);
  final emergency = staff ? await st.org.emergency(b) : const <String, List<(String, String)>>{};
  // гид и помощники — первыми
  others.sort((a, x) => (roles.isGuide(x.id) ? 2 : roles.isAssistant(x.id) ? 1 : 0).compareTo(roles.isGuide(a.id) ? 2 : roles.isAssistant(a.id) ? 1 : 0));
  if (!context.mounted) return;
  showModalBottomSheet(
    context: context,
    showDragHandle: true,
    builder: (ctx) => SafeArea(
      child: ListView(shrinkWrap: true, children: [
        ListTile(
          title: Text(tr('Участники'), style: TextStyle(fontWeight: FontWeight.w600)),
          subtitle: staff ? Text(tr('Долгое нажатие — роль: помощник, передать роль гида')) : null,
        ),
        if (b.me != null && roles.privileged(b.me!.id))
          ListTile(dense: true, leading: Avatar(b.me!.name, size: 32, device: b.me!.device), title: nameWithRole(trf('{0} (вы)', [b.me!.name]), roles, b.me!.id)),
        for (final m in others)
          ListTile(
            onLongPress: staff && !m.isChild && !invited.contains(m.id)
                ? () {
                    Navigator.pop(ctx);
                    showRoleMenu(context, b, roles, m);
                  }
                : null,
            leading: Opacity(opacity: invited.contains(m.id) ? 0.45 : 1, child: Avatar(m.name, size: 40, device: m.device)),
            title: nameWithRole(m.name, roles, m.id, style: invited.contains(m.id) ? TextStyle(color: Theme.of(context).colorScheme.onSurfaceVariant) : null),
            subtitle: Text(emergency[m.id] != null
                ? trf('Экстренно: {0}', [emergency[m.id]!.map((e) => e.$2).join(', ')])
                : invited.contains(m.id)
                ? tr('приглашён(а) — ещё не принял(а)')
                : m.device == null
                    ? tr('без приложения или ещё не вступил(а)')
                    : (m.isChild ? tr('ребёнок') : tr('в Roamly'))),
            trailing: m.device == null
                ? null
                : Row(mainAxisSize: MainAxisSize.min, children: [
                    if (emergency[m.id] != null)
                      IconButton(
                        icon: Icon(Icons.emergency_outlined, color: sosColor(context)),
                        tooltip: tr('Экстренный контакт'),
                        onPressed: () => launchUrl(Uri.parse('tel:${emergency[m.id]!.first.$2.replaceAll(RegExp(r'[^0-9+]'), '')}')),
                      ),
                    if (b.trip.isTrip && !invited.contains(m.id))
                      IconButton(
                        icon: const Icon(Icons.share_location_outlined),
                        tooltip: tr('Где ты?'),
                        onPressed: () {
                          Navigator.pop(ctx);
                          App.read(context).repo.askWhere(b.trip.id, m.id, b.me?.name ?? App.read(context).myName);
                          ScaffoldMessenger.of(context).showSnackBar(SnackBar(content: Text(trf('Спросили {0}, где он(а)', [m.name]))));
                        },
                      ),
                    IconButton(
                      icon: const Icon(Icons.chat_bubble_outline),
                      tooltip: tr('Написать лично'),
                      onPressed: () {
                        Navigator.pop(ctx);
                        openDirect(context, viaTripId: b.trip.id, memberId: m.id);
                      },
                    ),
                    IconButton(
                      icon: const Icon(Icons.call_outlined),
                      tooltip: tr('Позвонить лично'),
                      onPressed: () {
                        Navigator.pop(ctx);
                        openDirect(context, viaTripId: b.trip.id, memberId: m.id, call: true);
                      },
                    ),
                  ]),
          ),
        if (others.isEmpty) ListTile(title: Text(tr('Пока вы одни — пригласите остальных по QR'))),
        if (!b.trip.isDirect && (staff || !b.trip.isTrip))
          ListTile(
            leading: const Icon(Icons.group_add_outlined),
            title: Text(tr('Добавить из групп и контактов')),
            onTap: () {
              Navigator.pop(ctx);
              addPeopleTo(context, b);
            },
          ),
      ]),
    ),
  );
}

/// Открыть (или создать) личный чат с участником; call — сразу позвонить.
Future<void> openDirect(BuildContext context, {required String viaTripId, required String memberId, bool call = false}) async {
  final s = App.read(context);
  final messenger = ScaffoldMessenger.of(context);
  final nav = Navigator.of(context);
  try {
    final id = await s.direct.openWith(viaTripId: viaTripId, peerMemberId: memberId);
    if (call) {
      final b = await s.repo.bundle(id);
      final room = await s.calls.start(b, video: false, myName: s.myName);
      final peer = b.members.where((m) => !m.isMe).firstOrNull;
      nav.push(MaterialPageRoute(builder: (_) => CallScreen(tripId: id, room: room, video: false, title: peer?.name ?? tr('Звонок'), outgoing: true)));
    } else {
      nav.push(MaterialPageRoute(builder: (_) => TripScreen(tripId: id)));
    }
  } catch (e) {
    messenger.showSnackBar(SnackBar(content: Text('$e')));
  }
}

/// Начать звонок в поездке: запись «звонок» уходит всем, сами сразу входим в комнату.
/// [direct] — личный звонок (без вопроса «позвонить всем»).
Future<void> startTripCall(BuildContext context, TripBundle b, {required bool video, bool direct = false}) async {
  final s = App.read(context);
  if (!s.features.check(context, video ? 'calls.video' : 'calls.audio')) return;
  if (s.traffic == TrafficMode.offline) {
    ScaffoldMessenger.of(context).showSnackBar(SnackBar(content: Text(tr('Звонок нужен интернет — выключите режим «Без интернета»'))));
    return;
  }
  final others = b.members.where((m) => !m.isMe).length;
  if (!b.trip.isDirect && !direct && others > 1) {
    final ok = await showDialog<bool>(
      context: context,
      builder: (ctx) => AlertDialog(
        title: Text(trf('Позвонить всем ({0})?', [others])),
        content: Text(tr('Зазвонят телефоны всех участников.')),
        actions: [
          TextButton(onPressed: () => Navigator.pop(ctx, false), child: Text(tr('Отмена'))),
          FilledButton(onPressed: () => Navigator.pop(ctx, true), child: Text(video ? tr('Видеозвонок') : tr('Позвонить'))),
        ],
      ),
    );
    if (ok != true || !context.mounted) return;
  }
  final messenger = ScaffoldMessenger.of(context);
  final String room;
  try {
    room = await s.calls.start(b, video: video, myName: s.myName);
  } catch (e) {
    messenger.showSnackBar(SnackBar(content: Text('$e')));
    return;
  }
  if (!context.mounted) return;
  Navigator.push(context, MaterialPageRoute(builder: (_) => CallScreen(tripId: b.trip.id, room: room, video: video, title: b.trip.isDirect ? (b.members.where((m) => !m.isMe).firstOrNull?.name ?? b.trip.name) : b.trip.name, outgoing: true)));
}
