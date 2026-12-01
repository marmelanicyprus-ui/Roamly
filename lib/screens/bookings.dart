// Брони и билеты поездки (ТЗ 6.6): файл (PDF/фото) уходит всем в «Важное» и доступен без интернета,
// данные (тип, рейс, код, даты, место) распознаются на телефоне и видны в плане по дням.
import 'package:roamly/i18n.dart';
import 'dart:io';

import 'package:flutter/material.dart';
import 'package:intl/intl.dart';
import 'package:open_filex/open_filex.dart';
import 'package:path/path.dart' as p;

import '../app_state.dart';
import '../bookings/parse_booking.dart';
import '../bookings/recognize.dart';
import '../data.dart';
import '../docs/docs_screens.dart' show pickDocFile;
import 'trip.dart' show RepoListener;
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

String bookingWhen(Booking b) {
  String f(DateTime t) => t.hour == 0 && t.minute == 0 ? _d.format(t) : _dt.format(t);
  if (b.start == null) return '';
  return b.end == null ? f(b.start!) : '${f(b.start!)} — ${f(b.end!)}';
}

/// Бронь из файла (PDF или фото): распознать на телефоне → проверить → файл всем в «Важное», бронь — в план на свою дату.
Future<bool> addBookingFromFile(BuildContext context, TripBundle b, String path) async {
  final s = App.read(context);
  final messenger = ScaffoldMessenger.of(context);
  messenger.showSnackBar(SnackBar(content: Text(tr('Читаю бронь…')), duration: const Duration(seconds: 2)));
  final text = await recognizeText(path);
  final g = parseBooking(text);
  if (!context.mounted) return false;
  final draft = Booking(
    id: newId(),
    kind: g.kind,
    title: g.title.isEmpty ? bookingKindNames[g.kind]! : g.title,
    start: g.start,
    end: g.end,
    place: g.place,
    code: g.code,
    authorId: b.me?.id,
  );
  final r = await Navigator.push<Booking>(context, MaterialPageRoute(builder: (_) => BookingEditScreen(b: b, initial: draft, recognized: text.trim().isNotEmpty)));
  if (r == null) return false;
  final ext = p.extension(path);
  final mediaId = await s.media.addFile(b, path, '${r.title}$ext', mime: ext.toLowerCase() == '.pdf' ? 'application/pdf' : 'image/jpeg', channel: 1);
  await s.repo.saveBooking(b.trip.id, r.withMedia(mediaId));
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
  bool _done = false;
  bool _staff = false;

  @override
  Future<void> reload() async {
    final l = await repo.bookings(widget.b.trip.id);
    final done = await repo.isFinished(widget.b.trip.id);
    final staff = await repo.isPrivileged(widget.b.trip.id);
    if (mounted) {
      setState(() {
        _list = l;
        _done = done;
        _staff = staff;
      });
    }
  }

  Future<void> _add() async {
    if (!App.read(context).features.check(context, 'bookings')) return;
    final path = await pickDocFile(context);
    if (path == null || !mounted) return;
    await addBookingFromFile(context, widget.b, path);
  }

  Future<void> _open(Booking b) async {
    if (b.mediaId == null) return;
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

  Future<void> _menu(Booking b) async {
    final v = await showModalBottomSheet<String>(
      context: context,
      showDragHandle: true,
      builder: (ctx) => SafeArea(
        child: Column(mainAxisSize: MainAxisSize.min, children: [
          ListTile(title: Text(b.title, style: const TextStyle(fontWeight: FontWeight.w600))),
          if (b.mediaId != null) ListTile(leading: const Icon(Icons.description_outlined), title: Text(tr('Открыть файл')), onTap: () => Navigator.pop(ctx, 'open')),
          if (_staff && !_done)
            ListTile(
              leading: const Icon(Icons.call_split),
              title: Text(tr('Билеты на каждого')),
              subtitle: Text(tr('Один PDF на всех — разложить по людям')),
              onTap: () => Navigator.pop(ctx, 'split'),
            ),
          ListTile(leading: const Icon(Icons.confirmation_number_outlined), title: Text(tr('Мои билеты')), onTap: () => Navigator.pop(ctx, 'mine')),
          if (!_done) ListTile(leading: const Icon(Icons.edit_outlined), title: Text(tr('Изменить')), onTap: () => Navigator.pop(ctx, 'edit')),
          if (!_done) ListTile(leading: const Icon(Icons.delete_outline), title: Text(tr('Удалить у всех')), onTap: () => Navigator.pop(ctx, 'del')),
        ]),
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
        final r = await Navigator.push<Booking>(context, MaterialPageRoute(builder: (_) => BookingEditScreen(b: widget.b, initial: b)));
        if (r != null) await repo.saveBooking(widget.b.trip.id, r);
      case 'del':
        await repo.deleteBooking(widget.b.trip.id, b.id);
    }
  }

  @override
  Widget build(BuildContext context) {
    final cs = Theme.of(context).colorScheme;
    return Scaffold(
      appBar: AppBar(title: Text(tr('Брони и билеты'))),
      floatingActionButton: _done ? null : FloatingActionButton.extended(onPressed: _add, icon: const Icon(Icons.add), label: Text(tr('Бронь или билет'))),
      body: _list.isEmpty
          ? Center(
              child: Padding(
                padding: EdgeInsets.all(32),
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
                    bookingWhen(b),
                    if (b.place.isNotEmpty) b.place,
                    if (b.code.isNotEmpty) trf('код {0}', [b.code]),
                  ].where((x) => x.isNotEmpty).join(' · ')),
                  trailing: b.mediaId == null ? null : const Icon(Icons.attach_file, size: 18),
                  onTap: () => b.mediaId != null ? _open(b) : _menu(b),
                  onLongPress: () => _menu(b),
                ),
            ]),
    );
  }
}

extension on Booking {
  Booking withMedia(String id) =>
      Booking(id: this.id, kind: kind, title: title, start: start, end: end, place: place, code: code, note: note, mediaId: id, authorId: authorId);
}

class BookingEditScreen extends StatefulWidget {
  const BookingEditScreen({super.key, required this.b, required this.initial, this.recognized = false});
  final TripBundle b;
  final Booking initial;
  final bool recognized;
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

  Future<DateTime?> _pick(DateTime? v) async {
    final t = widget.b.trip;
    final d = await showDatePicker(
      context: context,
      firstDate: t.start.subtract(const Duration(days: 60)),
      lastDate: t.end.add(const Duration(days: 60)),
      initialDate: v ?? t.start,
    );
    if (d == null || !mounted) return null;
    final tm = await showTimePicker(context: context, initialTime: v == null ? const TimeOfDay(hour: 12, minute: 0) : TimeOfDay.fromDateTime(v));
    return DateTime(d.year, d.month, d.day, tm?.hour ?? 0, tm?.minute ?? 0);
  }

  @override
  Widget build(BuildContext context) {
    final cs = Theme.of(context).colorScheme;
    return Scaffold(
      appBar: AppBar(title: Text(tr('Бронь')), actions: [
        TextButton(
          onPressed: () => Navigator.pop(
            context,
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
          title: Text(_start == null ? tr('Начало — не указано') : trf('Начало: {0}', [_dt.format(_start!)])),
          subtitle: Text(_kind == BookingKind.hotel ? tr('заезд') : tr('вылет / отправление')),
          onTap: () async {
            final v = await _pick(_start);
            if (v != null) setState(() => _start = v);
          },
        ),
        ListTile(
          contentPadding: EdgeInsets.zero,
          leading: const Icon(Icons.event_available),
          title: Text(_end == null ? tr('Конец — не указан') : trf('Конец: {0}', [_dt.format(_end!)])),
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
