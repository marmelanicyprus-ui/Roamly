import 'package:flutter_test/flutter_test.dart';
import 'package:roamly/docs/doc_recognize.dart';

void main() {
  final now = DateTime(2026, 11, 30);
  test('паспорт по MRZ (TD3)', () {
    final f = recognizeDoc('''
PASSPORT  UTOPIA
P<UTOERIKSSON<<ANNA<MARIA<<<<<<<<<<<<<<<<<<<
L898902C36UTO7408122F3204159ZE184226B<<<<<10
''', now: now);
    expect(f['type'], 'passport');
    expect(f['surname'], 'ERIKSSON');
    expect(f['given'], 'ANNA MARIA');
    expect(f['number'], 'L898902C3');
    expect(f['nationality'], 'UTO');
    expect(f['birth'], '12.08.1974');
    expect(f['sex'], 'F');
    expect(f['expiry'], '15.04.2032');
    expect(docTitle(f), 'Паспорт — Anna');
  });

  test('ID-карта по MRZ (TD1) с ошибками распознавания', () {
    final f = recognizeDoc('''
I<UTOD231458907<<<<<<<<<<<<<<<
74O8122F3204159UTO<<<<<<<<<<<6
ERIKSSON<<ANNA<MARIA<<<<<<<<<<
''', now: now);
    expect(f['type'], 'id');
    expect(f['number'], 'D23145890');
    expect(f['birth'], '12.08.1974');
    expect(f['expiry'], '15.04.2032');
    expect(f['given'], 'ANNA MARIA');
  });

  test('права (ЕС) — срок по полю 4b', () {
    final f = recognizeDoc('''
DRIVING LICENCE
1. MUSTERMANN
2. ERIKA
3. 12.08.1985 BERLIN
4a. 01.03.2019
4b. 28.02.2034
5. B072RRE2I55
''', now: now);
    expect(f['type'], 'license');
    expect(f['expiry'], '28.02.2034');
    expect(f['birth'], '12.08.1985');
    expect(f['issued'], '01.03.2019');
    expect(f['number'], 'B072RRE2I55');
  });

  test('загранпаспорт РФ без читаемой MRZ — паспорт, а не свидетельство о рождении', () {
    final f = recognizeDoc('''РОССИЙСКАЯ ФЕДЕРАЦИЯ / RUSSIAN FEDERATION
ПАСПОРТ / PASSPORT
Дата рождения / Date of birth
12.03.1985
Место рождения / Place of birth
МОСКВА / USSR
Дата окончания срока / Date of expiry
15.06.2031''', now: DateTime(2026, 12, 2));
    expect(f['type'], 'passport');
    expect(f['expiry'], '15.06.2031');
  });

  test('свидетельство о рождении по-прежнему распознаётся', () {
    expect(recognizeDoc('СВИДЕТЕЛЬСТВО О РОЖДЕНИИ\nродился 01.02.2020', now: DateTime(2026, 12, 2))['type'], 'birth');
  });

  test('MRZ, где «<<» распознались как «»', () {
    final f = recognizeDoc('''PASSPORT
P«RUSIVANOV«IVAN««««««««««««««««««««««««««««
7512345674RUS8503122M3106157««««««««««««««06''', now: DateTime(2026, 12, 2));
    expect(f['type'], 'passport');
    expect(f['surname'], 'IVANOV');
  });
}
