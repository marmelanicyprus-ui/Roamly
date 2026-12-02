// Вынесено из trip.dart (02.12.2026), чтобы правки разных разделов не мешали друг другу.
import 'package:flutter/material.dart';
import 'package:roamly/i18n.dart';
import 'package:intl/intl.dart';
import '../app_state.dart';
import '../data.dart';
import 'meeting.dart' show MapPickerScreen;
import 'package:latlong2/latlong.dart' show LatLng;
import 'bookings.dart' show BookingsScreen, bookingIcon, bookingWhen;
import 'pack_list.dart' show PackListScreen, myPacked;
import 'plan_item.dart' show PlanItemScreen;
import 'package:open_filex/open_filex.dart';
import '../org/org.dart';
import '../org/plan_import.dart';

import 'trip.dart';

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


