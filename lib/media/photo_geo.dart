// Место съёмки из EXIF фото (ТЗ 6.4: фото с координатами — точками на карте).
// Android прячет координаты в фото из галереи, пока нет разрешения ACCESS_MEDIA_LOCATION;
// фото, добавленные сами (auto_photos.dart), берут место у галереи.
import 'dart:io';

import 'package:exif/exif.dart';

Future<(double, double)?> exifLatLng(String path) async {
  try {
    final tags = await readExifFromFile(File(path), details: false);
    double? part(String k, String refKey, String neg) {
      final t = tags[k];
      if (t == null) return null;
      final v = t.values.toList();
      if (v.length < 3) return null;
      double d(Object x) => x is Ratio ? (x.denominator == 0 ? 0 : x.toDouble()) : (x as num).toDouble();
      var r = d(v[0]) + d(v[1]) / 60 + d(v[2]) / 3600;
      if ((tags[refKey]?.printable ?? '').trim().toUpperCase() == neg) r = -r;
      return r;
    }

    final lat = part('GPS GPSLatitude', 'GPS GPSLatitudeRef', 'S');
    final lng = part('GPS GPSLongitude', 'GPS GPSLongitudeRef', 'W');
    if (lat == null || lng == null || (lat == 0 && lng == 0) || lat.abs() > 90 || lng.abs() > 180) return null;
    return (lat, lng);
  } catch (_) {
    return null;
  }
}
