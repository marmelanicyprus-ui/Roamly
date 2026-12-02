// «Найти своего» (ТЗ 6.9): стрелка-компас на участника и расстояние.
// Работает без интернета — по последней известной точке; направление телефона — по компасу (магнитометр).
import 'package:roamly/i18n.dart';
import 'dart:async';
import 'dart:math';

import 'package:flutter/material.dart';
import 'package:sensors_plus/sensors_plus.dart';

import '../app_state.dart';
import '../theme.dart';
import 'location_service.dart';
import 'open_in.dart';

class FindScreen extends StatefulWidget {
  const FindScreen({super.key, required this.tripId, required this.memberId, required this.name, this.device});
  final String tripId, memberId, name;
  final String? device;
  @override
  State<FindScreen> createState() => _FindScreenState();
}

class _FindScreenState extends State<FindScreen> {
  StreamSubscription? _acc, _mag;
  List<double>? _g, _m;
  double? _heading; // куда смотрит телефон, градусы от севера
  Timer? _tick;

  @override
  void initState() {
    super.initState();
    _acc = accelerometerEventStream(samplingPeriod: SensorInterval.uiInterval).listen((e) {
      _g = _lowPass([e.x, e.y, e.z], _g);
      _update();
    }, onError: (_) {});
    _mag = magnetometerEventStream(samplingPeriod: SensorInterval.uiInterval).listen((e) {
      _m = _lowPass([e.x, e.y, e.z], _m);
      _update();
    }, onError: (_) {});
    _tick = Timer.periodic(const Duration(seconds: 5), (_) {
      if (mounted) setState(() {});
    });
  }

  List<double> _lowPass(List<double> v, List<double>? old) => old == null ? v : [for (var i = 0; i < 3; i++) old[i] + 0.15 * (v[i] - old[i])];

  /// Азимут с поправкой на наклон телефона (как в Android SensorManager.getRotationMatrix).
  void _update() {
    final g = _g, m = _m;
    if (g == null || m == null) return;
    final hx = m[1] * g[2] - m[2] * g[1], hy = m[2] * g[0] - m[0] * g[2], hz = m[0] * g[1] - m[1] * g[0];
    final normH = sqrt(hx * hx + hy * hy + hz * hz);
    if (normH < 0.1) return;
    final invG = 1 / sqrt(g[0] * g[0] + g[1] * g[1] + g[2] * g[2]);
    final ay = g[1] * invG, az = g[2] * invG;
    final my = az * hx / normH - (g[0] * invG) * hz / normH;
    final az0 = atan2(hy / normH, my);
    final deg = (az0 * 180 / pi + 360) % 360;
    if (ay.isNaN) return;
    if (_heading == null || ((_heading! - deg).abs() > 1)) {
      setState(() => _heading = deg);
    }
  }

  @override
  void dispose() {
    _acc?.cancel();
    _mag?.cancel();
    _tick?.cancel();
    super.dispose();
  }

  double _bearing(double lat1, double lng1, double lat2, double lng2) {
    final p1 = lat1 * pi / 180, p2 = lat2 * pi / 180, dl = (lng2 - lng1) * pi / 180;
    final y = sin(dl) * cos(p2);
    final x = cos(p1) * sin(p2) - sin(p1) * cos(p2) * cos(dl);
    return (atan2(y, x) * 180 / pi + 360) % 360;
  }

  @override
  Widget build(BuildContext context) {
    final s = App.of(context);
    final me = s.location.me;
    final p = s.location.positions(widget.tripId)[widget.memberId];
    final cs = Theme.of(context).colorScheme;
    Widget body;
    if (p == null) {
      // места нет (невидимка, «по запросу», телефон не в сети) — можно спросить «Где ты?»
      body = Column(mainAxisSize: MainAxisSize.min, children: [
        Text(tr('Место участника пока неизвестно'), textAlign: TextAlign.center),
        const SizedBox(height: 16),
        FilledButton.icon(
          icon: const Icon(Icons.location_searching),
          label: Text(tr('Где ты?')),
          onPressed: () async {
            final messenger = ScaffoldMessenger.of(context);
            await s.repo.askWhere(widget.tripId, widget.memberId, (await s.repo.bundle(widget.tripId)).me?.name ?? s.myName);
            messenger.showSnackBar(SnackBar(content: Text(trf('Спросили {0}, где он(а). Место появится здесь', [widget.name]))));
          },
        ),
      ]);
    } else if (me == null) {
      body = Text(tr('Ищу ваше место… Включите геопозицию'), textAlign: TextAlign.center);
    } else {
      final dist = distanceM(me.latitude, me.longitude, p.lat, p.lng);
      final bearing = _bearing(me.latitude, me.longitude, p.lat, p.lng);
      final turn = _heading == null ? bearing : bearing - _heading!;
      body = Column(mainAxisSize: MainAxisSize.min, children: [
        Transform.rotate(
          angle: turn * pi / 180,
          child: Icon(Icons.navigation, size: 200, color: cs.primary),
        ),
        const SizedBox(height: 16),
        Text(distanceText(dist), style: const TextStyle(fontSize: 40, fontWeight: FontWeight.w700)),
        Text('${directionWord(me.latitude, me.longitude, p.lat, p.lng)} · ${ageText(p.age)}', style: TextStyle(color: cs.onSurfaceVariant)),
        if (_heading == null)
          Padding(
            padding: const EdgeInsets.only(top: 8),
            child: Text(tr('Компаса нет — стрелка показывает направление при севере вверху'), style: TextStyle(fontSize: 12, color: cs.onSurfaceVariant)),
          ),
        if (p.age > const Duration(minutes: 15))
          Padding(
            padding: const EdgeInsets.only(top: 8),
            child: Text(tr('Место давнее — человек мог уйти'), style: TextStyle(color: cs.error)),
          ),
        const SizedBox(height: 24),
        OutlinedButton.icon(
          icon: const Icon(Icons.directions),
          label: Text(tr('Маршрут в навигаторе')),
          onPressed: () => showOpenIn(context, p.lat, p.lng, widget.name),
        ),
      ]);
    }
    return Scaffold(
      appBar: AppBar(title: Row(children: [Avatar(widget.name, size: 32, device: widget.device), const SizedBox(width: 10), Text(trf('Найти: {0}', [widget.name]))])),
      body: Center(child: Padding(padding: const EdgeInsets.all(24), child: body)),
    );
  }
}
