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
import 'package:url_launcher/url_launcher.dart';

import '../app_state.dart';
import '../data.dart';
import '../geo/open_in.dart';
import 'home.dart' show dateRange;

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

class SosScreen extends StatefulWidget {
  const SosScreen({super.key, required this.tripId});
  final String tripId;
  @override
  State<SosScreen> createState() => _SosScreenState();
}

class _SosScreenState extends State<SosScreen> {
  TripBundle? _b;
  List<PlanItem> _plan = [];
  String _country = 'EU';
  Position? _pos;
  int? _battery;
  String? _sosId; // своя тревога поднята
  bool _sending = false;

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    if (_b != null) return;
    final s = App.read(context);
    s.repo.bundle(widget.tripId).then((b) async {
      final plan = await s.repo.plan(widget.tripId);
      final saved = await s.repo.getSetting('sos_country');
      final mine = (await s.repo.activeSos(tripId: widget.tripId)).where((x) => x['device'] == s.repo.deviceId).firstOrNull;
      final loc = WidgetsBinding.instance.platformDispatcher.locale.countryCode;
      if (!mounted) return;
      setState(() {
        _b = b;
        _plan = plan;
        _country = saved ?? (emergencyNumbers.containsKey(loc) ? loc! : 'EU');
        _sosId = mine?['id'] as String?;
        _pos = s.location.me;
      });
    });
    Battery().batteryLevel.then((v) {
      if (mounted) setState(() => _battery = v);
    }).catchError((_) {});
    Geolocator.getCurrentPosition(locationSettings: const LocationSettings(accuracy: LocationAccuracy.high, timeLimit: Duration(seconds: 20)))
        .then((p) {
      if (mounted) setState(() => _pos = p);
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
    final id = await s.repo.raiseSos(widget.tripId,
        memberId: b.me?.id, name: b.me?.name ?? s.myName, lat: _pos?.latitude, lng: _pos?.longitude, acc: _pos?.accuracy, battery: _battery);
    s.server.poke();
    if (mounted) setState(() {
      _sosId = id;
      _sending = false;
    });
  }

  Future<void> _cancel() async {
    final s = App.read(context);
    if (_sosId != null) await s.repo.endSos(widget.tripId, _sosId!, _b?.me?.name ?? s.myName);
    if (mounted) Navigator.pop(context);
  }

  String _package() {
    final b = _b!;
    final s = App.read(context);
    final pos = s.location.positions(widget.tripId);
    final buf = StringBuffer()
      ..writeln('SOS · Roamly offline')
      ..writeln(trf('Время: {0}', [DateFormat('d MMMM y, HH:mm', lang).format(DateTime.now())]))
      ..writeln(_pos == null
          ? tr('Координаты: неизвестны (нет GPS)')
          : trf('Координаты: {0}, {1} (±{2} м)\nКарта: https://maps.google.com/?q={3},{4}', [_pos!.latitude.toStringAsFixed(5), _pos!.longitude.toStringAsFixed(5), _pos!.accuracy.round(), _pos!.latitude, _pos!.longitude]))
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
    if (_plan.isNotEmpty) {
      buf.writeln(tr('План маршрута:'));
      for (final p in _plan.take(12)) {
        buf.writeln('  ${DateFormat('d MMM', lang).format(p.day)} ${p.time} — ${p.title}');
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
                            : trf('Участники видят ваше место{0}. Снимите тревогу, когда всё в порядке.', [_pos == null ? ' (GPS ещё ищет)' : '']),
                        style: TextStyle(fontSize: 13, color: cs.onSurfaceVariant),
                      ),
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
                App.read(context).repo.setSetting('sos_country', e.key);
                setState(() => _country = e.key);
                Navigator.pop(ctx);
              },
            ),
        ]),
      ),
    );
  }
}

/// Экран чужой тревоги: кто, где, маршрут, позвонить, снять (если всё выяснили).
class SosAlertScreen extends StatelessWidget {
  const SosAlertScreen({super.key, required this.tripId, required this.sos});
  final String tripId;
  final Map<String, Object?> sos;

  @override
  Widget build(BuildContext context) {
    const red = Color(0xFFB91C1C);
    final s = App.read(context);
    final lat = (sos['lat'] as num?)?.toDouble();
    final lng = (sos['lng'] as num?)?.toDouble();
    final name = sos['name'] as String? ?? '';
    final ts = DateTime.fromMillisecondsSinceEpoch((sos['ts'] as num?)?.toInt() ?? 0);
    final me = s.location.me;
    final dist = (me == null || lat == null) ? null : Geolocator.distanceBetween(me.latitude, me.longitude, lat, lng!);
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
                if (lat == null) tr('место неизвестно') else if (dist != null) trf('от вас {0}', [dist < 1000 ? '${dist.round()} м' : '${(dist / 1000).toStringAsFixed(1)} км']),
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
            const SizedBox(height: 10),
            OutlinedButton.icon(
              style: OutlinedButton.styleFrom(foregroundColor: Colors.white, side: const BorderSide(color: Colors.white), minimumSize: const Size.fromHeight(50)),
              icon: const Icon(Icons.call),
              label: Text(trf('Позвонить {0}', [emergencyNumbers['EU']!.$1])),
              onPressed: () => launchUrl(Uri(scheme: 'tel', path: '112')),
            ),
            const SizedBox(height: 10),
            TextButton(onPressed: () => Navigator.pop(context), child: Text(tr('Закрыть'), style: TextStyle(color: Colors.white70))),
          ]),
        ),
      ),
    );
  }
}
