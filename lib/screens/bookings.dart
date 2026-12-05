// Брони и билеты поездки (ТЗ 6.6): файл (PDF/фото) уходит всем в «Важное» и доступен без интернета,
// данные (тип, рейс, код, даты, место) распознаются на телефоне и видны в плане по дням.
import 'package:roamly/i18n.dart';
import 'dart:io';

import 'package:flutter/material.dart';
import 'package:intl/intl.dart';
import 'package:open_filex/open_filex.dart';
import 'package:path/path.dart' as p;
import 'package:path_provider/path_provider.dart';

import '../app_state.dart';
import '../bookings/parse_booking.dart';
import '../bookings/recognize.dart';
import '../data.dart';
import '../docs/docs_screens.dart' show pickDocFile;
import 'trip.dart' show RepoListener;
import '../org/org.dart' show TripTz, tripMoment, hhmm;
import '../org/tickets_ui.dart';

DateFormat get _dt => DateFormat('d MMM, HH:mm', lang);
DateFormat get _d => DateFormat('d MMM', lang);

IconData bookingIcon(BookingKind k) => switch (k) {
      BookingKind.flight => Icons.flight,
      BookingKind.train => Icons.train,
      BookingKind.bus => Icons.directions_bus,
      BookingKind.ferry => Icons.directions_boat,
      BookingKind.hotel => Icons.hotel,
      BookingKind.car => Icons.directions_car,
      BookingKind.event => Icons.confirmation_number_outlined,
      BookingKind.other => Icons.bookmark_outline,
    };

/// Бронь без времени (только дата): хранится как полдень поездки с меткой 7 мс — 00:00 остаётся обычным временем.
bool bookingDateOnly(DateTime t) => t.millisecond == 7;

/// «Часы на стене» брони в поясе поездки (время «как на билете»).
DateTime bookingWall(DateTime t, TripTz tz) => bookingDateOnly(t) ? DateTime(t.year, t.month, t.day) : tz.shown(t);

/// День брони в плане — той же функцией, что и у пунктов плана ([TripTz.dayOf]).
DateTime bookingDay(DateTime t, TripTz tz) => tz.dayOf(t);

/// Момент брони: день и «ЧЧ:ММ» в поясе поездки; [hm] == null — только дата.
DateTime bookingMoment(TripTz tz, DateTime day, String? hm) {
  if (hm == null) return DateTime.fromMillisecondsSinceEpoch(tripMoment(tz, day, '12:00') ~/ 1000 * 1000 + 7);
  return DateTime.fromMillisecondsSinceEpoch(tripMoment(tz, day, hm));
}

/// Время с билета (распознанное или введённое «на стене») → момент в поясе поездки.
DateTime? bookingFromWall(TripTz tz, DateTime? wall, {bool dateOnly = false}) {
  if (wall == null) return null;
  final d = DateTime(wall.year, wall.month, wall.day);
  return bookingMoment(tz, d, dateOnly ? null : hhmm(wall));
}

String bookingWhen(Booking b, [TripTz tz = const TripTz()]) {
  String f(DateTime t) {
    final w = bookingWall(t, tz);
    return bookingDateOnly(t) ? _d.format(w) : _dt.format(w);
  }

  if (b.start == null) return '';
  final s = f(b.start!) + (tz.known && !bookingDateOnly(b.start!) && tz.differs(b.start!) ? ' (${tz.short})' : '');
  return b.end == null ? s : '$s — ${f(b.end!)}';
}

/// Мои личные брони («Только мне»): лежат только на этом телефоне.
Future<List<Booking>> myBookings(Repo repo, String tripId) async => [
      for (final x in (await repo.getJson('my_bookings:$tripId') as List? ?? const []))
        if (x is Map) Booking.fromJson(x)
    ];

Future<void> saveMyBooking(Repo repo, String tripId, Booking b) async {
  final l = [...await myBookings(repo, tripId)]..removeWhere((x) => x.id == b.id);
  await repo.setJson('my_bookings:$tripId', [...l, b].map((x) => x.toJson()).toList(), notify: true);
}

Future<void> deleteMyBooking(Repo repo, String tripId, String id) async {
  final l = [...await myBookings(repo, tripId)]..removeWhere((x) => x.id == id);
  await repo.setJson('my_bookings:$tripId', l.map((x) => x.toJson()).toList(), notify: true);
}

/// Бронь из файла (PDF или фото): распознать на телефоне → проверить → файл всем в «Важное», бронь — в план на свою дату.
/// Время с билета считается временем поездки (пояс поездки), а не часами этого телефона.
Future<bool> addBookingFromFile(BuildContext context, TripBundle b, String path) async {
  final s = App.read(context);
  final nav = Navigator.of(context, rootNavigator: true);
  final messenger = ScaffoldMessenger.of(context);
  final tz = await s.org.tripTz(b.trip.id);
  if (!context.mounted) return false;
  // модальный прогресс: распознавание может занять несколько секунд
  showDialog<void>(
    context: context,
    barrierDismissible: false,
    builder: (_) => PopScope(
      canPop: false,
      child: AlertDialog(
        content: Row(children: [const CircularProgressIndicator(), const SizedBox(width: 20), Expanded(child: Text(tr('Читаю бронь…')))]),
      ),
    ),
  );
  String text = '';
  try {
    text = await recognizeText(path);
  } finally {
    nav.pop();
  }
  final g = parseBooking(text);
  if (!context.mounted) return false;
  final draft = Booking(
    id: newId(),
    kind: g.kind,
    title: g.title.isEmpty ? bookingKindNames[g.kind]! : g.title,
    start: bookingFromWall(tz, g.start, dateOnly: g.start != null && g.start!.hour == 0 && g.start!.minute == 0),
    end: bookingFromWall(tz, g.end, dateOnly: g.end != null && g.end!.hour == 0 && g.end!.minute == 0),
    place: g.place,
    code: g.code,
    authorId: b.me?.id,
  );
  final r = await Navigator.push<(Booking, bool)>(
      context, MaterialPageRoute(builder: (_) => BookingEditScreen(b: b, initial: draft, recognized: text.trim().isNotEmpty, tz: tz, isNew: true)));
  if (r == null) return false;
  final (bk, mine) = r;
  final ext = p.extension(path);
  final mime = ext.toLowerCase() == '.pdf' ? 'application/pdf' : 'image/jpeg';
  if (mine) {
    // личный билет: файл и бронь остаются только на этом телефоне (копия в папке приложения)
    final dir = Directory(p.join((await getApplicationDocumentsDirectory()).path, 'my_tickets'));
    await dir.create(recursive: true);
    final copy = await File(path).copy(p.join(dir.path, '${bk.id}$ext'));
    await saveMyBooking(s.repo, b.trip.id, bk.withMedia('local:${copy.path}'));
    messenger.showSnackBar(SnackBar(content: Text(tr('Личная бронь — видна только вам'))));
    return true;
  }
  final mediaId = await s.media.addFile(b, path, '${bk.title}$ext', mime: mime, channel: 1);
  await s.repo.saveBooking(b.trip.id, bk.withMedia(mediaId));
  messenger.showSnackBar(SnackBar(content: Text(tr('Бронь в плане поездки и у всех в «Важном»'))));
  return true;
}

class BookingsScreen extends StatefulWidget {
  const BookingsScreen({super.key, required this.b});
  final TripBundle b;
  @override
  State<BookingsScreen> createState() => _BookingsScreenState();
}

class _BookingsScreenState extends State<BookingsScreen> with RepoListener<BookingsScreen> {
  List<Booking> _list = [];
  Set<String> _mine = {};
  TripTz _tz = const TripTz();
  bool _done = false;
  bool _staff = false;

  @override
  Future<void> reload() async {
    final t = widget.b.trip.id;
    final l = await repo.bookings(t);
    final mine = await myBookings(repo, t);
    final done = await repo.isFinished(t);
    final staff = await repo.isPrivileged(t);
    final tz = await App.read(context).org.tripTz(t);
    if (mounted) {
      setState(() {
        _list = [...l, ...mine]..sort((a, b) => (a.start ?? DateTime(2100)).compareTo(b.start ?? DateTime(2100)));
        _mine = {for (final x in mine) x.id};
        _tz = tz;
        _done = done;
        _staff = staff;
      });
    }
  }

  /// Менять и удалять бронь могут автор, гид и помощники (личная — только я).
  bool _canEdit(Booking x) => !_done && (_mine.contains(x.id) || _staff || (x.authorId != null && x.authorId == widget.b.me?.id));

  Future<void> _add() async {
    if (!App.read(context).features.check(context, 'bookings')) return;
    final path = await pickDocFile(context);
    if (path == null || !mounted) return;
    await addBookingFromFile(context, widget.b, path);
  }

  Future<void> _open(Booking b) async {
    if (b.mediaId == null) return;
    if (b.mediaId!.startsWith('local:')) {
      final f = b.mediaId!.substring(6);
      if (File(f).existsSync()) await OpenFilex.open(f);
      return;
    }
    final path = await repo.mediaPath(b.mediaId!, 'f');
    if (path != null && File(path).existsSync()) {
      await OpenFilex.open(path);
      return;
    }
    final m = await repo.media(b.mediaId!);
    if (m != null && mounted) {
      await App.read(context).media.request(m, 'f');
      if (mounted) ScaffoldMessenger.of(context).showSnackBar(SnackBar(content: Text(tr('Файл ещё не скачан — загружаю'))));
    }
  }

  /// Карточка брони: подробности и кнопки.
  Future<void> _menu(Booking b) async {
    final mine = _mine.contains(b.id);
    final v = await showModalBottomSheet<String>(
      context: context,
      showDragHandle: true,
      isScrollControlled: true,
      builder: (ctx) => SafeArea(
        child: SingleChildScrollView(
          child: Column(mainAxisSize: MainAxisSize.min, crossAxisAlignment: CrossAxisAlignment.stretch, children: [
            ListTile(
              leading: Icon(bookingIcon(b.kind)),
              title: Text(b.title, style: const TextStyle(fontWeight: FontWeight.w600, fontSize: 18)),
              subtitle: Text(mine ? tr('Личная бронь — видна только вам') : tr(bookingKindNames[b.kind]!)),
            ),
            for (final (icon, t) in [
              (Icons.schedule, bookingWhen(b, _tz)),
              (Icons.place_outlined, b.place),
              (Icons.confirmation_number_outlined, b.code.isEmpty ? '' : trf('код {0}', [b.code])),
              (Icons.notes, b.note),
            ])
              if (t.isNotEmpty) ListTile(dense: true, leading: Icon(icon, size: 20), title: SelectableText(t)),
            if (b.mediaId != null) ListTile(leading: const Icon(Icons.description_outlined), title: Text(tr('Открыть файл')), onTap: () => Navigator.pop(ctx, 'open')),
            if (_staff && !_done && !mine)
              ListTile(
                leading: const Icon(Icons.call_split),
                title: Text(tr('Билеты на каждого')),
                subtitle: Text(tr('Один PDF на всех — разложить по людям')),
                onTap: () => Navigator.pop(ctx, 'split'),
              ),
            ListTile(leading: const Icon(Icons.confirmation_number_outlined), title: Text(tr('Мои билеты')), onTap: () => Navigator.pop(ctx, 'mine')),
            if (_canEdit(b)) ListTile(leading: const Icon(Icons.edit_outlined), title: Text(tr('Изменить')), onTap: () => Navigator.pop(ctx, 'edit')),
            if (_canEdit(b))
              ListTile(
                leading: const Icon(Icons.delete_outline),
                title: Text(mine ? tr('Удалить') : tr('Удалить у всех')),
                onTap: () => Navigator.pop(ctx, 'del'),
              ),
          ]),
        ),
      ),
    );
    if (!mounted) return;
    switch (v) {
      case 'open':
        await _open(b);
      case 'split':
        if (!App.read(context).features.check(context, 'org.tickets')) return;
        Navigator.push(context, MaterialPageRoute(builder: (_) => TicketsSplitScreen(b: widget.b, booking: b)));
      case 'mine':
        Navigator.push(context, MaterialPageRoute(builder: (_) => MyTicketsScreen(b: widget.b)));
      case 'edit':
        final r = await Navigator.push<(Booking, bool)>(
            context, MaterialPageRoute(builder: (_) => BookingEditScreen(b: widget.b, initial: b, tz: _tz)));
        if (r != null) {
          if (mine) {
            await saveMyBooking(repo, widget.b.trip.id, r.$1);
          } else {
            await repo.saveBooking(widget.b.trip.id, r.$1);
          }
        }
      case 'del':
        final ok = await showDialog<bool>(
          context: context,
          builder: (ctx) => AlertDialog(
            title: Text(tr('Удалить бронь?')),
            content: Text(mine ? trf('«{0}» будет удалена с этого телефона.', [b.title]) : trf('«{0}» пропадёт у всех участников.', [b.title])),
            actions: [
              TextButton(onPressed: () => Navigator.pop(ctx, false), child: Text(tr('Отмена'))),
              FilledButton(onPressed: () => Navigator.pop(ctx, true), child: Text(tr('Удалить'))),
            ],
          ),
        );
        if (ok != true) return;
        if (mine) {
          await deleteMyBooking(repo, widget.b.trip.id, b.id);
        } else {
          await repo.deleteBooking(widget.b.trip.id, b.id);
        }
    }
  }

  @override
  Widget build(BuildContext context) {
    final cs = Theme.of(context).colorScheme;
    return Scaffold(
      appBar: AppBar(title: Text(tr('Брони и билеты')), actions: [
        if (widget.b.trip.isTrip)
          IconButton(
            icon: const Icon(Icons.confirmation_number_outlined),
            tooltip: tr('Мои билеты'),
            onPressed: () => Navigator.push(context, MaterialPageRoute(builder: (_) => MyTicketsScreen(b: widget.b))),
          ),
      ]),
      floatingActionButton: _done ? null : FloatingActionButton.extended(onPressed: _add, icon: const Icon(Icons.add), label: Text(tr('Бронь или билет'))),
      body: _list.isEmpty
          ? Center(
              child: Padding(
                padding: const EdgeInsets.all(32),
                child: Text(tr('Загрузите PDF или фото брони: данные распознаются на телефоне, файл получат все участники и откроют без интернета.'),
                    textAlign: TextAlign.center),
              ),
            )
          : ListView(padding: const EdgeInsets.only(bottom: 90), children: [
              for (final b in _list)
                ListTile(
                  leading: CircleAvatar(backgroundColor: cs.primaryContainer, child: Icon(bookingIcon(b.kind), color: cs.onPrimaryContainer)),
                  title: Text(b.title),
                  subtitle: Text([
                    if (_mine.contains(b.id)) tr('только мне'),
                    bookingWhen(b, _tz),
                    if (b.place.isNotEmpty) b.place,
                    if (b.code.isNotEmpty) trf('код {0}', [b.code]),
                  ].where((x) => x.isNotEmpty).join(' · ')),
                  trailing: b.mediaId == null ? null : const Icon(Icons.attach_file, size: 18),
                  onTap: () => _menu(b),
                ),
            ]),
    );
  }
}

extension on Booking {
  Booking withMedia(String id) =>
      Booking(id: this.id, kind: kind, title: title, start: start, end: end, place: place, code: code, note: note, mediaId: id, authorId: authorId);
}

/// Правка брони. Время — в поясе поездки («как на билете»). Результат — (бронь, «только мне»).
class BookingEditScreen extends StatefulWidget {
  const BookingEditScreen({super.key, required this.b, required this.initial, this.recognized = false, this.tz = const TripTz(), this.isNew = false});
  final TripBundle b;
  final Booking initial;
  final bool recognized, isNew;
  final TripTz tz;
  @override
  State<BookingEditScreen> createState() => _BookingEditScreenState();
}

class _BookingEditScreenState extends State<BookingEditScreen> {
  late BookingKind _kind = widget.initial.kind;
  late final _title = TextEditingController(text: widget.initial.title);
  late final _place = TextEditingController(text: widget.initial.place);
  late final _code = TextEditingController(text: widget.initial.code);
  late final _note = TextEditingController(text: widget.initial.note);
  late DateTime? _start = widget.initial.start;
  late DateTime? _end = widget.initial.end;
  bool _personal = false;

  /// Дата, затем время. Отмена выбора времени — «только дата» (а не 00:00).
  Future<DateTime?> _pick(DateTime? v) async {
    final t = widget.b.trip;
    final wall = v == null ? null : bookingWall(v, widget.tz);
    final d = await showDatePicker(
      context: context,
      firstDate: t.start.subtract(const Duration(days: 60)),
      lastDate: t.end.add(const Duration(days: 60)),
      initialDate: wall ?? t.start,
    );
    if (d == null || !mounted) return null;
    final tm = await showTimePicker(
      context: context,
      helpText: tr('Время (отмена — только дата)'),
      initialTime: wall == null || (v != null && bookingDateOnly(v)) ? const TimeOfDay(hour: 12, minute: 0) : TimeOfDay.fromDateTime(wall),
    );
    return bookingMoment(widget.tz, d, tm == null ? null : '${tm.hour.toString().padLeft(2, '0')}:${tm.minute.toString().padLeft(2, '0')}');
  }

  String _fmt(DateTime t) => bookingWhen(Booking(id: '', kind: _kind, title: '', start: t), widget.tz);

  @override
  Widget build(BuildContext context) {
    final cs = Theme.of(context).colorScheme;
    return Scaffold(
      appBar: AppBar(title: Text(tr('Бронь')), actions: [
        TextButton(
          onPressed: () => Navigator.pop(
            context,
            (
              Booking(
                id: widget.initial.id,
                kind: _kind,
                title: _title.text.trim().isEmpty ? bookingKindNames[_kind]! : _title.text.trim(),
                start: _start,
                end: _end,
                place: _place.text.trim(),
                code: _code.text.trim(),
                note: _note.text.trim(),
                mediaId: widget.initial.mediaId,
                authorId: widget.initial.authorId,
              ),
              _personal
            ),
          ),
          child: Text(tr('Сохранить')),
        ),
      ]),
      body: ListView(padding: const EdgeInsets.all(16), children: [
        if (widget.recognized)
          Padding(
            padding: const EdgeInsets.only(bottom: 12),
            child: Text(tr('Данные распознаны на телефоне — проверьте и поправьте'), style: TextStyle(color: cs.onSurfaceVariant)),
          ),
        if (widget.isNew) ...[
          SegmentedButton<bool>(
            segments: [
              ButtonSegment(value: false, icon: const Icon(Icons.group_outlined), label: Text(tr('Всем'))),
              ButtonSegment(value: true, icon: const Icon(Icons.lock_outline), label: Text(tr('Только мне'))),
            ],
            selected: {_personal},
            onSelectionChanged: (v) => setState(() => _personal = v.first),
          ),
          Padding(
            padding: const EdgeInsets.fromLTRB(4, 6, 4, 12),
            child: Text(_personal ? tr('Бронь и файл останутся только на вашем телефоне') : tr('Файл и бронь получат все участники'),
                style: TextStyle(fontSize: 12, color: cs.onSurfaceVariant)),
          ),
        ],
        Wrap(spacing: 6, runSpacing: 6, children: [
          for (final k in BookingKind.values)
            ChoiceChip(avatar: Icon(bookingIcon(k), size: 18), label: Text(tr(bookingKindNames[k]!)), selected: _kind == k, onSelected: (_) => setState(() => _kind = k)),
        ]),
        const SizedBox(height: 12),
        TextField(controller: _title, decoration: InputDecoration(labelText: tr('Название (рейс, отель, поезд…)'))),
        TextField(controller: _code, textCapitalization: TextCapitalization.characters, decoration: InputDecoration(labelText: tr('Код брони'))),
        TextField(controller: _place, decoration: InputDecoration(labelText: tr('Откуда / адрес'))),
        const SizedBox(height: 8),
        ListTile(
          contentPadding: EdgeInsets.zero,
          leading: const Icon(Icons.event),
          title: Text(_start == null ? tr('Начало — не указано') : trf('Начало: {0}', [_fmt(_start!)])),
          subtitle: Text((_kind == BookingKind.hotel ? tr('заезд') : tr('вылет / отправление')) + (widget.tz.known ? ' · ${trf('время: {0}', [widget.tz.short])}' : '')),
          onTap: () async {
            final v = await _pick(_start);
            if (v != null) setState(() => _start = v);
          },
        ),
        ListTile(
          contentPadding: EdgeInsets.zero,
          leading: const Icon(Icons.event_available),
          title: Text(_end == null ? tr('Конец — не указан') : trf('Конец: {0}', [_fmt(_end!)])),
          subtitle: Text(_kind == BookingKind.hotel ? tr('выезд') : tr('прибытие')),
          trailing: _end == null ? null : IconButton(icon: const Icon(Icons.close), onPressed: () => setState(() => _end = null)),
          onTap: () async {
            final v = await _pick(_end ?? _start);
            if (v != null) setState(() => _end = v);
          },
        ),
        TextField(controller: _note, maxLines: 3, minLines: 1, decoration: InputDecoration(labelText: tr('Заметка'))),
      ]),
    );
  }
}
