// Ссылки на места из Google Maps (и не только): координаты и название.
// Полные ссылки разбираются на телефоне без интернета; короткие (maps.app.goo.gl, goo.gl/maps) —
// с интернетом: идём по переадресации до полной ссылки.
import 'package:http/http.dart' as http;

class MapPlace {
  final double lat, lng;
  final String name;
  const MapPlace(this.lat, this.lng, this.name);
}

final _linkRe = RegExp(r'https?://(?:www\.)?(?:google\.[a-z.]+/maps\S*|maps\.google\.[a-z.]+\S*|maps\.app\.goo\.gl/\S+|goo\.gl/maps/\S+|maps\.apple\.com/\S*|(?:www\.)?openstreetmap\.org/\S*|yandex\.[a-z.]+/maps\S*)', caseSensitive: false);

/// Первая ссылка на карту в тексте (или null).
String? findMapsLink(String text) => _linkRe.firstMatch(text)?.group(0)?.replaceAll(RegExp(r'[).,;!?»"]+$'), '');

bool isShortMapsLink(String url) => RegExp(r'maps\.app\.goo\.gl|goo\.gl/maps|yandex\.[a-z.]+/maps/-/', caseSensitive: false).hasMatch(url);

bool _ok(double lat, double lng) => lat.abs() <= 90 && lng.abs() <= 180 && !(lat == 0 && lng == 0);

/// Координаты и название из полной ссылки (без интернета). null — координат в ссылке нет.
MapPlace? parseMapsLink(String url) {
  final u = Uri.decodeFull(url.replaceAll('+', ' '));
  double? lat, lng;
  // Яндекс.Карты: ll=<долгота>,<широта> и pt=<долгота>,<широта> (порядок — наоборот, чем у Google)
  if (RegExp(r'yandex\.[a-z.]+/', caseSensitive: false).hasMatch(u)) {
    // метка (pt) точнее центра карты (ll)
    const num = r'(-?\d+(?:\.\d+)?)\s*,\s*(-?\d+(?:\.\d+)?)';
    final y = RegExp(r'[?&](?:pt|whatshere\[point\])=' + num).firstMatch(u) ?? RegExp(r'[?&]ll=' + num).firstMatch(u);
    if (y != null) {
      final la = double.tryParse(y.group(2)!), lo = double.tryParse(y.group(1)!);
      if (la != null && lo != null && _ok(la, lo)) {
        final name = RegExp(r'[?&]text=([^&]+)').firstMatch(u)?.group(1) ?? '';
        return MapPlace(la, lo, name.trim());
      }
    }
    return null;
  }
  // !3d<lat>!4d<lng> — точное место (точнее, чем центр карты @…)
  var m = RegExp(r'!3d(-?\d+(?:\.\d+)?)!4d(-?\d+(?:\.\d+)?)').firstMatch(u);
  m ??= RegExp(r'[?&](?:q|query|ll|sll|daddr|destination|center|mlat)=(-?\d+(?:\.\d+)?)\s*,\s*(-?\d+(?:\.\d+)?)').firstMatch(u);
  m ??= RegExp(r'@(-?\d+(?:\.\d+)?),(-?\d+(?:\.\d+)?)').firstMatch(u);
  if (m != null) {
    lat = double.tryParse(m.group(1)!);
    lng = double.tryParse(m.group(2)!);
  } else {
    // openstreetmap.org/?mlat=..&mlon=.. или #map=zoom/lat/lng
    final a = RegExp(r'mlat=(-?\d+(?:\.\d+)?)&mlon=(-?\d+(?:\.\d+)?)').firstMatch(u) ?? RegExp(r'#map=\d+/(-?\d+(?:\.\d+)?)/(-?\d+(?:\.\d+)?)').firstMatch(u);
    if (a != null) {
      lat = double.tryParse(a.group(1)!);
      lng = double.tryParse(a.group(2)!);
    }
  }
  if (lat == null || lng == null || !_ok(lat, lng)) return null;
  // название: /place/<название>/  или q=<название> (не координаты)
  var name = RegExp(r'/place/([^/@]+)').firstMatch(u)?.group(1) ?? '';
  if (name.isEmpty) {
    final q = RegExp(r'[?&]q=([^&]+)').firstMatch(u)?.group(1) ?? '';
    if (!RegExp(r'^-?\d+(\.\d+)?\s*,').hasMatch(q)) name = q;
  }
  return MapPlace(lat, lng, name.trim());
}

/// Место из ссылки: полная — сразу, короткая — через интернет (переадресация).
Future<MapPlace?> resolveMapsLink(String url) async {
  final p = parseMapsLink(url);
  if (p != null || !isShortMapsLink(url)) return p;
  try {
    var cur = Uri.parse(url);
    for (var i = 0; i < 5; i++) {
      final req = http.Request('GET', cur)..followRedirects = false;
      final r = await http.Client().send(req).timeout(const Duration(seconds: 10));
      final loc = r.headers['location'];
      if (loc == null) break;
      cur = cur.resolve(loc);
      final found = parseMapsLink(cur.toString());
      if (found != null) return found;
    }
  } catch (_) {}
  return null;
}
