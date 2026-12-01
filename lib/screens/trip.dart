import 'package:flutter/material.dart';
import 'package:roamly/i18n.dart';
import 'package:intl/intl.dart';

import '../app_state.dart';
import '../calls/call_screen.dart';
import '../data.dart';
import '../money.dart';
import '../sync/sync_badge.dart';
import '../theme.dart';
import 'add_expense.dart';
import 'chat.dart';
import 'home.dart' show dateRange;
import 'invite.dart';
import 'live_map.dart';
import 'photos.dart';
import 'sos.dart';
import 'meeting.dart' show MapPickerScreen;
import 'package:latlong2/latlong.dart' show LatLng;
import '../trip_end/trip_end.dart';
import 'pick_chat.dart' show chatIcon;
import 'people.dart' show addPeopleTo;
import 'avatar_edit.dart' show editTripAvatar;
import '../docs/docs_screens.dart' show GuideDocsScreen, ShareDocsScreen;
import 'bookings.dart' show BookingsScreen, bookingIcon, bookingWhen;
import 'pack_list.dart' show PackListScreen, myPacked;
import 'plan_item.dart' show PlanItemScreen;
import 'package:open_filex/open_filex.dart';
import '../org/org.dart';
import '../org/plan_import.dart';
import '../org/main_card.dart';
import '../org/forms_ui.dart' show FormsScreen;
import '../org/funds_ui.dart' show FundsScreen, myTotalLine;
import 'package:url_launcher/url_launcher.dart';
import '../org/roles_ui.dart';

/// Подписка экрана на изменения хранилища.
mixin RepoListener<T extends StatefulWidget> on State<T> {
  Repo? _r;
  Repo get repo => _r!;
  Future<void> reload();

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    if (_r == null) {
      _r = App.read(context).repo;
      _r!.addListener(_onChange);
      reload();
    }
  }

  void _onChange() => reload();

  @override
  void dispose() {
    _r?.removeListener(_onChange);
    super.dispose();
  }
}

class TripScreen extends StatefulWidget {
  TripScreen({super.key, required this.tripId});
  final String tripId;
  @override
  State<TripScreen> createState() => _TripScreenState();
}

class _TripScreenState extends State<TripScreen> with RepoListener<TripScreen> {
  TripBundle? _b;
  int _unreadImp = 0;
  bool _muted = false;
  bool _hideMedia = false;
  bool _searching = false;
  final _search = ValueNotifier<String>('');

  @override
  Future<void> reload() async {
    try {
      final b = await repo.bundle(widget.tripId);
      final unread = await repo.unreadImportant(widget.tripId);
      final muted = await repo.isMuted(widget.tripId);
      final hide = await repo.hideMedia(widget.tripId);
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
        });
      }
    } catch (_) {
      // поездку удалили
    }
  }

  @override
  void dispose() {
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

  Widget _callButton(TripBundle b, {String tip = 'Позвонить группе'}) => PopupMenuButton<bool>(
        icon: const Icon(Icons.call_outlined),
        tooltip: tip,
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
      initialIndex: 1,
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
    } else if (v == 'org') {
      Navigator.push(context, MaterialPageRoute(builder: (_) => OrgHubScreen(b: b)));
    } else if (v == 'forms') {
      Navigator.push(context, MaterialPageRoute(builder: (_) => FormsScreen(b: b)));
    } else if (v == 'funds') {
      Navigator.push(context, MaterialPageRoute(builder: (_) => FundsScreen(b: b)));
    } else if (v == 'pack') {
      Navigator.push(context, MaterialPageRoute(builder: (_) => PackListScreen(b: b)));
    } else if (v == 'bookings') {
      Navigator.push(context, MaterialPageRoute(builder: (_) => BookingsScreen(b: b)));
    } else if (v == 'finish') {
      if (await repo.isFinished(b.trip.id)) {
        if (mounted) ScaffoldMessenger.of(context).showSnackBar(SnackBar(content: Text(tr('Поездка уже завершена'))));
      } else if (mounted) {
        confirmFinish(context, b);
      }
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
    return DefaultTabController(
      length: 6,
      initialIndex: 1,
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
                    style: TextStyle(fontSize: 12, color: cs.onSurfaceVariant)),
                SyncBadge(tripId: b.trip.id),
              ]),
            ),
          ]),
          actions: [
            _callButton(b),
            OutlinedButton(
              style: OutlinedButton.styleFrom(
                foregroundColor: sos,
                side: BorderSide(color: sos, width: 2),
                padding: const EdgeInsets.symmetric(horizontal: 12),
                minimumSize: const Size(0, 36),
              ),
              onPressed: () => Navigator.push(context, MaterialPageRoute(builder: (_) => SosScreen(tripId: b.trip.id))),
              child: const Text('SOS', style: TextStyle(fontWeight: FontWeight.w700)),
            ),
            PopupMenuButton<String>(
              onSelected: (v) => _tripMenu(v, b),
              itemBuilder: (_) => [
                ..._chatMenuItems(),
                PopupMenuItem(value: 'members', child: Text(tr('Участники · написать лично'))),
                PopupMenuItem(value: 'invite', child: Text(tr('Пригласить: QR или ссылка'))),
                PopupMenuItem(value: 'org', child: Text(tr('Организация'))),
                PopupMenuItem(value: 'forms', child: Text(tr('Анкеты'))),
                PopupMenuItem(value: 'funds', child: Text(tr('Деньги: сборы'))),
                PopupMenuItem(value: 'docs', child: Text(tr('Документы для гида'))),
                PopupMenuItem(value: 'pack', child: Text(tr('Список вещей'))),
                PopupMenuItem(value: 'bookings', child: Text(tr('Брони и билеты'))),
                PopupMenuItem(value: 'finish', child: Text(tr('Завершить поездку'))),
                PopupMenuItem(value: 'archive', child: Text(b.trip.archived ? tr('Вернуть из архива') : tr('В архив'))),
                PopupMenuItem(value: 'delete', child: Text(tr('Удалить поездку'))),
              ],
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
            ],
          ),
        ),
        body: Column(children: [
          TripEndBanner(b: b),
          MainCard(b: b),
          Expanded(
            child: TabBarView(children: [
              ChatTab(b: b, channel: 1, search: _search),
              ChatTab(b: b, search: _search),
              LiveMapTab(b: b),
              ExpensesTab(b: b),
              PhotosTab(b: b),
              PlanTab(b: b),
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
  final staff = roles.privileged(b.me?.id);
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
        if (!b.trip.isDirect)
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

// ================= РАСХОДЫ =================

class ExpensesTab extends StatefulWidget {
  const ExpensesTab({super.key, required this.b});
  final TripBundle b;
  @override
  State<ExpensesTab> createState() => _ExpensesTabState();
}

class _ExpensesTabState extends State<ExpensesTab> with RepoListener<ExpensesTab> {
  List<Expense> _ex = [];
  List<Transfer> _tr = [];
  bool _done = false; // поездка завершена — только чтение

  @override
  Future<void> reload() async {
    final ex = await repo.expenses(widget.b.trip.id);
    final trs = await repo.transfers(widget.b.trip.id);
    final done = await repo.isFinished(widget.b.trip.id);
    if (mounted) setState(() {
      _ex = ex;
      _tr = trs;
      _done = done;
    });
  }

  @override
  Widget build(BuildContext context) {
    final b = widget.b;
    final cs = Theme.of(context).colorScheme;
    final cur = b.trip.currency;
    final bal = balances(b, _ex, _tr);
    final my = b.me?.walletId;
    final myBal = my == null ? 0 : (bal[my] ?? 0);
    final total = _ex.fold<int>(0, (a, e) => a + e.tripCents);
    final myShare = my == null ? 0 : _ex.fold<int>(0, (a, e) => a + (e.parts[my] ?? 0));
    final plan = settle(bal);
    final myWalletMembers = my == null ? <Member>[] : b.membersOf(my);
    final kids = myWalletMembers.where((m) => m.isChild).length;

    return Scaffold(
      backgroundColor: Colors.transparent,
      body: ListView(
        padding: const EdgeInsets.fromLTRB(16, 14, 16, 96),
        children: [
          Card(
            child: Padding(
              padding: const EdgeInsets.all(16),
              child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
                Text(trf('Ваш кошелёк{0}', [kids > 0 ? ' · вы + $kids дет.' : '']), style: TextStyle(fontSize: 13, color: cs.onSurfaceVariant)),
                const SizedBox(height: 6),
                Row(crossAxisAlignment: CrossAxisAlignment.baseline, textBaseline: TextBaseline.alphabetic, children: [
                  Text(
                    myBal == 0 ? money(0, cur) : '${myBal > 0 ? '+' : ''}${money(myBal, cur)}',
                    style: TextStyle(fontSize: 30, fontWeight: FontWeight.w700, color: myBal >= 0 ? cs.primary : cs.error),
                  ),
                  const SizedBox(width: 8),
                  Text(myBal > 0 ? tr('вам должны') : myBal < 0 ? tr('вы должны') : tr('всё ровно'), style: TextStyle(color: cs.onSurfaceVariant)),
                ]),
                const SizedBox(height: 8),
                Text(trf('Всего в поездке {0} · ваша доля {1}', [money(total, cur), money(myShare, cur)]), style: const TextStyle(fontSize: 13)),
                if (my != null && _ex.isNotEmpty) ...[
                  const SizedBox(height: 6),
                  Text(trf('Мой итог: {0}', [myTotalLine(b, _ex, _tr, my)]), style: const TextStyle(fontSize: 13, fontWeight: FontWeight.w600)),
                ],
              ]),
            ),
          ),
          const SizedBox(height: 12),
          if (plan.isNotEmpty)
            Card(
              child: Padding(
                padding: const EdgeInsets.fromLTRB(16, 12, 8, 4),
                child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
                  Text(trf('Минимум переводов · {0}', [plan.length]), style: const TextStyle(fontWeight: FontWeight.w600)),
                  for (final s in plan)
                    ListTile(
                      contentPadding: EdgeInsets.zero,
                      title: Text('${b.wallet(s.fromWallet)?.name ?? '—'} → ${b.wallet(s.toWallet)?.name ?? '—'}', style: const TextStyle(fontSize: 14)),
                      subtitle: Text(money(s.cents, cur), style: const TextStyle(fontWeight: FontWeight.w600)),
                      trailing: FilledButton.tonal(
                        onPressed: () => repo.addTransfer(
                          Transfer(
                            id: newId(),
                            tripId: b.trip.id,
                            fromWallet: s.fromWallet,
                            toWallet: s.toWallet,
                            cents: s.cents,
                            created: DateTime.now(),
                          ),
                          trf('{0} вернул(а) {1} → {2}', [b.wallet(s.fromWallet)?.name, money(s.cents, cur), b.wallet(s.toWallet)?.name]),
                        ),
                        child: Text(tr('Вернул')),
                      ),
                    ),
                ]),
              ),
            ),
          if (plan.isNotEmpty) const SizedBox(height: 12),
          Padding(
            padding: const EdgeInsets.fromLTRB(4, 4, 4, 8),
            child: Text(trf('Траты · {0}', [_ex.length]), style: const TextStyle(fontWeight: FontWeight.w600)),
          ),
          if (_ex.isEmpty)
            Padding(
              padding: const EdgeInsets.all(24),
              child: Text(tr('Пока нет трат. Нажмите «Трата».'), textAlign: TextAlign.center, style: TextStyle(color: cs.onSurfaceVariant)),
            )
          else
            Card(
              child: Column(children: [
                for (final e in _ex)
                  ListTile(
                    leading: CircleAvatar(
                      backgroundColor: cs.primary.withValues(alpha: 0.14),
                      child: Icon(categoryIcon(e.category), color: cs.primary, size: 20),
                    ),
                    title: Text(e.title),
                    subtitle: Text('${b.member(e.payerId)?.name ?? '—'} · ${_modeLabel(e.mode)}'
                        '${e.currency != cur ? ' · ${money(e.amountCents, e.currency)}' : ''}'),
                    trailing: Text(money(e.tripCents, cur), style: const TextStyle(fontWeight: FontWeight.w600)),
                    onLongPress: _done ? null : () async {
                      final ok = await showDialog<bool>(
                        context: context,
                        builder: (ctx) => AlertDialog(
                          title: Text(tr('Удалить трату?')),
                          content: Text('${e.title} · ${money(e.tripCents, cur)}'),
                          actions: [
                            TextButton(onPressed: () => Navigator.pop(ctx, false), child: Text(tr('Отмена'))),
                            FilledButton(onPressed: () => Navigator.pop(ctx, true), child: Text(tr('Удалить'))),
                          ],
                        ),
                      );
                      if (ok == true) await repo.deleteExpense(e.id);
                    },
                  ),
              ]),
            ),
        ],
      ),
      floatingActionButton: _done
          ? null
          : FloatingActionButton.extended(
        heroTag: 'addExpense',
        onPressed: () => Navigator.push(context, MaterialPageRoute(builder: (_) => AddExpenseScreen(tripId: b.trip.id))),
        icon: const Icon(Icons.add),
        label: Text(tr('Трата')),
      ),
    );
  }

  String _modeLabel(SplitMode m) => switch (m) {
        SplitMode.rules => tr('по правилам'),
        SplitMode.equal => tr('поровну'),
        SplitMode.manual => tr('вручную'),
      };
}

// ================= ПЛАН =================

class PlanTab extends StatefulWidget {
  const PlanTab({super.key, required this.b});
  final TripBundle b;
  @override
  State<PlanTab> createState() => _PlanTabState();
}

class _PlanTabState extends State<PlanTab> with RepoListener<PlanTab> {
  List<PlanItem> _items = [];
  List<Booking> _bookings = [];
  List<PackItem> _pack = [];
  Set<String> _packed = {};
  Map<String, DayInfo> _dayInfo = {};
  Map<String, dynamic> _wx = {};
  Set<String> _signups = {};
  TripTz _tz = const TripTz();
  bool _done = false; // поездка завершена — только чтение
  bool _staff = false; // гид или помощник — правит план

  @override
  Future<void> reload() async {
    final t = widget.b.trip.id;
    final org = App.read(context).org;
    final items = await repo.plan(t);
    final done = await repo.isFinished(t);
    final bookings = await repo.bookings(t);
    final pack = await repo.packItems(t);
    final packed = await myPacked(repo, t);
    final days = {for (final o in await repo.objs(t, kDay)) o.id.split(':').last: DayInfo.fromJson(o.data)};
    final wx = await org.weather(t);
    final tz = await org.tripTz(t);
    final su = {for (final o in await repo.objs(t, kSignup)) '${o.data['plan']}'};
    final r = await org.roles(t);
    if (mounted) setState(() {
      _items = items;
      _bookings = bookings;
      _pack = pack;
      _packed = packed;
      _dayInfo = days;
      _wx = wx;
      _tz = tz;
      _signups = su;
      _done = done;
      _staff = r.privileged(widget.b.me?.id);
    });
  }

  List<DateTime> get _days {
    final t = widget.b.trip;
    final out = <DateTime>[];
    var d = DateTime(t.start.year, t.start.month, t.start.day);
    final end = DateTime(t.end.year, t.end.month, t.end.day);
    while (!d.isAfter(end) && out.length < 60) {
      out.add(d);
      d = DateTime(d.year, d.month, d.day + 1);
    }
    return out;
  }

  Future<void> _add(DateTime day) async {
    final title = TextEditingController();
    TimeOfDay time = const TimeOfDay(hour: 9, minute: 0);
    LatLng? place; // место на карте — точка плана
    final ok = await showDialog<bool>(
      context: context,
      builder: (ctx) => StatefulBuilder(
        builder: (ctx, setD) => AlertDialog(
          title: Text(trf('План на {0}', [DateFormat('d MMMM', lang).format(day)])),
          content: Column(mainAxisSize: MainAxisSize.min, children: [
            TextField(controller: title, autofocus: true, textCapitalization: TextCapitalization.sentences, decoration: InputDecoration(labelText: tr('Что'))),
            const SizedBox(height: 12),
            OutlinedButton.icon(
              icon: const Icon(Icons.schedule),
              label: Text(trf('Время: {0}', [time.format(ctx)])),
              onPressed: () async {
                final t = await showTimePicker(context: ctx, initialTime: time);
                if (t != null) setD(() => time = t);
              },
            ),
            const SizedBox(height: 8),
            OutlinedButton.icon(
              icon: Icon(place == null ? Icons.add_location_alt_outlined : Icons.check_circle_outline),
              label: Text(place == null ? tr('Место на карте (не обязательно)') : tr('Место отмечено')),
              onPressed: () async {
                final p = await Navigator.push<LatLng>(ctx, MaterialPageRoute(builder: (_) => MapPickerScreen(initial: place)));
                if (p != null) setD(() => place = p);
              },
            ),
          ]),
          actions: [
            TextButton(onPressed: () => Navigator.pop(ctx, false), child: Text(tr('Отмена'))),
            FilledButton(onPressed: () => Navigator.pop(ctx, true), child: Text(tr('Добавить'))),
          ],
        ),
      ),
    );
    if (ok != true || title.text.trim().isEmpty) return;
    final hm = '${time.hour.toString().padLeft(2, '0')}:${time.minute.toString().padLeft(2, '0')}';
    // время вводится по поясу поездки: если телефон в другом поясе — пересчитать в точный момент
    var at = planAt(day, hm);
    if (_tz.known) {
      final local = DateTime.fromMillisecondsSinceEpoch(at);
      at -= (_tz.off - local.timeZoneOffset.inSeconds) * 1000;
    }
    await repo.addPlanItem(PlanItem(
      id: newId(),
      tripId: widget.b.trip.id,
      day: day,
      time: hm,
      title: title.text.trim(),
      lat: place?.latitude,
      lng: place?.longitude,
      at: at,
    ));
  }

  Future<void> _menu(String v) async {
    final b = widget.b;
    switch (v) {
      case 'import':
        if (!App.read(context).features.check(context, 'org.plan_import')) return;
        Navigator.push(context, MaterialPageRoute(builder: (_) => RouteImportScreen(b: b)));
      case 'track':
        await addTrack(context, b);
      case 'save':
        await savePlanTemplate(context, b);
      case 'apply':
        await applyPlanTemplate(context, b);
      case 'tz':
        await editTripTz(context, b);
    }
  }

  Widget _dayTile(DateTime d, ColorScheme cs) {
    final key = dayKey(d);
    final info = _dayInfo[key] ?? const DayInfo();
    final items = _items.where((i) => DateUtils.isSameDay(_tz.known && _tz.endsHome ? _tz.tripTime(i.when) : i.localDay, d)).toList();
    final bookings = _bookings.where((x) => (x.start != null && DateUtils.isSameDay(x.start, d)) || (x.end != null && DateUtils.isSameDay(x.end, d))).toList();
    final now = DateTime.now();
    final today = DateTime(now.year, now.month, now.day);
    final wx = ((_wx['days'] as Map?) ?? const {})[key];
    final open = DateUtils.isSameDay(d, today) || (today.isBefore(_days.first) && d == _days.first);
    final past = d.isBefore(today);
    return Card(
      margin: const EdgeInsets.fromLTRB(12, 6, 12, 0),
      child: ExpansionTile(
        key: PageStorageKey('day$key'),
        initiallyExpanded: open,
        shape: const Border(),
        title: Text(
          '${DateFormat('EEE, d MMM', lang).format(d)}${info.title.isNotEmpty ? ' · ${info.title}' : ''}',
          style: TextStyle(fontWeight: FontWeight.w600, color: past ? cs.onSurfaceVariant : null),
        ),
        subtitle: Text(
          [
            if (items.isNotEmpty) trf('пунктов: {0}', [items.length]),
            if (bookings.isNotEmpty) trf('броней: {0}', [bookings.length]),
            if (wx is Map) weatherLine(wx),
          ].join(' · '),
          style: const TextStyle(fontSize: 12),
        ),
        childrenPadding: const EdgeInsets.only(bottom: 8),
        children: [
          if (!info.isEmpty || (_staff && !_done))
            ListTile(
              dense: true,
              leading: const Icon(Icons.notes),
              title: Text(info.note.isEmpty ? (info.title.isEmpty ? tr('Описание дня, ночёвка, вложения') : info.title) : info.note, maxLines: 6, overflow: TextOverflow.ellipsis),
              subtitle: info.stay.isEmpty && info.files.isEmpty
                  ? null
                  : Text([if (info.stay.isNotEmpty) trf('Ночёвка: {0}', [info.stay]), if (info.files.isNotEmpty) trf('вложений: {0}', [info.files.length])].join(' · ')),
              trailing: _staff && !_done ? const Icon(Icons.edit_outlined, size: 18) : null,
              onTap: () => _staff && !_done ? editDay(context, widget.b, d) : _showDay(d, info),
            ),
          for (final x in bookings)
            ListTile(
              leading: Icon(bookingIcon(x.kind), color: cs.primary),
              title: Text(x.title),
              subtitle: Text([bookingWhen(x), if (x.code.isNotEmpty) trf('код {0}', [x.code])].where((t) => t.isNotEmpty).join(' · ')),
              onTap: () => Navigator.push(context, MaterialPageRoute(builder: (_) => BookingsScreen(b: widget.b))),
            ),
          for (final i in items) _itemTile(i, cs),
          if (_staff && !_done)
            Align(
              alignment: Alignment.centerLeft,
              child: TextButton.icon(onPressed: () => _add(d), icon: const Icon(Icons.add, size: 18), label: Text(tr('В план на этот день'))),
            ),
        ],
      ),
    );
  }

  Future<void> _showDay(DateTime d, DayInfo info) async {
    final s = App.read(context);
    final media = [for (final id in info.files) if (await s.repo.media(id) case final m?) m];
    if (!mounted) return;
    showModalBottomSheet(
      context: context,
      isScrollControlled: true,
      showDragHandle: true,
      builder: (ctx) => SafeArea(
        child: ListView(shrinkWrap: true, padding: const EdgeInsets.fromLTRB(16, 0, 16, 16), children: [
          Text(DateFormat('EEEE, d MMMM', lang).format(d), style: const TextStyle(fontWeight: FontWeight.w600)),
          if (info.title.isNotEmpty) Text(info.title, style: const TextStyle(fontSize: 18)),
          const SizedBox(height: 8),
          SelectableText(info.note),
          if (info.stay.isNotEmpty) Padding(padding: const EdgeInsets.only(top: 8), child: Text(trf('Ночёвка: {0}', [info.stay]))),
          for (final m in media)
            ListTile(
              contentPadding: EdgeInsets.zero,
              leading: const Icon(Icons.attach_file),
              title: Text(m.name ?? tr('Файл')),
              onTap: () async {
                final path = await s.repo.mediaPath(m.id, 'f');
                if (path != null) {
                  await OpenFilex.open(path);
                } else {
                  await s.media.request(m, 'f');
                }
              },
            ),
        ]),
      ),
    );
  }

  Widget _itemTile(PlanItem i, ColorScheme cs) {
    final (big, small) = planTimeLabels(i.when, _tz);
    return ListTile(
      leading: Checkbox(value: i.done, onChanged: _done ? null : (_) => repo.togglePlanItem(i)),
      title: Text(i.title, style: TextStyle(decoration: i.done ? TextDecoration.lineThrough : null)),
      subtitle: (i.lat != null || i.note.isNotEmpty || i.link.isNotEmpty || i.files.isNotEmpty || _signups.contains(i.id))
          ? Row(children: [
              if (_signups.contains(i.id)) ...[Icon(Icons.how_to_reg, size: 16, color: cs.primary), const SizedBox(width: 6)],
              if (i.lat != null) Icon(Icons.place_outlined, size: 16, color: cs.primary),
              if (i.files.isNotEmpty) ...[const SizedBox(width: 6), Icon(Icons.attach_file, size: 16, color: cs.onSurfaceVariant), Text('${i.files.length}', style: const TextStyle(fontSize: 12))],
              if (i.link.isNotEmpty) ...[const SizedBox(width: 6), Icon(Icons.link, size: 16, color: cs.onSurfaceVariant)],
              if (i.note.isNotEmpty) ...[
                const SizedBox(width: 6),
                Expanded(child: Text(i.note.replaceAll('\n', ' '), maxLines: 1, overflow: TextOverflow.ellipsis, style: const TextStyle(fontSize: 12))),
              ],
            ])
          : null,
      trailing: Column(mainAxisAlignment: MainAxisAlignment.center, crossAxisAlignment: CrossAxisAlignment.end, children: [
        Text(big, style: TextStyle(color: cs.onSurfaceVariant, fontWeight: FontWeight.w600)),
        if (small.isNotEmpty) Text(small, style: TextStyle(fontSize: 10, color: cs.onSurfaceVariant)),
      ]),
      onTap: () => Navigator.push(context, MaterialPageRoute(builder: (_) => PlanItemScreen(b: widget.b, itemId: i.id, readOnly: _done || !_staff))),
    );
  }

  @override
  Widget build(BuildContext context) {
    final cs = Theme.of(context).colorScheme;
    final days = _days;
    if (days.isEmpty) return const SizedBox.shrink();
    final mine = _pack.where((i) => i.each).toList();
    final packed = mine.where((i) => _packed.contains(i.id)).length;
    final groupLeft = _pack.where((i) => !i.each && i.takers.isEmpty).length;
    final now = DateTime.now();
    final today = DateTime(now.year, now.month, now.day);
    return Scaffold(
      backgroundColor: Colors.transparent,
      body: ListView(padding: const EdgeInsets.only(bottom: 96), children: [
        Padding(
          padding: const EdgeInsets.fromLTRB(16, 10, 8, 0),
          child: Row(children: [
            Expanded(
              child: ActionChip(
                avatar: const Icon(Icons.confirmation_number_outlined, size: 18),
                label: Text(trf('Брони{0}', [_bookings.isEmpty ? '' : ' · ${_bookings.length}']), overflow: TextOverflow.ellipsis),
                onPressed: () => Navigator.push(context, MaterialPageRoute(builder: (_) => BookingsScreen(b: widget.b))),
              ),
            ),
            const SizedBox(width: 8),
            Expanded(
              child: ActionChip(
                avatar: const Icon(Icons.luggage_outlined, size: 18),
                label: Text(
                  _pack.isEmpty ? tr('Вещи') : trf('Вещи · {0}/{1}{2}', [packed, mine.length, groupLeft > 0 ? ' · $groupLeft без хозяина' : '']),
                  overflow: TextOverflow.ellipsis,
                ),
                onPressed: () => Navigator.push(context, MaterialPageRoute(builder: (_) => PackListScreen(b: widget.b))),
              ),
            ),
            if (_staff && !_done)
              PopupMenuButton<String>(
                onSelected: _menu,
                itemBuilder: (_) => [
                  PopupMenuItem(value: 'import', child: ListTile(leading: const Icon(Icons.upload_file), title: Text(tr('Импорт маршрута (DOCX, PDF)')))),
                  PopupMenuItem(value: 'track', child: ListTile(leading: const Icon(Icons.route), title: Text(tr('Трек похода (GPX, KML)')))),
                  PopupMenuItem(value: 'apply', child: ListTile(leading: const Icon(Icons.bookmarks_outlined), title: Text(tr('План из моего шаблона')))),
                  PopupMenuItem(value: 'save', child: ListTile(leading: const Icon(Icons.bookmark_add_outlined), title: Text(tr('Сохранить план как шаблон')))),
                  PopupMenuItem(value: 'tz', child: ListTile(leading: const Icon(Icons.schedule), title: Text(tr('Часовой пояс поездки')))),
                ],
              ),
          ]),
        ),
        if (_tz.differs())
          Padding(
            padding: const EdgeInsets.fromLTRB(16, 6, 16, 0),
            child: Text(
              trf('Время поездки: {0} ({1}), у вас {2}', [_tz.name, utcLabel(_tz.off), utcLabel(now.timeZoneOffset.inSeconds)]),
              style: TextStyle(fontSize: 12, color: cs.onSurfaceVariant),
            ),
          ),
        const SizedBox(height: 4),
        for (final d in days)
          if (!d.isBefore(today) || _items.any((i) => DateUtils.isSameDay(i.localDay, d)) || _dayInfo[dayKey(d)] != null || today.isAfter(days.last)) _dayTile(d, cs),
        if (days.first.isBefore(today) && !today.isAfter(days.last))
          Padding(
            padding: const EdgeInsets.all(12),
            child: Text(tr('Прошедшие дни без планов скрыты'), textAlign: TextAlign.center, style: TextStyle(fontSize: 12, color: cs.onSurfaceVariant)),
          ),
      ]),
      floatingActionButton: _done || !_staff
          ? null
          : FloatingActionButton.extended(
              heroTag: 'addPlan',
              onPressed: () => _add(days.firstWhere((d) => !d.isBefore(today), orElse: () => days.first)),
              icon: const Icon(Icons.add),
              label: Text(tr('В план')),
            ),
    );
  }
}

/// Часовой пояс поездки: определить по месту старта (нужен интернет) или выбрать смещение вручную.
Future<void> editTripTz(BuildContext context, TripBundle b) async {
  final s = App.read(context);
  final cur = await s.org.tripTz(b.trip.id);
  if (!context.mounted) return;
  final v = await showModalBottomSheet<int>(
    context: context,
    isScrollControlled: true,
    showDragHandle: true,
    builder: (ctx) => SafeArea(
      child: SizedBox(
        height: MediaQuery.of(ctx).size.height * 0.7,
        child: ListView(children: [
          ListTile(
            title: Text(tr('Часовой пояс поездки')),
            subtitle: Text(cur.known ? '${cur.name} (${utcLabel(cur.off)})${cur.endName.isNotEmpty ? ' → ${cur.endName} (${utcLabel(cur.endOff)})' : ''}' : tr('не определён')),
          ),
          ListTile(leading: const Icon(Icons.my_location), title: Text(tr('Определить по месту старта и финиша')), subtitle: Text(tr('Нужен интернет и место у пунктов плана')), onTap: () => Navigator.pop(ctx, 99999)),
          for (var h = -12; h <= 14; h++) ListTile(dense: true, title: Text(utcLabel(h * 3600)), selected: cur.known && cur.off == h * 3600, onTap: () => Navigator.pop(ctx, h * 3600)),
        ]),
      ),
    ),
  );
  if (v == null || !context.mounted) return;
  if (v == 99999) {
    await s.repo.setSetting('tz_auto:${b.trip.id}', '1');
    await s.org.autoTz(b);
    final now = await s.org.tripTz(b.trip.id);
    if (context.mounted) {
      ScaffoldMessenger.of(context).showSnackBar(SnackBar(content: Text(now.known ? trf('Пояс поездки: {0}', [now.name]) : tr('Не получилось: нужен интернет и место у пунктов плана'))));
    }
    return;
  }
  await s.repo.setSetting('tz_auto:${b.trip.id}', '0');
  await s.org.setTripTz(b.trip.id, TripTz(name: utcLabel(v), off: v));
}


/// Начать звонок в поездке: запись «звонок» уходит всем, сами сразу входим в комнату.
Future<void> startTripCall(BuildContext context, TripBundle b, {required bool video}) async {
  final s = App.read(context);
  if (!s.features.check(context, video ? 'calls.video' : 'calls.audio')) return;
  final room = await s.calls.start(b, video: video, myName: s.myName);
  if (!context.mounted) return;
  Navigator.push(context, MaterialPageRoute(builder: (_) => CallScreen(tripId: b.trip.id, room: room, video: video, title: b.trip.isDirect ? (b.members.where((m) => !m.isMe).firstOrNull?.name ?? b.trip.name) : b.trip.name, outgoing: true)));
}
