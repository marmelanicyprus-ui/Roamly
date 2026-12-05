// Завершение поездки (ТЗ 6.12).
// Организатор завершает у всех (запись trip.finish), любой участник — только у себя; без действий — само
// через 3 дня после окончания. Дальше: день на фото → фотокнига (собирает телефон организатора)
// → 7 дней на скачивание → вложения удаляются с сервера (или раньше, когда все скачали).
import 'package:roamly/i18n.dart';
import 'dart:async';
import 'dart:convert';

import 'package:flutter/material.dart';
import 'package:gal/gal.dart';
import 'package:http/http.dart' as http;
import 'package:image_picker/image_picker.dart';
import 'package:intl/intl.dart';
import 'package:open_filex/open_filex.dart';

import '../app_state.dart';
import '../data.dart';
import '../money.dart';
import '../sync/nearby_sync.dart' show NearbySync;
import '../sync/server_sync.dart' show serverHost, ServerAuth, ServerState;
import 'photobook.dart';

DateFormat get _dm => DateFormat('d MMMM', lang);

String _left(DateTime until) {
  final d = until.difference(DateTime.now());
  if (d.isNegative) return tr('уже');
  if (d.inHours >= 24) return trf('{0} дн.', [d.inDays]);
  if (d.inHours >= 1) return trf('{0} ч', [d.inHours]);
  return trf('{0} мин', [d.inMinutes]);
}

/// Сообщить серверу, когда поездка завершена: от этого считаются 8 дней хранения вложений.
/// true — сервер принял (200); иначе (нет сети, 401 из-за часов, 403 «ещё не подписан») надо повторить позже.
Future<bool> reportFinished(String tripId, int at) async {
  try {
    final r = await http
        .post(Uri.https(serverHost, '/trip-finished'),
            headers: {'content-type': 'application/json', ...await ServerAuth.headers('POST', '/trip-finished')},
            body: jsonEncode({'t': NearbySync.tripHash(tripId), 'at': at}))
        .timeout(const Duration(seconds: 10));
    return r.statusCode == 200;
  } catch (_) {
    return false;
  }
}

/// «Вернуть поездку»: сообщить серверу, что завершение отменено (иначе он удалил бы вложения через 8 дней).
/// [at] — время отменяемого завершения: сервер запомнит его и не примет то же завершение от телефона, который
/// о возврате ещё не знает. true — сервер принял; старый сервер адреса не знает (404) — повторять незачем, тоже true.
Future<bool> reportUnfinished(String tripId, int at) async {
  try {
    final r = await http
        .post(Uri.https(serverHost, '/trip-unfinished'),
            headers: {'content-type': 'application/json', ...await ServerAuth.headers('POST', '/trip-unfinished')},
            body: jsonEncode({'t': NearbySync.tripHash(tripId), if (at > 0) 'at': at}))
        .timeout(const Duration(seconds: 10));
    return r.statusCode == 200 || r.statusCode == 404;
  } catch (_) {
    return false;
  }
}

/// Отчёты серверу о завершении и возврате поездки — с повтором до успеха (вызывается при запуске и раз в 30 минут).
/// kv `unfin_pending:<trip>` — время завершения, об отмене которого сервер ещё не знает; `fin_reported:<trip>` —
/// завершение, которое сервер уже принял. Возврат уходит раньше нового завершения: иначе сервер оставил бы старый срок.
/// Возвращает false, если по этой поездке серверу сейчас сообщить не удалось.
Future<bool> syncFinishReport(Repo repo, String tripId, FinishState st,
    {Future<bool> Function(String, int) finished = reportFinished, Future<bool> Function(String, int) unfinished = reportUnfinished}) async {
  final reported = await repo.getSetting('fin_reported:$tripId') ?? '';
  final pending = await repo.getSetting('unfin_pending:$tripId') ?? '';
  final all = st.finished && st.forAll;
  // поездку вернули: кнопкой здесь (pending) или на другом телефоне (мы о завершении сообщали, а она снова идёт)
  final undo = pending.isNotEmpty ? pending : (!all && reported.isNotEmpty ? reported : '');
  if (undo.isNotEmpty && undo != '${st.at}') {
    if (!await unfinished(tripId, int.tryParse(undo) ?? 0)) return false;
    await repo.setSetting('fin_reported:$tripId', '');
  }
  if (pending.isNotEmpty) await repo.setSetting('unfin_pending:$tripId', '');
  if (!all) return true;
  if (await repo.getSetting('fin_reported:$tripId') == '${st.at}') return true;
  if (!await finished(tripId, st.at)) return false;
  await repo.setSetting('fin_reported:$tripId', '${st.at}'); // только когда сервер принял
  return true;
}

/// Фотокнигу собирает один телефон: текущий гид; нет его (или у него нет приложения) — первый помощник.
/// Права — по ролям поездки, как для «Завершить» и плана (а не «кто создал беседу»).
Future<bool> isBookMaker(AppState s, String tripId) async {
  final r = await s.org.roles(tripId);
  final order = [r.guide, ...(r.assistants.toList()..sort())];
  final dev = order.map((m) => m == null ? null : r.devOf[m]).whereType<String>().firstOrNull ?? r.orgDevice;
  return dev == null ? r.privilegedDevice(s.repo.deviceId) : dev == s.repo.deviceId;
}

/// Само, без кнопок: гид собирает фотокнигу, когда прошёл день на фото; все сообщают серверу о завершении.
Future<void> tripEndAutopilot(AppState s) async {
  for (final t in await s.repo.trips()) {
    if (!t.isTrip) continue;
    final st = await s.repo.finishState(t);
    // заранее, в бесплатной сети: коридор карты вдоль маршрута для поездки, что начнётся в ближайшие 2 дня или уже идёт
    if (!st.finished && !s.economyNow && t.start.difference(DateTime.now()).inDays <= 2) {
      final day = DateTime.now().toIso8601String().substring(0, 10);
      if (await s.repo.getSetting('corridor:${t.id}') != day) {
        final pts = [
          for (final p in await s.repo.plan(t.id))
            if (p.lat != null && p.lng != null) (p.lat!, p.lng!),
          if (t.meetingLat != null) (t.meetingLat!, t.meetingLng!),
        ];
        if (pts.isNotEmpty && await s.offlineMaps.corridor(t.id, pts) > 0) await s.repo.setSetting('corridor:${t.id}', day);
      }
    }
    // серверу — о завершении и о возврате; не вышло (нет сети) — повторим в следующий раз
    if (s.server.state == ServerState.online) await syncFinishReport(s.repo, t.id, st);
    if (!st.finished || !st.forAll) continue;
    if (await s.repo.getSetting('maps_dropped:${t.id}') != '1') {
      await s.offlineMaps.dropTrip(t.id);
      await s.repo.setSetting('maps_dropped:${t.id}', '1');
    }
    if (DateTime.now().isBefore(st.photobookAt)) continue;
    if (!await isBookMaker(s, t.id)) continue;
    if (!s.features.isOn('photobook')) continue;
    final (book, _) = await s.repo.photobook(t.id);
    if (book != null) continue;
    try {
      await publishPhotobook(s, await s.repo.bundle(t.id), st);
    } catch (e) {
      debugPrint('photobook: $e');
    }
  }
}

/// Собрать фотокнигу и отправить всем в «Важное».
Future<PhotobookResult> publishPhotobook(AppState s, TripBundle b, FinishState st, {bool update = false}) async {
  final r = await buildPhotobook(s.repo, b);
  final name = r.path.split('/').last;
  await s.media.addFile(b, r.path, name, mime: 'application/pdf', channel: 1);
  final (book, _) = await s.repo.photobook(b.trip.id);
  if (book != null) await s.repo.setPhotobook(b.trip.id, book.id, r.photos);
  await s.repo.addMessage(Message(
    id: newId(),
    tripId: b.trip.id,
    authorId: b.me?.id,
    kind: MsgKind.text,
    // уходит всем — по-русски, без перевода
    text: '📖 Фотокнига ${update ? 'обновлена' : 'готова'}: ${r.photos} фото. Фото хранятся на сервере до ${DateFormat('d MMMM', 'ru').format(st.deleteAt)} — скачайте («Скачать все фото» вверху поездки).',
    created: DateTime.now(),
    channel: 1,
  ));
  return r;
}

/// Подтверждение «Завершить поездку»: долги, что произойдёт.
Future<void> confirmFinish(BuildContext context, TripBundle b) async {
  final s = App.read(context);
  if (!s.features.check(context, 'trip.finish')) return;
  final organizer = await s.repo.isPrivileged(b.trip.id); // гид или помощник
  final ex = await s.repo.expenses(b.trip.id);
  final trs = await s.repo.transfers(b.trip.id);
  final debts = settle(balances(b, ex, trs));
  if (!context.mounted) return;
  final forAll = await showDialog<bool>(
    context: context,
    builder: (ctx) => AlertDialog(
      title: Text(tr('Завершить поездку?')),
      content: SingleChildScrollView(
        child: Column(mainAxisSize: MainAxisSize.min, crossAxisAlignment: CrossAxisAlignment.start, children: [
          if (debts.isNotEmpty) ...[
            Text(tr('Остались долги:'), style: TextStyle(fontWeight: FontWeight.w600, color: Theme.of(ctx).colorScheme.error)),
            for (final d in debts.take(6))
              Text('${b.wallet(d.fromWallet)?.name ?? '—'} → ${b.wallet(d.toWallet)?.name ?? '—'}: ${money(d.cents, b.trip.currency)}'),
            const SizedBox(height: 10),
          ],
          Text(organizer
              ? tr('У всех участников:\n• выключится показ места на карте\n• пропадут точка сбора и метки\n• траты и план — только чтение\n• сутки на то, чтобы добавить фото, потом — фотокнига\n• фото хранятся на сервере ещё 7 дней\n\nВ течение суток поездку можно вернуть.')
              : tr('Поездка завершится только у вас: место перестанет показываться, траты и план — только чтение. У остальных поездка продолжится, фотокнигу соберёт гид. Вернуть можно в любой момент.')),
        ]),
      ),
      actions: [
        TextButton(onPressed: () => Navigator.pop(ctx), child: Text(tr('Отмена'))),
        FilledButton(onPressed: () => Navigator.pop(ctx, organizer), child: Text(organizer ? tr('Завершить у всех') : tr('Завершить у себя'))),
      ],
    ),
  );
  if (forAll == null) return;
  await s.repo.finishTrip(b.trip, b.me?.name ?? s.myName, forAll: forAll);
  if (forAll) reportFinished(b.trip.id, DateTime.now().millisecondsSinceEpoch);
}

/// «Добавить фото из поездки»: выбор нескольких из галереи; видно, сколько уже, ошибки показываются.
Future<void> addTripPhotos(BuildContext context, TripBundle b) async {
  final s = App.read(context);
  if (!s.features.check(context, 'photos.collect')) return;
  final messenger = ScaffoldMessenger.of(context);
  final files = await ImagePicker().pickMultiImage(limit: 100);
  if (files.isEmpty) return;
  var n = 0, failed = 0;
  String? lastError;
  for (final f in files) {
    messenger.hideCurrentSnackBar();
    messenger.showSnackBar(SnackBar(duration: const Duration(seconds: 30), content: Text(trf('Добавляю фото: {0} из {1}…', [n + failed + 1, files.length]))));
    try {
      await s.media.addPhoto(b, f.path);
      n++;
    } catch (e) {
      failed++;
      lastError = '$e';
    }
  }
  messenger.hideCurrentSnackBar();
  messenger.showSnackBar(SnackBar(
    duration: const Duration(seconds: 8),
    content: Text(failed == 0
        ? trf('Добавлено фото: {0}. Они уйдут всем и попадут в фотокнигу', [n])
        : trf('Добавлено фото: {0}, не получилось: {1} ({2})', [n, failed, lastError ?? ''])),
  ));
}

/// «Скачать все фото» в галерею телефона (что ещё не скачалось — догрузится, нажмите ещё раз).
Future<void> downloadAllPhotos(BuildContext context, TripBundle b) async {
  final s = App.read(context);
  if (!s.features.check(context, 'photos.download_all')) return;
  final messenger = ScaffoldMessenger.of(context);
  try {
    if (!await Gal.hasPermission(toAlbum: true)) await Gal.requestPermission(toAlbum: true);
  } catch (_) {}
  final local = await s.repo.localMediaFiles();
  var saved = 0, waiting = 0;
  final done = {for (final x in (await s.repo.getJson('gal_saved:${b.trip.id}') as List? ?? const [])) '$x'};
  for (final m in await s.repo.mediaList(tripId: b.trip.id, kinds: {MediaKind.photo, MediaKind.video})) {
    if (done.contains(m.id)) {
      saved++;
      continue;
    }
    final part = m.kind == MediaKind.photo ? (local[m.id]?['o'] != null ? 'o' : 'p') : 'v';
    final path = local[m.id]?[part];
    if (path == null) {
      waiting++;
      s.media.request(m, m.kind == MediaKind.photo ? 'p' : 'v');
      continue;
    }
    try {
      if (m.kind == MediaKind.photo) {
        await Gal.putImage(path, album: 'Roamly');
      } else {
        await Gal.putVideo(path, album: 'Roamly');
      }
      done.add(m.id);
      saved++;
    } catch (_) {}
  }
  await s.repo.setJson('gal_saved:${b.trip.id}', done.toList());
  messenger.showSnackBar(SnackBar(
    duration: const Duration(seconds: 6),
    content: Text((waiting == 0 ? trf('В галерее (альбом Roamly): {0}', [saved]) : trf('В галерее: {0}. Ещё {1} догружаются — нажмите снова чуть позже', [saved, waiting])) +
        '\n${tr('Фото — в сжатом качестве; оригиналы остались у авторов, их можно взять рядом.')}'),
  ));
}

/// Открыть фотокнигу (скачать, если её ещё нет на телефоне).
Future<void> openPhotobook(BuildContext context, Media book) async {
  final s = App.read(context);
  final path = await s.repo.mediaPath(book.id, 'f');
  if (path != null) {
    await OpenFilex.open(path, type: 'application/pdf');
    return;
  }
  s.media.request(book, 'f');
  if (context.mounted) {
    ScaffoldMessenger.of(context).showSnackBar(SnackBar(content: Text(tr('Фотокнига скачивается — откройте через минуту'))));
  }
}

/// Полоска вверху поездки: «Поездка закончилась», «Добавьте фото», «Фотокнига готова».
class TripEndBanner extends StatefulWidget {
  const TripEndBanner({super.key, required this.b});
  final TripBundle b;
  @override
  State<TripEndBanner> createState() => _TripEndBannerState();
}

class _TripEndBannerState extends State<TripEndBanner> {
  FinishState _st = const FinishState(0, false);
  bool _organizer = false; // гид или помощник — по ролям поездки
  bool _maker = false; // этот телефон собирает фотокнигу
  bool _dismissed = false; // полоску «Фотокнига готова» закрыли
  Media? _book;
  int _bookPhotos = 0;
  int _photos = 0;
  int _contributors = 0;
  Repo? _repo;
  bool _busy = false;

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    if (_repo == null) {
      _repo = App.read(context).repo;
      _repo!.addListener(_load);
      _load();
    }
  }

  @override
  void didUpdateWidget(covariant TripEndBanner old) {
    super.didUpdateWidget(old);
    _load();
  }

  @override
  void dispose() {
    _repo?.removeListener(_load);
    super.dispose();
  }

  Future<void> _load() async {
    final r = _repo!;
    final t = widget.b.trip;
    final st = await r.finishState(t);
    final org = await r.isPrivileged(t.id);
    final maker = mounted ? await isBookMaker(App.read(context), t.id) : false;
    final dismissed = await r.getSetting('end_banner_x:${t.id}') == '1';
    final (book, n) = await r.photobook(t.id);
    final photos = await r.mediaList(tripId: t.id, kinds: {MediaKind.photo});
    if (!mounted) return;
    setState(() {
      _st = st;
      _organizer = org;
      _maker = maker;
      _dismissed = dismissed;
      _book = book;
      _bookPhotos = n;
      _photos = photos.length;
      _contributors = photos.map((m) => m.authorId).toSet().length;
    });
  }

  /// Вернуть завершённую у всех поездку (сутки): место, точка сбора, траты и план снова работают.
  Future<void> _unfinish() async {
    final s = App.read(context);
    final ok = await showDialog<bool>(
      context: context,
      builder: (ctx) => AlertDialog(
        title: Text(tr('Вернуть поездку?')),
        content: Text(tr('У всех снова заработают показ места, точка сбора и метки, а траты и план можно будет менять. Фотокнига пока не собирается.')),
        actions: [
          TextButton(onPressed: () => Navigator.pop(ctx, false), child: Text(tr('Нет'))),
          FilledButton(onPressed: () => Navigator.pop(ctx, true), child: Text(tr('Вернуть'))),
        ],
      ),
    );
    if (ok == true) {
      final trip = widget.b.trip;
      // сначала запомнить, что серверу надо сообщить о возврате (сети сейчас может не быть — повторится само)
      if (_st.forAll && _st.at > 0) await s.repo.setSetting('unfin_pending:${trip.id}', '${_st.at}');
      await s.repo.unfinishTrip(trip, widget.b.me?.name ?? s.myName);
      unawaited(() async {
        try {
          final now = (await s.repo.bundle(trip.id)).trip; // свежая поездка: в виджете — ещё завершённая
          await syncFinishReport(s.repo, trip.id, await s.repo.finishState(now));
        } catch (_) {}
      }());
    }
  }

  Future<void> _make({bool update = false}) async {
    final s = App.read(context);
    if (!s.features.check(context, 'photobook')) return;
    final messenger = ScaffoldMessenger.of(context);
    setState(() => _busy = true);
    try {
      final r = await publishPhotobook(s, widget.b, _st, update: update);
      messenger.showSnackBar(SnackBar(
          content: Text(r.missing > 0 ? trf('Фотокнига отправлена всем: {0} фото. Не скачались ещё {1} — они войдут при обновлении', [r.photos, r.missing]) : trf('Фотокнига отправлена всем: {0} фото', [r.photos]))));
    } catch (e) {
      messenger.showSnackBar(SnackBar(content: Text(trf('Не получилось: {0}', [e]))));
    }
    if (mounted) setState(() => _busy = false);
  }

  @override
  Widget build(BuildContext context) {
    final t = widget.b.trip;
    if (!t.isTrip) return const SizedBox.shrink();
    final cs = Theme.of(context).colorScheme;
    final now = DateTime.now();
    final ended = DateTime(t.end.year, t.end.month, t.end.day).add(const Duration(days: 1));
    Widget bar(IconData icon, String title, String? sub, List<Widget> actions, {VoidCallback? onClose}) => Material(
          color: cs.primaryContainer,
          child: Padding(
            padding: const EdgeInsets.fromLTRB(16, 8, 8, 6),
            child: Column(crossAxisAlignment: CrossAxisAlignment.stretch, children: [
              Row(children: [
                Icon(icon, color: cs.onPrimaryContainer),
                const SizedBox(width: 10),
                Expanded(
                  child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
                    Text(title, style: TextStyle(fontWeight: FontWeight.w600, color: cs.onPrimaryContainer)),
                    if (sub != null) Text(sub, style: TextStyle(fontSize: 12, color: cs.onPrimaryContainer)),
                  ]),
                ),
                if (onClose != null)
                  IconButton(visualDensity: VisualDensity.compact, icon: Icon(Icons.close, color: cs.onPrimaryContainer), tooltip: tr('Закрыть'), onPressed: onClose),
              ]),
              if (actions.isNotEmpty) Wrap(alignment: WrapAlignment.end, spacing: 4, children: actions),
            ]),
          ),
        );

    if (!_st.finished) {
      if (now.isBefore(ended)) return const SizedBox.shrink();
      return bar(Icons.flag_circle_outlined, tr('Поездка закончилась'),
          _organizer ? tr('Завершите — участники добавят фото, и соберётся фотокнига') : tr('Гид завершит её у всех; можно завершить у себя'), [
        FilledButton(onPressed: () => confirmFinish(context, widget.b), child: Text(_organizer ? tr('Завершить') : tr('Завершить у себя'))),
      ]);
    }
    if (!_st.forAll) {
      return bar(Icons.check_circle_outline, tr('Вы завершили поездку у себя'), tr('Фотокнигу соберёт гид, когда завершит у всех'), [
        TextButton(onPressed: () => _repo!.unfinishMine(t.id), child: Text(tr('Вернуть у себя'))),
        TextButton(onPressed: () => addTripPhotos(context, widget.b), child: Text(tr('Добавить фото'))),
      ]);
    }
    final deleted = now.isAfter(_st.deleteAt);
    // сутки после «завершить у всех» (не автоматического) — гид или помощник может вернуть поездку
    final canUndo = _organizer && !_st.auto && now.difference(DateTime.fromMillisecondsSinceEpoch(_st.at)) < const Duration(days: 1);
    if (_book == null) {
      final soon = now.isBefore(_st.photobookAt);
      return bar(
        Icons.add_photo_alternate_outlined,
        soon ? tr('Добавьте свои фото из поездки') : tr('Собираем фотокнигу'),
        soon
            ? trf('До фотокниги {0} · фото: {1} от {2} из {3}', [_left(_st.photobookAt), _photos, _contributors, widget.b.members.length])
            : (_maker ? tr('Соберётся на этом телефоне') : tr('Её соберёт гид')),
        [
          if (canUndo) TextButton(onPressed: _unfinish, child: Text(tr('Вернуть поездку'))),
          TextButton(onPressed: () => addTripPhotos(context, widget.b), child: Text(tr('Добавить фото'))),
          if (_maker)
            FilledButton(onPressed: _busy ? null : () => _make(), child: Text(_busy ? tr('Собираю…') : tr('Собрать сейчас'))),
        ],
      );
    }
    if (_dismissed) return const SizedBox.shrink();
    final fresh = _photos - _bookPhotos;
    return bar(
      Icons.menu_book_outlined,
      tr('Фотокнига готова'),
      [
        deleted ? tr('Фото на сервере уже удалены — у вас остались скачанные') : trf('Фото на сервере до {0} — скачайте', [_dm.format(_st.deleteAt)]),
        if (_bookPhotos > 0 && _photos > _bookPhotos) trf('В книге {0} из {1} фото', [_bookPhotos, _photos]),
      ].join(' · '),
      [
        if (!deleted) TextButton(onPressed: () => addTripPhotos(context, widget.b), child: Text(tr('Добавить фото'))),
        if (_maker && fresh > 0 && !deleted)
          TextButton(onPressed: _busy ? null : () => _make(update: true), child: Text(_busy ? tr('Собираю…') : trf('Обновить (+{0} фото)', [fresh]))),
        TextButton(onPressed: () => downloadAllPhotos(context, widget.b), child: Text(tr('Скачать все фото'))),
        FilledButton(onPressed: () => openPhotobook(context, _book!), child: Text(tr('Открыть'))),
      ],
      onClose: () async {
        await _repo!.setSetting('end_banner_x:${t.id}', '1');
        if (mounted) setState(() => _dismissed = true);
      },
    );
  }
}
