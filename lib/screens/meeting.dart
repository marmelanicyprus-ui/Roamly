import 'package:flutter/foundation.dart';
import 'package:flutter/gestures.dart';
import 'package:flutter/material.dart';
import 'package:geolocator/geolocator.dart';
import 'package:intl/intl.dart';
import 'package:latlong2/latlong.dart';
import 'package:maplibre_gl/maplibre_gl.dart' as ml;
import 'package:roamly/i18n.dart';
import 'package:url_launcher/url_launcher.dart';

import '../app_state.dart';
import '../data.dart';
import '../geo/offline_maps.dart' show mapStyle;
import '../org/org.dart' show TripTz, tripMoment, hhmm, meetingMoment;
import '../share/suggest.dart' show suggestMeeting;

Future<LatLng?> myLocation(BuildContext context) async {
  try {
    if (!await Geolocator.isLocationServiceEnabled()) return null;
    var perm = await Geolocator.checkPermission();
    if (perm == LocationPermission.denied) perm = await Geolocator.requestPermission();
    if (perm == LocationPermission.denied || perm == LocationPermission.deniedForever) return null;
    final last = await Geolocator.getLastKnownPosition();
    try {
      final p = await Geolocator.getCurrentPosition(
        locationSettings: const LocationSettings(accuracy: LocationAccuracy.high),
      ).timeout(const Duration(seconds: 8));
      return LatLng(p.latitude, p.longitude);
    } catch (_) {
      return last == null ? null : LatLng(last.latitude, last.longitude);
    }
  } catch (_) {
    return null;
  }
}

/// Открыть точку в навигаторе (Google Карты или другое приложение карт).
Future<void> openInMaps(double lat, double lng, String label) async {
  final geo = Uri.parse('geo:$lat,$lng?q=$lat,$lng(${Uri.encodeComponent(label)})');
  if (!await launchUrl(geo, mode: LaunchMode.externalApplication)) {
    await launchUrl(Uri.parse('https://www.google.com/maps/search/?api=1&query=$lat,$lng'), mode: LaunchMode.externalApplication);
  }
}

/// Когда сбор (момент): дата не хранится отдельно — её дают «висит до» и «ЧЧ:ММ» (сбор ≤ 24 ч до конца срока).
/// «ЧЧ:ММ» сбора — в поясе поездки [tz] (пояс неизвестен — по часам телефона) [Решено 05.12.2026].
DateTime? meetingAt(Trip t, [TripTz tz = const TripTz()]) {
  final c = meetingMoment(t, tz);
  return c == null ? null : DateTime.fromMillisecondsSinceEpoch(c);
}

/// «Часы на стене» в поясе поездки как обычный DateTime (для выбора дня и времени).
DateTime tripWallClock(TripTz tz, DateTime m) {
  final s = tz.shown(m);
  return DateTime(s.year, s.month, s.day, s.hour, s.minute);
}

/// «09:00», «завтра 09:00», «чт, 12 июн 09:00» — время сбора с днём, если он не сегодня.
String meetingWhenLabel(Trip t, [TripTz tz = const TripTz()]) {
  final at = meetingAt(t, tz);
  if (at == null) return t.meetingTime ?? '';
  return dayTimeLabel(at, tz);
}

/// «09:00» / «завтра 09:00» / «вчера 09:00» / «чт, 12 июн 09:00».
String dayTimeLabel(DateTime moment, [TripTz tz = const TripTz()]) {
  final at = tripWallClock(tz, moment), now = tripWallClock(tz, DateTime.now());
  final d = DateTime(at.year, at.month, at.day).difference(DateTime(now.year, now.month, now.day)).inDays;
  final hm = hhmm(at);
  return switch (d) {
    0 => hm,
    1 => trf('завтра {0}', [hm]),
    -1 => trf('вчера {0}', [hm]),
    _ => '${DateFormat('EEE, d MMM', lang).format(at)} $hm',
  };
}

const _defaultCenter = LatLng(30, 15); // ни места, ни подсказки — карта мира

/// Экран выбора точки: тап по карте ставит метку. Карта MapLibre — работает и без интернета
/// там, где карта уже скачана (вокруг телефона, точки сбора, вдоль маршрута поездки).
class MapPickerScreen extends StatefulWidget {
  const MapPickerScreen({super.key, this.initial, this.title, this.hint, this.center});
  final LatLng? initial;

  /// Заголовок экрана (по умолчанию — «Место на карте»).
  final String? title;

  /// Подсказка сверху, пока точка не выбрана.
  final String? hint;

  /// Где открыть карту, если нет [initial] и геопозиции (например, первая точка плана поездки).
  final LatLng? center;
  @override
  State<MapPickerScreen> createState() => _MapPickerScreenState();
}

class _MapPickerScreenState extends State<MapPickerScreen> {
  ml.MapLibreMapController? _c;
  bool _ready = false;
  ml.Circle? _mark;
  LatLng? _point;
  LatLng? _me;

  @override
  void initState() {
    super.initState();
    _point = widget.initial;
    final known = App.read(context).location.me;
    if (known != null) _me = LatLng(known.latitude, known.longitude);
    WidgetsBinding.instance.addPostFrameCallback((_) async {
      final me = await myLocation(context);
      if (!mounted || me == null) return;
      setState(() => _me = me);
      if (widget.initial == null && widget.center == null) _move(me, 15);
    });
  }

  void _move(LatLng p, double zoom) => _c?.animateCamera(ml.CameraUpdate.newLatLngZoom(ml.LatLng(p.latitude, p.longitude), zoom));

  Future<void> _set(LatLng p) async {
    setState(() => _point = p);
    await _draw();
  }

  Future<void> _draw() async {
    final c = _c;
    if (c == null || !_ready) return;
    try {
      if (_mark != null) await c.removeCircle(_mark!);
      _mark = null;
      final p = _point;
      if (p == null) return;
      _mark = await c.addCircle(ml.CircleOptions(
        geometry: ml.LatLng(p.latitude, p.longitude),
        circleRadius: 11,
        circleColor: '#E53935',
        circleStrokeColor: '#FFFFFF',
        circleStrokeWidth: 3,
      ));
    } catch (e) {
      debugPrint('picker: $e');
    }
  }

  @override
  Widget build(BuildContext context) {
    final cs = Theme.of(context).colorScheme;
    final start = widget.initial ?? widget.center ?? _me;
    return Scaffold(
      appBar: AppBar(title: Text(widget.title ?? tr('Место на карте'))),
      body: Stack(children: [
        ml.MapLibreMap(
          styleString: mapStyle,
          initialCameraPosition: ml.CameraPosition(
            target: ml.LatLng((start ?? _defaultCenter).latitude, (start ?? _defaultCenter).longitude),
            zoom: widget.initial != null ? 16 : (start != null ? 13 : 2),
          ),
          onMapCreated: (c) => _c = c,
          onStyleLoadedCallback: () {
            _ready = true;
            _mark = null;
            _draw();
          },
          onMapClick: (_, g) => _set(LatLng(g.latitude, g.longitude)),
          myLocationEnabled: App.read(context).location.permission,
          compassEnabled: true,
          attributionButtonPosition: ml.AttributionButtonPosition.bottomLeft,
          gestureRecognizers: <Factory<OneSequenceGestureRecognizer>>{
            Factory<OneSequenceGestureRecognizer>(() => EagerGestureRecognizer()),
          },
        ),
        Positioned(
          left: 16,
          right: 16,
          top: 12,
          child: Material(
            color: cs.surface,
            elevation: 2,
            borderRadius: BorderRadius.circular(12),
            child: Padding(
              padding: const EdgeInsets.all(12),
              child: Text(
                _point == null ? (widget.hint ?? tr('Нажмите на карту, чтобы отметить место')) : tr('Точка выбрана. Можно нажать в другом месте, чтобы передвинуть.'),
                style: const TextStyle(fontSize: 14),
              ),
            ),
          ),
        ),
        Positioned(
          right: 16,
          bottom: 100,
          child: FloatingActionButton.small(
            heroTag: 'myLoc',
            tooltip: tr('Где я'),
            onPressed: () async {
              final me = _me ?? await myLocation(context);
              if (me == null) {
                if (mounted) ScaffoldMessenger.of(context).showSnackBar(SnackBar(content: Text(tr('Нет доступа к геопозиции'))));
                return;
              }
              setState(() => _me = me);
              _move(me, 16);
            },
            child: const Icon(Icons.my_location),
          ),
        ),
      ]),
      bottomNavigationBar: SafeArea(
        child: Padding(
          padding: const EdgeInsets.fromLTRB(16, 8, 16, 12),
          child: Row(children: [
            if (_me != null)
              Expanded(
                child: OutlinedButton(
                  style: OutlinedButton.styleFrom(minimumSize: const Size.fromHeight(50)),
                  onPressed: () {
                    _set(_me!);
                    _move(_me!, 16);
                  },
                  child: Text(tr('Я здесь')),
                ),
              ),
            if (_me != null) const SizedBox(width: 8),
            Expanded(
              flex: 2,
              child: FilledButton(
                style: FilledButton.styleFrom(minimumSize: const Size.fromHeight(50)),
                onPressed: _point == null ? null : () => Navigator.pop(context, _point),
                child: Text(tr('Готово')),
              ),
            ),
          ]),
        ),
      ),
    );
  }
}

/// Диалог точки сбора: название, день и время, метка на карте.
/// Гид и помощники ставят точку у всех; участник — предлагает её гиду (сообщение во «Важное»).
/// [text], [hm], [at], [lat], [lng] — заполнить заранее (например, из предложения участника).
Future<void> editMeeting(BuildContext context, TripBundle b, {String? text, String? hm, int? at, double? lat, double? lng}) async {
  final s = App.read(context);
  final repo = s.repo;
  final staff = !b.trip.isTrip || await repo.isPrivileged(b.trip.id);
  if (!context.mounted) return;
  final t = b.trip;
  final place = TextEditingController(text: text ?? t.meetingText ?? '');
  // день и время выбираются в поясе поездки
  final tz = await s.org.tripTz(t.id);
  if (!context.mounted) return;
  DateTime wallNow() => tripWallClock(tz, DateTime.now());
  final now = wallNow();
  final today = DateTime(now.year, now.month, now.day);
  // день и время: из подсказки, из текущей точки сбора или «через час»
  DateTime when;
  if (at != null && at > 0) {
    when = tripWallClock(tz, DateTime.fromMillisecondsSinceEpoch(at));
  } else if (hm != null && hm.contains(':')) {
    final p = hm.split(':');
    when = DateTime(now.year, now.month, now.day, int.tryParse(p[0]) ?? 9, int.tryParse(p[1]) ?? 0);
    if (when.isBefore(now)) when = when.add(const Duration(days: 1));
  } else {
    when = (text == null && meetingAt(t, tz) != null ? tripWallClock(tz, meetingAt(t, tz)!) : null) ?? DateTime(now.year, now.month, now.day, now.hour + 1);
  }
  var day = DateTime(when.year, when.month, when.day);
  var time = TimeOfDay(hour: when.hour, minute: when.minute);
  LatLng? point = lat != null && lng != null ? LatLng(lat, lng) : (text == null && t.meetingLat != null ? LatLng(t.meetingLat!, t.meetingLng!) : null);
  var hours = 1.0; // сколько точка живёт после времени сбора [Решено: по умолчанию 1 час]
  DateTime moment() => DateTime(day.year, day.month, day.day, time.hour, time.minute);
  final ok = await showDialog<String>(
    context: context,
    builder: (ctx) => StatefulBuilder(builder: (ctx, setD) {
      final past = moment().isBefore(wallNow());
      return AlertDialog(
        title: Text(staff ? tr('Точка сбора') : tr('Предложить точку сбора')),
        content: SingleChildScrollView(
          child: Column(mainAxisSize: MainAxisSize.min, crossAxisAlignment: CrossAxisAlignment.stretch, children: [
            if (!staff)
              Padding(
                padding: const EdgeInsets.only(bottom: 8),
                child: Text(tr('Точку сбора ставят гид и помощники. Ваше предложение придёт им во «Важное» — они поставят её в одно нажатие.'),
                    style: const TextStyle(fontSize: 12)),
              ),
            TextField(controller: place, autofocus: point == null, decoration: InputDecoration(labelText: tr('Где (например, марина, причал C)'))),
            const SizedBox(height: 12),
            Wrap(spacing: 6, children: [
              for (final (label, d) in [(tr('Сегодня'), today), (tr('Завтра'), today.add(const Duration(days: 1)))])
                ChoiceChip(label: Text(label), selected: day == d, showCheckmark: false, onSelected: (_) => setD(() => day = d)),
              ActionChip(
                avatar: const Icon(Icons.event, size: 18),
                label: Text(day == today || day == today.add(const Duration(days: 1)) ? tr('Другой день') : DateFormat('d MMM', lang).format(day)),
                onPressed: () async {
                  final v = await showDatePicker(context: ctx, firstDate: today, lastDate: today.add(const Duration(days: 365)), initialDate: day.isBefore(today) ? today : day);
                  if (v != null) setD(() => day = v);
                },
              ),
            ]),
            OutlinedButton.icon(
              icon: const Icon(Icons.schedule),
              label: Text(trf('Когда: {0}', [time.format(ctx)])),
              onPressed: () async {
                final v = await showTimePicker(context: ctx, initialTime: time);
                if (v == null) return;
                setD(() {
                  time = v;
                  // время сегодня уже прошло — значит, завтра (сбор «на рассвете», поставленный вечером)
                  if (day == today && moment().isBefore(wallNow())) day = today.add(const Duration(days: 1));
                });
              },
            ),
            if (past) Text(tr('Это время уже прошло'), style: TextStyle(fontSize: 12, color: Theme.of(ctx).colorScheme.error)),
            if (staff) ...[
              const SizedBox(height: 10),
              Text(tr('Сколько висит после времени сбора'), style: const TextStyle(fontSize: 13)),
              Wrap(spacing: 6, children: [
                for (final (label, h) in [(tr('30 мин'), 0.5), (tr('1 час'), 1.0), (tr('2 часа'), 2.0), (tr('3 часа'), 3.0)])
                  ChoiceChip(label: Text(label), selected: hours == h, showCheckmark: false, onSelected: (_) => setD(() => hours = h)),
              ]),
              Text(tr('Пропадёт раньше, если все уже на месте.'), style: const TextStyle(fontSize: 12)),
            ],
            const SizedBox(height: 8),
            OutlinedButton.icon(
              icon: Icon(point == null ? Icons.add_location_alt_outlined : Icons.check_circle_outline),
              label: Text(point == null ? tr('Отметить на карте') : trf('На карте: {0}, {1}', [point!.latitude.toStringAsFixed(4), point!.longitude.toStringAsFixed(4)])),
              onPressed: () async {
                final p = await Navigator.push<LatLng>(
                    ctx,
                    MaterialPageRoute(
                        builder: (_) => MapPickerScreen(
                              initial: point,
                              title: tr('Точка сбора на карте'),
                              hint: tr('Нажмите на карту, чтобы поставить точку сбора'),
                              center: t.meetingLat == null ? null : LatLng(t.meetingLat!, t.meetingLng!),
                            )));
                if (p != null) setD(() => point = p);
              },
            ),
          ]),
        ),
        actions: [
          if (staff && t.meetingText != null && text == null)
            TextButton(onPressed: () => Navigator.pop(ctx, 'clear'), child: Text(tr('Снять'), style: TextStyle(color: Theme.of(ctx).colorScheme.error))),
          TextButton(onPressed: () => Navigator.pop(ctx), child: Text(tr('Отмена'))),
          // на прошедшее время точку не ставим: она истекла бы сразу и молча
          FilledButton(onPressed: past ? null : () => Navigator.pop(ctx, 'ok'), child: Text(staff ? tr('Закрепить') : tr('Предложить'))),
        ],
      );
    }),
  );
  // контроллер живёт до конца закрытия диалога (поле ещё на экране во время анимации)
  final placeText = place.text;
  Future.delayed(const Duration(seconds: 1), place.dispose);
  if (!context.mounted) return;
  if (ok == 'clear') {
    await repo.clearMeeting(t, b.me?.id, b.me?.name ?? s.myName);
    return;
  }
  if (ok != 'ok') return;
  var name = placeText.trim();
  if (name.isEmpty && point == null) return;
  if (name.isEmpty) name = tr('Точка на карте');
  final hh = time.hour.toString().padLeft(2, '0');
  final mm = time.minute.toString().padLeft(2, '0');
  final m = DateTime.fromMillisecondsSinceEpoch(tripMoment(tz, day, '$hh:$mm'));
  if (!staff) {
    await suggestMeeting(context, b, text: name, hm: '$hh:$mm', at: m.millisecondsSinceEpoch, lat: point?.latitude, lng: point?.longitude);
    return;
  }
  final until = m.add(Duration(minutes: (hours * 60).round())).millisecondsSinceEpoch;
  await repo.setMeeting(t, name, '$hh:$mm', b.me?.id, lat: point?.latitude, lng: point?.longitude, until: until);
}

/// Поставить точку сбора из готовых данных (пункт плана): с подтверждением, если точка уже стоит.
Future<bool> setMeetingConfirmed(BuildContext context, TripBundle b, {required String text, required DateTime at, double? lat, double? lng}) async {
  final t = b.trip;
  final tzNow = await App.read(context).org.tripTz(t.id);
  if (!context.mounted) return false;
  if (t.meetingText != null) {
    final ok = await showDialog<bool>(
      context: context,
      builder: (ctx) => AlertDialog(
        title: Text(tr('Заменить точку сбора?')),
        content: Text(trf('Сейчас: {0} · {1}', [t.meetingText!, meetingWhenLabel(t, tzNow)])),
        actions: [
          TextButton(onPressed: () => Navigator.pop(ctx, false), child: Text(tr('Отмена'))),
          FilledButton(onPressed: () => Navigator.pop(ctx, true), child: Text(tr('Заменить'))),
        ],
      ),
    );
    if (ok != true || !context.mounted) return false;
  }
  final hm = hhmm(tzNow.shown(at));
  await App.read(context).repo.setMeeting(t, text, hm, b.me?.id, lat: lat, lng: lng, until: at.add(const Duration(hours: 1)).millisecondsSinceEpoch);
  return true;
}
