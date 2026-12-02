// Вынесено из trip.dart (02.12.2026), чтобы правки разных разделов не мешали друг другу.
import 'package:flutter/material.dart';
import 'package:roamly/i18n.dart';
import 'package:intl/intl.dart';
import '../app_state.dart';
import '../data.dart';
import 'meeting.dart' show MapPickerScreen;
import 'package:latlong2/latlong.dart' show LatLng;
import 'bookings.dart' show BookingsScreen, bookingIcon, bookingWhen, myBookings;
import 'pack_list.dart' show PackListScreen, myPacked, myOwnPack;
import 'plan_item.dart' show PlanItemScreen;
import 'package:open_filex/open_filex.dart';
import '../org/org.dart';
import '../org/plan_import.dart';
import '../share/suggest.dart' show suggestPlan;

import 'trip.dart';

// ================= ПЛАН =================

/// Дни поездки (не больше 60).
List<DateTime> tripDays(Trip t) {
  final out = <DateTime>[];
  var d = DateTime(t.start.year, t.start.month, t.start.day);
  final end = DateTime(t.end.year, t.end.month, t.end.day);
  while (!d.isAfter(end) && out.length < 60) {
    out.add(d);
    d = DateTime(d.year, d.month, d.day + 1);
  }
  return out;
}

/// Новый пункт плана: что, день, время, место. Гид и помощники добавляют сразу у всех;
/// участник — предлагает (сообщение во «Важное» с кнопкой «Добавить» у гида).
/// Время вводится в поясе поездки (как показано в плане) — пересчёт в точный момент через [tripMoment].
Future<bool> addPlanDialog(BuildContext context, TripBundle b,
    {DateTime? day, String title = '', String? hm, double? lat, double? lng, String note = '', String link = ''}) async {
  final s = App.read(context);
  final staff = await s.repo.isPrivileged(b.trip.id);
  final tz = await s.org.tripTz(b.trip.id);
  final plan = await s.repo.plan(b.trip.id);
  if (!context.mounted) return false;
  final days = tripDays(b.trip);
  if (days.isEmpty) return false;
  final today = tz.dayOf(DateTime.now());
  var d = day == null ? days.firstWhere((x) => !x.isBefore(today), orElse: () => days.first) : DateTime(day.year, day.month, day.day);
  if (!days.contains(d)) d = days.first;
  final titleC = TextEditingController(text: title);
  var time = TimeOfDay(hour: 9, minute: 0);
  if (hm != null && hm.contains(':')) {
    final p = hm.split(':');
    time = TimeOfDay(hour: int.tryParse(p[0]) ?? 9, minute: int.tryParse(p[1]) ?? 0);
  }
  LatLng? place = lat != null && lng != null ? LatLng(lat, lng) : null;
  final firstPt = plan.where((i) => i.lat != null).firstOrNull;
  final ok = await showDialog<bool>(
    context: context,
    builder: (ctx) => StatefulBuilder(
      builder: (ctx, setD) => AlertDialog(
        title: Text(staff ? tr('В план') : tr('Предложить в план')),
        content: SingleChildScrollView(
          child: Column(mainAxisSize: MainAxisSize.min, crossAxisAlignment: CrossAxisAlignment.stretch, children: [
            if (!staff)
              Padding(
                padding: const EdgeInsets.only(bottom: 8),
                child: Text(tr('План ведут гид и помощники. Предложение придёт им во «Важное» — они добавят его в одно нажатие.'),
                    style: const TextStyle(fontSize: 12)),
              ),
            TextField(
              controller: titleC,
              autofocus: title.isEmpty,
              textCapitalization: TextCapitalization.sentences,
              decoration: InputDecoration(labelText: tr('Что')),
              onChanged: (_) => setD(() {}),
            ),
            const SizedBox(height: 12),
            DropdownButtonFormField<DateTime>(
              initialValue: d,
              isExpanded: true,
              decoration: InputDecoration(labelText: tr('День')),
              items: [for (final x in days) DropdownMenuItem(value: x, child: Text(DateFormat('EEE, d MMMM', lang).format(x)))],
              onChanged: (v) => setD(() => d = v ?? d),
            ),
            const SizedBox(height: 8),
            OutlinedButton.icon(
              icon: const Icon(Icons.schedule),
              label: Text(trf('Время: {0}', [time.format(ctx)]) + (tz.inTripZone && tz.differs() ? ' (${tz.short})' : '')),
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
                final p = await Navigator.push<LatLng>(
                    ctx,
                    MaterialPageRoute(
                        builder: (_) => MapPickerScreen(
                              initial: place,
                              title: tr('Место пункта плана'),
                              center: firstPt == null ? null : LatLng(firstPt.lat!, firstPt.lng!),
                            )));
                if (p != null) setD(() => place = p);
              },
            ),
          ]),
        ),
        actions: [
          TextButton(onPressed: () => Navigator.pop(ctx, false), child: Text(tr('Отмена'))),
          FilledButton(
            onPressed: titleC.text.trim().isEmpty ? null : () => Navigator.pop(ctx, true),
            child: Text(staff ? tr('Добавить') : tr('Предложить')),
          ),
        ],
      ),
    ),
  );
  if (ok != true || titleC.text.trim().isEmpty || !context.mounted) return false;
  final h = '${time.hour.toString().padLeft(2, '0')}:${time.minute.toString().padLeft(2, '0')}';
  if (!staff) {
    await suggestPlan(context, b, title: titleC.text.trim(), day: d, hm: h, lat: place?.latitude, lng: place?.longitude, note: note, link: link);
    return true;
  }
  await s.repo.addPlanItem(PlanItem(
    id: newId(),
    tripId: b.trip.id,
    day: d,
    time: h,
    title: titleC.text.trim(),
    lat: place?.latitude,
    lng: place?.longitude,
    at: tripMoment(tz, d, h),
    note: note,
    link: link,
  ));
  return true;
}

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
  int _own = 0, _ownPacked = 0;
  Map<String, DayInfo> _dayInfo = {};
  Map<String, dynamic> _wx = {};
  Set<String> _signups = {};
  TripTz _tz = const TripTz();
  bool _done = false; // поездка завершена — только чтение
  bool _staff = false; // гид или помощник — правит план
  String _guide = '';
  bool _canTake = false; // гид молчит больше суток, помощников нет — можно взять роль

  @override
  Future<void> reload() async {
    final t = widget.b.trip.id;
    final org = App.read(context).org;
    final items = await repo.plan(t);
    final done = await repo.isFinished(t);
    final bookings = [...await repo.bookings(t), ...await myBookings(repo, t)];
    final pack = await repo.packItems(t);
    final packed = await myPacked(repo, t);
    final own = await myOwnPack(repo, t);
    final days = {for (final o in await repo.objs(t, kDay)) o.id.split(':').last: DayInfo.fromJson(o.data)};
    final wx = await org.weather(t);
    final tz = await org.tripTz(t);
    final su = {for (final o in await repo.objs(t, kSignup)) '${o.data['plan']}'};
    final r = await org.roles(t);
    final canTake = !_staffNow(r) && !done && await repo.canTakeGuide(t);
    if (!mounted) return;
    setState(() {
      _items = items;
      _bookings = bookings;
      _pack = pack;
      _packed = packed;
      _own = own.length;
      _ownPacked = own.where((x) => x['d'] == true).length;
      _dayInfo = days;
      _wx = wx;
      _tz = tz;
      _signups = su;
      _done = done;
      // одна проверка прав во всех экранах — по телефону (как Repo.isPrivileged)
      _staff = r.privilegedDevice(repo.deviceId);
      _guide = widget.b.member(r.guide)?.name ?? '';
      _canTake = canTake;
    });
  }

  bool _staffNow(Roles r) => r.privilegedDevice(repo.deviceId);

  List<DateTime> get _days => tripDays(widget.b.trip);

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

  /// День пункта плана — одинаково везде: по поясу, в котором время показано крупно.
  DateTime _dayOf(DateTime t) => _tz.dayOf(t);

  Widget _dayTile(DateTime d, ColorScheme cs) {
    final key = dayKey(d);
    final info = _dayInfo[key] ?? const DayInfo();
    final items = _items.where((i) => DateUtils.isSameDay(_dayOf(i.when), d)).toList();
    final bookings = _bookings.where((x) => (x.start != null && DateUtils.isSameDay(_dayOf(x.start!), d)) || (x.end != null && DateUtils.isSameDay(_dayOf(x.end!), d))).toList();
    final now = DateTime.now();
    final today = _tz.dayOf(now); // «сегодня» — по тому же поясу, что и дни пунктов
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
              subtitle: Text([bookingWhen(x, _tz), if (x.code.isNotEmpty) trf('код {0}', [x.code])].where((t) => t.isNotEmpty).join(' · ')),
              onTap: () => Navigator.push(context, MaterialPageRoute(builder: (_) => BookingsScreen(b: widget.b))),
            ),
          for (final i in items) _itemTile(i, cs),
          if (!_done)
            Align(
              alignment: Alignment.centerLeft,
              child: TextButton.icon(
                onPressed: () => addPlanDialog(context, widget.b, day: d),
                icon: Icon(_staff ? Icons.add : Icons.lightbulb_outline, size: 18),
                label: Text(_staff ? tr('В план на этот день') : tr('Предложить пункт на этот день')),
              ),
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
      // «выполнено» — у всех, поэтому отмечают гид и помощники; участник видит отметку
      leading: Checkbox(value: i.done, onChanged: _done || !_staff ? null : (_) => repo.togglePlanItem(i)),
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
    final packed = mine.where((i) => _packed.contains(i.id)).length + _ownPacked;
    final total = mine.length + _own;
    final groupLeft = _pack.where((i) => !i.each && i.takers.isEmpty).length;
    final now = DateTime.now();
    final today = _tz.dayOf(now);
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
                  _pack.isEmpty && _own == 0
                      ? tr('Вещи')
                      : [trf('Вещи · {0}/{1}', [packed, total]), if (groupLeft > 0) trf('{0} без хозяина', [groupLeft])].join(' · '),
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
        if (!_staff && !_done)
          Padding(
            padding: const EdgeInsets.fromLTRB(16, 6, 16, 0),
            child: Text(
              _guide.isEmpty
                  ? tr('План ведут гид и помощники. Хотите что-то добавить — предложите пункт.')
                  : trf('План ведёт гид {0}. Хотите что-то добавить — предложите пункт.', [_guide]),
              style: TextStyle(fontSize: 12, color: cs.onSurfaceVariant),
            ),
          ),
        if (_canTake && !_staff)
          Padding(
            padding: const EdgeInsets.fromLTRB(16, 0, 16, 0),
            child: Align(
              alignment: Alignment.centerLeft,
              child: TextButton.icon(
                icon: const Icon(Icons.flag_outlined, size: 18),
                label: Text(tr('Гид давно не в сети — взять роль гида')),
                onPressed: () async {
                  final ok = await showDialog<bool>(
                    context: context,
                    builder: (ctx) => AlertDialog(
                      title: Text(tr('Взять роль гида?')),
                      content: Text(tr('Вы сможете вести план и ставить точку сбора. В «Важном» все увидят, что роль перешла к вам. Прежний гид вернёт её, когда появится.')),
                      actions: [
                        TextButton(onPressed: () => Navigator.pop(ctx, false), child: Text(tr('Отмена'))),
                        FilledButton(onPressed: () => Navigator.pop(ctx, true), child: Text(tr('Взять'))),
                      ],
                    ),
                  );
                  if (ok == true) await repo.takeGuideRole(widget.b.trip.id);
                },
              ),
            ),
          ),
        if (_tz.differs())
          Padding(
            padding: const EdgeInsets.fromLTRB(16, 6, 16, 0),
            child: Text(
              trf('Время поездки: {0} ({1}), у вас {2}', [_tz.short, utcLabel(_tz.offAt(now)), utcLabel(now.timeZoneOffset.inSeconds)]),
              style: TextStyle(fontSize: 12, color: cs.onSurfaceVariant),
            ),
          ),
        const SizedBox(height: 4),
        for (final d in days)
          if (!d.isBefore(today) || _items.any((i) => DateUtils.isSameDay(_dayOf(i.when), d)) || _dayInfo[dayKey(d)] != null || today.isAfter(days.last)) _dayTile(d, cs),
        if (days.first.isBefore(today) && !today.isAfter(days.last))
          Padding(
            padding: const EdgeInsets.all(12),
            child: Text(tr('Прошедшие дни без планов скрыты'), textAlign: TextAlign.center, style: TextStyle(fontSize: 12, color: cs.onSurfaceVariant)),
          ),
      ]),
      floatingActionButton: _done
          ? null
          : FloatingActionButton.extended(
              heroTag: 'addPlan',
              onPressed: () => addPlanDialog(context, widget.b),
              icon: Icon(_staff ? Icons.add : Icons.lightbulb_outline),
              label: Text(_staff ? tr('В план') : tr('Предложить')),
            ),
    );
  }
}

/// Часовой пояс поездки: определить по месту старта (нужен интернет), выбрать город (IANA) или смещение вручную.
/// Уже внесённые пункты плана и брони сохраняют свои «ЧЧ:ММ» (пересчитываются в новый пояс).
Future<void> editTripTz(BuildContext context, TripBundle b) async {
  final s = App.read(context);
  final cur = await s.org.tripTz(b.trip.id);
  if (!context.mounted) return;
  final zones = ianaZones();
  // смещения с шагом 15 минут, где они реально бывают (+5:30 Индия, +5:45 Непал, −3:30 Ньюфаундленд…)
  final offsets = <int>[
    for (var h = -12; h <= 14; h++) h * 3600,
    for (final m in [-570, -210, 210, 270, 330, 345, 390, 525, 570, 630, 765, 825]) m * 60,
  ]..sort();
  var q = '';
  final v = await showModalBottomSheet<Object>(
    context: context,
    isScrollControlled: true,
    showDragHandle: true,
    builder: (ctx) => StatefulBuilder(
      builder: (ctx, setS) {
        final found = q.length < 2 ? const <String>[] : zones.where((z) => z.toLowerCase().contains(q.toLowerCase())).take(40).toList();
        return Padding(
          padding: EdgeInsets.only(bottom: MediaQuery.of(ctx).viewInsets.bottom),
          child: SafeArea(
            child: SizedBox(
              height: MediaQuery.of(ctx).size.height * 0.75,
              child: ListView(children: [
                ListTile(
                  title: Text(tr('Часовой пояс поездки')),
                  subtitle: Text(cur.known
                      ? '${cur.label()}${cur.endName.isNotEmpty && !cur.endsHome ? ' → ${cur.endName}' : ''}${cur.manual ? ' · ${tr('выбран вручную')}' : ''}'
                      : tr('не определён')),
                ),
                ListTile(
                  leading: const Icon(Icons.my_location),
                  title: Text(tr('Определить по месту старта и финиша')),
                  subtitle: Text(tr('Нужен интернет и место у пунктов плана')),
                  onTap: () => Navigator.pop(ctx, 'auto'),
                ),
                Padding(
                  padding: const EdgeInsets.symmetric(horizontal: 16),
                  child: TextField(
                    decoration: InputDecoration(prefixIcon: const Icon(Icons.search), hintText: tr('Город латиницей: Bangkok, Kolkata, Lisbon…')),
                    onChanged: (t) => setS(() => q = t.trim()),
                  ),
                ),
                for (final z in found) ListTile(dense: true, title: Text(z), selected: cur.name == z, onTap: () => Navigator.pop(ctx, z)),
                if (q.length < 2) ...[
                  ListTile(dense: true, title: Text(tr('Или смещение от UTC (без перехода на летнее время)'), style: const TextStyle(fontSize: 12))),
                  for (final o in offsets)
                    ListTile(dense: true, title: Text(utcLabel(o)), selected: cur.known && cur.name == utcLabel(o), onTap: () => Navigator.pop(ctx, o)),
                ],
              ]),
            ),
          ),
        );
      },
    ),
  );
  if (v == null || !context.mounted) return;
  final messenger = ScaffoldMessenger.of(context);
  if (v == 'auto') {
    await s.org.autoTz(b, force: true);
    final now = await s.org.tripTz(b.trip.id);
    messenger.showSnackBar(SnackBar(content: Text(now.known && !now.manual ? trf('Пояс поездки: {0}', [now.label()]) : tr('Не получилось: нужен интернет и место у пунктов плана'))));
    return;
  }
  final tz = v is int ? TripTz(name: utcLabel(v), off: v, manual: true) : TripTz(name: '$v', off: TripTz(name: '$v').offAt(b.trip.start), manual: true);
  final n = await s.org.changeTripTz(b, tz);
  messenger.showSnackBar(SnackBar(
      content: Text(n > 0 ? trf('Пояс поездки: {0}. Время пунктов осталось прежним ({1})', [tz.label(), n]) : trf('Пояс поездки: {0}', [tz.label()]))));
}
