// Пункт плана (наш календарь поездки): время по часам телефона, место на карте, описание,
// ссылка, вложения (описание похода, билеты), маршрут, «сделать точкой сбора».
import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:intl/intl.dart';
import 'package:latlong2/latlong.dart' show LatLng;
import 'package:open_filex/open_filex.dart';
import 'package:path/path.dart' as p;
import 'package:roamly/i18n.dart';
import 'package:url_launcher/url_launcher.dart';

import '../app_state.dart';
import '../data.dart';
import '../docs/docs_screens.dart' show pickDocFile;
import '../geo/open_in.dart';
import '../share/maps_link.dart';
import 'meeting.dart' show MapPickerScreen, setMeetingConfirmed;
import 'trip.dart' show RepoListener;
import '../org/org.dart';
import '../org/signup_ui.dart';

class PlanItemScreen extends StatefulWidget {
  const PlanItemScreen({super.key, required this.b, required this.itemId, this.readOnly = false});
  final TripBundle b;
  final String itemId;
  final bool readOnly;
  @override
  State<PlanItemScreen> createState() => _PlanItemScreenState();
}

class _PlanItemScreenState extends State<PlanItemScreen> with RepoListener<PlanItemScreen> {
  PlanItem? _i;
  Map<String, Media> _media = {};
  Map<String, Map<String, String>> _local = {};
  TripTz _tz = const TripTz();
  Map<String, String> _marks = {};
  String _guide = '';
  LatLng? _center; // где открыть карту выбора: рядом с другими точками плана
  // только чтение: при открытии — как сказал вызвавший экран, дальше пересчитывается (роль сняли или дали,
  // поездку завершили — кнопки правки на открытом экране меняются сразу)
  late bool _ro = widget.readOnly;

  @override
  Future<void> reload() async {
    final org = App.read(context).org;
    _tz = await org.tripTz(widget.b.trip.id);
    _marks = await org.marks(widget.b.trip.id);
    _guide = widget.b.member((await org.roles(widget.b.trip.id)).guide)?.name ?? '';
    final all = await repo.plan(widget.b.trip.id);
    final i = all.where((x) => x.id == widget.itemId).firstOrNull;
    final withPlace = all.where((x) => x.lat != null).firstOrNull;
    _center = withPlace == null ? null : LatLng(withPlace.lat!, withPlace.lng!);
    final media = <String, Media>{};
    for (final id in i?.files ?? const <String>[]) {
      final m = await repo.media(id);
      if (m != null) media[id] = m;
    }
    final local = await repo.localMediaFiles();
    final tripId = widget.b.trip.id;
    final ro = widget.b.trip.isTrip ? (await repo.isFinished(tripId) || !await repo.isPrivileged(tripId)) : widget.readOnly;
    if (mounted) {
      setState(() {
        _ro = ro;
        _i = i;
        _media = media;
        _local = local;
      });
    }
  }

  /// Правка только изменённых полей — параллельная правка другого поля (описание, место) не затирается.
  Future<void> _save(PlanItem i, Map<String, Object?> fields) async {
    setState(() => _i = i);
    await repo.editPlanFields(i.tripId, i.id, fields);
  }

  Future<String?> _ask(String title, String initial, {int lines = 1, String? hint}) {
    final c = TextEditingController(text: initial);
    return showDialog<String>(
      context: context,
      builder: (ctx) => AlertDialog(
        title: Text(title),
        content: TextField(controller: c, autofocus: true, maxLines: lines, minLines: 1, decoration: InputDecoration(hintText: hint)),
        actions: [
          TextButton(onPressed: () => Navigator.pop(ctx), child: Text(tr('Отмена'))),
          FilledButton(onPressed: () => Navigator.pop(ctx, c.text.trim()), child: Text(tr('Сохранить'))),
        ],
      ),
    );
  }

  /// Время: только часы (день не меняется). Ввод — в поясе, в котором время показано крупно.
  Future<void> _editTime(PlanItem i) async {
    final shown = _tz.shown(i.when);
    final tm = await showTimePicker(context: context, initialTime: TimeOfDay(hour: shown.hour, minute: shown.minute));
    if (tm == null) return;
    await _setWhen(i, _tz.dayOf(i.when), tm);
  }

  /// Другой день — время остаётся прежним.
  Future<void> _editDay(PlanItem i) async {
    final t = widget.b.trip;
    DateTime d0(DateTime d) => DateTime(d.year, d.month, d.day);
    var init = _tz.dayOf(i.when);
    if (init.isBefore(d0(t.start))) init = d0(t.start);
    if (init.isAfter(d0(t.end))) init = d0(t.end);
    final d = await showDatePicker(context: context, firstDate: d0(t.start), lastDate: d0(t.end), initialDate: init);
    if (d == null || !mounted) return;
    final shown = _tz.shown(i.when);
    await _setWhen(i, d, TimeOfDay(hour: shown.hour, minute: shown.minute));
  }

  Future<void> _setWhen(PlanItem i, DateTime d, TimeOfDay tm) async {
    final hm = '${tm.hour.toString().padLeft(2, '0')}:${tm.minute.toString().padLeft(2, '0')}';
    final at = tripMoment(_tz, d, hm);
    await _save(i.copyWith(day: d, time: hm, at: at), {'day': d.millisecondsSinceEpoch, 'time': hm, 'at': at});
  }

  Future<void> _editPlace(PlanItem i) async {
    final v = await showModalBottomSheet<String>(
      context: context,
      showDragHandle: true,
      builder: (ctx) => SafeArea(
        child: Column(mainAxisSize: MainAxisSize.min, children: [
          ListTile(leading: const Icon(Icons.map_outlined), title: Text(tr('Отметить на карте')), onTap: () => Navigator.pop(ctx, 'map')),
          ListTile(leading: const Icon(Icons.content_paste), title: Text(tr('Вставить ссылку на место')), subtitle: Text(tr('Google Maps, Apple Maps, OpenStreetMap')), onTap: () => Navigator.pop(ctx, 'paste')),
          if (i.lat != null) ListTile(leading: const Icon(Icons.location_off_outlined), title: Text(tr('Убрать место')), onTap: () => Navigator.pop(ctx, 'clear')),
        ]),
      ),
    );
    if (!mounted || v == null) return;
    if (v == 'map') {
      final pnt = await Navigator.push<LatLng>(
          context, MaterialPageRoute(builder: (_) => MapPickerScreen(initial: i.lat == null ? null : LatLng(i.lat!, i.lng!), title: tr('Место пункта плана'), center: _center)));
      if (pnt != null) await _save(i.copyWith(lat: pnt.latitude, lng: pnt.longitude), {'lat': pnt.latitude, 'lng': pnt.longitude});
    } else if (v == 'paste') {
      final messenger = ScaffoldMessenger.of(context);
      final t = (await Clipboard.getData(Clipboard.kTextPlain))?.text ?? '';
      final link = findMapsLink(t);
      final place = link == null ? null : await resolveMapsLink(link);
      if (place == null) {
        messenger.showSnackBar(SnackBar(content: Text(tr('Скопируйте ссылку на место и нажмите ещё раз (короткой ссылке нужен интернет)'))));
        return;
      }
      await _save(i.copyWith(lat: place.lat, lng: place.lng, link: i.link.isEmpty ? link : null),
          {'lat': place.lat, 'lng': place.lng, if (i.link.isEmpty) 'link': link});
    } else {
      await _save(i.copyWith(clearPlace: true), {'lat': null, 'lng': null});
    }
  }

  Future<void> _addFile(PlanItem i) async {
    final s = App.read(context);
    final path = await pickDocFile(context);
    if (path == null || !mounted) return;
    final ext = p.extension(path).toLowerCase();
    // файл получат все участники (рядом — по Wi‑Fi, иначе через сервер), строки в чате нет
    final id = await s.media.addFile(widget.b, path, '${i.title}$ext', mime: ext == '.pdf' ? 'application/pdf' : 'image/jpeg', channel: mediaAlbumOnly);
    final files = [...i.files, id];
    await _save(i.copyWith(files: files), {'files': files});
  }

  Future<void> _openFile(Media m) async {
    final path = _local[m.id]?['f'];
    if (path != null && File(path).existsSync()) {
      await OpenFilex.open(path);
      return;
    }
    await App.read(context).media.request(m, 'f');
    if (mounted) ScaffoldMessenger.of(context).showSnackBar(SnackBar(content: Text(tr('Файл ещё не скачан — загружаю'))));
  }

  Future<void> _makeMeeting(PlanItem i) async {
    final messenger = ScaffoldMessenger.of(context);
    if (await setMeetingConfirmed(context, widget.b, text: i.title, at: i.when, lat: i.lat, lng: i.lng)) {
      messenger.showSnackBar(SnackBar(content: Text(tr('Точка сбора поставлена — у всех на карте'))));
    }
  }

  Future<void> _delete(PlanItem i) async {
    final nav = Navigator.of(context);
    final ok = await showDialog<bool>(
      context: context,
      builder: (ctx) => AlertDialog(
        title: Text(tr('Удалить пункт плана?')),
        content: Text(trf('«{0}» пропадёт из плана у всех участников.', [i.title])),
        actions: [
          TextButton(onPressed: () => Navigator.pop(ctx, false), child: Text(tr('Отмена'))),
          FilledButton(onPressed: () => Navigator.pop(ctx, true), child: Text(tr('Удалить'))),
        ],
      ),
    );
    if (ok != true) return;
    await repo.deletePlanItem(i.id);
    nav.pop();
  }

  @override
  Widget build(BuildContext context) {
    final i = _i;
    final cs = Theme.of(context).colorScheme;
    if (i == null) return Scaffold(appBar: AppBar(), body: const Center(child: CircularProgressIndicator()));
    final ro = _ro;
    final tz = DateTime.now().timeZoneName;
    final (big, small) = planTimeLabels(i.when, _tz);
    return Scaffold(
      appBar: AppBar(
        title: Text(tr('Пункт плана')),
        actions: [
          if (!ro)
            IconButton(
              tooltip: tr('Удалить'),
              icon: const Icon(Icons.delete_outline),
              onPressed: () => _delete(i),
            ),
        ],
      ),
      body: ListView(children: [
        if (ro && _guide.isNotEmpty)
          Padding(
            padding: const EdgeInsets.fromLTRB(16, 8, 16, 0),
            child: Text(trf('План ведёт гид {0}', [_guide]), style: TextStyle(fontSize: 12, color: cs.onSurfaceVariant)),
          ),
        ListTile(
          title: Text(i.title, style: const TextStyle(fontSize: 20, fontWeight: FontWeight.w600)),
          trailing: ro ? null : const Icon(Icons.edit_outlined, size: 20),
          onTap: ro
              ? null
              : () async {
                  final v = await _ask(tr('Что'), i.title);
                  if (v != null && v.isNotEmpty) await _save(i.copyWith(title: v), {'title': v});
                },
        ),
        ListTile(
          leading: const Icon(Icons.schedule),
          title: Text('${DateFormat('EEEE, d MMMM', lang).format(_tz.shown(i.when))} · $big'),
          subtitle: Text(small.isNotEmpty
              ? [small, trf('пояс поездки {0}', [_tz.short])].join(' · ')
              : (_tz.known ? trf('По времени поездки ({0})', [_tz.short]) : trf('По времени телефона ({0})', [tz]))),
          onTap: ro ? null : () => _editTime(i),
          trailing: ro ? null : TextButton(onPressed: () => _editDay(i), child: Text(tr('Другой день'))),
        ),
        if (!ro || i.lat != null)
          ListTile(
            leading: Icon(Icons.place_outlined, color: i.lat == null ? null : cs.primary),
            title: Text(i.lat == null ? tr('Место — не указано') : '${i.lat!.toStringAsFixed(5)}, ${i.lng!.toStringAsFixed(5)}'),
            subtitle: i.lat == null ? Text(tr('Точка появится на карте поездки')) : null,
            onTap: ro ? null : () => _editPlace(i),
            trailing: i.lat == null
                ? null
                : IconButton(icon: const Icon(Icons.directions), tooltip: tr('Маршрут'), onPressed: () => showOpenIn(context, i.lat!, i.lng!, i.title)),
          ),
        if (!ro || i.note.isNotEmpty)
          ListTile(
            leading: const Icon(Icons.notes),
            title: Text(i.note.isEmpty ? tr('Описание — что взять, где встречаемся, сколько стоит') : i.note),
            onTap: ro
                ? null
                : () async {
                    final v = await _ask(tr('Описание'), i.note, lines: 6);
                    if (v != null) await _save(i.copyWith(note: v), {'note': v});
                  },
          ),
        if (!ro || i.link.isNotEmpty)
          ListTile(
            leading: const Icon(Icons.link),
            title: Text(i.link.isEmpty ? tr('Ссылка — сайт экскурсии, бронь') : i.link, maxLines: 2, overflow: TextOverflow.ellipsis),
            onTap: i.link.isNotEmpty
                ? () => launchUrl(Uri.parse(i.link), mode: LaunchMode.externalApplication)
                : (ro
                    ? null
                    : () async {
                        final v = await _ask(tr('Ссылка'), '', hint: 'https://');
                        if (v != null && v.isNotEmpty) {
                          final l = v.startsWith('http') ? v : 'https://$v';
                          await _save(i.copyWith(link: l), {'link': l});
                        }
                      }),
            trailing: i.link.isEmpty || ro ? null : IconButton(icon: const Icon(Icons.close), onPressed: () => _save(i.copyWith(link: ''), {'link': ''})),
          ),
        const Divider(),
        if (!ro || i.files.isNotEmpty) ListTile(dense: true, title: Text(tr('Вложения'), style: const TextStyle(fontWeight: FontWeight.w600))),
        for (final id in i.files)
          if (_media[id] case final m?)
            ListTile(
              leading: Icon((m.name ?? '').toLowerCase().endsWith('.pdf') ? Icons.picture_as_pdf_outlined : Icons.image_outlined),
              title: Text(m.name ?? tr('Файл')),
              subtitle: _local[id]?['f'] == null ? Text(tr('Загружается…')) : null,
              onTap: () => _openFile(m),
              trailing: ro
                  ? null
                  : IconButton(
                      icon: const Icon(Icons.close),
                      onPressed: () {
                        final files = [for (final x in i.files) if (x != id) x];
                        _save(i.copyWith(files: files), {'files': files});
                      }),
            ),
        if (!ro)
          ListTile(
            leading: const Icon(Icons.attach_file),
            title: Text(tr('Прикрепить документ')),
            subtitle: Text(tr('PDF или фото — получат все участники')),
            onTap: () => _addFile(i),
          ),
        const Divider(),
        SignupSection(b: widget.b, item: i, readOnly: ro),
        if (!ro && i.lat != null) ...[
          const Divider(),
          ListTile(leading: const Icon(Icons.flag_outlined), title: Text(tr('Сделать точкой сбора')), subtitle: Text(tr('Место и время — у всех на карте')), onTap: () => _makeMeeting(i)),
        ],
        if (!ro)
          Padding(
            padding: const EdgeInsets.symmetric(horizontal: 16),
            child: Wrap(spacing: 8, children: [
              FilterChip(
                label: Text(tr('Это старт поездки')),
                selected: _marks['start'] == i.id,
                onSelected: (v) async {
                  await App.read(context).org.setMarks(widget.b.trip.id, {..._marks, 'start': v ? i.id : ''});
                  reload();
                },
              ),
              FilterChip(
                label: Text(tr('Это финиш')),
                selected: _marks['finish'] == i.id,
                onSelected: (v) async {
                  await App.read(context).org.setMarks(widget.b.trip.id, {..._marks, 'finish': v ? i.id : ''});
                  reload();
                },
              ),
            ]),
          ),
        const SizedBox(height: 40),
      ]),
    );
  }
}
