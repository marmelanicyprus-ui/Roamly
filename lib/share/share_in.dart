// «Поделиться → Roamly Rest» и места из ссылок: всё попадает в наш календарь — план поездки.
//  • PDF / фото билета → бронь (распознаётся на телефоне) → в плане на свою дату, файл всем в «Важное»;
//  • ссылка Google Maps → пункт плана с точкой на карте (или метка на карте);
//  • другой текст → в план или в чат.
import 'dart:async';

import 'package:flutter/foundation.dart';
import 'package:flutter/material.dart';
import 'package:intl/intl.dart';
import 'package:receive_sharing_intent/receive_sharing_intent.dart';
import 'package:roamly/i18n.dart';

import '../app_state.dart';
import '../data.dart';
import '../screens/bookings.dart' show addBookingFromFile;
import '../screens/trip.dart' show TripScreen;
import 'maps_link.dart';

/// Что пришло из «Поделиться».
class SharedIn {
  final List<String> files;
  final String text;
  SharedIn(this.files, this.text);
  bool get isEmpty => files.isEmpty && text.trim().isEmpty;
}

/// Слушать «Поделиться» (Android). [open] — показать экран выбора поездки.
StreamSubscription? listenShareIn(void Function(SharedIn s) open) {
  if (defaultTargetPlatform != TargetPlatform.android) return null;
  SharedIn conv(List<SharedMediaFile> l) => SharedIn(
        [for (final f in l) if (f.type == SharedMediaType.file || f.type == SharedMediaType.image) f.path],
        [for (final f in l) if (f.type == SharedMediaType.text || f.type == SharedMediaType.url) f.path].join('\n'),
      );
  ReceiveSharingIntent.instance.getInitialMedia().then((l) {
    final s = conv(l);
    if (!s.isEmpty) open(s);
    ReceiveSharingIntent.instance.reset();
  }).catchError((_) {});
  return ReceiveSharingIntent.instance.getMediaStream().listen((l) {
    final s = conv(l);
    if (!s.isEmpty) open(s);
  }, onError: (_) {});
}

/// Экран «Куда добавить»: выбрать поездку, дальше — по типу содержимого.
class ShareInScreen extends StatefulWidget {
  const ShareInScreen({super.key, required this.shared});
  final SharedIn shared;
  @override
  State<ShareInScreen> createState() => _ShareInScreenState();
}

class _ShareInScreenState extends State<ShareInScreen> {
  List<Trip> _trips = [];
  MapPlace? _place;
  bool _resolving = false;

  @override
  void initState() {
    super.initState();
    final repo = App.read(context).repo;
    repo.trips().then((l) {
      final now = DateTime.now();
      final list = l.where((t) => t.isTrip && !t.archived).toList()
        // сначала идущие и будущие, ближайшие — выше
        ..sort((a, b) {
          int rank(Trip t) => t.end.isBefore(now.subtract(const Duration(days: 1))) ? 1 : 0;
          final r = rank(a).compareTo(rank(b));
          return r != 0 ? r : a.start.compareTo(b.start);
        });
      if (mounted) setState(() => _trips = list);
    });
    final link = findMapsLink(widget.shared.text);
    if (link != null) {
      _resolving = true;
      resolveMapsLink(link).then((p) {
        if (mounted) {
          setState(() {
            _place = p;
            _resolving = false;
          });
        }
      });
    }
  }

  Future<void> _pick(Trip t) async {
    final s = App.read(context);
    final nav = Navigator.of(context);
    final b = await s.repo.bundle(t.id);
    if (!mounted) return;
    final sh = widget.shared;
    if (sh.files.isNotEmpty) {
      for (final f in sh.files) {
        if (!mounted) return;
        await addBookingFromFile(context, b, f);
      }
    } else if (_place != null) {
      await addPlaceToTrip(context, b, _place!, note: sh.text);
    } else {
      await addTextToTrip(context, b, sh.text);
    }
    if (!mounted) return;
    nav.pushReplacement(MaterialPageRoute(builder: (_) => TripScreen(tripId: t.id)));
  }

  @override
  Widget build(BuildContext context) {
    final cs = Theme.of(context).colorScheme;
    final sh = widget.shared;
    final what = sh.files.isNotEmpty
        ? trf('Файлов: {0} — станут бронями в плане', [sh.files.length])
        : _resolving
            ? tr('Ищу место по ссылке…')
            : _place != null
                ? trf('Место: {0}', [_place!.name.isEmpty ? '${_place!.lat.toStringAsFixed(5)}, ${_place!.lng.toStringAsFixed(5)}' : _place!.name])
                : tr('Текст — в план или в чат');
    return Scaffold(
      appBar: AppBar(title: Text(tr('Добавить в поездку'))),
      body: ListView(children: [
        Padding(padding: const EdgeInsets.fromLTRB(16, 12, 16, 4), child: Text(what, style: TextStyle(color: cs.onSurfaceVariant))),
        if (findMapsLink(sh.text) != null && !_resolving && _place == null)
          Padding(
            padding: const EdgeInsets.symmetric(horizontal: 16),
            child: Text(tr('Координаты из ссылки не получились (короткой ссылке нужен интернет) — добавлю как текст'), style: TextStyle(fontSize: 12, color: cs.error)),
          ),
        if (_trips.isEmpty) ListTile(title: Text(tr('Поездок пока нет'))),
        for (final t in _trips)
          ListTile(
            leading: const Icon(Icons.luggage_outlined),
            title: Text(t.name),
            subtitle: Text('${DateFormat('d MMM', lang).format(t.start)} — ${DateFormat('d MMM', lang).format(t.end)}'),
            onTap: _resolving ? null : () => _pick(t),
          ),
      ]),
    );
  }
}

DateTime _dayOnly(DateTime d) => DateTime(d.year, d.month, d.day);

/// Выбрать день поездки и время.
Future<(DateTime, TimeOfDay)?> _pickDayTime(BuildContext context, Trip t) async {
  final now = DateTime.now();
  var init = _dayOnly(now);
  if (init.isBefore(_dayOnly(t.start)) || init.isAfter(_dayOnly(t.end))) init = _dayOnly(t.start);
  final d = await showDatePicker(context: context, firstDate: _dayOnly(t.start), lastDate: _dayOnly(t.end), initialDate: init, helpText: tr('День в плане'));
  if (d == null || !context.mounted) return null;
  final tm = await showTimePicker(context: context, initialTime: const TimeOfDay(hour: 10, minute: 0));
  return (d, tm ?? const TimeOfDay(hour: 10, minute: 0));
}

String _hm(TimeOfDay t) => '${t.hour.toString().padLeft(2, '0')}:${t.minute.toString().padLeft(2, '0')}';

/// Место (из ссылки) → в план поездки с точкой на карте или меткой на карте.
Future<void> addPlaceToTrip(BuildContext context, TripBundle b, MapPlace place, {String note = ''}) async {
  final s = App.read(context);
  final messenger = ScaffoldMessenger.of(context);
  final title = TextEditingController(text: place.name);
  final where = await showModalBottomSheet<String>(
    context: context,
    showDragHandle: true,
    isScrollControlled: true,
    builder: (ctx) => Padding(
      padding: EdgeInsets.only(bottom: MediaQuery.of(ctx).viewInsets.bottom),
      child: SafeArea(
        child: Column(mainAxisSize: MainAxisSize.min, children: [
          Padding(
            padding: const EdgeInsets.fromLTRB(16, 0, 16, 8),
            child: TextField(controller: title, decoration: InputDecoration(labelText: tr('Название места'))),
          ),
          ListTile(leading: const Icon(Icons.event_note), title: Text(tr('В план поездки')), subtitle: Text(tr('Выбрать день и время; точка появится на карте')), onTap: () => Navigator.pop(ctx, 'plan')),
          ListTile(leading: const Icon(Icons.push_pin_outlined), title: Text(tr('Метка на карте для всех')), subtitle: Text(tr('До конца поездки')), onTap: () => Navigator.pop(ctx, 'pin')),
        ]),
      ),
    ),
  );
  if (where == null || !context.mounted) return;
  final name = title.text.trim().isEmpty ? tr('Место') : title.text.trim();
  if (where == 'plan') {
    final dt = await _pickDayTime(context, b.trip);
    if (dt == null) return;
    await s.repo.addPlanItem(PlanItem(id: newId(), tripId: b.trip.id, day: dt.$1, time: _hm(dt.$2), title: name, lat: place.lat, lng: place.lng, at: planAt(dt.$1, _hm(dt.$2))));
    messenger.showSnackBar(SnackBar(content: Text(trf('«{0}» в плане на {1}', [name, DateFormat('d MMM', lang).format(dt.$1)]))));
  } else {
    final end = DateTime(b.trip.end.year, b.trip.end.month, b.trip.end.day, 23, 59);
    await s.repo.addPin(b.trip.id, authorId: b.me?.id, authorName: b.me?.name ?? s.myName, lat: place.lat, lng: place.lng, text: name, until: end.millisecondsSinceEpoch);
    messenger.showSnackBar(SnackBar(content: Text(trf('Метка «{0}» на карте', [name]))));
  }
}

/// Текст → пункт плана или сообщение в чат.
Future<void> addTextToTrip(BuildContext context, TripBundle b, String text, {bool planOnly = false}) async {
  final s = App.read(context);
  final where = planOnly ? 'plan' : await showModalBottomSheet<String>(
    context: context,
    showDragHandle: true,
    builder: (ctx) => SafeArea(
      child: Column(mainAxisSize: MainAxisSize.min, children: [
        ListTile(leading: const Icon(Icons.event_note), title: Text(tr('В план поездки')), onTap: () => Navigator.pop(ctx, 'plan')),
        ListTile(leading: const Icon(Icons.chat_outlined), title: Text(tr('В чат поездки')), onTap: () => Navigator.pop(ctx, 'chat')),
      ]),
    ),
  );
  if (where == null || !context.mounted) return;
  if (where == 'plan') {
    final dt = await _pickDayTime(context, b.trip);
    if (dt == null) return;
    final first = text.trim().split('\n').first;
    await s.repo.addPlanItem(PlanItem(id: newId(), tripId: b.trip.id, day: dt.$1, time: _hm(dt.$2), title: first.length > 120 ? '${first.substring(0, 120)}…' : first, at: planAt(dt.$1, _hm(dt.$2))));
  } else {
    await s.repo.sendText(Message(id: newId(), tripId: b.trip.id, authorId: b.me?.id, kind: MsgKind.text, text: text.trim(), created: DateTime.now()));
  }
}
