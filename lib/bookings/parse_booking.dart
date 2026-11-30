// Распознавание брони или билета по тексту (ТЗ 6.6: «данные брони распознаются автоматически на устройстве»).
// Текст даёт ML Kit (фото или страницы PDF), здесь — только разбор: тип, номер рейса, код брони, даты, место.
// Результат — подсказка в форме: человек всегда может поправить.
import '../data.dart';

class BookingGuess {
  BookingKind kind = BookingKind.other;
  String title = '';
  String code = '';
  String place = '';
  DateTime? start, end;
  @override
  String toString() => 'BookingGuess($kind, $title, $code, $place, $start, $end)';
}

const _months = {
  'jan': 1, 'january': 1, 'янв': 1, 'января': 1, 'январь': 1,
  'feb': 2, 'february': 2, 'фев': 2, 'февраля': 2, 'февраль': 2,
  'mar': 3, 'march': 3, 'мар': 3, 'марта': 3, 'март': 3,
  'apr': 4, 'april': 4, 'апр': 4, 'апреля': 4, 'апрель': 4,
  'may': 5, 'мая': 5, 'май': 5,
  'jun': 6, 'june': 6, 'июн': 6, 'июня': 6, 'июнь': 6,
  'jul': 7, 'july': 7, 'июл': 7, 'июля': 7, 'июль': 7,
  'aug': 8, 'august': 8, 'авг': 8, 'августа': 8, 'август': 8,
  'sep': 9, 'sept': 9, 'september': 9, 'сен': 9, 'сент': 9, 'сентября': 9, 'сентябрь': 9,
  'oct': 10, 'october': 10, 'окт': 10, 'октября': 10, 'октябрь': 10,
  'nov': 11, 'november': 11, 'ноя': 11, 'ноября': 11, 'ноябрь': 11,
  'dec': 12, 'december': 12, 'дек': 12, 'декабря': 12, 'декабрь': 12,
  // de / es / pt — частые на билетах
  'jän': 1, 'januar': 1, 'enero': 1, 'janeiro': 1, 'ene': 1,
  'februar': 2, 'febrero': 2, 'fevereiro': 2, 'fev': 2,
  'märz': 3, 'mär': 3, 'marzo': 3, 'março': 3,
  'abril': 4, 'abr': 4,
  'mai': 5, 'mayo': 5, 'maio': 5,
  'juni': 6, 'junio': 6, 'junho': 6,
  'juli': 7, 'julio': 7, 'julho': 7,
  'agosto': 8, 'ago': 8,
  'septiembre': 9, 'setembro': 9, 'set': 9,
  'oktober': 10, 'okt': 10, 'octubre': 10, 'outubro': 10, 'out': 10,
  'noviembre': 11, 'novembro': 11,
  'dezember': 12, 'dez': 12, 'diciembre': 12, 'dic': 12, 'dezembro': 12,
};

/// Даты и время в тексте по порядку появления.
List<DateTime> findDates(String text, {DateTime? now}) {
  now ??= DateTime.now();
  final found = <(int, DateTime)>[];
  int year(String? y, int m, int d) {
    if (y == null || y.isEmpty) {
      // без года: ближайшая будущая дата
      final c = DateTime(now!.year, m, d);
      return c.isBefore(now.subtract(const Duration(days: 30))) ? now.year + 1 : now.year;
    }
    final v = int.parse(y);
    return v < 100 ? 2000 + v : v;
  }

  void add(int pos, int y, int m, int d) {
    if (m < 1 || m > 12 || d < 1 || d > 31 || y < 2000 || y > 2100) return;
    found.add((pos, DateTime(y, m, d)));
  }

  // 2026-05-12
  for (final m in RegExp(r'\b(20\d\d)-(\d{1,2})-(\d{1,2})\b').allMatches(text)) {
    add(m.start, int.parse(m[1]!), int.parse(m[2]!), int.parse(m[3]!));
  }
  // 12.05.2026, 12/05/26, 12.05
  for (final m in RegExp(r'\b(\d{1,2})[./](\d{1,2})(?:[./](\d{2,4}))?\b').allMatches(text)) {
    if (m[3] == null && text.length > m.end && RegExp(r'[./]\d').hasMatch(text.substring(m.end, (m.end + 2).clamp(0, text.length)))) continue;
    if (m[3] == null) {
      // «12.05» без года — только если похоже на дату (не цена «12.50»)
      final mm = int.parse(m[2]!);
      if (mm > 12 || m[2]!.length != 2) continue;
    }
    final d = int.parse(m[1]!), mo = int.parse(m[2]!);
    add(m.start, year(m[3], mo, d), mo, d);
  }
  // 12 May 2026, 12 мая, 12MAY26
  for (final m in RegExp(r'\b(\d{1,2})\s?([A-Za-zА-Яа-яёäöüçã]{3,10})\.?,?\s?(\d{2,4})?\b', unicode: true).allMatches(text)) {
    final mo = _months[m[2]!.toLowerCase()];
    if (mo == null) continue;
    final d = int.parse(m[1]!);
    add(m.start, year(m[3], mo, d), mo, d);
  }
  // May 12, 2026
  for (final m in RegExp(r'\b([A-Za-z]{3,9})\.?\s(\d{1,2}),?\s(20\d\d)\b').allMatches(text)) {
    final mo = _months[m[1]!.toLowerCase()];
    if (mo == null) continue;
    add(m.start, int.parse(m[3]!), mo, int.parse(m[2]!));
  }
  found.sort((a, b) => a.$1.compareTo(b.$1));
  // время рядом с датой (в пределах 40 символов после неё)
  final out = <DateTime>[];
  for (final f in found) {
    final tail = text.substring(f.$1, (f.$1 + 60).clamp(0, text.length));
    final t = RegExp(r'\b([01]?\d|2[0-3])[:.h]([0-5]\d)\b').allMatches(tail).where((x) {
      // не путать с самой датой «12.05»
      return x.start > 4;
    }).firstOrNull;
    final d = f.$2;
    final dt = t == null ? d : DateTime(d.year, d.month, d.day, int.parse(t[1]!), int.parse(t[2]!));
    if (!out.any((x) => x.year == dt.year && x.month == dt.month && x.day == dt.day && (x.hour == dt.hour || dt.hour == 0))) out.add(dt);
  }
  return out;
}

BookingGuess parseBooking(String raw, {DateTime? now}) {
  final g = BookingGuess();
  final text = raw.replaceAll('\r', '');
  final low = text.toLowerCase();
  bool has(List<String> w) => w.any(low.contains);

  if (has(['boarding pass', 'flight', 'рейс', 'посадочный', 'airline', 'авиабилет', 'gate', 'flug', 'vuelo', 'voo', 'e-ticket'])) {
    g.kind = BookingKind.flight;
  } else if (has(['check-in', 'check in', 'заезд', 'hotel', 'отель', 'гостиниц', 'booking.com', 'airbnb', 'apartment', 'апартамент', 'hostel', 'хостел', 'unterkunft', 'alojamiento'])) {
    g.kind = BookingKind.hotel;
  } else if (has(['ferry', 'паром', 'fähre', 'balsa', 'ferri'])) {
    g.kind = BookingKind.ferry;
  } else if (has(['train', 'поезд', 'вагон', 'rail', 'bahn', 'zug', 'tren', 'comboio', 'ржд'])) {
    g.kind = BookingKind.train;
  } else if (has(['bus', 'автобус', 'flixbus', 'autobús', 'ônibus'])) {
    g.kind = BookingKind.bus;
  } else if (has(['car rental', 'rent a car', 'аренда авто', 'прокат', 'pick-up', 'mietwagen', 'alquiler de coche'])) {
    g.kind = BookingKind.car;
  } else if (has(['ticket', 'билет', 'museum', 'музей', 'tour', 'экскурс', 'concert', 'концерт', 'entrada', 'eintritt'])) {
    g.kind = BookingKind.event;
  }

  // код брони: 5–8 заглавных букв/цифр рядом с ключевым словом
  final codeRe = RegExp(
      r'(?:PNR|booking[ \t]*(?:code|reference|ref|number|no\.?)?|confirmation[ \t]*(?:code|number|no\.?)?|reservation[ \t]*(?:code|number)?|код[ \t]*брони(?:рования)?|номер[ \t]*брони(?:рования)?|бронь|buchungs(?:nummer|code)|localizador|reserva)[ \t]*[:#№-]?[ \t]*([A-Z0-9]{5,12})\b',
      caseSensitive: false);
  final cm = codeRe.allMatches(text).where((m) => m[1]!.toUpperCase() == m[1] && (RegExp(r'\d').hasMatch(m[1]!) || m[1]!.length == 6)).firstOrNull;
  if (cm != null) g.code = cm[1]!;

  if (g.kind == BookingKind.flight) {
    // номер рейса: LH 1234, SU1480, U2 8123
    final fm = RegExp(r'\b(?:flight|рейс|flug|vuelo|voo)?\s*[:#№]?\s*\b([A-Z]{2}|[A-Z]\d|\d[A-Z])\s?(\d{2,4})\b').allMatches(text).where((m) {
      final s = '${m[1]}${m[2]}';
      return !RegExp(r'^\d+$').hasMatch(s) && m[1] != g.code.substring(0, g.code.length.clamp(0, 2));
    }).firstOrNull;
    // маршрут: три заглавные буквы IATA через стрелку/тире
    final route = RegExp(r'\b([A-Z]{3})\s?(?:-|–|—|→|>|to)\s?([A-Z]{3})\b').firstMatch(text);
    final parts = <String>[
      if (fm != null) '${fm[1]} ${fm[2]}',
      if (route != null) '${route[1]} → ${route[2]}',
    ];
    g.title = parts.isEmpty ? 'Рейс' : parts.join(' · ');
    if (route != null) g.place = route[1]!;
  } else if (g.kind == BookingKind.hotel) {
    // название: строка со словом Hotel/Отель или первая содержательная строка
    final lines = text.split('\n').map((l) => l.trim()).where((l) => l.length > 3).toList();
    final h = lines.where((l) => RegExp(r'hotel|отель|hostel|хостел|apart|resort|inn\b|guest', caseSensitive: false).hasMatch(l) && l.length < 60).firstOrNull;
    g.title = h ?? 'Жильё';
    final addr = lines.where((l) => RegExp(r'(address|адрес|adresse|dirección|endereço)\s*:?', caseSensitive: false).hasMatch(l)).firstOrNull;
    if (addr != null) g.place = addr.replaceFirst(RegExp(r'^.*?(address|адрес|adresse|dirección|endereço)\s*:?\s*', caseSensitive: false), '');
  } else {
    g.title = bookingKindNames[g.kind]!;
  }

  final dates = findDates(text, now: now);
  if (dates.isNotEmpty) {
    g.start = dates.first;
    if (dates.length > 1 && dates[1].isAfter(dates.first)) g.end = dates[1];
  }
  return g;
}
