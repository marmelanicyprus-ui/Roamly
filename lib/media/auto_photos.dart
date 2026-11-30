// Автодобавление фото за даты поездки (ТЗ 6.4, отдельной галочкой — kv `auto_photos:<trip>`).
// Пока идёт поездка (и сутки после завершения — время на фото), раз в 15 минут смотрим галерею:
// новые снимки, сделанные в дни поездки, уходят в общий альбом без строк в чате; место съёмки — точкой на карте.
import 'dart:async';

import 'package:flutter/foundation.dart';
import 'package:photo_manager/photo_manager.dart';

import '../data.dart';
import 'media_service.dart';

class AutoPhotos {
  AutoPhotos(this.repo, this.media);
  final Repo repo;
  final MediaService media;
  Timer? _timer;
  bool _busy = false;

  void start() {
    _timer?.cancel();
    _timer = Timer.periodic(const Duration(minutes: 15), (_) => run());
    Future.delayed(const Duration(seconds: 20), run);
  }

  Future<bool> isOn(String tripId) async => await repo.getSetting('auto_photos:$tripId') == '1';

  /// Включить: спрашиваем доступ к фото (с местом съёмки). false — доступа не дали.
  Future<bool> enable(String tripId, bool on) async {
    if (on) {
      final st = await PhotoManager.requestPermissionExtend(
        requestOption: const PermissionRequestOption(androidPermission: AndroidPermission(type: RequestType.image, mediaLocation: true)),
      );
      if (!st.hasAccess) return false;
    }
    await repo.setSetting('auto_photos:$tripId', on ? '1' : '0');
    if (on) unawaited(run());
    return true;
  }

  Future<int> run() async {
    if (_busy) return 0;
    _busy = true;
    var added = 0;
    try {
      for (final id in await repo.tripIds()) {
        if (!await isOn(id)) continue;
        final b = await repo.bundle(id);
        if (!b.trip.isTrip || b.me == null) continue;
        final st = await repo.finishState(b.trip);
        final now = DateTime.now();
        if (st.finished && now.isAfter(st.photobookAt)) continue; // время на фото вышло
        final from = DateTime(b.trip.start.year, b.trip.start.month, b.trip.start.day);
        var to = DateTime(b.trip.end.year, b.trip.end.month, b.trip.end.day).add(const Duration(days: 1));
        if (st.finished) to = DateTime.fromMillisecondsSinceEpoch(st.at);
        if (now.isBefore(from)) continue;
        if (to.isAfter(now)) to = now;
        added += await _scan(b, from, to);
      }
    } catch (e) {
      debugPrint('auto_photos: $e');
    } finally {
      _busy = false;
    }
    return added;
  }

  Future<int> _scan(TripBundle b, DateTime from, DateTime to) async {
    final st = await PhotoManager.getPermissionState(
      requestOption: const PermissionRequestOption(androidPermission: AndroidPermission(type: RequestType.image, mediaLocation: true)),
    );
    if (!st.hasAccess) return 0;
    final seenKey = 'auto_seen:${b.trip.id}';
    final seen = <String>{...((await repo.getJson(seenKey) as List?) ?? const []).map((e) => '$e')};
    final paths = await PhotoManager.getAssetPathList(
      onlyAll: true,
      type: RequestType.image,
      filterOption: FilterOptionGroup(createTimeCond: DateTimeCond(min: from, max: to)),
    );
    if (paths.isEmpty) return 0;
    final count = await paths.first.assetCountAsync;
    if (count == 0) return 0;
    final assets = await paths.first.getAssetListRange(start: 0, end: count.clamp(1, 500));
    var n = 0;
    for (final a in assets) {
      if (seen.contains(a.id)) continue;
      if (n >= 30) break; // остальное — в следующий раз
      seen.add(a.id);
      try {
        final f = await a.originFile;
        if (f == null) continue;
        final ll = await a.latlngAsync();
        final geo = ll == null || (ll.latitude == 0 && ll.longitude == 0) ? null : (ll.latitude, ll.longitude);
        await media.addPhoto(b, f.path, channel: mediaAlbumOnly, geo: geo);
        n++;
      } catch (e) {
        debugPrint('auto_photos: ${a.id}: $e');
      }
    }
    await repo.setJson(seenKey, seen.toList());
    return n;
  }

  void dispose() => _timer?.cancel();
}
