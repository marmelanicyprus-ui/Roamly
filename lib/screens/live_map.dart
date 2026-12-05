// Вкладка «Карта»: где сейчас свои, точка сбора, «я на месте», открыть в навигаторе.
// Движок MapLibre, карты OpenFreeMap; без интернета — из скачанных квадратов (geo/offline_maps.dart).
import 'package:roamly/i18n.dart';
import 'dart:async';
import 'dart:ui' as ui;

import 'package:flutter/foundation.dart';
import 'package:flutter/gestures.dart';
import 'package:flutter/material.dart';
import 'package:intl/intl.dart';
import 'package:maplibre_gl/maplibre_gl.dart' as ml;

import '../app_state.dart';
import '../org/org.dart' show TripTz, kTrack, planTimeLabels;
import '../data.dart';
import '../geo/location_service.dart';
import '../geo/offline_maps.dart';
import '../geo/open_in.dart';
import '../geo/find_screen.dart';
import '../media/media_widgets.dart' show PhotoViewer;
import '../theme.dart';
import 'trip.dart' show openDirect;
import 'meeting.dart' show editMeeting, meetingWhenLabel;
import 'plan_item.dart' show PlanItemScreen;

String _hex(Color c) => '#${(c.toARGB32() & 0xFFFFFF).toRadixString(16).padLeft(6, '0')}';

class LiveMapTab extends StatefulWidget {
  const LiveMapTab({super.key, required this.b});
  final TripBundle b;
  @override
  State<LiveMapTab> createState() => _LiveMapTabState();
}

class _LiveMapTabState extends State<LiveMapTab> with AutomaticKeepAliveClientMixin {
  ml.MapLibreMapController? _c;
  bool _styleReady = false;
  Timer? _redraw;
  bool _sharing = true;
  DateTime? _hidden;
  Set<String> _arrived = {};
  List<MapPin> _pins = [];
  List<PlanItem> _planPts = []; // пункты плана с местом
  List<List<ml.LatLng>> _tracks = []; // маршруты походов (GPX/KML из плана)
  List<Media> _photos = []; // фото с местом съёмки
  final Set<String> _images = {}; // аватарки, уже добавленные в стиль карты
  TripTz _tz = const TripTz();
  bool _staff = false; // гид или помощник
  bool _finished = false; // поездка завершена — метки не ставим
  bool _planToday = false; // точки плана: только сегодня / все
  bool _centered = false; // камера уже наведена на план или трек
  LocationService? _loc;
  Repo? _repo;

  @override
  bool get wantKeepAlive => true;

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    if (_loc == null) {
      final s = App.read(context);
      _loc = s.location;
      _loc!.addListener(_scheduleDraw);
      _repo = s.repo;
      _repo!.addListener(_loadState);
      _loadState();
      s.location.start();
    }
  }

  @override
  void dispose() {
    _loc?.removeListener(_scheduleDraw);
    _repo?.removeListener(_loadState);
    _redraw?.cancel();
    super.dispose();
  }

  Future<void> _loadState() async {
    final s = App.read(context);
    final t = widget.b.trip;
    final mode = await s.location.mode(t.id);
    final sharing = mode == 'always';
    final hidden = await s.location.hiddenUntil();
    final arrived = t.meetingLat == null ? <String>{} : await s.repo.arrivals(t.id, LocationService.meetingKey(t));
    final pins = await s.repo.pins(t.id);
    final tz = await s.org.tripTz(t.id);
    final staff = !t.isTrip || await s.repo.isPrivileged(t.id);
    final finished = await s.repo.isFinished(t.id);
    final planPts = (await s.repo.plan(t.id)).where((p) => p.lat != null && p.lng != null).toList();
    final tracks = [
      for (final o in await s.repo.objs(t.id, kTrack))
        [for (final pt in (o.data['pts'] as List? ?? const [])) ml.LatLng(((pt as List)[0] as num).toDouble(), (pt[1] as num).toDouble())],
    ];
    final photos = s.features.isOn('map.photos') ? await s.repo.geoPhotos(t.id) : <Media>[];
    if (t.meetingLat != null) s.offlineMaps.around(t.meetingLat!, t.meetingLng!, kind: 'meeting');
    // трек похода — офлайн-коридор у каждого участника (а не только у того, кто его загрузил)
    final pts = [for (final tr in tracks) for (final q in tr) (q.latitude, q.longitude)];
    if (pts.isNotEmpty && !s.economyNow) {
      final sig = '${tracks.length}:${pts.length}';
      if (await s.repo.getSetting('track_corr:${t.id}') != sig && !(await s.repo.isFinished(t.id))) {
        s.offlineMaps.corridor(t.id, pts, prefix: 'track').then((n) {
          if (n > 0) s.repo.setSetting('track_corr:${t.id}', sig);
        });
      }
    }
    if (!mounted) return;
    setState(() {
      _sharing = sharing;
      _mode = mode;
      _hidden = hidden;
      _arrived = arrived;
      _pins = pins;
      _planPts = planPts;
      _tz = tz;
      _staff = staff;
      _finished = finished;
      _tracks = tracks;
      _photos = photos;
    });
    _scheduleDraw();
    _centerOnPlan();
  }

  /// Нет ни точки сбора, ни своего места — карта открывается на плане или треке, а не «где-то на Кипре».
  void _centerOnPlan() {
    if (_centered || _c == null || !_styleReady) return;
    final t = widget.b.trip;
    if (t.meetingLat != null || _loc?.me != null) return;
    ml.LatLng? g;
    if (_planPts.isNotEmpty) {
      g = ml.LatLng(_planPts.first.lat!, _planPts.first.lng!);
    } else if (_tracks.isNotEmpty && _tracks.first.isNotEmpty) {
      g = _tracks.first.first;
    }
    if (g == null) return;
    _centered = true;
    _c!.moveCamera(ml.CameraUpdate.newLatLngZoom(g, 11));
  }

  /// Точки плана на карте: все или только сегодняшние (по дню плана, а не телефона).
  List<PlanItem> get _shownPlan {
    if (!_planToday) return _planPts;
    final now = DateTime.now();
    final today = DateTime(now.year, now.month, now.day);
    return [for (final p in _planPts) if (DateUtils.isSameDay(_tz.dayOf(p.when), today)) p];
  }

  void _scheduleDraw() {
    if (!mounted) return;
    setState(() {});
    _redraw?.cancel();
    _redraw = Timer(const Duration(milliseconds: 600), _draw);
  }

  // Нарисованное на карте: точка сбора и метки меняются редко — перерисовываем их, только когда они изменились;
  // участников двигаем на месте (updateCircle/updateSymbol), без очистки карты — ничего не мигает.
  String _staticKey = '';
  final List<ml.Circle> _staticCircles = [];
  final List<ml.Symbol> _staticSymbols = [];
  final List<ml.Line> _staticLines = [];
  final Map<String, (ml.Circle, ml.Symbol, ml.Symbol?, String?)> _memberMarks = {}; // id → (кружок, подпись, аватарка, имя картинки)
  bool _drawing = false;
  bool _again = false; // пока рисовали, пришли новые места — нарисовать ещё раз

  Future<void> _draw() async {
    final c = _c;
    if (c == null || !_styleReady || !mounted) return;
    if (_drawing) {
      _again = true;
      return;
    }
    _drawing = true;
    final t = widget.b.trip;
    final pos = _loc!.positions(t.id);
    try {
      final key = '${t.meetingLat},${t.meetingLng},${t.meetingTime}|${_pins.map((p) => '${p.id}:${p.text}').join(',')}|${_shownPlan.map((p) => '${p.id}:${p.at}:${p.title}').join(',')}|${_tz.name}|${_photos.length}|${_tracks.length}';
      if (key != _staticKey) {
        _staticKey = key;
        if (_staticCircles.isNotEmpty) await c.removeCircles(List.of(_staticCircles));
        if (_staticSymbols.isNotEmpty) await c.removeSymbols(List.of(_staticSymbols));
        if (_staticLines.isNotEmpty) await c.removeLines(List.of(_staticLines));
        _staticCircles.clear();
        _staticSymbols.clear();
        _staticLines.clear();
        // маршруты походов — оранжевой линией
        for (final tr in _tracks) {
          if (tr.length < 2) continue;
          _staticLines.add(await c.addLine(ml.LineOptions(geometry: tr, lineColor: '#F97316', lineWidth: 3.5, lineOpacity: 0.85)));
        }
        if (t.meetingLat != null) {
          final g = ml.LatLng(t.meetingLat!, t.meetingLng!);
          _staticCircles.add(await c.addCircle(ml.CircleOptions(
            geometry: g,
            circleRadius: 10,
            circleColor: '#E53935',
            circleStrokeColor: '#FFFFFF',
            circleStrokeWidth: 3,
          ), {'meet': 1}));
          _staticSymbols.add(await c.addSymbol(ml.SymbolOptions(
            geometry: g,
            textField: trf('Сбор{0}', [t.meetingTime == null ? '' : ' · ${t.meetingTime}']),
            textSize: 13,
            textOffset: const Offset(0, 1.6),
            textColor: '#B71C1C',
            textHaloColor: '#FFFFFF',
            textHaloWidth: 1.5,
            fontNames: const ['Noto Sans Bold'],
          ), {'meet': 1}));
        }
        // фото с местом съёмки — фиолетовые (ТЗ 6.4)
        for (final m in _photos) {
          _staticCircles.add(await c.addCircle(ml.CircleOptions(
            geometry: ml.LatLng(m.lat!, m.lng!),
            circleRadius: 6,
            circleColor: '#9333EA',
            circleOpacity: 0.85,
            circleStrokeColor: '#FFFFFF',
            circleStrokeWidth: 1.5,
          ), {'photo': m.id}));
        }
        // точки плана — синие, с номером по порядку в своём дне: 1 → 2 → 3
        final order = <String, int>{};
        final byDay = <String, int>{};
        for (final it in List.of(_shownPlan)..sort((a, b) => a.when.compareTo(b.when))) {
          final k = '${_tz.dayOf(it.when)}';
          byDay[k] = (byDay[k] ?? 0) + 1;
          order[it.id] = byDay[k]!;
        }
        for (final it in _shownPlan) {
          final g = ml.LatLng(it.lat!, it.lng!);
          _staticCircles.add(await c.addCircle(ml.CircleOptions(
            geometry: g,
            circleRadius: 7,
            circleColor: '#2563EB',
            circleStrokeColor: '#FFFFFF',
            circleStrokeWidth: 2,
          ), {'plan': it.id}));
          _staticSymbols.add(await c.addSymbol(ml.SymbolOptions(
            geometry: g,
            textField: '${order[it.id]}. ${planTimeLabels(it.when, _tz).$1} ${it.title}',
            textSize: 11,
            textOffset: const Offset(0, 1.4),
            textColor: '#1E3A8A',
            textHaloColor: '#FFFFFF',
            textHaloWidth: 1.5,
            fontNames: const ['Noto Sans Regular'],
          ), {'plan': it.id}));
        }
        for (final pin in _pins) {
          final g = ml.LatLng(pin.lat, pin.lng);
          _staticCircles.add(await c.addCircle(ml.CircleOptions(
            geometry: g,
            circleRadius: 8,
            circleColor: '#7C3AED',
            circleStrokeColor: '#FFFFFF',
            circleStrokeWidth: 2.5,
          ), {'pin': pin.id}));
          _staticSymbols.add(await c.addSymbol(ml.SymbolOptions(
            geometry: g,
            textField: pin.text,
            textSize: 12,
            textOffset: const Offset(0, 1.5),
            textColor: '#4C1D95',
            textHaloColor: '#FFFFFF',
            textHaloWidth: 1.5,
            fontNames: const ['Noto Sans Regular'],
          ), {'pin': pin.id}));
        }
      }
      final seen = <String>{};
      for (final m in widget.b.members) {
        if (m.isMe) continue;
        final p = pos[m.id];
        if (p == null) continue;
        seen.add(m.id);
        final g = ml.LatLng(p.lat, p.lng);
        final stale = p.age > const Duration(minutes: 15);
        final icon = await _avatarImage(c, m.device);
        final label = '${m.name}${stale ? ' · ${ageText(p.age)}' : ''}';
        final old = _memberMarks[m.id];
        if (old != null && old.$4 == icon) {
          await c.updateCircle(old.$1, ml.CircleOptions(geometry: g, circleOpacity: stale ? 0.45 : 1));
          await c.updateSymbol(old.$2, ml.SymbolOptions(geometry: g, textField: label));
          if (old.$3 != null) await c.updateSymbol(old.$3!, ml.SymbolOptions(geometry: g, iconOpacity: stale ? 0.5 : 1));
          continue;
        }
        if (old != null) await _removeMember(c, old);
        final circle = await c.addCircle(ml.CircleOptions(
          geometry: g,
          circleRadius: 9,
          circleColor: _hex(avatarColor(m.name)),
          circleOpacity: stale ? 0.45 : 1,
          circleStrokeColor: '#FFFFFF',
          circleStrokeWidth: 2.5,
        ), {'m': m.id});
        final iconSym = icon == null
            ? null
            : await c.addSymbol(ml.SymbolOptions(geometry: g, iconImage: icon, iconSize: 0.42, iconOpacity: stale ? 0.5 : 1), {'m': m.id});
        final text = await c.addSymbol(ml.SymbolOptions(
          geometry: g,
          textField: label,
          textSize: 12,
          textOffset: const Offset(0, 1.5),
          textColor: '#1B1B1B',
          textHaloColor: '#FFFFFF',
          textHaloWidth: 1.5,
          fontNames: const ['Noto Sans Regular'],
        ), {'m': m.id});
        _memberMarks[m.id] = (circle, text, iconSym, icon);
      }
      for (final id in _memberMarks.keys.where((id) => !seen.contains(id)).toList()) {
        await _removeMember(c, _memberMarks.remove(id)!);
      }
    } catch (e) {
      debugPrint('map: $e');
    } finally {
      _drawing = false;
      if (_again) {
        _again = false;
        _draw();
      }
    }
  }

  Future<void> _removeMember(ml.MapLibreMapController c, (ml.Circle, ml.Symbol, ml.Symbol?, String?) m) async {
    await c.removeCircle(m.$1);
    await c.removeSymbol(m.$2);
    if (m.$3 != null) await c.removeSymbol(m.$3!);
  }

  /// Аватарка участника кружком — картинка для карты (null — нет фото, рисуем цветной кружок).
  Future<String?> _avatarImage(ml.MapLibreMapController c, String? device) async {
    final jpg = Avatars.of(device);
    if (jpg == null) return null;
    final name = 'av-$device-${jpg.length}';
    if (_images.contains(name)) return name;
    try {
      const s = 96.0;
      final codec = await ui.instantiateImageCodec(jpg, targetWidth: 96, targetHeight: 96);
      final fr = await codec.getNextFrame();
      final rec = ui.PictureRecorder();
      final cv = Canvas(rec);
      cv.drawCircle(const Offset(s / 2, s / 2), s / 2, Paint()..color = Colors.white);
      cv.save();
      cv.clipPath(Path()..addOval(const Rect.fromLTWH(6, 6, s - 12, s - 12)));
      cv.drawImageRect(fr.image, const Rect.fromLTWH(0, 0, 96, 96), const Rect.fromLTWH(6, 6, s - 12, s - 12), Paint());
      cv.restore();
      final img = await rec.endRecording().toImage(96, 96);
      final png = await img.toByteData(format: ui.ImageByteFormat.png);
      await c.addImage(name, png!.buffer.asUint8List());
      _images.add(name);
      return name;
    } catch (e) {
      debugPrint(trf('map: аватарка: {0}', [e]));
      return null;
    }
  }

  void _onTap(Map? d) {
    if (d == null) return;
    if (d['m'] is String) _memberSheet(d['m'] as String);
    if (d['meet'] != null) _meetingSheet();
    if (d['pin'] is String) _pinSheet(d['pin'] as String);
    if (d['photo'] is String) {
      final m = _photos.where((p) => p.id == d['photo']).firstOrNull;
      if (m != null) Navigator.push(context, MaterialPageRoute(builder: (_) => PhotoViewer(media: m, b: widget.b)));
    }
    if (d['plan'] is String) _planSheet(d['plan'] as String);
  }

  /// Тап по точке плана: время, «Открыть пункт», «Маршрут».
  void _planSheet(String id) {
    final it = _planPts.where((p) => p.id == id).firstOrNull;
    if (it == null) return;
    final (big, small) = planTimeLabels(it.when, _tz);
    showModalBottomSheet(
      context: context,
      showDragHandle: true,
      builder: (ctx) => SafeArea(
        child: Column(mainAxisSize: MainAxisSize.min, children: [
          ListTile(
            leading: const Icon(Icons.event_note, color: Color(0xFF2563EB)),
            title: Text(it.title, style: const TextStyle(fontWeight: FontWeight.w600)),
            subtitle: Text([DateFormat('EEE, d MMM', lang).format(_tz.dayOf(it.when)), big, if (small.isNotEmpty) small].join(' · ')),
          ),
          ListTile(
            leading: const Icon(Icons.open_in_new),
            title: Text(tr('Открыть пункт плана')),
            onTap: () {
              Navigator.pop(ctx);
              Navigator.push(context, MaterialPageRoute(builder: (_) => PlanItemScreen(b: widget.b, itemId: it.id, readOnly: _finished || !_staff)));
            },
          ),
          Padding(
            padding: const EdgeInsets.fromLTRB(16, 0, 16, 8),
            child: FilledButton.icon(
              style: FilledButton.styleFrom(minimumSize: const Size.fromHeight(46)),
              icon: const Icon(Icons.directions),
              label: Text(tr('Маршрут')),
              onPressed: () {
                Navigator.pop(ctx);
                showOpenIn(context, it.lat!, it.lng!, it.title);
              },
            ),
          ),
        ]),
      ),
    );
  }

  void _onMapCreated(ml.MapLibreMapController c) {
    _c = c;
    c.onCircleTapped.add((circle) => _onTap(circle.data));
    c.onSymbolTapped.add((sym) => _onTap(sym.data));
  }

  /// Долгое нажатие на карту: метка с комментарием или маршрут в навигаторе.
  void _longPress(ml.LatLng g) {
    showModalBottomSheet(
      context: context,
      showDragHandle: true,
      builder: (ctx) => SafeArea(
        child: Column(mainAxisSize: MainAxisSize.min, children: [
          ListTile(
            title: Text(tr('Это место'), style: TextStyle(fontWeight: FontWeight.w600)),
            subtitle: Text('${g.latitude.toStringAsFixed(5)}, ${g.longitude.toStringAsFixed(5)}'),
          ),
          ListTile(
            leading: const Icon(Icons.push_pin_outlined, color: Color(0xFF7C3AED)),
            title: Text(tr('Поставить метку для всех')),
            subtitle: Text(tr('«иду сюда», «хороший винный», «парковка»…')),
            onTap: () {
              Navigator.pop(ctx);
              _addPin(g);
            },
          ),
          if (widget.b.trip.isTrip && !_finished)
            ListTile(
              leading: const Icon(Icons.flag_outlined, color: Color(0xFFE53935)),
              title: Text(_staff ? tr('Сделать точкой сбора') : tr('Предложить место сбора гиду')),
              onTap: () {
                Navigator.pop(ctx);
                editMeeting(context, widget.b, lat: g.latitude, lng: g.longitude);
              },
            ),
          ListTile(
            leading: const Icon(Icons.directions),
            title: Text(tr('Маршрут сюда в навигаторе')),
            onTap: () {
              Navigator.pop(ctx);
              showOpenIn(context, g.latitude, g.longitude, tr('Точка на карте'));
            },
          ),
        ]),
      ),
    );
  }

  Future<void> _addPin(ml.LatLng g) async {
    final s = App.read(context);
    if (!s.features.check(context, 'map.pins')) return;
    if (_finished) {
      ScaffoldMessenger.of(context).showSnackBar(SnackBar(content: Text(tr('Поездка завершена — метки больше не ставятся'))));
      return;
    }
    final c = TextEditingController();
    final now = DateTime.now();
    final endOfDay = DateTime(now.year, now.month, now.day, 23, 59);
    final endOfTrip = DateTime(widget.b.trip.end.year, widget.b.trip.end.month, widget.b.trip.end.day, 23, 59);
    final lives = <(String, DateTime)>[
      (tr('1 час'), now.add(const Duration(hours: 1))),
      (tr('3 часа'), now.add(const Duration(hours: 3))),
      (tr('до конца дня'), endOfDay),
      if (widget.b.trip.isTrip && endOfTrip.isAfter(endOfDay)) (tr('до конца поездки'), endOfTrip),
    ];
    var life = 2; // по умолчанию — до конца дня
    final text = await showDialog<String>(
      context: context,
      builder: (ctx) => StatefulBuilder(
        builder: (ctx, setD) => AlertDialog(
          title: Text(tr('Метка на карте')),
          content: Column(mainAxisSize: MainAxisSize.min, crossAxisAlignment: CrossAxisAlignment.start, children: [
            TextField(
              controller: c,
              autofocus: true,
              maxLength: 80,
              textCapitalization: TextCapitalization.sentences,
              decoration: InputDecoration(hintText: tr('Комментарий')),
            ),
            Wrap(spacing: 6, children: [
              for (final q in [tr('Иду сюда'), tr('Хорошее место'), tr('Парковка'), tr('Вода'), tr('Осторожно')])
                ActionChip(label: Text(q), onPressed: () => setD(() => c.text = q)),
            ]),
            const SizedBox(height: 10),
            Text(tr('Сколько висит'), style: TextStyle(fontSize: 13)),
            Wrap(spacing: 6, children: [
              for (var i = 0; i < lives.length; i++)
                ChoiceChip(label: Text(lives[i].$1), selected: life == i, showCheckmark: false, onSelected: (_) => setD(() => life = i)),
            ]),
            if (_staff && widget.b.trip.isTrip) ...[
              const SizedBox(height: 6),
              Text(tr('Сбор для всех — это «Точка сбора»: у неё время и «кто на месте». Поставить её можно долгим нажатием на карту.'), style: const TextStyle(fontSize: 12)),
            ],
          ]),
          actions: [
            TextButton(onPressed: () => Navigator.pop(ctx), child: Text(tr('Отмена'))),
            FilledButton(onPressed: () => Navigator.pop(ctx, c.text), child: Text(tr('Поставить'))),
          ],
        ),
      ),
    );
    if (text == null) return;
    final me = widget.b.me;
    await s.repo.addPin(widget.b.trip.id,
        authorId: me?.id,
        authorName: me?.name ?? s.myName,
        lat: g.latitude,
        lng: g.longitude,
        text: text.trim().isEmpty ? tr('Метка') : text.trim(),
        until: lives[life].$2.millisecondsSinceEpoch);
  }

  void _pinSheet(String id) {
    final pin = _pins.where((p) => p.id == id).firstOrNull;
    if (pin == null) return;
    final s = App.read(context);
    final author = widget.b.member(pin.authorId);
    final me = _loc!.me;
    final dist = me == null ? null : distanceM(me.latitude, me.longitude, pin.lat, pin.lng);
    final until = pin.until == 0 ? null : DateTime.fromMillisecondsSinceEpoch(pin.until);
    showModalBottomSheet(
      context: context,
      showDragHandle: true,
      builder: (ctx) => SafeArea(
        child: Column(mainAxisSize: MainAxisSize.min, children: [
          ListTile(
            leading: const Icon(Icons.push_pin, color: Color(0xFF7C3AED)),
            title: Text(pin.text, style: const TextStyle(fontWeight: FontWeight.w600)),
            subtitle: Text([
              author?.name ?? '—',
              if (dist != null) distanceText(dist),
              ageText(DateTime.now().difference(pin.created)),
              if (until != null) trf('висит до {0}{1}:{2}', [until.day == DateTime.now().day ? '' : '${until.day}.${until.month.toString().padLeft(2, '0')} ', until.hour.toString().padLeft(2, '0'), until.minute.toString().padLeft(2, '0')]),
            ].join(' · ')),
          ),
          Padding(
            padding: const EdgeInsets.symmetric(horizontal: 16),
            child: FilledButton.icon(
              style: FilledButton.styleFrom(minimumSize: const Size.fromHeight(46)),
              icon: const Icon(Icons.directions),
              label: Text(tr('Маршрут в навигаторе')),
              onPressed: () {
                Navigator.pop(ctx);
                showOpenIn(context, pin.lat, pin.lng, pin.text);
              },
            ),
          ),
          if (!_finished && (_staff || (pin.authorId != null && pin.authorId == widget.b.me?.id)))
            ListTile(
              leading: const Icon(Icons.delete_outline),
              title: Text(tr('Убрать метку у всех')),
              subtitle: Text(tr('В «Важном» будет видно, кто убрал')),
              onTap: () async {
                Navigator.pop(ctx);
                final messenger = ScaffoldMessenger.of(context);
                final ok = await showDialog<bool>(
                  context: context,
                  builder: (c2) => AlertDialog(
                    title: Text(tr('Убрать метку?')),
                    content: Text(trf('«{0}» пропадёт у всех участников.', [pin.text])),
                    actions: [
                      TextButton(onPressed: () => Navigator.pop(c2, false), child: Text(tr('Отмена'))),
                      FilledButton(onPressed: () => Navigator.pop(c2, true), child: Text(tr('Убрать'))),
                    ],
                  ),
                );
                if (ok != true) return;
                await s.repo.deletePin(pin, byName: widget.b.me?.name ?? s.myName);
                messenger.showSnackBar(SnackBar(content: Text(tr('Метка убрана'))));
              },
            ),
          const SizedBox(height: 8),
        ]),
      ),
    );
  }

  void _onStyleLoaded() {
    _styleReady = true;
    // новый стиль — всё нарисованное пропало, рисуем заново
    _staticKey = '';
    _staticCircles.clear();
    _staticSymbols.clear();
    _memberMarks.clear();
    _images.clear();
    _draw();
    _centerOnPlan();
  }

  ml.CameraPosition _initial() {
    final t = widget.b.trip;
    final me = _loc?.me;
    if (t.meetingLat != null) return ml.CameraPosition(target: ml.LatLng(t.meetingLat!, t.meetingLng!), zoom: 14);
    if (me != null) return ml.CameraPosition(target: ml.LatLng(me.latitude, me.longitude), zoom: 14);
    // ни сбора, ни своего места: на план или трек поездки, иначе — карта мира
    if (_planPts.isNotEmpty) return ml.CameraPosition(target: ml.LatLng(_planPts.first.lat!, _planPts.first.lng!), zoom: 11);
    if (_tracks.isNotEmpty && _tracks.first.isNotEmpty) return ml.CameraPosition(target: _tracks.first.first, zoom: 11);
    return const ml.CameraPosition(target: ml.LatLng(30, 15), zoom: 1.5);
  }

  void _moveTo(double lat, double lng, [double zoom = 15]) =>
      _c?.animateCamera(ml.CameraUpdate.newLatLngZoom(ml.LatLng(lat, lng), zoom));

  // ---------------- листы ----------------

  void _memberSheet(String memberId) {
    final m = widget.b.member(memberId);
    final p = _loc!.positions(widget.b.trip.id)[memberId];
    if (m == null || p == null) return;
    final me = _loc!.me;
    final dist = me == null ? null : distanceM(me.latitude, me.longitude, p.lat, p.lng);
    showModalBottomSheet(
      context: context,
      showDragHandle: true,
      builder: (ctx) => SafeArea(
        child: Column(mainAxisSize: MainAxisSize.min, children: [
          ListTile(
            leading: Avatar(m.name, size: 44, device: m.device),
            title: Text(m.name, style: const TextStyle(fontWeight: FontWeight.w600)),
            subtitle: Text([
              if (dist != null) '${distanceText(dist)} ${directionWord(me!.latitude, me.longitude, p.lat, p.lng)}',
              ageText(p.age),
              if (p.battery != null && p.battery! >= 0) trf('батарея {0}%', [p.battery]),
              if (p.acc > 30) trf('точность ±{0} м', [p.acc.round()]),
            ].join(' · ')),
          ),
          ListTile(
            leading: const Icon(Icons.explore_outlined),
            title: Text(tr('Найти: стрелка и расстояние')),
            subtitle: Text(tr('Работает и без интернета')),
            onTap: () {
              Navigator.pop(ctx);
              Navigator.push(context, MaterialPageRoute(builder: (_) => FindScreen(tripId: widget.b.trip.id, memberId: m.id, name: m.name, device: m.device)));
            },
          ),
          ListTile(
            leading: const Icon(Icons.center_focus_strong),
            title: Text(tr('Показать на карте')),
            onTap: () {
              Navigator.pop(ctx);
              _moveTo(p.lat, p.lng, 16);
            },
          ),
          Padding(
            padding: const EdgeInsets.symmetric(horizontal: 16),
            child: FilledButton.icon(
              style: FilledButton.styleFrom(minimumSize: const Size.fromHeight(46)),
              icon: const Icon(Icons.directions),
              label: Text(trf('Маршрут к {0}', [m.name])),
              onPressed: () {
                Navigator.pop(ctx);
                showOpenIn(context, p.lat, p.lng, m.name);
              },
            ),
          ),
          if (m.device != null)
            ListTile(
              leading: const Icon(Icons.call_outlined),
              title: Text(tr('Позвонить лично')),
              onTap: () {
                Navigator.pop(ctx);
                openDirect(context, viaTripId: widget.b.trip.id, memberId: m.id, call: true);
              },
            ),
        ]),
      ),
    );
  }

  void _meetingSheet() {
    final t = widget.b.trip;
    if (t.meetingLat == null) return;
    final me = _loc!.me;
    final dist = me == null ? null : distanceM(me.latitude, me.longitude, t.meetingLat!, t.meetingLng!);
    final names = [for (final m in widget.b.members) if (_arrived.contains(m.id)) m.name];
    final myArrived = widget.b.me != null && _arrived.contains(widget.b.me!.id);
    showModalBottomSheet(
      context: context,
      showDragHandle: true,
      builder: (ctx) => SafeArea(
        child: Column(mainAxisSize: MainAxisSize.min, children: [
          ListTile(
            leading: const Icon(Icons.flag, color: Color(0xFFE53935)),
            title: Text(t.meetingText ?? tr('Точка сбора'), style: const TextStyle(fontWeight: FontWeight.w600)),
            subtitle: Text([
              if (t.meetingTime != null) trf('в {0}', [meetingWhenLabel(t, _tz)]),
              if (t.meetingUntil > 0)
                trf('висит до {0}:{1}', [DateTime.fromMillisecondsSinceEpoch(t.meetingUntil).hour.toString().padLeft(2, '0'), DateTime.fromMillisecondsSinceEpoch(t.meetingUntil).minute.toString().padLeft(2, '0')]),
              if (dist != null) trf('до неё {0}', [distanceText(dist)]),
              names.isEmpty ? tr('пока никто не на месте') : trf('на месте: {0}', [names.join(', ')]),
            ].join(' · ')),
          ),
          if (!myArrived && !_finished)
            ListTile(
              leading: const Icon(Icons.where_to_vote_outlined),
              title: Text(tr('Я на месте')),
              subtitle: Text(tr('Отмечается само, когда вы в 10 м от точки')),
              onTap: () {
                Navigator.pop(ctx);
                _arriveHere();
              },
            ),
          if (!_finished)
            ListTile(
              leading: const Icon(Icons.edit_location_alt_outlined),
              title: Text(_staff ? tr('Изменить или снять точку сбора') : tr('Предложить другое место сбора гиду')),
              onTap: () {
                Navigator.pop(ctx);
                editMeeting(context, widget.b);
              },
            ),
          Padding(
            padding: const EdgeInsets.fromLTRB(16, 0, 16, 8),
            child: FilledButton.icon(
              style: FilledButton.styleFrom(minimumSize: const Size.fromHeight(46)),
              icon: const Icon(Icons.directions),
              label: Text(tr('Маршрут к точке сбора')),
              onPressed: () {
                Navigator.pop(ctx);
                showOpenIn(context, t.meetingLat!, t.meetingLng!, t.meetingText ?? tr('Точка сбора'));
              },
            ),
          ),
        ]),
      ),
    );
  }

  /// «Я на месте» вручную: дальше 200 м от точки — сначала спрашиваем.
  Future<void> _arriveHere() async {
    final t = widget.b.trip;
    final me = _loc!.me;
    if (t.meetingLat == null) return;
    final d = me == null ? null : distanceM(me.latitude, me.longitude, t.meetingLat!, t.meetingLng!);
    if (d == null || d > 200) {
      final ok = await showDialog<bool>(
        context: context,
        builder: (ctx) => AlertDialog(
          title: Text(tr('Отметиться всё равно?')),
          content: Text(d == null ? tr('Ваше место неизвестно — мы не можем проверить, что вы у точки сбора.') : trf('До точки сбора около {0}. Остальные увидят, что вы на месте.', [distanceText(d)])),
          actions: [
            TextButton(onPressed: () => Navigator.pop(ctx, false), child: Text(tr('Нет'))),
            FilledButton(onPressed: () => Navigator.pop(ctx, true), child: Text(tr('Отметиться'))),
          ],
        ),
      );
      if (ok != true) return;
    }
    await App.read(context).location.markArrived(widget.b);
  }

  String _mode = 'always';

  void _visibilitySheet() {
    final s = App.read(context);
    final t = widget.b.trip;
    final child = widget.b.me?.isChild ?? false;
    showModalBottomSheet(
      context: context,
      showDragHandle: true,
      isScrollControlled: true,
      builder: (ctx) => SafeArea(
        child: SingleChildScrollView(
          child: Column(mainAxisSize: MainAxisSize.min, children: [
            ListTile(title: Text(tr('Моё место в этой поездке'), style: TextStyle(fontWeight: FontWeight.w600))),
            if (child)
              ListTile(leading: Icon(Icons.child_care), title: Text(tr('Детский режим: место видно всегда, менять его может только родитель')))
            else
              for (final (m, title, sub) in [
                ('always', tr('Всегда'), tr('Свои видят, где вы, пока идёт поездка')),
                ('ask', tr('По запросу'), tr('Только когда кто-то спросит «Где ты?» и вы согласитесь')),
                ('off', tr('Выключено'), tr('Никто не видит')),
              ])
                ListTile(
                  leading: Icon(_mode == m ? Icons.radio_button_checked : Icons.radio_button_unchecked, color: Theme.of(ctx).colorScheme.primary),
                  title: Text(title),
                  subtitle: Text(sub),
                  onTap: () {
                    Navigator.pop(ctx);
                    s.location.setMode(t.id, m);
                    _loadState();
                  },
                ),
            const Divider(),
            ListTile(title: Text(tr('Невидимка во всех поездках'))),
            if (!child) ...[
              for (final (label, d) in [
                (tr('на 1 час'), const Duration(hours: 1)),
                (tr('на 2 часа'), const Duration(hours: 2)),
                (tr('на 4 часа'), const Duration(hours: 4)),
                (tr('на 8 часов'), const Duration(hours: 8)),
              ])
                ListTile(
                  dense: true,
                  leading: const Icon(Icons.visibility_off_outlined),
                  title: Text(label),
                  onTap: () {
                    Navigator.pop(ctx);
                    s.location.hideFor(d);
                    _loadState();
                  },
                ),
              ListTile(
                dense: true,
                leading: const Icon(Icons.bedtime_outlined),
                title: Text(tr('до утра (8:00)')),
                onTap: () {
                  Navigator.pop(ctx);
                  final now = DateTime.now();
                  var morning = DateTime(now.year, now.month, now.day, 8);
                  if (!morning.isAfter(now)) morning = morning.add(const Duration(days: 1));
                  s.location.hideUntil(morning);
                  _loadState();
                },
              ),
              ListTile(
                dense: true,
                leading: const Icon(Icons.schedule),
                title: Text(tr('до своего времени…')),
                onTap: () async {
                  Navigator.pop(ctx);
                  final tm = await showTimePicker(context: context, initialTime: TimeOfDay.fromDateTime(DateTime.now().add(const Duration(hours: 3))));
                  if (tm == null) return;
                  final now = DateTime.now();
                  var until = DateTime(now.year, now.month, now.day, tm.hour, tm.minute);
                  if (!until.isAfter(now)) until = until.add(const Duration(days: 1));
                  await s.location.hideUntil(until);
                  _loadState();
                },
              ),
            ],
            if (_hidden != null)
              ListTile(
                leading: const Icon(Icons.visibility_outlined),
                title: Text(trf('Снять невидимку (до {0}:{1})', [_hidden!.hour.toString().padLeft(2, '0'), _hidden!.minute.toString().padLeft(2, '0')])),
                onTap: () {
                  Navigator.pop(ctx);
                  s.location.hideFor(null);
                  _loadState();
                },
              ),
            ListTile(
              dense: true,
              title: Text(tr('SOS работает всегда, даже в невидимке.'), style: TextStyle(fontSize: 12)),
            ),
          ]),
        ),
      ),
    );
  }

  // ---------------- экран ----------------

  @override
  Widget build(BuildContext context) {
    super.build(context);
    final cs = Theme.of(context).colorScheme;
    final s = App.of(context);
    final t = widget.b.trip;
    final loc = s.location;
    final pos = loc.positions(t.id);
    final me = loc.me;
    // в ленте все участники: у кого места нет (невидимка, «по запросу») — карточка «Где ты?»
    final others = [
      for (final m in widget.b.members)
        if (!m.isMe) m,
    ];
    others.sort((a, b) {
      final pa = pos[a.id], pb = pos[b.id];
      if (pa == null || pb == null) return pa == null && pb == null ? 0 : (pa == null ? 1 : -1);
      return me == null ? 0 : distanceM(me.latitude, me.longitude, pa.lat, pa.lng).compareTo(distanceM(me.latitude, me.longitude, pb.lat, pb.lng));
    });
    final visible = _sharing && _hidden == null;
    return Stack(children: [
      ml.MapLibreMap(
        styleString: mapStyle,
        initialCameraPosition: _initial(),
        onMapCreated: _onMapCreated,
        onStyleLoadedCallback: _onStyleLoaded,
        onMapLongClick: (_, g) => _longPress(g),
        myLocationEnabled: loc.permission,
        compassEnabled: true,
        attributionButtonPosition: ml.AttributionButtonPosition.bottomLeft,
        gestureRecognizers: <Factory<OneSequenceGestureRecognizer>>{
          Factory<OneSequenceGestureRecognizer>(() => EagerGestureRecognizer()),
        },
      ),
      Positioned(
        top: 10,
        left: 10,
        right: 10,
        child: Row(children: [
          ActionChip(
            avatar: Icon(visible ? Icons.visibility_outlined : Icons.visibility_off_outlined, size: 18),
            label: Text(visible ? tr('Вас видят свои') : (_hidden != null ? tr('Невидимка') : (_mode == 'ask' ? tr('По запросу') : tr('Вас не видно')))),
            onPressed: _visibilitySheet,
          ),
          if (_planPts.isNotEmpty) ...[
            const SizedBox(width: 6),
            ActionChip(
              avatar: const Icon(Icons.event_note, size: 18),
              label: Text(_planToday ? tr('План: сегодня') : tr('План: все дни')),
              onPressed: () {
                setState(() => _planToday = !_planToday);
                _scheduleDraw();
              },
            ),
          ],
          const Spacer(),
          ListenableBuilder(
            listenable: s.offlineMaps,
            builder: (context, _) {
              final p = s.offlineMaps.progress;
              if (p == null) return const SizedBox.shrink();
              return Chip(
                avatar: SizedBox(width: 16, height: 16, child: CircularProgressIndicator(strokeWidth: 2, value: p == 0 ? null : p)),
                label: Text(trf('Карта вокруг {0}%', [(p * 100).round()])),
              );
            },
          ),
        ]),
      ),
      Positioned(
        right: 12,
        bottom: 150,
        child: Column(children: [
          if (me != null)
            FloatingActionButton.small(
              heroTag: 'map-me',
              tooltip: tr('Где я'),
              onPressed: () => _moveTo(me.latitude, me.longitude),
              child: const Icon(Icons.my_location),
            ),
          if (t.meetingLat != null) ...[
            const SizedBox(height: 8),
            FloatingActionButton.small(
              heroTag: 'map-meet',
              tooltip: tr('Точка сбора'),
              onPressed: () {
                _moveTo(t.meetingLat!, t.meetingLng!);
                _meetingSheet();
              },
              child: const Icon(Icons.flag_outlined),
            ),
            const SizedBox(height: 8),
            FloatingActionButton.extended(
              heroTag: 'map-route',
              onPressed: () => showOpenIn(context, t.meetingLat!, t.meetingLng!, t.meetingText ?? tr('Точка сбора')),
              icon: const Icon(Icons.directions),
              label: Text(tr('Маршрут')),
            ),
          ],
        ]),
      ),
      Positioned(
        left: 12,
        right: 12,
        bottom: 16,
        child: Material(
          color: cs.surface,
          elevation: 3,
          borderRadius: BorderRadius.circular(16),
          child: SizedBox(
            height: 112,
            child: others.isEmpty && _pins.isEmpty
                ? Center(
                    child: Padding(
                      padding: const EdgeInsets.all(16),
                      child: Text(
                        loc.permission
                            ? tr('Здесь появятся участники, когда их телефоны рядом или в интернете. Долгое нажатие на карту — метка или маршрут')
                            : tr('Разрешите доступ к геопозиции, чтобы видеть себя и своих'),
                        textAlign: TextAlign.center,
                        style: TextStyle(color: cs.onSurfaceVariant),
                      ),
                    ),
                  )
                : ListView(
                    scrollDirection: Axis.horizontal,
                    padding: const EdgeInsets.all(10),
                    children: [
                      for (final m in others) _memberCard(m, pos[m.id], cs),
                      for (final p in _pins) _pinCard(p, cs),
                    ],
                  ),
          ),
        ),
      ),
    ]);
  }

  Widget _pinCard(MapPin p, ColorScheme cs) {
    final myLoc = _loc!.me;
    final dist = myLoc == null ? null : distanceM(myLoc.latitude, myLoc.longitude, p.lat, p.lng);
    return GestureDetector(
      onTap: () {
        _moveTo(p.lat, p.lng, 16);
        _pinSheet(p.id);
      },
      child: Container(
        width: 120,
        margin: const EdgeInsets.only(right: 8),
        padding: const EdgeInsets.all(8),
        decoration: BoxDecoration(color: cs.surfaceContainerHighest, borderRadius: BorderRadius.circular(12)),
        child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
          Row(children: [
            const Icon(Icons.push_pin, size: 18, color: Color(0xFF7C3AED)),
            const SizedBox(width: 4),
            Expanded(child: Text(p.text, maxLines: 2, overflow: TextOverflow.ellipsis, style: const TextStyle(fontWeight: FontWeight.w600, fontSize: 13))),
          ]),
          const Spacer(),
          Row(children: [
            if (dist != null) Expanded(child: Text(distanceText(dist), style: const TextStyle(fontSize: 14, fontWeight: FontWeight.w600))) else const Spacer(),
            InkWell(onTap: () => showOpenIn(context, p.lat, p.lng, p.text), child: Icon(Icons.directions, color: cs.primary)),
          ]),
        ]),
      ),
    );
  }

  Widget _memberCard(Member m, MemberPos? p, ColorScheme cs) {
    final myLoc = _loc!.me;
    if (p == null) {
      return Container(
        width: 120,
        margin: const EdgeInsets.only(right: 8),
        padding: const EdgeInsets.all(8),
        decoration: BoxDecoration(color: cs.surfaceContainerHighest, borderRadius: BorderRadius.circular(12)),
        child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
          Row(children: [
            Avatar(m.name, size: 26, device: m.device),
            const SizedBox(width: 6),
            Expanded(child: Text(m.name, maxLines: 1, overflow: TextOverflow.ellipsis, style: const TextStyle(fontWeight: FontWeight.w600))),
          ]),
          const Spacer(),
          Text(tr('места нет'), style: TextStyle(fontSize: 12, color: cs.onSurfaceVariant)),
          if (m.device != null)
            InkWell(
              onTap: () async {
                final s = App.read(context);
                await s.repo.askWhere(widget.b.trip.id, m.id, widget.b.me?.name ?? s.myName);
                if (mounted) ScaffoldMessenger.of(context).showSnackBar(SnackBar(content: Text(trf('Спросили {0}, где он(а). Ответ появится на карте и в чате', [m.name]))));
              },
              child: Padding(
                padding: const EdgeInsets.symmetric(vertical: 4),
                child: Text(tr('Где ты?'), style: TextStyle(fontWeight: FontWeight.w600, color: cs.primary)),
              ),
            ),
        ]),
      );
    }
    final dist = myLoc == null ? null : distanceM(myLoc.latitude, myLoc.longitude, p.lat, p.lng);
    return GestureDetector(
      onTap: () {
        _moveTo(p.lat, p.lng, 16);
        _memberSheet(m.id);
      },
      child: Container(
        width: 120,
        margin: const EdgeInsets.only(right: 8),
        padding: const EdgeInsets.all(8),
        decoration: BoxDecoration(color: cs.surfaceContainerHighest, borderRadius: BorderRadius.circular(12)),
        child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
          Row(children: [
            Avatar(m.name, size: 26, device: m.device),
            const SizedBox(width: 6),
            Expanded(child: Text(m.name, maxLines: 1, overflow: TextOverflow.ellipsis, style: const TextStyle(fontWeight: FontWeight.w600))),
          ]),
          const Spacer(),
          Row(children: [
            Expanded(
              child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
                if (dist != null) Text(distanceText(dist), style: const TextStyle(fontSize: 15, fontWeight: FontWeight.w600)),
                Text(ageText(p.age), style: TextStyle(fontSize: 12, color: cs.onSurfaceVariant)),
              ]),
            ),
            InkWell(onTap: () => showOpenIn(context, p.lat, p.lng, m.name), child: Icon(Icons.directions, color: cs.primary)),
          ]),
          if (_arrived.contains(m.id)) Text(tr('на месте'), style: TextStyle(fontSize: 12, color: cs.primary)),
        ]),
      ),
    );
  }
}
