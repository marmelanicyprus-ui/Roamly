// План, брони, карта: время и пояса, импорт маршрута, ссылки Яндекс.Карт, текстовый слой PDF.
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:pdf/pdf.dart';
import 'package:pdf/widgets.dart' as pw;
import 'package:roamly/bookings/pdf_text.dart';
import 'package:roamly/org/org.dart';
import 'package:roamly/org/plan_import.dart';
import 'package:roamly/screens/bookings.dart' show bookingDateOnly, bookingMoment, bookingWall;
import 'package:roamly/share/maps_link.dart';

void main() {
  group('пояс поездки', () {
    test('«09:00» остаётся 09:00 в поясе поездки, с летним временем на дату пункта', () {
      const tz = TripTz(name: 'Europe/Lisbon', off: 0);
      final winter = tz.momentOf(DateTime(2027, 1, 10), '09:00');
      final summer = tz.momentOf(DateTime(2027, 7, 10), '09:00');
      expect(DateTime.fromMillisecondsSinceEpoch(winter, isUtc: true).hour, 9); // UTC+0
      expect(DateTime.fromMillisecondsSinceEpoch(summer, isUtc: true).hour, 8); // UTC+1
      // обратно: те же часы на стене
      expect(tripWall(tz, DateTime.fromMillisecondsSinceEpoch(summer)).$2, '09:00');
      expect(tz.dayOf(DateTime.fromMillisecondsSinceEpoch(summer)), DateTime(2027, 7, 10));
    });

    test('получасовые и ручное смещение', () {
      const tz = TripTz(name: 'Asia/Kolkata', off: 19800);
      final m = tz.momentOf(DateTime(2027, 3, 1), '08:30');
      expect(DateTime.fromMillisecondsSinceEpoch(m, isUtc: true).hour, 3);
      expect(DateTime.fromMillisecondsSinceEpoch(m, isUtc: true).minute, 0);
      const man = TripTz(name: 'UTC+5:30', off: 19800, manual: true);
      expect(man.momentOf(DateTime(2027, 3, 1), '08:30'), m);
    });

    test('бронь «только дата» не путается с 00:00', () {
      const tz = TripTz(name: 'Asia/Bangkok', off: 25200);
      final d = bookingMoment(tz, DateTime(2027, 2, 5), null);
      expect(bookingDateOnly(d), isTrue);
      expect(bookingWall(d, tz).day, 5);
      final midnight = bookingMoment(tz, DateTime(2027, 2, 5), '00:00');
      expect(bookingDateOnly(midnight), isFalse);
      expect(bookingWall(midnight, tz).hour, 0);
    });
  });

  group('импорт маршрута', () {
    final start = DateTime(2027, 1, 8), end = DateTime(2027, 1, 12);
    test('дата вне поездки — отдельный блок, а не продолжение прошлого дня', () {
      final days = parseRoute('8.01 Старт\n09:00 сбор\n20.02.2027 Другая поездка\n10:00 что-то\n9.01 День два\n10:00 поход', start, end);
      expect(days.length, 3);
      final out = days.firstWhere((d) => d.outside);
      expect(out.day, DateTime(2027, 2, 20));
      expect(days.first.items.length, 1);
      expect(days.last.items.single.title, 'поход');
    });

    test('«09.10 трансфер» внутри дня — время', () {
      final days = parseRoute('8.01 Старт\n09.10 трансфер в порт\n11:00 лодка', start, end);
      expect(days.length, 1);
      expect(days.first.items.map((i) => i.hm), ['09:10', '11:00']);
    });
  });

  test('Яндекс.Карты: ll и pt — долгота, широта', () {
    final p = parseMapsLink('https://yandex.ru/maps/?ll=37.6173%2C55.7558&z=12&pt=37.62%2C55.75')!;
    expect(p.lat, closeTo(55.75, 1e-6));
    expect(p.lng, closeTo(37.62, 1e-6));
    final q = parseMapsLink('https://yandex.com/maps/213/moscow/?ll=37.6173,55.7558&z=10')!;
    expect(q.lat, closeTo(55.7558, 1e-6));
    expect(isShortMapsLink('https://yandex.ru/maps/-/CDabc123'), isTrue);
    expect(findMapsLink('вот https://yandex.ru/maps/-/CDabc123 тут'), 'https://yandex.ru/maps/-/CDabc123');
    // Google по-прежнему lat,lng
    expect(parseMapsLink('https://maps.google.com/?ll=34.67,33.04')!.lat, closeTo(34.67, 1e-6));
  });

  test('текстовый слой PDF читает кириллицу', () async {
    final font = pw.Font.ttf((await File('assets/fonts/Roboto-Regular.ttf').readAsBytes()).buffer.asByteData());
    final doc = pw.Document();
    doc.addPage(pw.Page(
      pageFormat: PdfPageFormat.a4,
      build: (_) => pw.Column(crossAxisAlignment: pw.CrossAxisAlignment.start, children: [
        pw.Text('8 января Старт похода', style: pw.TextStyle(font: font, fontSize: 14)),
        pw.Text('09:00 сбор у причала', style: pw.TextStyle(font: font, fontSize: 14)),
        pw.Text('Booking code ABC123', style: pw.TextStyle(font: font, fontSize: 14)),
      ]),
    ));
    final text = pdfTextLayer(await doc.save());
    expect(text, contains('Старт похода'));
    expect(text, contains('сбор у причала'));
    expect(text, contains('ABC123'));
    final days = parseRoute(text, DateTime(2027, 1, 8), DateTime(2027, 1, 12));
    expect(days.length, 1);
    expect(days.first.items.single.hm, '09:00');
  });
}
