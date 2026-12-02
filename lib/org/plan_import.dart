// План по дням (п. 10): импорт маршрута из DOCX / PDF / текста, «шапка» дня, треки GPX/KML.
// Правило: распознанное проверяет гид — участникам ничего не уходит, пока он не нажал «Добавить в план».
import 'dart:convert';
import 'dart:io';

import 'package:archive/archive.dart';
import 'package:file_selector/file_selector.dart' show openFile;
import 'package:flutter/material.dart';
import 'package:google_mlkit_text_recognition/google_mlkit_text_recognition.dart';
import 'package:intl/intl.dart';
import 'package:path/path.dart' as p;
import 'package:path_provider/path_provider.dart';
import 'package:printing/printing.dart';

import '../app_state.dart';
import '../bookings/pdf_text.dart';
import '../data.dart';
import '../docs/docs_screens.dart' show pickDocFile;
import '../i18n.dart';
import 'common_ui.dart';
import 'org.dart';

// ---------------- разбор текста маршрута ----------------

class DraftItem {
  String hm, title;
  DraftItem(this.hm, this.title);
}

class DraftDay {
  DateTime day;
  String title;
  final List<DraftItem> items = [];
  final List<String> note = [];
  bool unsure; // дата угадана по «День N» или без года
  bool outside; // дата вне дат поездки — в план не попадёт, пока гид не выберет день
  DraftDay(this.day, this.title, {this.unsure = false, this.outside = false});
}

const _months = {
  'янв': 1, 'фев': 2, 'мар': 3, 'апр': 4, 'мая': 5, 'май': 5, 'июн': 6, 'июл': 7, 'авг': 8, 'сен': 9, 'окт': 10, 'ноя': 11, 'дек': 12,
  'jan': 1, 'feb': 2, 'mar': 3, 'apr': 4, 'may': 5, 'jun': 6, 'jul': 7, 'aug': 8, 'sep': 9, 'oct': 10, 'nov': 11, 'dec': 12,
  'ene': 1, 'abr': 4, 'ago': 8, 'dic': 12,
};

/// Разложить текст маршрута по дням поездки. Строки с датой («8.01», «8 января», «День 3») начинают день;
/// строки со временем («09:00 старт») — пункты плана; остальное — описание дня.
List<DraftDay> parseRoute(String text, DateTime tripStart, DateTime tripEnd) {
  final out = <DraftDay>[];
  final start = DateTime(tripStart.year, tripStart.month, tripStart.day);
  DateTime fit(int d, int m, int? y) {
    var year = y ?? start.year;
    if (year < 100) year += 2000;
    var dt = DateTime(year, m, d);
    // без года: ближайшая к поездке дата (поездка через Новый год)
    if (y == null && dt.isBefore(start.subtract(const Duration(days: 60)))) dt = DateTime(year + 1, m, d);
    return dt;
  }

  final numDate = RegExp(r'^\s*(?:[*•\-–]\s*)?(\d{1,2})[./](\d{1,2})(?:[./](\d{2,4}))?\b[\s.:,–—\-)]*(.*)$');
  // \b в Dart — только для латиницы, поэтому после русского месяца — явный разделитель
  final wordDate = RegExp(r'^\s*(?:[*•\-–]\s*)?(\d{1,2})\s+([A-Za-zА-Яа-яё]{3,})\.?(?:\s+(\d{4}))?(?=[\s.:,–—\-)]|$)[\s.:,–—\-)]*(.*)$');
  final dayN = RegExp(r'^\s*(?:день|day|día|dia|tag)\s*(\d{1,2})(?!\d)[\s.:,–—\-)]*(.*)$', caseSensitive: false);
  final time = RegExp(r'^\s*(?:[*•\-–]\s*)?(\d{1,2})[:.](\d{2})\s*(?:[–\-]\s*\d{1,2}[:.]\d{2})?\s*[\-–:—]?\s*(.+)$');
  for (final raw in const LineSplitter().convert(text)) {
    final line = raw.trim();
    if (line.isEmpty) continue;
    DraftDay? nd;
    final a = numDate.firstMatch(line);
    final w = a == null ? wordDate.firstMatch(line) : null;
    final dn = a == null && w == null ? dayN.firstMatch(line) : null;
    if (a != null) {
      final d = int.parse(a.group(1)!), m = int.parse(a.group(2)!);
      if (d >= 1 && d <= 31 && m >= 1 && m <= 12) nd = DraftDay(fit(d, m, a.group(3) == null ? null : int.parse(a.group(3)!)), a.group(4)!.trim());
    } else if (w != null) {
      final mk = w.group(2)!.toLowerCase();
      final m = _months.entries.where((e) => mk.startsWith(e.key)).firstOrNull?.value;
      if (m != null) nd = DraftDay(fit(int.parse(w.group(1)!), m, w.group(3) == null ? null : int.parse(w.group(3)!)), w.group(4)!.trim());
    } else if (dn != null) {
      nd = DraftDay(start.add(Duration(days: int.parse(dn.group(1)!) - 1)), dn.group(2)!.trim(), unsure: true);
    }
    if (nd != null) {
      final inRange = !nd.day.isBefore(start.subtract(const Duration(days: 1))) && !nd.day.isAfter(tripEnd.add(const Duration(days: 1)));
      final tm = time.firstMatch(line);
      // «09.10 трансфер» внутри дня, когда 9 октября — не дата поездки, — это время 09:10
      final asTime = !inRange && a != null && a.group(3) == null && out.isNotEmpty && tm != null && int.parse(tm.group(1)!) < 24 && int.parse(tm.group(2)!) < 60;
      if (!asTime) {
        if (!inRange) nd.outside = true;
        final same = out.where((x) => DateUtils.isSameDay(x.day, nd!.day) && x.outside == nd.outside).firstOrNull;
        if (same != null) {
          if (same.title.isEmpty) same.title = nd.title;
          out.remove(same);
          out.add(same);
        } else {
          out.add(nd);
        }
        continue;
      }
    }
    if (out.isEmpty) continue; // до первой даты — вступление, пропускаем
    final t = time.firstMatch(line);
    final h = t == null ? -1 : int.parse(t.group(1)!);
    if (t != null && h < 24 && int.parse(t.group(2)!) < 60) {
      out.last.items.add(DraftItem('${h.toString().padLeft(2, '0')}:${t.group(2)}', t.group(3)!.trim()));
    } else {
      out.last.note.add(line);
    }
  }
  return out;
}

/// Текст из DOCX (word/document.xml): абзацы — строки.
String docxText(List<int> bytes) {
  final arc = ZipDecoder().decodeBytes(bytes);
  final f = arc.files.where((x) => x.name == 'word/document.xml').firstOrNull;
  if (f == null) return '';
  final xml = utf8.decode(f.content as List<int>, allowMalformed: true);
  final paras = xml.split(RegExp(r'</w:p>'));
  final out = StringBuffer();
  for (final para in paras) {
    final t = RegExp(r'<w:t[^>]*>([^<]*)</w:t>|<w:tab/>|<w:br/>').allMatches(para).map((m) => m.group(1) ?? (m.group(0) == '<w:tab/>' ? '\t' : '\n')).join();
    out.writeln(t.replaceAll('&amp;', '&').replaceAll('&lt;', '<').replaceAll('&gt;', '>').replaceAll('&quot;', '"').replaceAll('&apos;', "'"));
  }
  return out.toString();
}

/// Текст файла маршрута: DOCX, TXT, PDF / фото (распознавание на телефоне, все страницы).
Future<String> routeText(String path, {void Function(int page)? onPage}) async {
  final low = path.toLowerCase();
  if (low.endsWith('.docx')) return docxText(await File(path).readAsBytes());
  if (low.endsWith('.txt') || low.endsWith('.md')) return File(path).readAsString();
  if (low.endsWith('.pdf')) {
    // сначала текстовый слой: читает и кириллицу (у ML Kit на телефоне только латиница)
    final layer = pdfTextLayer(await File(path).readAsBytes());
    if (RegExp(r'[A-Za-zА-Яа-яЁё]').allMatches(layer).length >= 30) return layer;
  }
  final rec = TextRecognizer(script: TextRecognitionScript.latin);
  final tmp = <File>[];
  try {
    final out = StringBuffer();
    final images = <String>[];
    if (low.endsWith('.pdf')) {
      final dir = await getTemporaryDirectory();
      var i = 0;
      await for (final page in Printing.raster(await File(path).readAsBytes(), dpi: 200)) {
        final f = File(p.join(dir.path, 'route_${DateTime.now().millisecondsSinceEpoch}_$i.png'));
        await f.writeAsBytes(await page.toPng());
        tmp.add(f);
        images.add(f.path);
        onPage?.call(++i);
        if (i >= 40) break;
      }
    } else {
      images.add(path);
    }
    for (final img in images) {
      out.writeln((await rec.processImage(InputImage.fromFilePath(img))).text);
    }
    return out.toString();
  } finally {
    await rec.close();
    for (final f in tmp) {
      try {
        await f.delete();
      } catch (_) {}
    }
  }
}

// ---------------- треки GPX / KML ----------------

/// Точки трека из GPX (trkpt/rtept/wpt) или KML (coordinates). Не больше 500 (прорежено).
List<List<double>> parseTrack(String xml) {
  final pts = <List<double>>[];
  for (final m in RegExp(r'<(?:trkpt|rtept)\b[^>]*?lat="([\-\d.]+)"[^>]*?lon="([\-\d.]+)"').allMatches(xml)) {
    pts.add([double.parse(m.group(1)!), double.parse(m.group(2)!)]);
  }
  for (final m in RegExp(r'<(?:trkpt|rtept)\b[^>]*?lon="([\-\d.]+)"[^>]*?lat="([\-\d.]+)"').allMatches(xml)) {
    pts.add([double.parse(m.group(2)!), double.parse(m.group(1)!)]);
  }
  if (pts.isEmpty) {
    for (final c in RegExp(r'<coordinates>([^<]+)</coordinates>').allMatches(xml)) {
      for (final t in c.group(1)!.trim().split(RegExp(r'\s+'))) {
        final v = t.split(',');
        if (v.length >= 2) pts.add([double.parse(v[1]), double.parse(v[0])]);
      }
    }
  }
  if (pts.length <= 500) return pts;
  final step = pts.length / 500;
  return [for (var i = 0.0; i < pts.length; i += step) pts[i.floor()], pts.last];
}

/// Загрузить трек похода: линия на карте поездки + офлайн-карта вдоль трека.
Future<void> addTrack(BuildContext context, TripBundle b) async {
  final s = App.read(context);
  final messenger = ScaffoldMessenger.of(context);
  final f = await openFile();
  final path = f?.path;
  if (path == null) return;
  final low = path.toLowerCase();
  if (!low.endsWith('.gpx') && !low.endsWith('.kml') && !low.endsWith('.xml')) {
    messenger.showSnackBar(SnackBar(content: Text(tr('Нужен файл трека .gpx или .kml'))));
    return;
  }
  final pts = parseTrack(await File(path).readAsString());
  if (pts.length < 2) {
    messenger.showSnackBar(SnackBar(content: Text(tr('В файле не нашлось точек маршрута'))));
    return;
  }
  final name = p.basenameWithoutExtension(path);
  await s.repo.putObj(b.trip.id, kTrack, newId(), {'name': name, 'pts': pts});
  s.offlineMaps.corridor(b.trip.id, [for (final x in pts) (x[0], x[1])], prefix: 'track');
  messenger.showSnackBar(SnackBar(content: Text(trf('Маршрут «{0}» на карте поездки', [name]))));
}

// ---------------- экран черновика ----------------

class RouteImportScreen extends StatefulWidget {
  const RouteImportScreen({super.key, required this.b});
  final TripBundle b;
  @override
  State<RouteImportScreen> createState() => _RouteImportScreenState();
}

class _RouteImportScreenState extends State<RouteImportScreen> {
  List<DraftDay>? _days;
  String _status = '';
  String? _path;
  bool _saving = false;
  bool _attach = false;
  bool _failed = false;

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addPostFrameCallback((_) => _pick());
  }

  Future<void> _pick() async {
    final path = await pickDocFile(context, extra: const ['docx', 'txt']);
    if (path == null) {
      if (mounted && _days == null) Navigator.pop(context);
      return;
    }
    setState(() {
      _path = path;
      _failed = false;
      _status = tr('Читаю маршрут…');
    });
    try {
      final text = await routeText(path, onPage: (i) {
        if (mounted) setState(() => _status = trf('Страница {0}…', [i]));
      });
      final days = parseRoute(text, widget.b.trip.start, widget.b.trip.end);
      if (mounted) setState(() => _days = days);
    } catch (e) {
      if (mounted) {
        setState(() {
          _failed = true;
          _status = trf('Не удалось прочитать файл: {0}', ['$e']);
        });
      }
    }
  }

  bool _inTrip(DateTime d) {
    final t = widget.b.trip;
    final x = DateTime(d.year, d.month, d.day);
    return !x.isBefore(DateTime(t.start.year, t.start.month, t.start.day)) && !x.isAfter(DateTime(t.end.year, t.end.month, t.end.day));
  }

  Future<void> _apply() async {
    final s = App.read(context);
    final b = widget.b;
    setState(() => _saving = true);
    var n = 0, skipped = 0;
    final tz = await s.org.tripTz(b.trip.id);
    final have = {for (final i in await s.repo.plan(b.trip.id)) '${dayKey(tz.dayOf(i.when))}|${i.hm}|${i.title.toLowerCase()}'};
    for (final d in _days!) {
      if (d.outside) {
        skipped++;
        continue;
      }
      final key = dayKey(d.day);
      final old = (await s.repo.obj('day:${b.trip.id}:$key'))?.data ?? const {};
      final oldNote = '${old['note'] ?? ''}';
      final newNote = d.note.join('\n');
      await s.repo.putObj(b.trip.id, kDay, 'day:${b.trip.id}:$key', {
        ...old,
        if (d.title.isNotEmpty) 'title': d.title,
        if (newNote.isNotEmpty && !oldNote.contains(newNote)) 'note': [if (oldNote.isNotEmpty) oldNote, newNote].join('\n'),
      });
      for (final it in d.items) {
        // один и тот же пункт при повторном импорте не дублируется
        if (have.contains('${dayKey(d.day)}|${it.hm}|${it.title.toLowerCase()}')) continue;
        await s.repo.addPlanItem(PlanItem(id: newId(), tripId: b.trip.id, day: d.day, time: it.hm, title: it.title, at: tripMoment(tz, d.day, it.hm)));
        n++;
      }
    }
    // исходный файл — всем в «Важное», только если гид отметил
    if (_path != null && _attach) {
      await s.media.addFile(b, _path!, p.basename(_path!), mime: _path!.toLowerCase().endsWith('.pdf') ? 'application/pdf' : null, channel: 1);
    }
    if (!mounted) return;
    ScaffoldMessenger.of(context).showSnackBar(SnackBar(
        content: Text(trf('В плане: дней {0}, пунктов {1}', [_days!.length - skipped, n]) + (skipped > 0 ? ' · ${trf('вне дат поездки пропущено: {0}', [skipped])}' : ''))));
    Navigator.pop(context);
  }

  @override
  Widget build(BuildContext context) {
    final cs = Theme.of(context).colorScheme;
    final days = _days;
    return Scaffold(
      appBar: AppBar(title: Text(tr('Импорт маршрута')), actions: [
        if (days != null && days.isNotEmpty) TextButton(onPressed: _saving ? null : _apply, child: Text(tr('Добавить в план'))),
      ]),
      body: days == null
          ? Center(
              child: Padding(
                padding: const EdgeInsets.all(24),
                child: Column(mainAxisSize: MainAxisSize.min, children: [
                  if (!_failed) const CircularProgressIndicator() else Icon(Icons.error_outline, color: cs.error, size: 40),
                  const SizedBox(height: 12),
                  Text(_status, textAlign: TextAlign.center),
                  if (_failed) ...[
                    const SizedBox(height: 12),
                    FilledButton(onPressed: _pick, child: Text(tr('Выбрать другой файл'))),
                  ],
                ]),
              ),
            )
          : days.isEmpty
              ? emptyHint(context, tr('Не нашёл дат в файле. Строки маршрута должны начинаться с даты («8.01», «8 января») или «День 3».'))
              : ListView(padding: const EdgeInsets.only(bottom: 40), children: [
                  Padding(
                    padding: const EdgeInsets.all(16),
                    child: Text(tr('Проверьте: участники ничего не увидят, пока вы не нажмёте «Добавить в план». Нажмите на строку, чтобы поправить.'),
                        style: TextStyle(color: cs.onSurfaceVariant)),
                  ),
                  if (_path != null)
                    CheckboxListTile(
                      value: _attach,
                      onChanged: (v) => setState(() => _attach = v == true),
                      title: Text(tr('Приложить исходный файл всем')),
                      subtitle: Text(tr('Появится у всех участников в «Важном»')),
                    ),
                  for (final d in days)
                    Card(
                      margin: const EdgeInsets.fromLTRB(12, 0, 12, 10),
                      color: d.unsure || d.outside ? Colors.orange.withValues(alpha: 0.12) : null,
                      child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
                        ListTile(
                          title: Text(DateFormat('EEEE, d MMMM', lang).format(d.day), style: const TextStyle(fontWeight: FontWeight.w600)),
                          subtitle: Text([if (d.outside) tr('Вне дат поездки — не добавится, пока не выберете день'), d.title.isEmpty ? tr('без заголовка') : d.title].join('\n')),
                          trailing: Row(mainAxisSize: MainAxisSize.min, children: [
                            IconButton(
                              icon: const Icon(Icons.event),
                              tooltip: tr('Другой день'),
                              onPressed: () async {
                                final v = await showDatePicker(context: context, firstDate: widget.b.trip.start, lastDate: widget.b.trip.end, initialDate: _inTrip(d.day) ? d.day : widget.b.trip.start);
                                if (v != null) {
                                  setState(() {
                                    d.day = v;
                                    d.unsure = false;
                                    d.outside = false;
                                  });
                                }
                              },
                            ),
                            IconButton(icon: const Icon(Icons.delete_outline), onPressed: () => setState(() => days.remove(d))),
                          ]),
                          onTap: () async {
                            final v = await askText(context, tr('Заголовок дня'), initial: d.title);
                            if (v != null) setState(() => d.title = v);
                          },
                        ),
                        for (final it in List.of(d.items))
                          ListTile(
                            dense: true,
                            leading: Text(it.hm, style: const TextStyle(fontWeight: FontWeight.w600)),
                            title: Text(it.title),
                            trailing: IconButton(icon: const Icon(Icons.close, size: 18), onPressed: () => setState(() => d.items.remove(it))),
                            onTap: () async {
                              final v = await askText(context, it.hm, initial: it.title);
                              if (v != null && v.isNotEmpty) setState(() => it.title = v);
                            },
                          ),
                        if (d.note.isNotEmpty)
                          Padding(
                            padding: const EdgeInsets.fromLTRB(16, 0, 16, 12),
                            child: Text(d.note.join('\n'), maxLines: 6, overflow: TextOverflow.ellipsis, style: TextStyle(fontSize: 12, color: cs.onSurfaceVariant)),
                          ),
                      ]),
                    ),
                ]),
    );
  }
}

// ---------------- «шапка» дня ----------------

class DayInfo {
  final String title, note, stay;
  final List<String> files;
  const DayInfo({this.title = '', this.note = '', this.stay = '', this.files = const []});
  static DayInfo fromJson(Map? j) => j == null
      ? const DayInfo()
      : DayInfo(title: '${j['title'] ?? ''}', note: '${j['note'] ?? ''}', stay: '${j['stay'] ?? ''}', files: [for (final f in (j['files'] as List? ?? const [])) '$f']);
  bool get isEmpty => title.isEmpty && note.isEmpty && stay.isEmpty && files.isEmpty;
}

/// Правка «шапки» дня (гид, помощник).
Future<void> editDay(BuildContext context, TripBundle b, DateTime day) async {
  final s = App.read(context);
  final id = 'day:${b.trip.id}:${dayKey(day)}';
  final d = DayInfo.fromJson((await s.repo.obj(id))?.data);
  if (!context.mounted) return;
  final title = TextEditingController(text: d.title), note = TextEditingController(text: d.note), stay = TextEditingController(text: d.stay);
  final files = List.of(d.files);
  final ok = await showModalBottomSheet<bool>(
    context: context,
    isScrollControlled: true,
    showDragHandle: true,
    builder: (ctx) => StatefulBuilder(
      builder: (ctx, setS) => Padding(
        padding: EdgeInsets.only(bottom: MediaQuery.of(ctx).viewInsets.bottom),
        child: SafeArea(
          child: SingleChildScrollView(
            padding: const EdgeInsets.fromLTRB(16, 0, 16, 16),
            child: Column(mainAxisSize: MainAxisSize.min, crossAxisAlignment: CrossAxisAlignment.start, children: [
              Text(DateFormat('EEEE, d MMMM', lang).format(day), style: const TextStyle(fontWeight: FontWeight.w600)),
              TextField(controller: title, decoration: InputDecoration(labelText: tr('Заголовок дня'), hintText: tr('Торрес-дель-Пайне, трек W'))),
              TextField(controller: note, maxLines: 8, minLines: 2, decoration: InputDecoration(labelText: tr('Описание дня'))),
              TextField(controller: stay, decoration: InputDecoration(labelText: tr('Ночёвка'), hintText: tr('Отель, кемпинг, рефугио'))),
              const SizedBox(height: 8),
              Text(trf('Вложения: {0}', [files.length])),
              Wrap(spacing: 8, children: [
                OutlinedButton.icon(
                  icon: const Icon(Icons.attach_file),
                  label: Text(tr('Прикрепить')),
                  onPressed: () async {
                    final path = await pickDocFile(ctx);
                    if (path == null) return;
                    final mid = await s.media.addFile(b, path, p.basename(path), mime: path.toLowerCase().endsWith('.pdf') ? 'application/pdf' : null, channel: mediaAlbumOnly);
                    setS(() => files.add(mid));
                  },
                ),
                OutlinedButton.icon(
                  icon: const Icon(Icons.route),
                  label: Text(tr('Трек GPX / KML')),
                  onPressed: () {
                    Navigator.pop(ctx, false);
                    addTrack(context, b);
                  },
                ),
              ]),
              const SizedBox(height: 12),
              Align(alignment: Alignment.centerRight, child: FilledButton(onPressed: () => Navigator.pop(ctx, true), child: Text(tr('Сохранить')))),
            ]),
          ),
        ),
      ),
    ),
  );
  if (ok != true) return;
  await s.repo.putObj(b.trip.id, kDay, id, {
    'title': title.text.trim(),
    'note': note.text.trim(),
    'stay': stay.text.trim(),
    'files': files,
  });
}

// ---------------- шаблон плана ----------------

/// Сохранить план (дни со смещением от начала поездки) как шаблон гида.
Future<void> savePlanTemplate(BuildContext context, TripBundle b) async {
  final s = App.read(context);
  final name = await askText(context, tr('Название шаблона'), initial: b.trip.name);
  if (name == null || name.isEmpty) return;
  final start = DateTime(b.trip.start.year, b.trip.start.month, b.trip.start.day);
  final tz = await s.org.tripTz(b.trip.id);
  final items = [
    for (final i in await s.repo.plan(b.trip.id))
      {'d': tz.dayOf(i.when).difference(start).inDays, 'hm': tripWall(tz, i.when).$2, 'title': i.title, 'note': i.note, 'link': i.link, if (i.lat != null) 'lat': i.lat, if (i.lng != null) 'lng': i.lng},
  ];
  final days = [
    for (final o in await s.repo.objs(b.trip.id, kDay))
      if (o.id.split(':').length == 3)
        {'d': DateTime.parse(o.id.split(':')[2]).difference(start).inDays, 'title': o.data['title'], 'note': o.data['note'], 'stay': o.data['stay']},
  ];
  await s.org.saveTemplate('plan', name, {'items': items, 'days': days});
  if (context.mounted) ScaffoldMessenger.of(context).showSnackBar(SnackBar(content: Text(tr('Сохранено в «Мои шаблоны»'))));
}

/// Применить шаблон плана: даты сдвигаются к началу этой поездки.
Future<void> applyPlanTemplate(BuildContext context, TripBundle b) async {
  final s = App.read(context);
  final mine = await s.org.templates('plan');
  if (!context.mounted) return;
  if (mine.isEmpty) {
    ScaffoldMessenger.of(context).showSnackBar(SnackBar(content: Text(tr('Шаблонов плана пока нет — сохраните план любой поездки как шаблон'))));
    return;
  }
  final t = await pickTemplate(context, mine, const [], onDelete: (n) => s.org.deleteTemplate('plan', n));
  if (t == null || t.isEmpty) return;
  final start = DateTime(b.trip.start.year, b.trip.start.month, b.trip.start.day);
  final span = DateTime(b.trip.end.year, b.trip.end.month, b.trip.end.day).difference(start).inDays;
  final tz = await s.org.tripTz(b.trip.id);
  var skipped = 0;
  for (final d in (t['days'] as List? ?? const [])) {
    final off = (d['d'] as num).toInt();
    if (off < 0 || off > span) {
      skipped++; // день шаблона длиннее этой поездки
      continue;
    }
    final day = DateTime(start.year, start.month, start.day + off);
    final id = 'day:${b.trip.id}:${dayKey(day)}';
    final old = (await s.repo.obj(id))?.data ?? const {};
    // вложения и то, что гид уже вписал в этот день, не теряются
    await s.repo.putObj(b.trip.id, kDay, id, {
      ...old,
      if ('${d['title'] ?? ''}'.isNotEmpty) 'title': d['title'],
      if ('${d['note'] ?? ''}'.isNotEmpty && !'${old['note'] ?? ''}'.contains('${d['note']}')) 'note': ['${old['note'] ?? ''}', '${d['note']}'].where((x) => x.isNotEmpty).join('\n'),
      if ('${d['stay'] ?? ''}'.isNotEmpty) 'stay': d['stay'],
    });
  }
  final have = {for (final i in await s.repo.plan(b.trip.id)) '${dayKey(tz.dayOf(i.when))}|${tripWall(tz, i.when).$2}|${i.title.toLowerCase()}'};
  for (final i in (t['items'] as List? ?? const [])) {
    final off = (i['d'] as num).toInt();
    if (off < 0 || off > span) {
      skipped++;
      continue;
    }
    final day = DateTime(start.year, start.month, start.day + off);
    if (have.contains('${dayKey(day)}|${i['hm']}|${'${i['title']}'.toLowerCase()}')) continue;
    await s.repo.addPlanItem(PlanItem(
      id: newId(),
      tripId: b.trip.id,
      day: day,
      time: '${i['hm']}',
      title: '${i['title']}',
      note: '${i['note'] ?? ''}',
      link: '${i['link'] ?? ''}',
      lat: (i['lat'] as num?)?.toDouble(),
      lng: (i['lng'] as num?)?.toDouble(),
      at: tripMoment(tz, day, '${i['hm']}'),
    ));
  }
  if (context.mounted) {
    ScaffoldMessenger.of(context).showSnackBar(SnackBar(
        content: Text(tr('План из шаблона добавлен') + (skipped > 0 ? ' · ${trf('не поместилось в даты поездки: {0}', [skipped])}' : ''))));
  }
}
