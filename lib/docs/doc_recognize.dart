// Распознавание документов (ТЗ 6.13, замечание 30.11.2026): тип, ФИО, номер, даты, гражданство, срок действия.
// Паспорт, ID-карта, виза — по машиночитаемой строке внизу (MRZ, «<<<<»): она на латинице и надёжна;
// права, свидетельство о рождении и прочее — по ключевым словам и датам. Всё на телефоне, без интернета.

/// Поля документа: ключ → значение (ключи — см. [docFieldNames]).
typedef DocFields = Map<String, String>;

const docFieldNames = {
  'type': 'Тип',
  'surname': 'Фамилия',
  'given': 'Имя',
  'number': 'Номер',
  'nationality': 'Гражданство',
  'birth': 'Дата рождения',
  'sex': 'Пол',
  'issued': 'Дата выдачи',
  'expiry': 'Действует до',
  'country': 'Страна выдачи',
};

const docTypes = {
  'passport': 'Паспорт',
  'passport_ru': 'Паспорт РФ',
  'id': 'ID-карта',
  'visa': 'Виза',
  'license': 'Права',
  'birth': 'Свидетельство о рождении',
  'insurance': 'Страховка',
  'other': 'Документ',
};

String _digits(String s) => s.replaceAll('O', '0').replaceAll('Q', '0').replaceAll('D', '0').replaceAll('I', '1').replaceAll('L', '1').replaceAll('Z', '2').replaceAll('S', '5').replaceAll('B', '8').replaceAll('G', '6');

String _clean(String s) => s.replaceAll('<', ' ').replaceAll(RegExp(r'\s+'), ' ').trim();

/// YYMMDD → ДД.ММ.ГГГГ; [future] — срок действия (всегда 20xx), иначе дата рождения (век по смыслу).
String? _date(String raw, {required bool future, DateTime? now}) {
  final d = _digits(raw);
  if (!RegExp(r'^\d{6}$').hasMatch(d)) return null;
  final yy = int.parse(d.substring(0, 2)), mm = int.parse(d.substring(2, 4)), dd = int.parse(d.substring(4, 6));
  if (mm < 1 || mm > 12 || dd < 1 || dd > 31) return null;
  final cur = (now ?? DateTime.now()).year % 100;
  final year = future ? 2000 + yy : (yy > cur ? 1900 + yy : 2000 + yy);
  return '${dd.toString().padLeft(2, '0')}.${mm.toString().padLeft(2, '0')}.$year';
}

int _check(String s) {
  const w = [7, 3, 1];
  var sum = 0;
  for (var i = 0; i < s.length; i++) {
    final c = s.codeUnitAt(i);
    final v = c == 60 ? 0 : (c >= 48 && c <= 57 ? c - 48 : (c >= 65 && c <= 90 ? c - 55 : 0));
    sum += v * w[i % 3];
  }
  return sum % 10;
}

void _names(String line, DocFields f) {
  final parts = line.split('<<');
  final sur = _clean(parts.first);
  final given = parts.length > 1 ? _clean(parts.sublist(1).join(' ')) : '';
  if (sur.isNotEmpty) f['surname'] = sur;
  if (given.isNotEmpty) f['given'] = given;
}

// Кириллица, похожая на латиницу: при распознавании ещё и кириллицей MRZ иногда читается русскими буквами.
const _lookalike = {'А': 'A', 'В': 'B', 'Е': 'E', 'К': 'K', 'М': 'M', 'Н': 'H', 'О': 'O', 'Р': 'P', 'С': 'C', 'Т': 'T', 'Х': 'X', 'У': 'Y', 'І': 'I'};

String _latinize(String s) => s.split('').map((c) => _lookalike[c] ?? c).join();

// Внутренний паспорт РФ: имена в MRZ — особой таблицей (Ч=3, Ш=4, Ю=7, Я=8 …), обратно — в кириллицу.
const _ruMrz = {
  'A': 'А', 'B': 'Б', 'V': 'В', 'G': 'Г', 'D': 'Д', 'E': 'Е', '2': 'Ё', 'J': 'Ж', 'Z': 'З', 'I': 'И', 'Q': 'Й',
  'K': 'К', 'L': 'Л', 'M': 'М', 'N': 'Н', 'O': 'О', 'P': 'П', 'R': 'Р', 'S': 'С', 'T': 'Т', 'U': 'У', 'F': 'Ф',
  'H': 'Х', 'C': 'Ц', '3': 'Ч', '4': 'Ш', 'W': 'Щ', 'X': 'Ъ', 'Y': 'Ы', '9': 'Ь', '6': 'Э', '7': 'Ю', '8': 'Я',
};

String _ruName(String s) => s.split(' ').map((w) => w.split('').map((c) => _ruMrz[c] ?? c).join()).join(' ');

/// MRZ из текста: null — не нашли.
DocFields? parseMrz(String text, {DateTime? now}) {
  final lines = [
    for (final l in text.split('\n'))
      if (l.contains('<') || l.contains('«') || l.contains('»'))
        _latinize(l.toUpperCase())
            .replaceAll(RegExp(r'[«»]'), '<<') // распознавание часто склеивает «<<» в «»
            .replaceAll(RegExp(r'\s'), '')
            .replaceAll(RegExp(r'[^A-Z0-9<]'), '')
            .replaceAllMapped(RegExp(r'<[K<]{3,}$'), (m) => '<' * m[0]!.length) // хвост «<<<<» прочитан как «KKKK»
            .replaceFirstMapped(RegExp(r'^([PVAIC])<<(?=[A-Z]{3})'), (m) => '${m[1]}<') // «P«RUS» → «P<RUS»
  ].where((l) => l.length >= 28).toList();
  if (lines.length < 2) return null;
  final f = <String, String>{};
  String fix(String l, int n) => (l.length >= n ? l.substring(0, n) : l.padRight(n, '<'));
  // TD3 (паспорт, 2×44) или TD2 (2×36)
  for (var i = 0; i + 1 < lines.length; i++) {
    final a = lines[i], b = lines[i + 1];
    final td3 = a.length >= 40 && b.length >= 40;
    final td2 = !td3 && a.length >= 33 && b.length >= 33 && a.length <= 38;
    if ((td3 || td2) && RegExp(r'^[PVAICS][A-Z<]').hasMatch(a)) {
      final n = td3 ? 44 : 36;
      final l1 = fix(a, n), l2 = fix(b, n);
      f['type'] = l1[0] == 'P' ? 'passport' : (l1[0] == 'V' ? 'visa' : 'id');
      f['country'] = _clean(l1.substring(2, 5));
      _names(l1.substring(5), f);
      final num = l2.substring(0, 9).replaceAll('<', '');
      if (num.isNotEmpty) f['number'] = num;
      f['nationality'] = _clean(l2.substring(10, 13));
      final birth = _date(l2.substring(13, 19), future: false, now: now);
      if (birth != null) f['birth'] = birth;
      final sex = l2[20];
      if (sex == 'M' || sex == 'F') f['sex'] = sex;
      final exp = _date(l2.substring(21, 27), future: true, now: now);
      if (exp != null) f['expiry'] = exp;
      if (td3 && l1.startsWith('PNRUS')) _ruPassport(l2, f, now);
      return f;
    }
  }
  // TD1 (ID-карта, 3×30)
  for (var i = 0; i + 2 < lines.length; i++) {
    final a = fix(lines[i], 30), b = fix(lines[i + 1], 30), c = fix(lines[i + 2], 30);
    if (!RegExp(r'^[IAC][A-Z<]').hasMatch(a)) continue;
    f['type'] = 'id';
    f['country'] = _clean(a.substring(2, 5));
    final num = a.substring(5, 14).replaceAll('<', '');
    if (num.isNotEmpty) f['number'] = num;
    final birth = _date(b.substring(0, 6), future: false, now: now);
    if (birth != null) f['birth'] = birth;
    final sex = b[7];
    if (sex == 'M' || sex == 'F') f['sex'] = sex;
    final exp = _date(b.substring(8, 14), future: true, now: now);
    if (exp != null) f['expiry'] = exp;
    f['nationality'] = _clean(b.substring(15, 18));
    _names(c, f);
    return f;
  }
  return null;
}

/// Внутренний паспорт РФ (MRZ «PNRUS…»): имена — кириллицей, серия и номер полностью
/// (в поле номера — 3 последние цифры серии и номер, первая цифра серии — в дополнительных данных),
/// дата выдачи и код подразделения — тоже там. Срока действия у него нет.
void _ruPassport(String l2, DocFields f, DateTime? now) {
  for (final k in ['surname', 'given']) {
    if (f[k] != null) f[k] = _ruName(f[k]!);
  }
  final num = _digits(l2.substring(0, 9)), opt = _digits(l2.substring(28, 42));
  if (RegExp(r'^\d{9}$').hasMatch(num) && RegExp(r'^\d{13}').hasMatch(opt)) {
    f['number'] = '${opt[0]}${num.substring(0, 1)} ${num.substring(1, 3)} ${num.substring(3)}';
    final issued = _date(opt.substring(1, 7), future: false, now: now);
    if (issued != null) f['issued'] = issued;
  }
  f['country'] = 'RUS';
  f['nationality'] = 'RUS';
  f['type'] = 'passport_ru'; // внутренний, не загранпаспорт
}

/// Проверка контрольной цифры номера (для подсказки «проверьте номер»).
bool mrzNumberOk(String line2) => line2.length >= 10 && _check(line2.substring(0, 9)) == int.tryParse(_digits(line2[9]));

final _dateRe = RegExp(r'\b(\d{1,2})[./-](\d{1,2})[./-](\d{4}|\d{2})\b');

DateTime? parseDmy(String s) {
  final m = _dateRe.firstMatch(s);
  if (m == null) return null;
  var y = int.parse(m[3]!);
  if (y < 100) y += 2000;
  final mo = int.parse(m[2]!), d = int.parse(m[1]!);
  if (mo < 1 || mo > 12 || d < 1 || d > 31) return null;
  return DateTime(y, mo, d);
}

String _fmt(DateTime d) => '${d.day.toString().padLeft(2, '0')}.${d.month.toString().padLeft(2, '0')}.${d.year}';

/// Любой документ: сначала MRZ, иначе тип по словам и даты (самая поздняя будущая — срок действия).
DocFields recognizeDoc(String text, {DateTime? now}) {
  now ??= DateTime.now();
  final mrz = parseMrz(text, now: now);
  if (mrz != null) return mrz;
  final low = text.toLowerCase();
  final f = <String, String>{};
  bool has(List<String> w) => w.any(low.contains);
  f['type'] = has(['driving licence', 'driving license', 'permis de conduire', 'führerschein', 'водительское', 'permiso de conducción', 'carta de condução', 'patente'])
      ? 'license'
      // паспорт — раньше свидетельства: в каждом паспорте есть «дата / место рождения»
      : has(['passport', 'паспорт', 'reisepass', 'pasaporte', 'passaporte'])
          // «ПАСПОРТ» без «PASSPORT» и не «загранпаспорт» — внутренний паспорт РФ
          ? (has(['паспорт']) && !has(['passport', 'загран', 'заграничный']) ? 'passport_ru' : 'passport')
          : has(['birth certificate', 'свидетельство о рождении', 'geburtsurkunde', 'certificado de nacimiento', 'acta de nacimiento', 'certidão de nascimento'])
              ? 'birth'
              : has(['visa', 'виза'])
                  ? 'visa'
                  : has(['insurance', 'страхов', 'versicherung', 'seguro', 'policy'])
                      ? 'insurance'
                      : has(['identity card', 'id card', 'personalausweis', 'удостоверение личности', 'documento nacional', 'carte d\'identité'])
                          ? 'id'
                          : 'other';
  // явная подпись срока: «4b.», «Date of expiry», «Valid until», «Действителен до», «gültig bis»
  final lines = text.split('\n');
  for (var i = 0; i < lines.length; i++) {
    final l = lines[i].toLowerCase();
    if (RegExp(r'(^|\s)4b[.)]|expir|valid until|valid to|действителен до|действует до|срок действия|gültig bis|ablauf|caducidad|validade|válido hasta').hasMatch(l)) {
      final d = parseDmy(lines[i]) ?? (i + 1 < lines.length ? parseDmy(lines[i + 1]) : null);
      if (d != null) f['expiry'] = _fmt(d);
    }
    if (RegExp(r'(^|\s)3[.)]|date of birth|дата рождения|geburtsdatum|fecha de nacimiento|data de nascimento').hasMatch(l)) {
      final d = parseDmy(lines[i]) ?? (i + 1 < lines.length ? parseDmy(lines[i + 1]) : null);
      if (d != null && d.isBefore(now)) f['birth'] = _fmt(d);
    }
    if (RegExp(r'(^|\s)4a[.)]|date of issue|дата выдачи|ausstellungsdatum|fecha de expedición|data de emissão').hasMatch(l)) {
      final d = parseDmy(lines[i]) ?? (i + 1 < lines.length ? parseDmy(lines[i + 1]) : null);
      if (d != null && d.isBefore(now)) f['issued'] = _fmt(d);
    }
    if (RegExp(r'(^|\s)5[.)]\s').hasMatch(l) && f['type'] == 'license') {
      final n = lines[i].replaceFirst(RegExp(r'^\s*5[.)]\s*'), '').trim();
      if (n.length >= 5) f['number'] = n;
    }
  }
  if (!f.containsKey('expiry') && f['type'] != 'passport_ru') {
    // подписи нет — берём самую позднюю будущую дату и помечаем «угадано, проверьте»
    final future = [for (final m in _dateRe.allMatches(text)) parseDmy(m[0]!)].whereType<DateTime>().where((d) => d.isAfter(now!)).toList()..sort();
    if (future.isNotEmpty) {
      f['expiry'] = _fmt(future.last);
      f['_guess'] = 'expiry';
    }
  }
  return f;
}

/// Название по типу: «Паспорт — Anna» (одинаковые различает DocsService.uniqueTitle).
String docTitle(DocFields f) {
  final type = docTypes[f['type'] ?? 'other'] ?? 'Документ';
  final g = (f['given'] ?? '').split(' ').first;
  if (g.isEmpty || g.contains(RegExp(r'\d'))) return type;
  return '$type — ${g[0]}${g.substring(1).toLowerCase()}';
}

/// «ДД.ММ.ГГГГ» → мс (0 — не дата).
int dmyToMs(String? s) => s == null ? 0 : (parseDmy(s)?.millisecondsSinceEpoch ?? 0);
