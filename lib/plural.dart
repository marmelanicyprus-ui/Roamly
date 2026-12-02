// Числа со словами: «1 участник, 2 участника, 5 участников» (русские падежи; в других языках — через tr).
import 'i18n.dart';

/// «3 участника». Для русского — три формы, для остальных языков — строка «участников: N» из словаря.
String membersLabel(int n) {
  if (lang != 'ru') return trf('участников: {0}', [n]);
  return '$n ${_form(n, 'участник', 'участника', 'участников')}';
}

/// «2 телефона».
String phonesLabel(int n) {
  if (lang != 'ru') return trf('телефонов: {0}', [n]);
  return '$n ${_form(n, 'телефон', 'телефона', 'телефонов')}';
}

String _form(int n, String one, String few, String many) {
  final m10 = n % 10, m100 = n % 100;
  if (m100 >= 11 && m100 <= 14) return many;
  if (m10 == 1) return one;
  if (m10 >= 2 && m10 <= 4) return few;
  return many;
}
