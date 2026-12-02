// Текстовый слой PDF — без OCR и без интернета. ML Kit на телефоне читает только латиницу (кириллицы у него нет),
// поэтому у PDF с текстом (билеты, брони, программы маршрутов из Word) текст берётся прямо из файла: так читается и кириллица.
// Разбираются: потоки FlateDecode, объектные потоки (ObjStm), шрифты с ToUnicode (Type0 / Identity-H) и простые шрифты.
// Сканы и фото (картинки без текста) вернут пустую строку — для них остаётся распознавание латиницы.
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

class _Obj {
  String dict = '';
  Uint8List? data; // распакованный поток
}

/// Текст из PDF (страницы по порядку). Пустая строка — текстового слоя нет.
String pdfTextLayer(List<int> bytes, {int maxPages = 60}) {
  try {
    return _extract(bytes, maxPages);
  } catch (_) {
    return '';
  }
}

Uint8List? _inflate(List<int> d) {
  try {
    return Uint8List.fromList(ZLibDecoder().convert(d));
  } catch (_) {
    // «хвост» с лишними байтами или без заголовка zlib
    try {
      return Uint8List.fromList(ZLibCodec(raw: true).decode(d.sublist(2)));
    } catch (_) {
      return null;
    }
  }
}

Map<int, _Obj> _parseObjects(Uint8List raw) {
  final src = latin1.decode(raw);
  final objs = <int, _Obj>{};
  final head = RegExp(r'(\d+)\s+(\d+)\s+obj\b');
  final ms = head.allMatches(src).toList();
  for (var k = 0; k < ms.length; k++) {
    final m = ms[k];
    final num = int.parse(m.group(1)!);
    final end = src.indexOf('endobj', m.end);
    final body = src.substring(m.end, end < 0 ? (k + 1 < ms.length ? ms[k + 1].start : src.length) : end);
    final o = _Obj();
    final si = RegExp(r'stream\r?\n').firstMatch(body);
    if (si == null) {
      o.dict = body;
    } else {
      o.dict = body.substring(0, si.start);
      var e = body.lastIndexOf('endstream');
      if (e < 0) e = body.length;
      final startAbs = m.end + si.end;
      var endAbs = m.end + e;
      // убрать перевод строки перед endstream
      while (endAbs > startAbs && (raw[endAbs - 1] == 10 || raw[endAbs - 1] == 13)) {
        endAbs--;
      }
      final data = Uint8List.sublistView(raw, startAbs, endAbs);
      o.data = o.dict.contains('FlateDecode') ? _inflate(data) : Uint8List.fromList(data);
    }
    objs[num] = o;
  }
  // объектные потоки: внутри лежат словари страниц и шрифтов
  for (final o in List.of(objs.values)) {
    if (o.data == null || !o.dict.contains('/ObjStm')) continue;
    final n = int.tryParse(RegExp(r'/N\s+(\d+)').firstMatch(o.dict)?.group(1) ?? '') ?? 0;
    final first = int.tryParse(RegExp(r'/First\s+(\d+)').firstMatch(o.dict)?.group(1) ?? '') ?? 0;
    final text = latin1.decode(o.data!);
    final nums = RegExp(r'\d+').allMatches(text.substring(0, first.clamp(0, text.length))).map((x) => int.parse(x.group(0)!)).toList();
    for (var i = 0; i < n && i * 2 + 1 < nums.length; i++) {
      final off = first + nums[i * 2 + 1];
      final next = i + 1 < n && i * 2 + 3 < nums.length ? first + nums[i * 2 + 3] : text.length;
      if (off >= text.length) continue;
      objs.putIfAbsent(nums[i * 2], () => _Obj()..dict = text.substring(off, next.clamp(off, text.length)));
    }
  }
  return objs;
}

/// ToUnicode: код → строка; [bytes] — сколько байт на код (1 или 2).
class _CMap {
  final map = <int, String>{};
  int bytes = 1;
}

String _utf16(String hex) {
  final h = hex.replaceAll(RegExp(r'\s'), '');
  final units = <int>[];
  for (var i = 0; i + 3 < h.length + 0 && i + 4 <= h.length; i += 4) {
    units.add(int.parse(h.substring(i, i + 4), radix: 16));
  }
  if (h.length == 2) return String.fromCharCode(int.parse(h, radix: 16));
  return String.fromCharCodes(units);
}

_CMap _parseCMap(String t) {
  final c = _CMap();
  for (final blk in RegExp(r'beginbfchar(.*?)endbfchar', dotAll: true).allMatches(t)) {
    for (final m in RegExp(r'<([0-9A-Fa-f]+)>\s*<([0-9A-Fa-f\s]+)>').allMatches(blk.group(1)!)) {
      if (m.group(1)!.length >= 4) c.bytes = 2;
      c.map[int.parse(m.group(1)!, radix: 16)] = _utf16(m.group(2)!);
    }
  }
  for (final blk in RegExp(r'beginbfrange(.*?)endbfrange', dotAll: true).allMatches(t)) {
    for (final m in RegExp(r'<([0-9A-Fa-f]+)>\s*<([0-9A-Fa-f]+)>\s*(<[0-9A-Fa-f\s]+>|\[[^\]]*\])').allMatches(blk.group(1)!)) {
      if (m.group(1)!.length >= 4) c.bytes = 2;
      final lo = int.parse(m.group(1)!, radix: 16), hi = int.parse(m.group(2)!, radix: 16);
      final d = m.group(3)!;
      if (d.startsWith('[')) {
        final items = RegExp(r'<([0-9A-Fa-f\s]+)>').allMatches(d).toList();
        for (var i = 0; i < items.length && lo + i <= hi; i++) {
          c.map[lo + i] = _utf16(items[i].group(1)!);
        }
      } else {
        final base = _utf16(d.substring(1, d.length - 1));
        if (base.isEmpty) continue;
        for (var code = lo; code <= hi && code - lo < 65536; code++) {
          c.map[code] = base.substring(0, base.length - 1) + String.fromCharCode(base.codeUnitAt(base.length - 1) + code - lo);
        }
      }
    }
  }
  return c;
}

String _extract(List<int> bytes, int maxPages) {
  final raw = Uint8List.fromList(bytes);
  if (raw.length < 20) return '';
  final objs = _parseObjects(raw);

  // шрифты → ToUnicode
  final cmaps = <int, _CMap?>{};
  _CMap? cmapOf(int fontNum) => cmaps.putIfAbsent(fontNum, () {
        final f = objs[fontNum];
        final tu = RegExp(r'/ToUnicode\s+(\d+)\s+\d+\s+R').firstMatch(f?.dict ?? '')?.group(1);
        final d = tu == null ? null : objs[int.parse(tu)]?.data;
        return d == null ? null : _parseCMap(latin1.decode(d));
      });

  Map<String, int> fontsIn(String res) {
    var fd = '';
    final inl = RegExp(r'/Font\s*<<(.*?)>>', dotAll: true).firstMatch(res);
    if (inl != null) {
      fd = inl.group(1)!;
    } else {
      final ref = RegExp(r'/Font\s+(\d+)\s+\d+\s+R').firstMatch(res);
      if (ref != null) fd = objs[int.parse(ref.group(1)!)]?.dict ?? '';
    }
    return {for (final m in RegExp(r'/([^\s/<>\[\]()]+)\s+(\d+)\s+\d+\s+R').allMatches(fd)) m.group(1)!: int.parse(m.group(2)!)};
  }

  // страницы по порядку номеров объектов (порядок Kids точнее, но номера обычно совпадают с порядком)
  final pageNums = <int>[
    for (final e in objs.entries)
      if (RegExp(r'/Type\s*/Page(?![a-zA-Z])').hasMatch(e.value.dict)) e.key
  ];
  // порядок из дерева страниц, если читается
  final order = <int>[];
  void walk(int n, int depth) {
    final o = objs[n];
    if (o == null || depth > 12) return;
    if (RegExp(r'/Type\s*/Pages').hasMatch(o.dict)) {
      final kids = RegExp(r'/Kids\s*\[(.*?)\]', dotAll: true).firstMatch(o.dict)?.group(1) ?? '';
      for (final k in RegExp(r'(\d+)\s+\d+\s+R').allMatches(kids)) {
        walk(int.parse(k.group(1)!), depth + 1);
      }
    } else if (pageNums.contains(n)) {
      order.add(n);
    }
  }

  for (final e in objs.entries) {
    if (RegExp(r'/Type\s*/Catalog').hasMatch(e.value.dict)) {
      final root = RegExp(r'/Pages\s+(\d+)\s+\d+\s+R').firstMatch(e.value.dict)?.group(1);
      if (root != null) walk(int.parse(root), 0);
    }
  }
  final pages = order.isNotEmpty ? order : pageNums..sort();
  final all = <String, int>{};
  for (final o in objs.values) {
    if (o.dict.contains('/Font')) all.addAll(fontsIn(o.dict));
  }

  final out = StringBuffer();
  for (final pn in pages.take(maxPages)) {
    final page = objs[pn]!;
    var res = RegExp(r'/Resources\s*<<.*', dotAll: true).firstMatch(page.dict)?.group(0) ?? '';
    if (res.isEmpty) {
      final r = RegExp(r'/Resources\s+(\d+)\s+\d+\s+R').firstMatch(page.dict)?.group(1);
      if (r != null) res = objs[int.parse(r)]?.dict ?? '';
    }
    final fonts = {...all, ...fontsIn(res)};
    final cont = RegExp(r'/Contents\s*(\[.*?\]|\d+\s+\d+\s+R)', dotAll: true).firstMatch(page.dict)?.group(1) ?? '';
    for (final c in RegExp(r'(\d+)\s+\d+\s+R').allMatches(cont)) {
      final d = objs[int.parse(c.group(1)!)]?.data;
      if (d != null) out.write(_content(latin1.decode(d), fonts, cmapOf));
    }
    out.writeln();
  }
  return out.toString().replaceAll(RegExp(r'[ \t]+\n'), '\n').replaceAll(RegExp(r'\n{3,}'), '\n\n').trim();
}

final _op = RegExp(
  r'/([^\s/\[\]()<>]+)\s+[-\d.]+\s+Tf'
  r'|\[((?:[^\]\\(]|\\.|\((?:\\.|[^\\)])*\))*)\]\s*TJ'
  r'|(\((?:\\.|[^\\)])*\)|<[0-9A-Fa-f\s]*>)\s*(?:Tj|\x27|")'
  r'|([-\d.]+)\s+([-\d.]+)\s+T[dD]'
  r'|[-\d.]+\s+[-\d.]+\s+[-\d.]+\s+[-\d.]+\s+[-\d.]+\s+([-\d.]+)\s+Tm'
  r'|(T\*)|(ET)|(BT)',
  dotAll: true,
);

String _content(String s, Map<String, int> fonts, _CMap? Function(int) cmapOf) {
  final out = StringBuffer();
  _CMap? cm;
  double? lastY;
  var needSpace = false;
  void put(String t) {
    if (t.isEmpty) return;
    if (needSpace && out.isNotEmpty && !out.toString().endsWith('\n') && !out.toString().endsWith(' ')) out.write(' ');
    needSpace = false;
    out.write(t);
  }

  String decode(String lit) {
    final b = <int>[];
    if (lit.startsWith('<')) {
      final h = lit.substring(1, lit.length - 1).replaceAll(RegExp(r'\s'), '');
      for (var i = 0; i + 2 <= h.length; i += 2) {
        b.add(int.parse(h.substring(i, i + 2), radix: 16));
      }
    } else {
      final t = lit.substring(1, lit.length - 1);
      for (var i = 0; i < t.length; i++) {
        var c = t.codeUnitAt(i);
        if (c == 0x5C && i + 1 < t.length) {
          final n = t[++i];
          switch (n) {
            case 'n':
              c = 10;
            case 'r':
              c = 13;
            case 't':
              c = 9;
            case 'b':
              c = 8;
            case 'f':
              c = 12;
            default:
              if (RegExp(r'[0-7]').hasMatch(n)) {
                var v = int.parse(n);
                for (var k = 0; k < 2 && i + 1 < t.length && RegExp(r'[0-7]').hasMatch(t[i + 1]); k++) {
                  v = v * 8 + int.parse(t[++i]);
                }
                c = v & 255;
              } else {
                c = n.codeUnitAt(0);
              }
          }
        }
        b.add(c);
      }
    }
    final sb = StringBuffer();
    if (cm != null && cm.map.isNotEmpty) {
      final w = cm.bytes;
      for (var i = 0; i + w <= b.length; i += w) {
        final code = w == 2 ? (b[i] << 8) | b[i + 1] : b[i];
        sb.write(cm.map[code] ?? '');
      }
    } else {
      for (final x in b) {
        if (x >= 32) sb.writeCharCode(x);
      }
    }
    return sb.toString();
  }

  var curY = 0.0;
  var moved = false;
  // перед показом текста: сдвиг по вертикали — новая строка, по горизонтали — пробел между словами
  void beforeShow() {
    if (!moved) return;
    moved = false;
    if (lastY != null && (curY - lastY!).abs() > 1) {
      if (out.isNotEmpty && !out.toString().endsWith('\n')) out.write('\n');
      needSpace = false;
    } else {
      needSpace = true;
    }
    lastY = curY;
  }

  for (final m in _op.allMatches(s)) {
    if (m.group(1) != null) {
      final n = fonts[m.group(1)!];
      cm = n == null ? null : cmapOf(n);
    } else if (m.group(2) != null) {
      beforeShow();
      for (final p in RegExp(r'\((?:\\.|[^\\)])*\)|<[0-9A-Fa-f\s]*>|-?\d+(?:\.\d+)?').allMatches(m.group(2)!)) {
        final t = p.group(0)!;
        if (t.startsWith('(') || t.startsWith('<')) {
          put(decode(t));
        } else if ((double.tryParse(t) ?? 0) < -250) {
          needSpace = true;
        }
      }
    } else if (m.group(3) != null) {
      beforeShow();
      put(decode(m.group(3)!));
    } else if (m.group(4) != null) {
      curY += double.tryParse(m.group(5)!) ?? 0;
      moved = true;
    } else if (m.group(6) != null) {
      curY = double.tryParse(m.group(6)!) ?? curY;
      moved = true;
    } else if (m.group(7) != null) {
      curY -= 12;
      moved = true;
    } else if (m.group(9) != null) {
      curY = 0;
      moved = true;
    }
  }
  return out.toString();
}
