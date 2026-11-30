// Языки интерфейса (ТЗ 11): русский — исходный, переводы — словари «русская строка → перевод».
// Встроены английский, немецкий, испанский, португальский; сервер может прислать правки из админки
// (GET /i18n/<язык>, хранится в kv `i18n:<язык>`). Нет перевода — показываем английский, потом русский.
import 'i18n_de.dart';
import 'i18n_en.dart';
import 'i18n_es.dart';
import 'i18n_pt.dart';

const languages = {'ru': 'Русский', 'en': 'English', 'de': 'Deutsch', 'es': 'Español', 'pt': 'Português'};

String lang = 'ru';
Map<String, String> _server = {};

const _builtin = {'en': i18nEn, 'de': i18nDe, 'es': i18nEs, 'pt': i18nPt};

void setLanguage(String code, {Map<String, String>? server}) {
  lang = languages.containsKey(code) ? code : 'ru';
  _server = server ?? {};
}

String tr(String ru) {
  if (lang == 'ru') return ru;
  return _server[ru] ?? _builtin[lang]?[ru] ?? (lang == 'en' ? null : i18nEn[ru]) ?? ru;
}

/// Строка с подстановками: {0}, {1}…
String trf(String ru, List<Object?> args) {
  var s = tr(ru);
  for (var i = 0; i < args.length; i++) {
    s = s.replaceAll('{$i}', '${args[i] ?? ''}');
  }
  return s;
}
