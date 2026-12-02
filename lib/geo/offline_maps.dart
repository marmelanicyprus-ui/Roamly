// Карта без интернета: MapLibre хранит скачанные регионы на телефоне.
// Пока есть интернет (и не роуминг), подкачиваем квадрат ±10 км вокруг телефона и вокруг точки сбора.
// Карта мира целиком не качается. Векторные тайлы OpenFreeMap: бесплатно, без ключей;
// их наибольший масштаб 14 уже содержит все улицы и дома, дальше карта просто увеличивается.
import 'dart:math';

import 'package:flutter/foundation.dart';
import 'package:maplibre_gl/maplibre_gl.dart' as ml;

import 'location_service.dart' show distanceM;

const mapStyle = 'https://tiles.openfreemap.org/styles/liberty';
const _radiusKm = 10.0;

class OfflineMaps extends ChangeNotifier {
  OfflineMaps({required this.canDownload});

  /// Есть интернет и не режим «Роуминг».
  final bool Function() canDownload;

  double? progress; // 0..1, null — не качаем
  String? lastError;
  DateTime? lastDone;
  bool _busy = false;
  final Map<String, (double, double)> _last = {}; // вид → центр последней подкачки

  /// Подкачать ±10 км вокруг точки (не чаще, чем при сдвиге на 5 км).
  Future<void> around(double lat, double lng, {String kind = 'around'}) async {
    if (_busy || !canDownload()) return;
    final prev = _last[kind];
    if (prev != null && distanceM(prev.$1, prev.$2, lat, lng) < 5000) return;
    _busy = true;
    _last[kind] = (lat, lng);
    progress = 0;
    notifyListeners();
    try {
      final dLat = _radiusKm / 111.0;
      final dLng = _radiusKm / (111.0 * max(0.1, cos(lat * pi / 180)));
      final def = ml.OfflineRegionDefinition(
        bounds: ml.LatLngBounds(
          southwest: ml.LatLng(lat - dLat, lng - dLng),
          northeast: ml.LatLng(lat + dLat, lng + dLng),
        ),
        mapStyleUrl: mapStyle,
        minZoom: 5,
        maxZoom: 14,
      );
      await ml.downloadOfflineRegion(
        def,
        metadata: {'kind': kind, 'lat': lat, 'lng': lng, 'ts': DateTime.now().millisecondsSinceEpoch},
        onEvent: (ev) {
          if (ev is ml.InProgress) {
            final p = ev.progress;
            progress = (p > 1 ? p / 100 : p).clamp(0.0, 1.0);
          } else if (ev is ml.Success) {
            progress = null;
            lastDone = DateTime.now();
            lastError = null;
            _busy = false;
          } else if (ev is ml.Error) {
            progress = null;
            lastError = 'Карта не скачалась';
            _busy = false;
            _last.remove(kind);
          }
          notifyListeners();
        },
      );
      await _prune(kind);
    } catch (e) {
      debugPrint('offline: $e');
      lastError = 'Карта не скачалась';
      progress = null;
      _busy = false;
      _last.remove(kind);
      notifyListeners();
    }
  }

  /// Коридор вдоль маршрута (ТЗ 6.9): ±10 км вокруг каждой точки плана и полоса между соседними точками
  /// (по прямой, расширенная на 10% длины). Полосы — до масштаба 12 (дороги и посёлки), точки — до 14.
  /// Прореживание точек: не чаще одной на [minKm] км (первая и последняя остаются), но не больше [max] штук.
  static List<(double, double)> thin(List<(double, double)> pts, {double minKm = 10, int max = 60}) {
    if (pts.length <= 2) return pts;
    var gap = minKm;
    List<(double, double)> run(double g) {
      final out = [pts.first];
      for (final p in pts.skip(1).take(pts.length - 2)) {
        if (distanceM(out.last.$1, out.last.$2, p.$1, p.$2) >= g * 1000) out.add(p);
      }
      out.add(pts.last);
      return out;
    }

    var out = run(gap);
    while (out.length > max && gap < 400) {
      gap *= 1.5;
      out = run(gap);
    }
    return out;
  }

  /// [kind] — вид региона: план поездки и трек хранятся отдельно, один не стирает другой.
  Future<int> corridor(String tripId, List<(double, double)> points, {String prefix = 'corridor'}) async {
    if (!canDownload() || points.isEmpty) return 0;
    var n = 0;
    final kind = '$prefix:$tripId';
    // точки трека идут густо (каждые десятки метров) — оставляем по одной на ~10 км, иначе кроме первых 30 всё терялось
    final pts = prefix == 'track' ? thin(points) : points;
    try {
      final old = (await ml.getListOfRegions()).where((r) => r.metadata['kind'] == kind);
      for (final r in old) {
        await ml.deleteOfflineRegion(r.id);
      }
    } catch (_) {}
    Future<void> region(double s, double w, double nn, double e, double maxZ) async {
      try {
        await ml.downloadOfflineRegion(
          ml.OfflineRegionDefinition(
            bounds: ml.LatLngBounds(southwest: ml.LatLng(s, w), northeast: ml.LatLng(nn, e)),
            mapStyleUrl: mapStyle,
            minZoom: 5,
            maxZoom: maxZ,
          ),
          metadata: {'kind': kind, 'ts': DateTime.now().millisecondsSinceEpoch},
          onEvent: (_) {},
        );
        n++;
      } catch (e) {
        debugPrint('offline: коридор: $e');
      }
    }

    for (final p in pts.take(60)) {
      final dLat = _radiusKm / 111.0;
      final dLng = _radiusKm / (111.0 * max(0.1, cos(p.$1 * pi / 180)));
      await region(p.$1 - dLat, p.$2 - dLng, p.$1 + dLat, p.$2 + dLng, 14);
    }
    for (var i = 0; i + 1 < pts.length && i < 60; i++) {
      final a = pts[i], b = pts[i + 1];
      final len = distanceM(a.$1, a.$2, b.$1, b.$2) / 1000;
      // 10 км между центрами: квадраты ±10 км уже перекрываются — полоса нужна только когда точки дальше 20 км; перелёт (>600 км) пропускаем
      if (len < 2 * _radiusKm || len > 600) continue;
      final pad = (_radiusKm + len * 0.1) / 111.0;
      await region(min(a.$1, b.$1) - pad, min(a.$2, b.$2) - pad, max(a.$1, b.$1) + pad, max(a.$2, b.$2) + pad, 12);
    }
    return n;
  }

  /// Поездка завершена — её коридор и карту у точки сбора можно удалить (ТЗ 6.9).
  Future<void> dropTrip(String tripId) async {
    try {
      for (final r in await ml.getListOfRegions()) {
        if (r.metadata['kind'] == 'corridor:$tripId' || r.metadata['kind'] == 'track:$tripId') await ml.deleteOfflineRegion(r.id);
      }
    } catch (_) {}
  }

  /// Держим не больше трёх последних квадратов каждого вида.
  Future<void> _prune(String kind, {int keep = 3}) async {
    try {
      final list = await ml.getListOfRegions();
      final mine = list.where((r) => r.metadata['kind'] == kind).toList()
        ..sort((a, b) => ((b.metadata['ts'] as num?) ?? 0).compareTo((a.metadata['ts'] as num?) ?? 0));
      for (final r in mine.skip(keep)) {
        await ml.deleteOfflineRegion(r.id);
      }
    } catch (e) {
      debugPrint('offline: очистка: $e');
    }
  }
}
