// SOS (ТЗ 6В): штатный экстренный вызов + тревога группе + пакет для спасателей.
// Тревога — запись журнала «sos»: рядом идёт по цепочке телефонов (Bluetooth / Wi‑Fi, работает и в роуминге
// и в невидимке), через сервер — как звонок, пробивает «без звука». У остальных звонит и открывается экран тревоги.
import 'package:roamly/i18n.dart';
import 'dart:async';

import 'package:battery_plus/battery_plus.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:geolocator/geolocator.dart';
import 'package:intl/intl.dart';
import 'package:roamly_net/roamly_net.dart';
import 'package:url_launcher/url_launcher.dart';

import '../app_state.dart';
import '../data.dart';
import '../geo/find_screen.dart';
import '../geo/location_service.dart' show LocationService;
import '../geo/open_in.dart';
import '../org/org.dart' show TripTz, planTimeLabels;
import 'home.dart' show dateRange;
import 'trip.dart' show openDirect;

/// Экстренные номера (без интернета): страна → (общий, полиция, скорая, пожарные, на море).
const emergencyNumbers = <String, (String, String, String, String, String?)>{
  'EU': ('112', '112', '112', '112', null),
  'CY': ('112', '199', '199', '199', '1441'),
  'GR': ('112', '100', '166', '199', '108'),
  'TR': ('112', '155', '112', '110', '158'),
  'HR': ('112', '192', '194', '193', '195'),
  'ME': ('112', '122', '124', '123', null),
  'IT': ('112', '113', '118', '115', '1530'),
  'ES': ('112', '091', '061', '080', '900202202'),
  'PT': ('112', '112', '112', '112', null),
  'FR': ('112', '17', '15', '18', '196'),
  'DE': ('112', '110', '112', '112', null),
  'AT': ('112', '133', '144', '122', null),
  'CH': ('112', '117', '144', '118', null),
  'GB': ('999', '999', '999', '999', '999'),
  'RU': ('112', '102', '103', '101', null),
  'GE': ('112', '112', '112', '112', null),
  'AM': ('112', '102', '103', '101', null),
  'AE': ('999', '999', '998', '997', null),
  'EG': ('122', '122', '123', '180', null),
  'TH': ('191', '191', '1669', '199', '1199'),
  'ID': ('112', '110', '118', '113', null),
  'US': ('911', '911', '911', '911', null),
  'MX': ('911', '911', '911', '911', null),
};

final countryNames = {
  'EU': tr('Европа (112)'), 'CY': tr('Кипр'), 'GR': tr('Греция'), 'TR': tr('Турция'), 'HR': tr('Хорватия'), 'ME': tr('Черногория'), 'IT': tr('Италия'),
  'ES': tr('Испания'), 'PT': tr('Португалия'), 'FR': tr('Франция'), 'DE': tr('Германия'), 'AT': tr('Австрия'), 'CH': tr('Швейцария'),
  'GB': tr('Великобритания'), 'RU': tr('Россия'), 'GE': tr('Грузия'), 'AM': tr('Армения'), 'AE': tr('ОАЭ'), 'EG': tr('Египет'), 'TH': tr('Таиланд'),
  'ID': tr('Индонезия'), 'US': tr('США'), 'MX': tr('Мексика'),
};

/// Грубые рамки стран (мин. широта, макс. широта, мин. долгота, макс. долгота) — страна по координатам без интернета.
/// Маленькие страны — раньше больших.
const _countryBoxes = <String, (double, double, double, double)>{
  'CY': (34.4, 35.8, 32.2, 34.7),
  'ME': (41.8, 43.6, 18.4, 20.4),
  'AM': (38.8, 41.4, 43.4, 46.7),
  'GE': (41.0, 43.7, 40.0, 46.8),
  'CH': (45.8, 47.9, 5.9, 10.6),
  'AT': (46.3, 49.1, 9.5, 17.2),
  'HR': (42.3, 46.6, 13.4, 19.5),
  'GR': (34.7, 41.8, 19.3, 28.3),
  'PT': (36.9, 42.2, -9.6, -6.1),
  'IT': (35.4, 47.1, 6.6, 18.6),
  'ES': (35.9, 43.9, -9.4, 3.4),
  'FR': (42.3, 51.1, -5.2, 8.3),
  'DE': (47.2, 55.1, 5.8, 15.1),
  'TR': (35.8, 42.2, 25.6, 44.9),
  'EG': (22.0, 31.7, 24.6, 36.9),
  'AE': (22.5, 26.1, 51.5, 56.4),
  'TH': (5.6, 20.5, 97.3, 105.7),
  'ID': (-11.1, 6.1, 95.0, 141.1),
  'GB': (49.9, 60.9, -8.2, 1.8),
  'MX': (14.5, 32.8, -118.5, -86.7),
  'US': (24.4, 49.5, -125.0, -66.9),
  'RU': (41.2, 77.7, 27.0, 180.0),
};

/// Страна для экстренных номеров: по мобильной сети, затем по координатам, SIM, языку телефона; иначе общеевропейский 112.
Future<String> detectSosCountry({double? lat, double? lng}) async {
  final c = await RoamlyNet.countries();
  if (emergencyNumbers.containsKey(c.net)) return c.net;
  if (lat != null && lng != null) {
    for (final e in _countryBoxes.entries) {
      final b = e.value;
      if (lat >= b.$1 && lat <= b.$2 && lng >= b.$3 && lng <= b.$4) return e.key;
    }
  }
  if (emergencyNumbers.containsKey(c.sim)) return c.sim;
  final loc = WidgetsBinding.instance.platformDispatcher.locale.countryCode;
  return emergencyNumbers.containsKey(loc) ? loc! : 'EU';
}

class SosScreen extends StatefulWidget {
  const SosScreen({super.key, required this.tripId});
  final String tripId;
  @override
  State<SosScreen> createState() => _SosScreenState();
}

class _SosScreenState extends State<SosScreen> with WidgetsBindingObserver {
  TripBundle? _b;
  List<PlanItem> _plan = [];
  String _country = 'EU';
  Position? _pos;
  int? _battery;
  String? _sosId; // своя тревога поднята
  bool _sending = false;
  TripTz _tz = const TripTz();
  Position? _sentPos; // место, которое уже ушло в тревоге
  LocationService? _loc;
  bool _started = false;
  String? _locProblem; // 'off' — геолокация выключена, 'denied' — нет разрешения

  void _onLoc() {
    if (!mounted) return;
    final me = _loc?.me;
    if (me != null && (_pos == null || me.timestamp.isAfter(_pos!.timestamp))) {
      setState(() => _pos = me);
    } else if (_sosId != null) {
      setState(() {});
    }
  }

  /// Разрешение и включённая геолокация — проверяются при открытии экрана и перед тревогой.
  Future<void> _checkLoc() async {
    final loc = _loc;
    if (loc == null) return;
    final p = await loc.locationProblem();
    if (!mounted) return;
    setState(() => _locProblem = p);
    if (p != null) return;
    try {
      final pos = await Geolocator.getCurrentPosition(
          locationSettings: const LocationSettings(accuracy: LocationAccuracy.high, timeLimit: Duration(seconds: 20)));
      if (!mounted) return;
      setState(() => _pos = pos);
      // страну определяем ещё раз по настоящим координатам, если её не выбирали руками
      final s = App.read(context);
      if (await s.repo.getSetting('sos_country:${widget.tripId}') == null) {
        final c = await detectSosCountry(lat: pos.latitude, lng: pos.longitude);
        if (mounted) setState(() => _country = c);
      }
    } catch (_) {}
  }

  String get _locProblemText => _locProblem == 'denied'
      ? tr('Нет разрешения на геопозицию — тревога уйдёт без места')
      : tr('Геопозиция выключена — тревога уйдёт без места');

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addObserver(this);
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    // вернулись из настроек телефона — геолокацию могли включить
    if (state == AppLifecycleState.resumed && _pos == null) _checkLoc();
  }

  @override
  void dispose() {
    WidgetsBinding.instance.removeObserver(this);
    _loc?.removeListener(_onLoc);
    super.dispose();
  }

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    if (_started) return;
    _started = true;
    final s = App.read(context);
    _loc = s.location..addListener(_onLoc);
    _checkLoc();
    s.repo.bundle(widget.tripId).then((b) async {
      final plan = await s.repo.plan(widget.tripId);
      // страна выбирается на поездку: своя у каждой (в одной — Греция, в другой — Таиланд)
      final saved = await s.repo.getSetting('sos_country:${widget.tripId}');
      final tz = await s.org.tripTz(widget.tripId);
      final mine = (await s.repo.activeSos(tripId: widget.tripId)).where((x) => x['device'] == s.repo.deviceId).firstOrNull;
      final auto = saved == null ? await detectSosCountry(lat: s.location.me?.latitude, lng: s.location.me?.longitude) : null;
      if (!mounted) return;
      setState(() {
        _b = b;
        _plan = plan;
        _tz = tz;
        _country = saved ?? auto!;
        _sosId = mine?['id'] as String?;
        _pos = s.location.me;
      });
      if (_sosId != null) _startFollow();
    });
    Battery().batteryLevel.then((v) {
      if (mounted) setState(() => _battery = v);
    }).catchError((_) {});
  }

  Future<void> _call(String number) async {
    final ok = await launchUrl(Uri(scheme: 'tel', path: number));
    if (!ok && mounted) {
      ScaffoldMessenger.of(context).showSnackBar(SnackBar(content: Text(trf('Не удалось открыть звонилку — наберите {0} вручную', [number]))));
    }
  }

  /// Тревога группе: всем участникам — рядом по цепочке телефонов и через сервер.
  Future<void> _raise() async {
    final s = App.read(context);
    final b = _b!;
    setState(() => _sending = true);
    // места нет: проверяем разрешение и геолокацию ещё раз (тревога уходит в любом случае — она важнее)
    if (_pos == null) {
      final p = await s.location.locationProblem();
      if (mounted) setState(() => _locProblem = p);
      if (p != null && mounted) {
        ScaffoldMessenger.of(context).showSnackBar(SnackBar(content: Text(_locProblemText)));
      }
    }
    final id = await s.repo.raiseSos(widget.tripId,
        memberId: b.me?.id, name: b.me?.name ?? s.myName, lat: _pos?.latitude, lng: _pos?.longitude, acc: _pos?.accuracy, battery: _battery);
    s.server.poke();
    _sentPos = _pos;
    if (mounted) {
      setState(() {
        _sosId = id;
        _sending = false;
      });
    }
    // не через context: экран могли закрыть, пока тревога записывалась, — досылка места всё равно нужна
    s.location.followSos(widget.tripId, sent: _sentPos);
    if (_locProblem == null && _pos == null) unawaited(_checkLoc());
  }

  /// Пока тревога поднята, место досылается всем — это делает LocationService, поэтому и после закрытия экрана
  /// и в свёрнутом приложении (служба с уведомлением).
  void _startFollow() => _loc?.followSos(widget.tripId, sent: _sentPos);

  Future<void> _cancel() async {
    final s = App.read(context);
    s.location.stopSosFollow(widget.tripId);
    if (_sosId != null) await s.repo.endSos(widget.tripId, _sosId!, _b?.me?.name ?? s.myName);
    if (mounted) Navigator.pop(context);
  }

  String _package() {
    final b = _b!;
    final s = App.read(context);
    final pos = s.location.positions(widget.tripId);
    final cur = (s.location.me != null && (_pos == null || s.location.me!.timestamp.isAfter(_pos!.timestamp))) ? s.location.me : _pos;
    final buf = StringBuffer()
      ..writeln('SOS · Roamly Rest')
      ..writeln(trf('Время: {0}', [DateFormat('d MMMM y, HH:mm', lang).format(DateTime.now())]))
      ..writeln(cur == null
          ? tr('Координаты: неизвестны (нет GPS)')
          : trf('Координаты: {0}, {1} (±{2} м)\nКарта: https://maps.google.com/?q={3},{4}', [cur.latitude.toStringAsFixed(5), cur.longitude.toStringAsFixed(5), cur.accuracy.round(), cur.latitude, cur.longitude]))
      ..writeln(trf('Заряд телефона: {0}', [_battery == null ? '—' : '$_battery%']))
      ..writeln(trf('Поездка: {0} ({1}), {2}', [b.trip.name, b.trip.type.label, dateRange(b.trip.start, b.trip.end)]))
      ..writeln(trf('Группа: {0} взрослых, {1} детей', [b.adults, b.children]));
    for (final m in b.members) {
      final p = pos[m.id];
      final extra = [
        if (m.isChild) tr('ребёнок'),
        if (p != null) '${p.lat.toStringAsFixed(4)}, ${p.lng.toStringAsFixed(4)}',
        if (p?.battery != null && p!.battery! >= 0) trf('батарея {0}%', [p.battery]),
      ];
      buf.writeln('  • ${m.name}${extra.isEmpty ? '' : ' (${extra.join(', ')})'}');
    }
    if (b.trip.meetingText != null) buf.writeln(trf('Точка сбора: {0} {1}', [b.trip.meetingText, b.trip.meetingTime ?? '']));
    // пункты плана с сегодняшнего дня; время — как в плане (пояс поездки)
    final now = DateTime.now();
    final upcoming = _plan.where((p) => p.when.isAfter(DateTime(now.year, now.month, now.day))).take(12).toList();
    if (upcoming.isNotEmpty) {
      buf.writeln(tr('План маршрута:'));
      for (final p in upcoming) {
        final (big, small) = planTimeLabels(p.when, _tz);
        buf.writeln('  ${DateFormat('d MMM', lang).format(_tz.dayOf(p.when))} $big${small.isEmpty ? '' : ' ($small)'} — ${p.title}');
      }
    }
    return buf.toString();
  }

  @override
  Widget build(BuildContext context) {
    final b = _b;
    const red = Color(0xFFB91C1C);
    final cs = Theme.of(context).colorScheme;
    final n = emergencyNumbers[_country] ?? emergencyNumbers['EU']!;
    return Scaffold(
      appBar: AppBar(backgroundColor: red, foregroundColor: Colors.white, title: Text(_sosId == null ? 'SOS' : tr('Тревога поднята'))),
      body: b == null
          ? const Center(child: CircularProgressIndicator())
          : ListView(
              padding: const EdgeInsets.all(16),
              children: [
                FilledButton.icon(
                  style: FilledButton.styleFrom(backgroundColor: red, foregroundColor: Colors.white, minimumSize: const Size.fromHeight(60)),
                  icon: const Icon(Icons.call),
                  label: Text(trf('Позвонить {0}', [n.$1]), style: const TextStyle(fontSize: 18, fontWeight: FontWeight.w700)),
                  onPressed: () => _call(n.$1),
                ),
                const SizedBox(height: 8),
                Row(children: [
                  Expanded(child: Text(tr('Звонок штатный, координаты оператору телефон передаёт сам, где это работает.'),
                      style: TextStyle(fontSize: 12, color: cs.onSurfaceVariant))),
                  TextButton(
                    onPressed: _pickCountry,
                    child: Text(countryNames[_country] ?? _country),
                  ),
                ]),
                Wrap(spacing: 6, children: [
                  ActionChip(avatar: const Icon(Icons.local_police_outlined, size: 18), label: Text(trf('Полиция {0}', [n.$2])), onPressed: () => _call(n.$2)),
                  ActionChip(avatar: const Icon(Icons.medical_services_outlined, size: 18), label: Text(trf('Скорая {0}', [n.$3])), onPressed: () => _call(n.$3)),
                  ActionChip(avatar: const Icon(Icons.local_fire_department_outlined, size: 18), label: Text(trf('Пожарные {0}', [n.$4])), onPressed: () => _call(n.$4)),
                  if (n.$5 != null) ActionChip(avatar: const Icon(Icons.sailing_outlined, size: 18), label: Text(trf('На море {0}', [n.$5])), onPressed: () => _call(n.$5!)),
                ]),
                const SizedBox(height: 16),
                Card(
                  color: _sosId == null ? null : red.withValues(alpha: 0.12),
                  child: Padding(
                    padding: const EdgeInsets.all(16),
                    child: Column(crossAxisAlignment: CrossAxisAlignment.stretch, children: [
                      Row(children: [
                        const Icon(Icons.campaign, color: red),
                        const SizedBox(width: 8),
                        Expanded(
                          child: Text(_sosId == null ? tr('Тревога группе') : tr('Группа получает тревогу'),
                              style: const TextStyle(fontWeight: FontWeight.w600, fontSize: 16)),
                        ),
                      ]),
                      const SizedBox(height: 6),
                      Text(
                        _sosId == null
                            ? tr('У всех участников зазвонит, даже без звука, с вашим местом и зарядом. Рядом — напрямую по цепочке телефонов, без интернета.')
                            : _pos == null && _locProblem != null
                                ? tr('Участники получили тревогу, но без вашего места. Снимите тревогу, когда всё в порядке.')
                                : trf('Участники видят ваше место{0}. Снимите тревогу, когда всё в порядке.', [_pos == null ? tr(' (GPS ещё ищет)') : '']),
                        style: TextStyle(fontSize: 13, color: cs.onSurfaceVariant),
                      ),
                      if (_pos == null && _locProblem != null) ...[
                        const SizedBox(height: 8),
                        Row(children: [
                          const Icon(Icons.location_off_outlined, color: red, size: 20),
                          const SizedBox(width: 8),
                          Expanded(child: Text(_locProblemText, style: const TextStyle(fontSize: 13, color: red, fontWeight: FontWeight.w600))),
                          TextButton(
                            onPressed: () async {
                              if (_locProblem == 'denied') {
                                await Geolocator.openAppSettings();
                              } else {
                                await Geolocator.openLocationSettings();
                              }
                            },
                            child: Text(tr('Включить')),
                          ),
                        ]),
                      ],
                      const SizedBox(height: 10),
                      if (_sosId == null)
                        FilledButton(
                          style: FilledButton.styleFrom(backgroundColor: red, minimumSize: const Size.fromHeight(48)),
                          onPressed: _sending ? null : _raise,
                          child: Text(_sending ? tr('Отправляю…') : tr('Поднять тревогу')),
                        ),
                    ]),
                  ),
                ),
                const SizedBox(height: 8),
                ListTile(
                  leading: Icon(Icons.satellite_alt_outlined),
                  title: Text(tr('Спутниковый SOS')),
                  subtitle: Text(tr('нет сотовой сети? Новые телефоны предложат его сами при звонке')),
                ),
                const SizedBox(height: 8),
                Card(
                  child: Padding(
                    padding: const EdgeInsets.all(16),
                    child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
                      Text(tr('Пакет для спасателей'), style: TextStyle(fontWeight: FontWeight.w600, fontSize: 16)),
                      const SizedBox(height: 8),
                      SelectableText(_package(), style: const TextStyle(fontSize: 13, height: 1.4)),
                      const SizedBox(height: 8),
                      Wrap(spacing: 8, children: [
                        OutlinedButton.icon(
                          icon: const Icon(Icons.copy),
                          label: Text(tr('Скопировать')),
                          onPressed: () {
                            Clipboard.setData(ClipboardData(text: _package()));
                            ScaffoldMessenger.of(context).showSnackBar(SnackBar(content: Text(tr('Скопировано'))));
                          },
                        ),
                        OutlinedButton.icon(
                          icon: const Icon(Icons.sms_outlined),
                          label: const Text('SMS'),
                          onPressed: () => launchUrl(Uri(scheme: 'sms', queryParameters: {'body': _package()})),
                        ),
                      ]),
                    ]),
                  ),
                ),
                const SizedBox(height: 16),
                OutlinedButton(
                  style: OutlinedButton.styleFrom(minimumSize: const Size.fromHeight(48)),
                  onPressed: _cancel,
                  child: Text(_sosId == null ? tr('Закрыть') : tr('Снять тревогу — всё в порядке')),
                ),
              ],
            ),
    );
  }

  void _pickCountry() {
    showModalBottomSheet(
      context: context,
      showDragHandle: true,
      isScrollControlled: true,
      builder: (ctx) => DraggableScrollableSheet(
        expand: false,
        builder: (ctx, sc) => ListView(controller: sc, children: [
          for (final e in countryNames.entries)
            ListTile(
              title: Text(e.value),
              trailing: Text(emergencyNumbers[e.key]!.$1),
              selected: e.key == _country,
              onTap: () {
                App.read(context).repo.setSetting('sos_country:${widget.tripId}', e.key);
                setState(() => _country = e.key);
                Navigator.pop(ctx);
              },
            ),
        ]),
      ),
    );
  }
}

/// Экран чужой тревоги: кто, где (место обновляется, если человек поднял тревогу без GPS), маршрут, позвонить, найти.
class SosAlertScreen extends StatefulWidget {
  const SosAlertScreen({super.key, required this.tripId, required this.sos});
  final String tripId;
  final Map<String, Object?> sos;

  @override
  State<SosAlertScreen> createState() => _SosAlertScreenState();
}

class _SosAlertScreenState extends State<SosAlertScreen> {
  late Map<String, Object?> _sos = widget.sos;
  Timer? _t;
  String _country = 'EU';
  List<(String, String)> _emergency = []; // экстренные контакты пострадавшего — видны гиду и помощникам (из анкет)

  @override
  void initState() {
    super.initState();
    _t = Timer.periodic(const Duration(seconds: 5), (_) => _refresh());
    _refresh();
    _loadEmergency();
  }

  Future<void> _loadEmergency() async {
    try {
      final s = App.read(context);
      final memberId = _sos['member_id'] as String? ?? _sos['member'] as String?;
      if (memberId == null) return;
      final b = await s.repo.bundle(widget.tripId);
      final e = (await s.org.emergency(b))[memberId] ?? const [];
      if (mounted && e.isNotEmpty) setState(() => _emergency = e);
    } catch (_) {}
  }

  @override
  void dispose() {
    _t?.cancel();
    super.dispose();
  }

  Future<void> _refresh() async {
    final s = App.read(context);
    final rows = await s.repo.activeSos(tripId: widget.tripId);
    final row = rows.where((x) => x['id'] == _sos['id']).firstOrNull;
    if (!mounted) return;
    final lat = ((row ?? _sos)['lat'] as num?)?.toDouble(), lng = ((row ?? _sos)['lng'] as num?)?.toDouble();
    final c = await detectSosCountry(lat: lat ?? s.location.me?.latitude, lng: lng ?? s.location.me?.longitude);
    if (!mounted) return;
    setState(() {
      if (row != null) _sos = {..._sos, ...row};
      _country = c;
    });
  }

  Future<void> _callPerson() async {
    final memberId = _sos['member_id'] as String? ?? _sos['member'] as String?;
    if (memberId == null) return;
    await openDirect(context, viaTripId: widget.tripId, memberId: memberId, call: true);
  }

  @override
  Widget build(BuildContext context) {
    const red = Color(0xFFB91C1C);
    final s = App.read(context);
    final sos = _sos;
    final lat = (sos['lat'] as num?)?.toDouble();
    final lng = (sos['lng'] as num?)?.toDouble();
    final name = sos['name'] as String? ?? '';
    final memberId = sos['member_id'] as String? ?? sos['member'] as String?;
    final ts = DateTime.fromMillisecondsSinceEpoch((sos['ts'] as num?)?.toInt() ?? 0);
    final me = s.location.me;
    final dist = (me == null || lat == null) ? null : Geolocator.distanceBetween(me.latitude, me.longitude, lat, lng!);
    final emNum = (emergencyNumbers[_country] ?? emergencyNumbers['EU']!).$1;
    return Scaffold(
      backgroundColor: red,
      body: SafeArea(
        child: Padding(
          padding: const EdgeInsets.all(24),
          child: Column(crossAxisAlignment: CrossAxisAlignment.stretch, children: [
            const Spacer(),
            const Icon(Icons.sos, color: Colors.white, size: 80),
            const SizedBox(height: 12),
            Text(name, textAlign: TextAlign.center, style: const TextStyle(color: Colors.white, fontSize: 28, fontWeight: FontWeight.w700)),
            Text(trf('поднял(а) тревогу в {0}', [DateFormat('HH:mm').format(ts)]), textAlign: TextAlign.center, style: const TextStyle(color: Colors.white70)),
            const SizedBox(height: 10),
            Text(
              [
                if (lat == null) tr('место неизвестно — ищу, обновится само') else if (dist != null) trf('от вас {0}', [dist < 1000 ? '${dist.round()} м' : '${(dist / 1000).toStringAsFixed(1)} км']),
                if (sos['battery'] != null) trf('батарея {0}%', [sos['battery']]),
              ].join(' · '),
              textAlign: TextAlign.center,
              style: const TextStyle(color: Colors.white, fontSize: 16),
            ),
            const Spacer(),
            if (lat != null)
              FilledButton.icon(
                style: FilledButton.styleFrom(backgroundColor: Colors.white, foregroundColor: red, minimumSize: const Size.fromHeight(54)),
                icon: const Icon(Icons.directions),
                label: Text(tr('Маршрут к нему')),
                onPressed: () => showOpenIn(context, lat, lng!, 'SOS: $name'),
              ),
            for (final e in _emergency) ...[
              const SizedBox(height: 10),
              OutlinedButton.icon(
                style: OutlinedButton.styleFrom(foregroundColor: Colors.white, side: const BorderSide(color: Colors.white), minimumSize: const Size.fromHeight(50)),
                icon: const Icon(Icons.emergency_outlined),
                label: Text(trf('Экстренный контакт: {0}', [e.$2]), overflow: TextOverflow.ellipsis),
                onPressed: () => launchUrl(Uri.parse('tel:${e.$2.replaceAll(RegExp(r'[^0-9+]'), '')}')),
              ),
            ],
            if (memberId != null) ...[
              const SizedBox(height: 10),
              Row(children: [
                Expanded(
                  child: OutlinedButton.icon(
                    style: OutlinedButton.styleFrom(foregroundColor: Colors.white, side: const BorderSide(color: Colors.white), minimumSize: const Size.fromHeight(50)),
                    icon: const Icon(Icons.call),
                    label: Text(trf('Позвонить {0}', [name]), overflow: TextOverflow.ellipsis),
                    onPressed: _callPerson,
                  ),
                ),
                const SizedBox(width: 10),
                Expanded(
                  child: OutlinedButton.icon(
                    style: OutlinedButton.styleFrom(foregroundColor: Colors.white, side: const BorderSide(color: Colors.white), minimumSize: const Size.fromHeight(50)),
                    icon: const Icon(Icons.explore_outlined),
                    label: Text(tr('Найти')),
                    onPressed: () => Navigator.push(
                        context, MaterialPageRoute(builder: (_) => FindScreen(tripId: widget.tripId, memberId: memberId, name: name))),
                  ),
                ),
              ]),
            ],
            const SizedBox(height: 10),
            OutlinedButton.icon(
              style: OutlinedButton.styleFrom(foregroundColor: Colors.white, side: const BorderSide(color: Colors.white), minimumSize: const Size.fromHeight(50)),
              icon: const Icon(Icons.local_hospital_outlined),
              label: Text(trf('Экстренные службы {0}', [emNum])),
              onPressed: () => launchUrl(Uri(scheme: 'tel', path: emNum)),
            ),
            const SizedBox(height: 10),
            TextButton(onPressed: () => Navigator.pop(context), child: Text(tr('Закрыть'), style: const TextStyle(color: Colors.white70))),
          ]),
        ),
      ),
    );
  }
}
