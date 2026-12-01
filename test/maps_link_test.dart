import 'package:flutter_test/flutter_test.dart';
import 'package:roamly/share/maps_link.dart';

void main() {
  test('ссылки Google Maps: место, q=, @центр, внутри текста', () {
    final p = parseMapsLink('https://www.google.com/maps/place/Volc%C3%A1n+Chait%C3%A9n/@-42.83,-72.65,13z/data=!3m1!4b1!4m6!3m5!1s0x0:0x0!8m2!3d-42.8338!4d-72.6461')!;
    expect(p.lat, closeTo(-42.8338, 1e-6));
    expect(p.lng, closeTo(-72.6461, 1e-6));
    expect(p.name, 'Volcán Chaitén');
    final q = parseMapsLink('https://maps.google.com/?q=-53.1638,-70.9171')!;
    expect(q.lat, closeTo(-53.1638, 1e-6));
    expect(parseMapsLink('https://www.google.com/maps/@34.67,33.04,15z')!.lng, closeTo(33.04, 1e-6));
    expect(findMapsLink('Встречаемся тут https://maps.app.goo.gl/nBgyLwS6ZFjv8w1o9?g_st=aw — до встречи'), 'https://maps.app.goo.gl/nBgyLwS6ZFjv8w1o9?g_st=aw');
    expect(isShortMapsLink('https://maps.app.goo.gl/abc'), isTrue);
    expect(parseMapsLink('https://maps.app.goo.gl/abc'), isNull);
    expect(findMapsLink('просто текст https://example.com'), isNull);
    expect(parseMapsLink('https://www.openstreetmap.org/?mlat=45.1&mlon=7.2#map=12/45.1/7.2')!.lat, closeTo(45.1, 1e-6));
  });
}
