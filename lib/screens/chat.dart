// Чат беседы: сообщения, вложения, голосовые, ответы, реакции, правка и удаление,
// @упоминания, поиск, опросы. Используется во вкладках «Важное» и «Чат» и в личных чатах.
import 'package:roamly/i18n.dart';
import 'dart:async';

import 'package:flutter/material.dart';
import 'package:intl/intl.dart';
import 'package:path/path.dart' as pth;
import 'package:path_provider/path_provider.dart';
import 'package:record/record.dart';

import '../app_state.dart';
import '../org/roles_ui.dart' show nameWithRole;
import '../share/maps_link.dart';
import '../share/share_in.dart' show addPlaceToTrip, addTextToTrip;
import '../share/suggest.dart' show SuggestionAction, isSuggestionRef;
import 'pack_list.dart' show parsePackLines, pastePackList;
import '../calls/call_screen.dart';
import '../data.dart';
import '../features.dart';
import '../sync/nearby_sync.dart' show NearbySync;
import '../geo/open_in.dart';
import '../media/media_service.dart';
import '../media/media_widgets.dart';
import '../money.dart';
import '../theme.dart';
import '../org/org.dart' show TripTz, hhmm;
import '../org/todo_bar.dart' show TodoBar;
import 'add_expense.dart';
import 'meeting.dart';
import 'pick_chat.dart';
import 'sos.dart' show SosAlertScreen;
import 'trip.dart' show RepoListener, startTripCall, openDirect;

const _reactionSet = ['👍', '❤️', '😂', '😮', '😢', '🙏', '🔥', '👌'];

class ChatTab extends StatefulWidget {
  const ChatTab({super.key, required this.b, this.channel = 0, this.search});
  final TripBundle b;

  /// 0 — «Чат», 1 — «Важное».
  final int channel;

  /// Строка поиска (управляет экран поездки); пустая — показываем всё.
  final ValueNotifier<String>? search;
  @override
  State<ChatTab> createState() => _ChatTabState();
}

class _ChatTabState extends State<ChatTab> with RepoListener<ChatTab>, AutomaticKeepAliveClientMixin<ChatTab> {
  // вкладка не пересобирается при перелистывании: недописанное, цитата и запись голосового не пропадают
  @override
  bool get wantKeepAlive => true;

  List<Message> _msgs = [];
  Map<String, Message> _byId = {};
  Map<String, Expense> _expenses = {};
  Map<String, String> _expAuthors = {}; // трата → телефон, который её записал
  Set<String> _excludedDevs = {}; // выбывшие участники: в «прочитано всеми» не считаются
  bool _staff = true; // гид или помощник (в группе и личном — да)
  bool _finished = false; // поездка завершена — роль гида закончилась вместе с ней [Решено 05.12.2026]
  TripTz _tz = const TripTz(); // пояс поездки (время точки сбора)
  List<Receipt> _rcpt = [];
  int? _unsentSince;
  Map<String, Media> _media = {};
  Map<String, Map<String, String>> _local = {};
  Map<String, Map<String, String>> _reactions = {};
  Map<String, Poll> _polls = {};
  Map<String, Map<String, List<int>>> _votes = {};
  bool _hideMedia = false;
  Set<String> _blocked = {}; // заблокированные телефоны
  bool _request = false; // личный чат ещё не принят
  Roles? _roles; // гид и помощники — значок у имени
  final _text = TextEditingController();
  final _scroll = ScrollController();

  // поиск по переписке: найденные сообщения и текущее
  List<String> _hits = [];
  int _hit = -1;
  final Map<String, GlobalKey> _keys = {};
  List<Object> _rows = []; // что показано (сверху вниз — с конца): сообщения и плашки дат
  int _newCount = 0; // пришло, пока читали старое
  String? _lastId;

  Message? _replyTo;
  Message? _editing;

  // голосовое
  final _rec = AudioRecorder();
  bool _recording = false;
  DateTime? _recStart;
  Timer? _recTick;

  String get _query => widget.search?.value.trim().toLowerCase() ?? '';

  @override
  void initState() {
    super.initState();
    // пустое поле — вместо «отправить» кнопка микрофона; «@» — подсказка участников
    // перерисовка только когда есть что менять: микрофон ↔ «отправить» и подсказка @-упоминаний
    // (иначе каждая буква пересобирает весь список сообщений)
    var hadText = false, hadAt = false;
    _text.addListener(() {
      final has = _text.text.trim().isNotEmpty, at = _text.text.contains('@');
      if (mounted && (has != hadText || at || hadAt)) setState(() {});
      hadText = has;
      hadAt = at;
      _onTyping();
    });
    widget.search?.addListener(_onSearch);
    _scroll.addListener(() {
      if (_newCount > 0 && _scroll.hasClients && _scroll.offset < 60 && mounted) setState(() => _newCount = 0);
    });
  }

  void _onSearch() {
    if (!mounted) return;
    final q = _query;
    final hits = q.isEmpty ? <String>[] : [for (final m in _visible()) if (m.text.toLowerCase().contains(q)) m.id];
    setState(() {
      _hits = hits;
      _hit = hits.isEmpty ? -1 : hits.length - 1; // с самого нового
    });
    if (_hit >= 0) _scrollTo(_hits[_hit]);
  }

  /// Сообщения без заблокированных и без скрытых фото.
  List<Message> _visible() {
    final blockedIds = {for (final m in widget.b.members) if (m.device != null && _blocked.contains(m.device)) m.id};
    final visibleMsgs = blockedIds.isEmpty ? _msgs : _msgs.where((m) => !blockedIds.contains(m.authorId)).toList();
    return _hideMedia
        ? visibleMsgs.where((m) {
            final md = _mediaOf(m);
            return md == null || md.kind == MediaKind.voice || md.kind == MediaKind.file;
          }).toList()
        : visibleMsgs;
  }

  void _stepHit(int d) {
    if (_hits.isEmpty) return;
    final n = _hits.length;
    setState(() => _hit = ((_hit + d) % n + n) % n);
    _scrollTo(_hits[_hit]);
  }

  /// Прокрутить к сообщению: если его ещё не построили — сначала грубо по номеру, потом точно.
  void _scrollTo(String id, [int tries = 0]) {
    final key = _keys[id];
    final ctx = key?.currentContext;
    if (ctx != null) {
      Scrollable.ensureVisible(ctx, alignment: 0.5, duration: const Duration(milliseconds: 250));
      return;
    }
    if (tries > 6 || !_scroll.hasClients) return;
    final i = _rows.indexWhere((r) => r is Message && r.id == id);
    if (i < 0) return;
    final target = (i * 70.0).clamp(0.0, _scroll.position.maxScrollExtent);
    _scroll.jumpTo(target);
    WidgetsBinding.instance.addPostFrameCallback((_) => _scrollTo(id, tries + 1));
  }

  @override
  Future<void> reload() async {
    final id = widget.b.trip.id;
    final all = await repo.messages(id);
    final msgs = all.where((m) => m.channel == widget.channel).toList();
    final ex = await repo.expenses(id);
    final rcpt = await repo.receipts(id);
    final unsent = await repo.oldestUnsent(id);
    final media = await repo.mediaList(tripId: id);
    final local = await repo.localMediaFiles();
    final reactions = await repo.reactions(id);
    final polls = await repo.polls(id);
    final votes = await repo.votes(id);
    final hide = await repo.hideMedia(id);
    final blocked = await repo.blockedDevices();
    final request = widget.b.trip.isDirect && await repo.isRequest(id);
    final authors = await repo.expenseAuthors(id);
    final left = await repo.leftMembers(id);
    final nowMs = DateTime.now().millisecondsSinceEpoch;
    final excluded = <String>{
      for (final x in widget.b.members)
        if (x.device != null && left[x.id] != null && left[x.id]! <= nowMs) x.device!,
    };
    final staff = !widget.b.trip.isTrip || await repo.isPrivileged(id);
    final finished = widget.b.trip.isTrip && await repo.isFinished(id);
    if (!mounted) return;
    final roles = widget.b.trip.isTrip || widget.b.trip.isGroup ? await App.read(context).org.roles(id) : null;
    if (!mounted) return;
    final tz = widget.b.trip.isTrip && widget.channel == 1 ? await App.read(context).org.tripTz(id) : const TripTz();
    if (!mounted) return;
    setState(() {
      _tz = tz;
      // пока читали старое — считаем чужие новые, чтобы показать «↓ N новых»
      if (_lastId != null && msgs.isNotEmpty && msgs.last.id != _lastId && _scroll.hasClients && _scroll.offset > 250) {
        final at = msgs.indexWhere((m) => m.id == _lastId);
        final fresh = (at < 0 ? msgs : msgs.sublist(at + 1)).where((m) => m.authorId != widget.b.me?.id).length;
        _newCount += fresh;
      }
      _lastId = msgs.isEmpty ? null : msgs.last.id;
      _expAuthors = authors;
      _excludedDevs = excluded;
      _staff = staff;
      _finished = finished;
      _msgs = msgs;
      _byId = {for (final m in all) m.id: m};
      _expenses = {for (final e in ex) e.id: e};
      _rcpt = rcpt;
      _unsentSince = unsent;
      _media = {for (final m in media) m.id: m};
      _local = local;
      _reactions = reactions;
      _polls = polls;
      _votes = votes;
      _hideMedia = hide;
      _blocked = blocked;
      _request = request;
      _roles = roles;
    });
    _loadDraft();
    final st = App.read(context);
    if (st.foreground) repo.markSeen(id);
    // открыли чат — отметить «прочитано» (только если приложение на экране, а не за погасшим экраном)
    if (!st.foreground) return;
    st.direct.markRead(widget.b);
    if (widget.channel == 1) repo.markImportantSeen(id);
  }

  @override
  void dispose() {
    widget.search?.removeListener(_onSearch);
    _recTick?.cancel();
    // недописанное сохраняем сразу, даже если не прошло 0,7 с
    if (_draftLoaded && _editing == null && _text.text.trim().isNotEmpty) repo.setSetting(_draftKey, _text.text);
    _draftTimer?.cancel();
    _rec.dispose();
    _text.dispose();
    _scroll.dispose();
    super.dispose();
  }

  // ---------------- отправка ----------------

  /// Упомянутые в тексте участники (@Имя) → их телефоны.
  List<String> _mentionedDevices(String text) => [
        for (final m in widget.b.members)
          if (!m.isMe && m.device != null && _mentions(text, m.name)) m.device!,
      ];

  /// «@Имя» по границе слова: «@Ann» не считается упоминанием Anna.
  static bool _mentions(String text, String name) =>
      RegExp('@${RegExp.escape(name)}(?![\\p{L}\\p{N}_])', caseSensitive: false, unicode: true).hasMatch(text);

  // ---------------- черновик и «печатает…» ----------------

  Timer? _draftTimer;
  bool _draftLoaded = false;
  String get _draftKey => 'draft:${widget.b.trip.id}:${widget.channel}';

  Future<void> _loadDraft() async {
    if (_draftLoaded) return;
    _draftLoaded = true;
    final d = await repo.getSetting(_draftKey);
    if (d != null && d.isNotEmpty && _text.text.isEmpty && mounted) _text.text = d;
  }

  void _onTyping() {
    if (!_draftLoaded || _editing != null) return;
    _draftTimer?.cancel();
    _draftTimer = Timer(const Duration(milliseconds: 700), () => repo.setSetting(_draftKey, _text.text));
    if (_text.text.trim().isNotEmpty && !widget.b.trip.isNotes) App.read(context).server.sendTyping(widget.b.trip.id);
  }

  /// «Моё место» одним сообщением: координаты, по нажатию — маршрут.
  Future<void> _sendMyPlace() async {
    final s = App.read(context);
    final p = s.location.me;
    if (p == null) {
      ScaffoldMessenger.of(context).showSnackBar(SnackBar(content: Text(tr('Место ещё не определено — включите геопозицию'))));
      return;
    }
    await repo.sendText(Message(
      id: newId(),
      tripId: widget.b.trip.id,
      authorId: widget.b.me?.id,
      kind: MsgKind.text,
      text: '📍 Моё место', // уходит другим — по-русски; в пузыре подпись берётся из refId
      refId: 'loc:${p.latitude.toStringAsFixed(6)},${p.longitude.toStringAsFixed(6)}',
      created: DateTime.now(),
      channel: widget.channel,
    ));
  }

  Future<void> _send() async {
    final t = _text.text.trim();
    if (t.isEmpty) return;
    if (widget.channel == 1 && _editing == null && !App.read(context).features.check(context, 'chat.important')) return;
    _text.clear();
    _draftTimer?.cancel();
    repo.setSetting(_draftKey, '');
    final editing = _editing;
    if (editing != null) {
      setState(() => _editing = null);
      if (t != editing.text) await repo.editMessage(editing, t);
      return;
    }
    final reply = _replyTo;
    setState(() => _replyTo = null);
    await repo.sendText(
      Message(
        id: newId(),
        tripId: widget.b.trip.id,
        authorId: widget.b.me?.id,
        kind: MsgKind.text,
        text: t,
        created: DateTime.now(),
        channel: widget.channel,
        replyTo: reply?.id,
      ),
      at: _mentionedDevices(t),
    );
  }

  Future<void> _startVoice() async {
    final messenger = ScaffoldMessenger.of(context);
    try {
      if (!await _rec.hasPermission()) {
        messenger.showSnackBar(SnackBar(content: Text(tr('Нужно разрешение на микрофон'))));
        return;
      }
      final dir = await getTemporaryDirectory();
      final path = pth.join(dir.path, 'voice_${DateTime.now().millisecondsSinceEpoch}.m4a');
      await _rec.start(
        const RecordConfig(encoder: AudioEncoder.aacLc, bitRate: 32000, sampleRate: 22050, numChannels: 1),
        path: path,
      );
      _recStart = DateTime.now();
      _recTick = Timer.periodic(const Duration(milliseconds: 300), (_) {
        if (!mounted) return;
        setState(() {});
        if (DateTime.now().difference(_recStart!) >= const Duration(minutes: 10)) _stopVoice(send: true);
      });
      setState(() => _recording = true);
    } catch (e) {
      messenger.showSnackBar(SnackBar(content: Text(trf('Запись не началась: {0}', [e]))));
    }
  }

  Future<void> _stopVoice({required bool send}) async {
    if (!_recording) return;
    _recTick?.cancel();
    final dur = DateTime.now().difference(_recStart!).inMilliseconds;
    setState(() => _recording = false);
    if (!send || dur < 700) {
      await _rec.cancel();
      return;
    }
    final path = await _rec.stop();
    if (path == null || !mounted) return;
    try {
      await App.read(context).media.addVoice(widget.b, path, dur, channel: widget.channel);
    } catch (e) {
      if (mounted) ScaffoldMessenger.of(context).showSnackBar(SnackBar(content: Text(trf('Не отправилось: {0}', [e]))));
    }
  }

  Future<void> _setMeeting() => editMeeting(context, widget.b);

  void _attach() {
    final direct = !widget.b.trip.isTrip;
    showAttachSheet(context, widget.b, channel: widget.channel, extra: [
      if (!direct)
        ListTile(
          leading: const Icon(Icons.receipt_long_outlined),
          title: Text(tr('Трата')),
          onTap: () {
            Navigator.pop(context);
            Navigator.push(context, MaterialPageRoute(builder: (_) => AddExpenseScreen(tripId: widget.b.trip.id)));
          },
        ),
      if (!direct)
        ListTile(
          leading: const Icon(Icons.flag_outlined),
          title: Text(_staff ? tr('Точка сбора') : tr('Предложить место сбора гиду')),
          onTap: () {
            Navigator.pop(context);
            _setMeeting();
          },
        ),
      ListTile(
        leading: const Icon(Icons.my_location),
        title: Text(tr('Моё место')),
        onTap: () {
          Navigator.pop(context);
          _sendMyPlace();
        },
      ),
      if (!widget.b.trip.isNotes)
      ListTile(
        leading: const Icon(Icons.poll_outlined),
        title: Text(tr('Опрос')),
        onTap: () {
          Navigator.pop(context);
          _newPoll();
        },
      ),
    ]);
  }

  Future<void> _newPoll() async {
    final q = TextEditingController();
    final opts = [TextEditingController(), TextEditingController()];
    var multi = false;
    final ok = await showDialog<bool>(
      context: context,
      builder: (ctx) => StatefulBuilder(
        builder: (ctx, set) => AlertDialog(
          title: Text(tr('Опрос')),
          content: SingleChildScrollView(
            child: Column(mainAxisSize: MainAxisSize.min, children: [
              TextField(
                controller: q,
                autofocus: true,
                textCapitalization: TextCapitalization.sentences,
                decoration: InputDecoration(labelText: tr('Вопрос'), hintText: tr('Например, где ужинаем?')),
              ),
              for (var i = 0; i < opts.length; i++)
                TextField(
                  controller: opts[i],
                  textCapitalization: TextCapitalization.sentences,
                  decoration: InputDecoration(labelText: trf('Вариант {0}', [i + 1])),
                ),
              if (opts.length < 10)
                Align(
                  alignment: Alignment.centerLeft,
                  child: TextButton.icon(
                    onPressed: () => set(() => opts.add(TextEditingController())),
                    icon: const Icon(Icons.add),
                    label: Text(tr('Ещё вариант')),
                  ),
                ),
              CheckboxListTile(
                contentPadding: EdgeInsets.zero,
                value: multi,
                onChanged: (v) => set(() => multi = v ?? false),
                title: Text(tr('Можно выбрать несколько')),
              ),
            ]),
          ),
          actions: [
            TextButton(onPressed: () => Navigator.pop(ctx, false), child: Text(tr('Отмена'))),
            FilledButton(onPressed: () => Navigator.pop(ctx, true), child: Text(tr('Создать'))),
          ],
        ),
      ),
    );
    final question = q.text.trim();
    final options = [for (final o in opts) if (o.text.trim().isNotEmpty) o.text.trim()];
    if (ok != true || question.isEmpty || options.length < 2) return;
    await repo.addPoll(widget.b.trip.id, widget.b.me?.id, question, options, multi: multi, channel: widget.channel);
  }

  // ---------------- статусы доставки ----------------

  /// Статус своего сообщения: 0 — ждёт отправки, 1 — ушло, 2 — доставлено всем, 3 — прочитано всеми.
  int _status(Message m) {
    final t = m.created.millisecondsSinceEpoch;
    final myDev = repo.deviceId;
    final others = <String>{
      for (final x in widget.b.members)
        if (!x.isMe && x.device != null && x.device != myDev) x.device!,
      for (final r in _rcpt)
        if (r.device != myDev) r.device,
    }..removeAll(_excludedDevs)..removeAll(_blocked); // выбывшие и заблокированные «прочитано всеми» не мешают
    final got = _rcpt.where((r) => r.device != myDev && r.delivered >= t).map((r) => r.device).toSet();
    final read = _rcpt.where((r) => r.device != myDev && r.read >= t).map((r) => r.device).toSet();
    if (others.isNotEmpty && others.every(read.contains)) return 3;
    if (others.isNotEmpty && others.every(got.contains)) return 2;
    if (got.isNotEmpty) return 1;
    final u = _unsentSince;
    return (u != null && u <= t + 1000) ? 0 : 1;
  }

  Widget _statusIcon(Message m, ColorScheme cs) {
    final st = _status(m);
    final (icon, color, tip) = switch (st) {
      0 => (Icons.schedule, cs.onSurfaceVariant, tr('Сохранено на телефоне, ждёт отправки')),
      1 => (Icons.done, cs.onSurfaceVariant, tr('Отправлено')),
      2 => (Icons.done_all, cs.onSurfaceVariant, tr('Доставлено всем')),
      _ => (Icons.done_all, cs.primary, tr('Прочитано всеми')),
    };
    return Tooltip(message: tip, child: Icon(icon, size: 14, color: color));
  }

  /// Кому доставлено и кто прочитал.
  void _showStatus(Message m) {
    final t = m.created.millisecondsSinceEpoch;
    final fmt = DateFormat('d MMM HH:mm', lang);
    final byDevice = {for (final r in _rcpt) r.device: r};
    final people = widget.b.members.where((x) => !x.isMe && !_excludedDevs.contains(x.device) && !_blocked.contains(x.device)).toList();
    showModalBottomSheet(
      context: context,
      showDragHandle: true,
      builder: (ctx) => SafeArea(
        child: ListView(shrinkWrap: true, children: [
          ListTile(title: Text(tr('Статус сообщения'), style: TextStyle(fontWeight: FontWeight.w600))),
          for (final p in people) _statusTile(p, t, fmt, byDevice),
        ]),
      ),
    );
  }

  Widget _statusTile(Member p, int t, DateFormat fmt, Map<String, Receipt> byDevice) {
    final r = p.device == null ? _rcpt.where((x) => x.memberId == p.id).firstOrNull : byDevice[p.device];
    final String line;
    final IconData icon;
    if (r != null && r.read >= t) {
      line = trf('прочитано · {0}', [fmt.format(DateTime.fromMillisecondsSinceEpoch(r.read))]);
      icon = Icons.done_all;
    } else if (r != null && r.delivered >= t) {
      line = trf('доставлено · {0}', [fmt.format(DateTime.fromMillisecondsSinceEpoch(r.delivered))]);
      icon = Icons.done_all;
    } else {
      line = p.device == null ? tr('нет приложения или ещё не вступил(а)') : tr('ещё не доставлено');
      icon = Icons.schedule;
    }
    return ListTile(leading: Avatar(p.name, size: 36, device: p.device), title: Text(p.name), subtitle: Text(line), trailing: Icon(icon, size: 18));
  }

  // ---------------- меню сообщения ----------------

  Media? _mediaOf(Message m) =>
      m.refId != null && m.refId!.startsWith('media:') ? _media[m.refId!.substring(6)] : null;

  bool _isPlainText(Message m) => m.kind == MsgKind.text && m.refId == null;

  /// Долгое нажатие: реакции, ответить, переслать в «Важное», изменить, удалить, статус.
  void _messageMenu(Message m, bool mine) {
    final myReaction = _reactions[m.id]?[widget.b.me?.id ?? ''];
    final media = _mediaOf(m);
    final delAny = widget.b.trip.isTrip && _staff && !_finished && !mine; // гид и помощник: «Удалить у всех» чужое
    showModalBottomSheet(
      context: context,
      showDragHandle: true,
      builder: (ctx) => SafeArea(
        child: SingleChildScrollView(
          child: Column(mainAxisSize: MainAxisSize.min, children: [
            Padding(
              padding: const EdgeInsets.symmetric(horizontal: 12),
              child: Wrap(spacing: 4, children: [
                for (final e in _reactionSet)
                  ChoiceChip(
                    label: Text(e, style: const TextStyle(fontSize: 20)),
                    selected: myReaction == e,
                    showCheckmark: false,
                    onSelected: (_) {
                      Navigator.pop(ctx);
                      repo.react(widget.b.trip.id, m.id, widget.b.me?.id, myReaction == e ? '' : e);
                    },
                  ),
              ]),
            ),
            const SizedBox(height: 8),
            ListTile(
              leading: const Icon(Icons.reply),
              title: Text(tr('Ответить')),
              onTap: () {
                Navigator.pop(ctx);
                setState(() {
                  _editing = null;
                  _replyTo = m;
                });
              },
            ),
            if (widget.channel == 0 && _isPlainText(m))
              ListTile(
                leading: const Icon(Icons.priority_high),
                title: Text(tr('Переслать в «Важное»')),
                onTap: () async {
                  Navigator.pop(ctx);
                  if (!App.read(context).features.check(context, 'chat.important')) return;
                  final author = widget.b.member(m.authorId);
                  await repo.addMessage(Message(
                    id: newId(),
                    tripId: widget.b.trip.id,
                    authorId: widget.b.me?.id,
                    kind: MsgKind.text,
                    text: author == null || author.isMe ? m.text : '${author.name}: ${m.text}',
                    created: DateTime.now(),
                    channel: 1,
                  ));
                },
              ),
            if (_isPlainText(m) && widget.b.trip.isTrip && parsePackLines(m.text).length >= 2)
              ListTile(
                leading: const Icon(Icons.luggage_outlined),
                title: Text(tr('В список вещей')),
                subtitle: Text(trf('Вещей в сообщении: {0} — каждый отметит, что взял', [parsePackLines(m.text).length])),
                onTap: () async {
                  Navigator.pop(ctx);
                  final messenger = ScaffoldMessenger.of(context);
                  final n = await pastePackList(context, widget.b, m.text);
                  if (n > 0) messenger.showSnackBar(SnackBar(content: Text(trf('Добавлено вещей: {0}', [n]))));
                },
              ),
            if (_isPlainText(m) && widget.b.trip.isTrip)
              ListTile(
                leading: const Icon(Icons.event_note),
                title: Text(tr('В план поездки')),
                onTap: () async {
                  Navigator.pop(ctx);
                  final link = findMapsLink(m.text);
                  final place = link == null ? null : await resolveMapsLink(link);
                  if (!mounted) return;
                  if (place != null) {
                    await addPlaceToTrip(context, widget.b, place, note: m.text);
                  } else {
                    await addTextToTrip(context, widget.b, m.text, planOnly: true);
                  }
                },
              ),
            if (_isPlainText(m) || media != null)
              ListTile(
                leading: const Icon(Icons.forward_outlined),
                title: Text(widget.b.trip.isNotes ? tr('Поделиться в поездку или группу') : tr('Переслать')),
                onTap: () {
                  Navigator.pop(ctx);
                  _forward(m, media);
                },
              ),
            if (!mine && m.kind == MsgKind.text && !widget.b.trip.isNotes)
              ListTile(
                leading: const Icon(Icons.flag_outlined),
                title: Text(tr('Пожаловаться')),
                onTap: () {
                  Navigator.pop(ctx);
                  _report(m);
                },
              ),
            if (!mine && widget.b.member(m.authorId)?.device != null && !widget.b.trip.isNotes)
              ListTile(
                leading: const Icon(Icons.block),
                title: Text(trf('Заблокировать {0}', [widget.b.member(m.authorId)!.name])),
                onTap: () {
                  Navigator.pop(ctx);
                  _block(widget.b.member(m.authorId));
                },
              ),
            if (mine && _isPlainText(m))
              ListTile(
                leading: const Icon(Icons.edit_outlined),
                title: Text(tr('Изменить')),
                onTap: () {
                  Navigator.pop(ctx);
                  setState(() {
                    _replyTo = null;
                    _editing = m;
                    _text.text = m.text;
                  });
                },
              ),
            // чужое сообщение в поездке могут убрать гид и помощник (слой данных это разрешает)
            if ((mine || delAny) && media != null)
              ListTile(
                leading: const Icon(Icons.delete_outline),
                title: Text(tr('Удалить у всех')),
                onTap: () {
                  Navigator.pop(ctx);
                  confirmDeleteMedia(context, media);
                },
              )
            else if ((mine || delAny) && m.kind == MsgKind.text)
              ListTile(
                leading: const Icon(Icons.delete_outline),
                title: Text(tr('Удалить у всех')),
                onTap: () {
                  Navigator.pop(ctx);
                  _confirmDelete(m);
                },
              ),
            if (mine)
              ListTile(
                leading: const Icon(Icons.done_all),
                title: Text(tr('Кому доставлено')),
                onTap: () {
                  Navigator.pop(ctx);
                  _showStatus(m);
                },
              ),
          ]),
        ),
      ),
    );
  }

  Future<void> _forward(Message m, Media? media) async {
    final s = App.read(context);
    if (!s.features.check(context, 'chat.forward')) return;
    final messenger = ScaffoldMessenger.of(context);
    final to = await pickChat(context, except: widget.b.trip.id, title: widget.b.trip.isNotes ? tr('Поделиться в…') : tr('Переслать в…'));
    if (to == null) return;
    final author = widget.b.member(m.authorId);
    try {
      await repo.forward(m, media, to.id, fromName: author == null || author.isMe ? null : author.name);
      messenger.showSnackBar(SnackBar(content: Text(trf('Отправлено в «{0}»', [to.name]))));
    } catch (e) {
      messenger.showSnackBar(SnackBar(content: Text('$e')));
    }
  }

  /// Личный чат начал другой человек: принять, отклонить или заблокировать.
  Widget _requestBanner(ColorScheme cs) {
    final peer = widget.b.members.where((m) => !m.isMe).firstOrNull;
    return Material(
      color: cs.primaryContainer,
      child: Padding(
        padding: const EdgeInsets.fromLTRB(16, 10, 16, 8),
        child: Column(crossAxisAlignment: CrossAxisAlignment.stretch, children: [
          Text(trf('{0} хочет переписываться с вами. Пока вы не примете, звонки от него не звонят.', [peer?.name ?? tr('Человек')]),
              style: TextStyle(color: cs.onPrimaryContainer)),
          const SizedBox(height: 6),
          Wrap(spacing: 8, alignment: WrapAlignment.end, children: [
            TextButton(
              onPressed: () => _block(peer, leave: true),
              child: Text(tr('Заблокировать'), style: TextStyle(color: cs.error)),
            ),
            TextButton(
              onPressed: () async {
                final nav = Navigator.of(context);
                await repo.deleteTrip(widget.b.trip.id);
                nav.pop();
              },
              child: Text(tr('Отклонить')),
            ),
            FilledButton(onPressed: () => repo.setRequest(widget.b.trip.id, false), child: Text(tr('Принять'))),
          ]),
        ]),
      ),
    );
  }

  /// Заблокировать человека: его сообщения скрыты, звонки и уведомления не приходят.
  Future<void> _block(Member? m, {bool leave = false}) async {
    if (m?.device == null) {
      ScaffoldMessenger.of(context).showSnackBar(SnackBar(content: Text(tr('Телефон этого человека ещё не известен'))));
      return;
    }
    final ok = await showDialog<bool>(
      context: context,
      builder: (ctx) => AlertDialog(
        title: Text(trf('Заблокировать {0}?', [m!.name])),
        content: Text(tr('Его сообщения будут скрыты во всех беседах, звонки и уведомления от него не придут. Снять блокировку — в «Контактах».')),
        actions: [
          TextButton(onPressed: () => Navigator.pop(ctx, false), child: Text(tr('Отмена'))),
          FilledButton(onPressed: () => Navigator.pop(ctx, true), child: Text(tr('Заблокировать'))),
        ],
      ),
    );
    if (ok != true || !mounted) return;
    final nav = Navigator.of(context);
    await repo.setBlocked(m!.device!, true);
    if (leave) {
      await repo.deleteTrip(widget.b.trip.id);
      nav.pop();
    }
  }

  Future<void> _report(Message m) async {
    final reasons = [tr('Спам или реклама'), tr('Оскорбления, угрозы'), tr('Мошенничество'), tr('Недопустимое содержимое'), tr('Другое')];
    final reason = await showModalBottomSheet<String>(
      context: context,
      showDragHandle: true,
      builder: (ctx) => SafeArea(
        child: Column(mainAxisSize: MainAxisSize.min, children: [
          ListTile(
            title: Text(tr('Пожаловаться'), style: TextStyle(fontWeight: FontWeight.w600)),
            subtitle: Text(tr('Текст этого сообщения уйдёт администрации Roamly. Остальную переписку никто не увидит.')),
          ),
          for (final r in reasons) ListTile(title: Text(r), onTap: () => Navigator.pop(ctx, r)),
        ]),
      ),
    );
    if (reason == null || !mounted) return;
    final messenger = ScaffoldMessenger.of(context);
    final author = widget.b.member(m.authorId);
    try {
      await sendReport(
        dev: repo.deviceId,
        tripHash: NearbySync.tripHash(widget.b.trip.id),
        reason: reason,
        text: m.text,
        author: author?.name ?? '',
        authorDev: author?.device,
      );
      messenger.showSnackBar(SnackBar(content: Text(tr('Жалоба отправлена. Спасибо!'))));
    } catch (e) {
      messenger.showSnackBar(SnackBar(content: Text(trf('Не отправилось (нужен интернет): {0}', [e]))));
    }
  }

  Future<void> _confirmDelete(Message m) async {
    final ok = await showDialog<bool>(
      context: context,
      builder: (ctx) => AlertDialog(
        title: Text(tr('Удалить у всех?')),
        content: Text(tr('Сообщение пропадёт у всех участников беседы.')),
        actions: [
          TextButton(onPressed: () => Navigator.pop(ctx, false), child: Text(tr('Отмена'))),
          FilledButton(onPressed: () => Navigator.pop(ctx, true), child: Text(tr('Удалить'))),
        ],
      ),
    );
    if (ok == true) await repo.deleteMessage(m);
  }

  // ---------------- экран ----------------

  /// Подсказка участников после «@».
  List<Member> get _mentionSuggestions {
    final t = _text.text;
    final at = t.lastIndexOf('@');
    if (at < 0 || (at > 0 && t[at - 1] != ' ' && t[at - 1] != '\n')) return [];
    final part = t.substring(at + 1).toLowerCase();
    if (part.contains(' ') && !widget.b.members.any((m) => m.name.toLowerCase().startsWith(part))) return [];
    return widget.b.members.where((m) => !m.isMe && m.name.toLowerCase().startsWith(part)).take(5).toList();
  }

  void _insertMention(Member m) {
    final t = _text.text;
    final at = t.lastIndexOf('@');
    final next = '${t.substring(0, at)}@${m.name} ';
    _text.value = TextEditingValue(text: next, selection: TextSelection.collapsed(offset: next.length));
  }

  String _snippet(Message m) {
    final media = _mediaOf(m);
    if (media != null) {
      return switch (media.kind) {
        MediaKind.photo => tr('📷 Фото'),
        MediaKind.video => tr('🎬 Видео'),
        MediaKind.note => tr('⏺ Видеосообщение'),
        MediaKind.voice => tr('🎤 Голосовое'),
        MediaKind.file => '📎 ${media.name ?? tr('Файл')}',
      };
    }
    if (m.refId != null && m.refId!.startsWith('poll:')) return m.text;
    return m.text.replaceAll('\n', ' ');
  }

  /// Плашка даты между сообщениями: «Сегодня», «Вчера», «3 декабря».
  String _dayLabel(DateTime d) {
    final now = DateTime.now();
    final today = DateTime(now.year, now.month, now.day);
    final day = DateTime(d.year, d.month, d.day);
    final diff = today.difference(day).inDays;
    if (diff == 0) return tr('Сегодня');
    if (diff == 1) return tr('Вчера');
    return DateFormat(d.year == now.year ? 'd MMMM' : 'd MMMM yyyy', lang).format(d);
  }

  @override
  Widget build(BuildContext context) {
    super.build(context); // keepAlive
    final cs = Theme.of(context).colorScheme;
    final dark = Theme.of(context).brightness == Brightness.dark;
    final t = widget.b.trip;
    final q = _query;
    // при поиске показываем всю переписку, найденное подсвечено и листается стрелками
    final shown = _visible();
    final rows = <Object>[];
    DateTime? prevDay;
    for (final m in shown) {
      final d = DateTime(m.created.year, m.created.month, m.created.day);
      if (prevDay != d) rows.add(d);
      rows.add(m);
      prevDay = d;
    }
    final items = rows.reversed.toList();
    _rows = items;
    if (_keys.length > shown.length + 50) {
      // ключи сообщений, которых уже нет в чате (удалены, ушли из поиска), больше не копим
      final ids = {for (final m in shown) m.id};
      _keys.removeWhere((id, _) => !ids.contains(id));
    }
    final suggestions = _recording ? <Member>[] : _mentionSuggestions;
    return Container(
      color: dark ? const Color(0xFF0D1412) : const Color(0xFFEEF2F0),
      child: Column(children: [
        if (widget.channel == 1 && q.isEmpty) TodoBar(b: widget.b),
        // точка сбора — в одном месте: только во «Важном» (в «Чате» её нет, чтобы не занимать место)
        if (t.meetingText != null && q.isEmpty && widget.channel == 1)
          Material(
            color: cs.surface,
            child: ListTile(
              dense: true,
              leading: Icon(Icons.flag_outlined, color: cs.primary),
              // время сбора и «висит до» — по поясу поездки, с днём, если он не сегодня
              title: Text(trf('Точка сбора · {0}', [meetingWhenLabel(t, _tz)]), style: TextStyle(color: cs.primary, fontWeight: FontWeight.w600)),
              subtitle: Text(t.meetingUntil > 0
                  ? trf('{0} · висит до {1}', [t.meetingText!, hhmm(_tz.shown(DateTime.fromMillisecondsSinceEpoch(t.meetingUntil)))])
                  : t.meetingText!),
              trailing: Row(mainAxisSize: MainAxisSize.min, children: [
                if (t.meetingLat != null)
                  IconButton(
                    icon: const Icon(Icons.directions),
                    tooltip: tr('Маршрут'),
                    onPressed: () => showOpenIn(context, t.meetingLat!, t.meetingLng!, t.meetingText!),
                  ),
                IconButton(
                  icon: Icon(_staff ? Icons.edit_outlined : Icons.lightbulb_outline),
                  tooltip: _staff ? tr('Изменить') : tr('Предложить место сбора гиду'),
                  onPressed: _setMeeting,
                ),
              ]),
            ),
          ),
        if (_request) _requestBanner(cs),
        if (_hideMedia && q.isEmpty)
          Material(
            color: cs.surfaceContainerHighest,
            child: InkWell(
              onTap: () => repo.setHideMedia(t.id, false),
              child: Padding(
                padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 6),
                child: Row(children: [
                  Icon(Icons.hide_image_outlined, size: 18, color: cs.onSurfaceVariant),
                  const SizedBox(width: 8),
                  Expanded(child: Text(tr('Фото и видео скрыты — смотрите во вкладке «Фото»'), style: TextStyle(fontSize: 13, color: cs.onSurfaceVariant))),
                  Text(tr('Показать'), style: TextStyle(fontSize: 13, color: cs.primary, fontWeight: FontWeight.w600)),
                ]),
              ),
            ),
          ),
        if (q.isNotEmpty)
          Material(
            color: cs.surfaceContainerHighest,
            child: Padding(
              padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 6),
              child: Row(children: [
                Icon(Icons.search, size: 18, color: cs.onSurfaceVariant),
                const SizedBox(width: 8),
                Expanded(
                  child: Text(_hits.isEmpty ? tr('Ничего не найдено') : trf('{0} из {1}', [_hit + 1, _hits.length]), style: TextStyle(color: cs.onSurfaceVariant)),
                ),
                IconButton(visualDensity: VisualDensity.compact, icon: const Icon(Icons.keyboard_arrow_up), tooltip: tr('Раньше'), onPressed: _hits.length > 1 ? () => _stepHit(-1) : null),
                IconButton(visualDensity: VisualDensity.compact, icon: const Icon(Icons.keyboard_arrow_down), tooltip: tr('Позже'), onPressed: _hits.length > 1 ? () => _stepHit(1) : null),
              ]),
            ),
          ),
        Expanded(
          child: Stack(children: [
            ListView.builder(
              controller: _scroll,
              reverse: true,
              padding: const EdgeInsets.fromLTRB(12, 12, 12, 8),
              itemCount: items.length,
              itemBuilder: (_, i) {
                final r = items[i];
                if (r is DateTime) {
                  return Center(
                    child: Container(
                      margin: const EdgeInsets.symmetric(vertical: 8),
                      padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 4),
                      decoration: BoxDecoration(color: cs.surface.withValues(alpha: 0.9), borderRadius: BorderRadius.circular(12)),
                      child: Text(_dayLabel(r), style: TextStyle(fontSize: 12, fontWeight: FontWeight.w600, color: cs.onSurfaceVariant)),
                    ),
                  );
                }
                final m = r as Message;
                final hit = q.isNotEmpty && _hit >= 0 && _hit < _hits.length && _hits[_hit] == m.id;
                return Container(
                  key: _keys.putIfAbsent(m.id, () => GlobalKey()),
                  decoration: hit ? BoxDecoration(color: cs.tertiaryContainer.withValues(alpha: 0.5), borderRadius: BorderRadius.circular(12)) : null,
                  child: _bubble(m),
                );
              },
            ),
            if (_newCount > 0)
              Positioned(
                right: 12,
                bottom: 8,
                child: FloatingActionButton.extended(
                  heroTag: null,
                  onPressed: () {
                    setState(() => _newCount = 0);
                    _scroll.animateTo(0, duration: const Duration(milliseconds: 250), curve: Curves.easeOut);
                  },
                  icon: const Icon(Icons.arrow_downward),
                  label: Text(trf('{0} новых', [_newCount])),
                ),
              ),
          ]),
        ),
        if (suggestions.isNotEmpty)
          Material(
            color: cs.surface,
            child: Column(mainAxisSize: MainAxisSize.min, children: [
              for (final m in suggestions)
                ListTile(
                  dense: true,
                  leading: Avatar(m.name, size: 28, device: m.device),
                  title: Text(m.name),
                  onTap: () => _insertMention(m),
                ),
            ]),
          ),
        ListenableBuilder(
          listenable: App.of(context).server,
          builder: (context, _) {
            final devs = App.read(context).server.typingIn(widget.b.trip.id);
            final names = [for (final m in widget.b.members) if (!m.isMe && m.device != null && devs.contains(m.device)) m.name];
            if (names.isEmpty) return const SizedBox.shrink();
            return Container(
              width: double.infinity,
              color: cs.surface,
              padding: const EdgeInsets.fromLTRB(16, 4, 16, 0),
              child: Text(names.length == 1 ? trf('{0} печатает…', [names.first]) : trf('{0} печатают…', [names.join(', ')]),
                  style: TextStyle(fontSize: 12, fontStyle: FontStyle.italic, color: cs.primary)),
            );
          },
        ),
        if (_replyTo != null || _editing != null) _composeBanner(cs),
        Material(
          color: cs.surface,
          child: SafeArea(
            top: false,
            child: Padding(
              padding: const EdgeInsets.fromLTRB(4, 6, 8, 6),
              child: _recording
                  ? _recordingRow(cs)
                  : Row(children: [
                      IconButton(icon: const Icon(Icons.attach_file), tooltip: tr('Прикрепить'), onPressed: _attach),
                      Expanded(
                        child: TextField(
                          controller: _text,
                          minLines: 1,
                          maxLines: 4,
                          textCapitalization: TextCapitalization.sentences,
                          decoration: InputDecoration(
                            hintText: widget.channel == 1 ? tr('Важное для всех: место, время, изменения') : tr('Сообщение'),
                            filled: true,
                            fillColor: cs.surfaceContainerHighest,
                            border: OutlineInputBorder(borderRadius: BorderRadius.circular(20), borderSide: BorderSide.none),
                            contentPadding: const EdgeInsets.symmetric(horizontal: 14, vertical: 10),
                          ),
                          onSubmitted: (_) => _send(),
                        ),
                      ),
                      const SizedBox(width: 6),
                      if (_text.text.trim().isEmpty && _editing == null)
                        IconButton.filled(icon: const Icon(Icons.mic), tooltip: tr('Голосовое'), onPressed: _startVoice)
                      else
                        IconButton.filled(
                          icon: Icon(_editing != null ? Icons.check : Icons.send),
                          tooltip: _editing != null ? tr('Сохранить') : tr('Отправить'),
                          onPressed: _send,
                        ),
                    ]),
            ),
          ),
        ),
      ]),
    );
  }

  Widget _composeBanner(ColorScheme cs) {
    final m = _editing ?? _replyTo!;
    final editing = _editing != null;
    final author = widget.b.member(m.authorId)?.name ?? '';
    return Material(
      color: cs.surface,
      child: Container(
        padding: const EdgeInsets.fromLTRB(12, 6, 4, 0),
        child: Row(children: [
          Icon(editing ? Icons.edit_outlined : Icons.reply, color: cs.primary, size: 20),
          const SizedBox(width: 8),
          Expanded(
            child: Container(
              padding: const EdgeInsets.only(left: 8),
              decoration: BoxDecoration(border: Border(left: BorderSide(color: cs.primary, width: 3))),
              child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
                Text(editing ? tr('Изменить сообщение') : author,
                    style: TextStyle(fontSize: 13, fontWeight: FontWeight.w600, color: cs.primary)),
                Text(_snippet(m), maxLines: 1, overflow: TextOverflow.ellipsis, style: TextStyle(fontSize: 13, color: cs.onSurfaceVariant)),
              ]),
            ),
          ),
          IconButton(
            icon: const Icon(Icons.close),
            onPressed: () => setState(() {
              if (editing) _text.clear();
              _editing = null;
              _replyTo = null;
            }),
          ),
        ]),
      ),
    );
  }

  Widget _recordingRow(ColorScheme cs) {
    final ms = _recStart == null ? 0 : DateTime.now().difference(_recStart!).inMilliseconds;
    return Row(children: [
      IconButton(icon: const Icon(Icons.delete_outline), tooltip: tr('Отменить'), onPressed: () => _stopVoice(send: false)),
      const SizedBox(width: 4),
      Icon(Icons.fiber_manual_record, color: (ms ~/ 600).isEven ? Colors.red : Colors.red.shade200, size: 14),
      const SizedBox(width: 8),
      Text(formatDur(ms), style: const TextStyle(fontSize: 16)),
      const SizedBox(width: 12),
      Expanded(child: Text(tr('Идёт запись голосового'), style: TextStyle(color: cs.onSurfaceVariant))),
      IconButton.filled(icon: const Icon(Icons.send), tooltip: tr('Отправить'), onPressed: () => _stopVoice(send: true)),
    ]);
  }

  /// Текст с выделенными @упоминаниями и найденным словом.
  Widget _richText(String text, ColorScheme cs) {
    final q = _query;
    final names = [for (final m in widget.b.members) '@${m.name}']..sort((a, b) => b.length.compareTo(a.length));
    final spans = <TextSpan>[];
    var i = 0;
    final lower = text.toLowerCase();
    while (i < text.length) {
      String? hit;
      for (final n in names) {
        if (lower.startsWith(n.toLowerCase(), i) && (i + n.length >= text.length || !RegExp(r'[\p{L}\p{N}_]', unicode: true).hasMatch(text[i + n.length]))) {
          hit = text.substring(i, i + n.length);
          break;
        }
      }
      if (hit != null) {
        spans.add(TextSpan(text: hit, style: TextStyle(color: cs.primary, fontWeight: FontWeight.w600)));
        i += hit.length;
        continue;
      }
      if (q.isNotEmpty && lower.startsWith(q, i)) {
        spans.add(TextSpan(text: text.substring(i, i + q.length), style: TextStyle(backgroundColor: cs.tertiaryContainer)));
        i += q.length;
        continue;
      }
      spans.add(TextSpan(text: text[i]));
      i++;
    }
    return Text.rich(TextSpan(children: spans), style: const TextStyle(fontSize: 15, height: 1.3));
  }

  Widget _quote(Message m, ColorScheme cs) {
    final orig = _byId[m.replyTo];
    final author = orig == null ? '' : (widget.b.member(orig.authorId)?.name ?? '');
    return GestureDetector(
      onTap: orig == null ? null : () => _scrollTo(orig.id), // к исходному сообщению
      child: Container(
        margin: const EdgeInsets.only(bottom: 4),
        padding: const EdgeInsets.fromLTRB(8, 4, 8, 4),
        decoration: BoxDecoration(
          color: cs.primary.withValues(alpha: 0.08),
          border: Border(left: BorderSide(color: cs.primary, width: 3)),
          borderRadius: BorderRadius.circular(4),
        ),
        child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
          if (author.isNotEmpty) Text(author, style: TextStyle(fontSize: 12, fontWeight: FontWeight.w600, color: cs.primary)),
          Text(orig == null ? tr('Сообщение удалено') : _snippet(orig),
              maxLines: 2, overflow: TextOverflow.ellipsis, style: TextStyle(fontSize: 13, color: cs.onSurfaceVariant)),
        ]),
      ),
    );
  }

  Widget _reactionRow(Message m, ColorScheme cs) {
    final r = _reactions[m.id];
    if (r == null || r.isEmpty) return const SizedBox.shrink();
    final counts = <String, int>{};
    for (final e in r.values) {
      counts[e] = (counts[e] ?? 0) + 1;
    }
    final mine = r[widget.b.me?.id ?? ''];
    return Padding(
      padding: const EdgeInsets.only(top: 4),
      child: Wrap(spacing: 4, runSpacing: 4, children: [
        for (final e in counts.entries)
          GestureDetector(
            onTap: () => repo.react(widget.b.trip.id, m.id, widget.b.me?.id, mine == e.key ? '' : e.key),
            onLongPress: () => _showReactors(m),
            child: Container(
              padding: const EdgeInsets.symmetric(horizontal: 6, vertical: 2),
              decoration: BoxDecoration(
                color: mine == e.key ? cs.primaryContainer : cs.surfaceContainerHighest,
                borderRadius: BorderRadius.circular(12),
              ),
              child: Text('${e.key} ${e.value}', style: const TextStyle(fontSize: 13)),
            ),
          ),
      ]),
    );
  }

  void _showReactors(Message m) {
    final r = _reactions[m.id] ?? {};
    showModalBottomSheet(
      context: context,
      showDragHandle: true,
      builder: (ctx) => SafeArea(
        child: ListView(shrinkWrap: true, children: [
          for (final e in r.entries)
            ListTile(
              leading: Avatar(widget.b.member(e.key)?.name ?? "?", size: 32, device: widget.b.member(e.key)?.device),
              title: Text(widget.b.member(e.key)?.name ?? '—'),
              trailing: Text(e.value, style: const TextStyle(fontSize: 22)),
            ),
        ]),
      ),
    );
  }

  Widget _pollBody(Poll p, ColorScheme cs) {
    final votes = _votes[p.id] ?? {};
    final me = widget.b.me?.id ?? '';
    final mine = votes[me] ?? const <int>[];
    final counts = List<int>.filled(p.options.length, 0);
    for (final v in votes.values) {
      for (final i in v) {
        if (i >= 0 && i < counts.length) counts[i]++;
      }
    }
    final voters = votes.values.where((v) => v.isNotEmpty).length;
    return SizedBox(
      width: 260,
      child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
        Row(children: [
          Icon(Icons.poll_outlined, size: 18, color: cs.primary),
          const SizedBox(width: 6),
          Expanded(child: Text(p.question, style: const TextStyle(fontSize: 15, fontWeight: FontWeight.w600))),
        ]),
        if (p.multi) Text(tr('можно несколько'), style: TextStyle(fontSize: 12, color: cs.onSurfaceVariant)),
        const SizedBox(height: 6),
        for (var i = 0; i < p.options.length; i++)
          InkWell(
            onTap: () {
              final next = p.multi ? (mine.contains(i) ? (mine.toList()..remove(i)) : [...mine, i]) : (mine.contains(i) ? <int>[] : [i]);
              repo.vote(widget.b.trip.id, p.id, widget.b.me?.id, next);
            },
            child: Padding(
              padding: const EdgeInsets.symmetric(vertical: 4),
              child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
                Row(children: [
                  Icon(mine.contains(i) ? Icons.check_circle : Icons.radio_button_unchecked, size: 18, color: cs.primary),
                  const SizedBox(width: 6),
                  Expanded(child: Text(p.options[i])),
                  Text('${counts[i]}', style: TextStyle(color: cs.onSurfaceVariant)),
                ]),
                const SizedBox(height: 3),
                LinearProgressIndicator(
                  value: voters == 0 ? 0 : counts[i] / voters,
                  minHeight: 4,
                  borderRadius: BorderRadius.circular(2),
                ),
              ]),
            ),
          ),
        const SizedBox(height: 4),
        GestureDetector(
          onTap: () => _showVoters(p),
          child: Text(trf('Проголосовали: {0}', [voters]), style: TextStyle(fontSize: 12, color: cs.primary)),
        ),
      ]),
    );
  }

  void _showVoters(Poll p) {
    final votes = _votes[p.id] ?? {};
    showModalBottomSheet(
      context: context,
      showDragHandle: true,
      builder: (ctx) => SafeArea(
        child: ListView(shrinkWrap: true, children: [
          ListTile(title: Text(p.question, style: const TextStyle(fontWeight: FontWeight.w600))),
          for (final e in votes.entries)
            if (e.value.isNotEmpty)
              ListTile(
                leading: Avatar(widget.b.member(e.key)?.name ?? "?", size: 32, device: widget.b.member(e.key)?.device),
                title: Text(widget.b.member(e.key)?.name ?? '—'),
                subtitle: Text([for (final i in e.value) if (i < p.options.length) p.options[i]].join(', ')),
              ),
        ]),
      ),
    );
  }

  Widget _bubble(Message m) {
    final cs = Theme.of(context).colorScheme;
    final dark = Theme.of(context).brightness == Brightness.dark;
    final time = DateFormat('HH:mm').format(m.created);
    final call = m.refId != null && m.refId!.startsWith('call:') ? m.refId!.split(':') : null;
    if (m.kind == MsgKind.system && call != null && call.length == 3) {
      return Center(
        child: Padding(
          padding: const EdgeInsets.symmetric(vertical: 6),
          child: ActionChip(
            avatar: Icon(call[2] == '1' ? Icons.videocam : Icons.call, color: cs.primary),
            label: Text(trf('{0} · {1} · войти', [m.text.replaceAll(' · нажмите, чтобы присоединиться', ''), time])),
            onPressed: () => Navigator.push(
              context,
              MaterialPageRoute(
                  builder: (_) => CallScreen(tripId: widget.b.trip.id, room: call[1], video: call[2] == '1', title: widget.b.trip.name, check: true)),
            ),
          ),
        ),
      );
    }
    // тревога SOS: красная строка, нажатие — где он и маршрут
    if (m.kind == MsgKind.system && (m.refId?.startsWith('sos:') ?? false)) {
      return Center(
        child: Padding(
          padding: const EdgeInsets.symmetric(vertical: 6),
          child: ActionChip(
            backgroundColor: const Color(0xFFB91C1C),
            avatar: const Icon(Icons.sos, color: Colors.white),
            label: Text('${m.text.replaceFirst('🆘 ', '')} · $time', style: const TextStyle(color: Colors.white)),
            onPressed: () async {
              final nav = Navigator.of(context);
              final rows = await repo.activeSos(tripId: widget.b.trip.id);
              final row = rows.where((x) => 'sos:${x['id']}' == m.refId).firstOrNull;
              if (row != null) nav.push(MaterialPageRoute(builder: (_) => SosAlertScreen(tripId: widget.b.trip.id, sos: row)));
            },
          ),
        ),
      );
    }
    // звонок закончился: «Пропущенный звонок · перезвонить»
    final ended = m.refId != null && m.refId!.startsWith('callx:') ? m.refId!.split(':') : null;
    if (m.kind == MsgKind.system && ended != null && ended.length >= 3) {
      final missed = ended.length > 3 ? ended[3] == 'missed' : m.text.contains('Пропущенный'); // признак — в refId, текст запасной
      return Center(
        child: Padding(
          padding: const EdgeInsets.symmetric(vertical: 6),
          child: ActionChip(
            avatar: Icon(missed ? Icons.phone_missed : (ended[2] == '1' ? Icons.videocam_off_outlined : Icons.call_end), color: missed ? cs.error : cs.onSurfaceVariant),
            label: Text(trf('{0} · {1} · перезвонить', [m.text.replaceFirst('📞 ', ''), time])),
            onPressed: () {
              // в общем чате «перезвонить» — тому, кто звонил, а не всей группе
              final caller = widget.b.member(m.authorId);
              if (!widget.b.trip.isDirect && caller != null && !caller.isMe) {
                openDirect(context, viaTripId: widget.b.trip.id, memberId: caller.id, call: true);
              } else {
                startTripCall(context, widget.b, video: ended[2] == '1');
              }
            },
          ),
        ),
      );
    }
    if (m.kind == MsgKind.system) {
      return Center(
        child: Container(
          margin: const EdgeInsets.symmetric(vertical: 6),
          padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 4),
          decoration: BoxDecoration(color: cs.surface.withValues(alpha: 0.85), borderRadius: BorderRadius.circular(10)),
          child: Text(m.text, style: TextStyle(fontSize: 12, color: cs.onSurfaceVariant)),
        ),
      );
    }
    final author = widget.b.member(m.authorId);
    final mine = author?.isMe ?? false;
    final me = widget.b.me;
    final mentionsMe = !mine && me != null && _mentions(m.text, me.name);
    final bg = mine ? (dark ? const Color(0xFF14544C) : const Color(0xFFD7EEE9)) : cs.surface;
    final media = _mediaOf(m);
    final poll = m.refId != null && m.refId!.startsWith('poll:') ? _polls[m.refId!.substring(5)] : null;
    Widget body;
    if (m.kind == MsgKind.expense) {
      final e = _expenses[m.refId];
      if (e == null) return const SizedBox.shrink();
      final myWallet = widget.b.me?.walletId;
      final myPart = myWallet == null ? 0 : (e.parts[myWallet] ?? 0);
      // записал не плательщик — «Иван записал: платил Борис»
      final recorder = _expAuthors[e.id] == null ? null : widget.b.members.where((x) => x.device == _expAuthors[e.id]).firstOrNull;
      body = SizedBox(
        width: 260,
        child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
          Text(
              recorder != null && recorder.id != author?.id
                  ? trf('{0} записал(а): платил(а) {1}', [recorder.name, author?.name ?? '—'])
                  : trf('{0} · трата', [author?.name ?? '—']),
              style: TextStyle(fontSize: 13, fontWeight: FontWeight.w600, color: avatarColor(author?.name ?? ''))),
          const SizedBox(height: 4),
          Row(children: [
            Expanded(child: Text(e.title, style: const TextStyle(fontWeight: FontWeight.w500))),
            Text(money(e.tripCents, widget.b.trip.currency), style: const TextStyle(fontSize: 18, fontWeight: FontWeight.w700)),
          ]),
          if (e.currency != widget.b.trip.currency)
            Text(trf('оплачено {0}', [money(e.amountCents, e.currency)]), style: TextStyle(fontSize: 12, color: cs.onSurfaceVariant)),
          const Divider(height: 14),
          Text(myPart == 0 ? tr('Вас не касается') : trf('Доля вашего кошелька {0}', [money(myPart, widget.b.trip.currency)]), style: const TextStyle(fontSize: 13)),
        ]),
      );
    } else if (m.kind == MsgKind.meeting) {
      body = Row(mainAxisSize: MainAxisSize.min, children: [
        Icon(Icons.flag_outlined, size: 18, color: cs.primary),
        const SizedBox(width: 6),
        Flexible(child: Text(trf('Точка сбора: {0}', [m.text]), style: const TextStyle(fontSize: 15))),
      ]);
    } else if (media != null) {
      body = Column(crossAxisAlignment: CrossAxisAlignment.start, mainAxisSize: MainAxisSize.min, children: [
        const SizedBox(height: 2),
        MediaBubble(media: media, local: _local[media.id] ?? const {}, b: widget.b),
        if (media.caption != null && media.caption!.isNotEmpty)
          Padding(padding: const EdgeInsets.only(top: 6), child: Text(media.caption!, style: const TextStyle(fontSize: 15))),
      ]);
    } else if (m.refId?.startsWith('loc:') ?? false) {
      final ll = m.refId!.substring(4).split(',');
      final lat = double.tryParse(ll.first), lng = ll.length > 1 ? double.tryParse(ll[1]) : null;
      body = Column(crossAxisAlignment: CrossAxisAlignment.start, mainAxisSize: MainAxisSize.min, children: [
        Row(mainAxisSize: MainAxisSize.min, children: [
          Icon(Icons.location_on, color: cs.primary),
          const SizedBox(width: 4),
          Text(mine ? tr('Моё место') : trf('{0}: место', [author?.name ?? '']), style: const TextStyle(fontSize: 15)),
        ]),
        if (lat != null && lng != null)
          TextButton.icon(
            style: TextButton.styleFrom(padding: EdgeInsets.zero, visualDensity: VisualDensity.compact),
            onPressed: () => showOpenIn(context, lat, lng, author?.name ?? tr('Место')),
            icon: const Icon(Icons.directions, size: 18),
            label: Text(tr('Маршрут')),
          ),
      ]);
    } else if (isSuggestionRef(m.refId)) {
      // предложение в план / точку сбора: у гида и помощников — кнопка «Добавить»
      body = Column(crossAxisAlignment: CrossAxisAlignment.start, mainAxisSize: MainAxisSize.min, children: [
        _richText(m.text, cs),
        SuggestionAction(b: widget.b, refId: m.refId!),
      ]);
    } else if (poll != null) {
      body = _pollBody(poll, cs);
    } else {
      body = _richText(m.text, cs);
      final link = findMapsLink(m.text);
      // ссылка на место (Google Maps и др.) — сразу в план поездки или на карту
      if (link != null && widget.b.trip.isTrip) {
        body = Column(crossAxisAlignment: CrossAxisAlignment.start, mainAxisSize: MainAxisSize.min, children: [
          body,
          const SizedBox(height: 4),
          ActionChip(
            visualDensity: VisualDensity.compact,
            avatar: const Icon(Icons.add_location_alt_outlined, size: 18),
            label: Text(tr('В план / на карту')),
            onPressed: () async {
              final messenger = ScaffoldMessenger.of(context);
              final place = await resolveMapsLink(link);
              if (!mounted) return;
              if (place == null) {
                messenger.showSnackBar(SnackBar(content: Text(tr('Координаты из ссылки не получились (короткой ссылке нужен интернет)'))));
                return;
              }
              await addPlaceToTrip(context, widget.b, place);
            },
          ),
        ]);
      }
    }
    final showAvatar = !mine && !widget.b.trip.isDirect && !widget.b.trip.isNotes;
    final bubble = GestureDetector(
        onLongPress: () => _messageMenu(m, mine),
        child: Container(
          constraints: const BoxConstraints(maxWidth: 290),
          margin: const EdgeInsets.symmetric(vertical: 3),
          padding: const EdgeInsets.fromLTRB(12, 8, 12, 6),
          decoration: BoxDecoration(
            color: bg,
            border: mentionsMe ? Border.all(color: cs.primary, width: 1.5) : null,
            borderRadius: BorderRadius.only(
              topLeft: const Radius.circular(16),
              topRight: const Radius.circular(16),
              bottomLeft: Radius.circular(mine ? 16 : 4),
              bottomRight: Radius.circular(mine ? 4 : 16),
            ),
          ),
          child: Column(crossAxisAlignment: CrossAxisAlignment.start, mainAxisSize: MainAxisSize.min, children: [
            if (!mine && m.kind != MsgKind.expense)
              nameWithRole(author?.name ?? '—', _roles, author?.id, small: true, style: TextStyle(fontSize: 13, fontWeight: FontWeight.w600, color: avatarColor(author?.name ?? ''))),
            if (m.replyTo != null) _quote(m, cs),
            body,
            _reactionRow(m, cs),
            Align(
              alignment: Alignment.centerRight,
              child: Row(mainAxisSize: MainAxisSize.min, children: [
                if (m.edited > 0) Text(tr('изменено · '), style: TextStyle(fontSize: 11, color: cs.onSurfaceVariant)),
                Text(time, style: TextStyle(fontSize: 11, color: cs.onSurfaceVariant)),
                if (mine && !widget.b.trip.isNotes) ...[
                  const SizedBox(width: 4),
                  _statusIcon(m, cs),
                ],
              ]),
            ),
          ]),
        ),
      );
    return Align(
      alignment: mine ? Alignment.centerRight : Alignment.centerLeft,
      child: showAvatar
          ? Row(mainAxisSize: MainAxisSize.min, crossAxisAlignment: CrossAxisAlignment.end, children: [
              Padding(padding: const EdgeInsets.only(right: 6, bottom: 4), child: Avatar(author?.name ?? '?', size: 30, device: author?.device)),
              Flexible(child: bubble),
            ])
          : bubble,
    );
  }
}
