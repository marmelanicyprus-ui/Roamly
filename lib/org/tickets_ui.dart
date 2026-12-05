// Билеты на каждого (п. 9): гид загружает один большой PDF / несколько файлов / фото → телефон режет
// по страницам, ищет имя пассажира и раскладывает по людям; гид проверяет; каждый получает только свой
// билет (зашифрован для его телефона) и открывает его без интернета.
import 'dart:io';

import 'package:flutter/material.dart';
import 'package:google_mlkit_text_recognition/google_mlkit_text_recognition.dart';
import 'package:open_filex/open_filex.dart';
import 'package:path/path.dart' as p;
import 'package:path_provider/path_provider.dart';
import 'package:printing/printing.dart';

import '../app_state.dart';
import '../data.dart';
import '../docs/docs_screens.dart' show pickDocFiles;
import '../i18n.dart';
import '../screens/trip.dart' show RepoListener;
import 'common_ui.dart';
import 'org.dart';

/// Русские буквы → латиница (как в загранпаспорте), для поиска имени в билете.
String translit(String s) {
  const t = {
    'а': 'a', 'б': 'b', 'в': 'v', 'г': 'g', 'д': 'd', 'е': 'e', 'ё': 'e', 'ж': 'zh', 'з': 'z', 'и': 'i', 'й': 'i', 'к': 'k',
    'л': 'l', 'м': 'm', 'н': 'n', 'о': 'o', 'п': 'p', 'р': 'r', 'с': 's', 'т': 't', 'у': 'u', 'ф': 'f', 'х': 'kh', 'ц': 'ts',
    'ч': 'ch', 'ш': 'sh', 'щ': 'shch', 'ъ': 'ie', 'ы': 'y', 'ь': '', 'э': 'e', 'ю': 'iu', 'я': 'ia',
  };
  return s.toLowerCase().split('').map((c) => t[c] ?? c).join();
}

String _norm(String s) => s.toUpperCase().replaceAll(RegExp(r'[^A-Z ]'), ' ').replaceAll(RegExp(r'\s+'), ' ').trim();

/// Варианты написания имени участника латиницей.
List<List<String>> nameVariants(String name, {String latin = ''}) {
  final out = <List<String>>[];
  void add(String s) {
    final tokens = _norm(s).split(' ').where((t) => t.length >= 2).toList();
    if (tokens.isNotEmpty && !out.any((o) => o.join(' ') == tokens.join(' '))) out.add(tokens);
  }

  add(latin);
  add(name);
  final tl = translit(name);
  add(tl);
  // распространённые написания: Юрий → Yuri / Yuriy, Хан → Han, Ксения → Xenia
  add(tl.replaceAll('kh', 'h').replaceAll('ia', 'ya').replaceAll('iu', 'yu').replaceAll('ks', 'x'));
  add(tl.replaceAll('iu', 'yu').replaceAll('ia', 'ya').replaceAll(RegExp(r'ii\b'), 'y'));
  add(tl.replaceAll('iu', 'yu').replaceAll('ia', 'ya').replaceAll(RegExp(r'ii\b'), 'iy'));
  return out;
}

/// Слова почти совпадают: одинаковые или (для длинных) отличаются одной буквой — YURI / YURII.
bool _near(String a, String b) {
  if (a == b) return true;
  if (a.length < 4 || b.length < 4 || (a.length - b.length).abs() > 1) return false;
  var i = 0, j = 0, diff = 0;
  while (i < a.length && j < b.length) {
    if (a[i] == b[j]) {
      i++;
      j++;
      continue;
    }
    if (++diff > 1) return false;
    if (a.length > b.length) {
      i++;
    } else if (b.length > a.length) {
      j++;
    } else {
      i++;
      j++;
    }
  }
  return diff + (a.length - i) + (b.length - j) <= 1;
}

/// Насколько страница похожа на билет этого человека: 0 — нет, 1 — фамилия, 2 — имя и фамилия.
int matchScore(String pageText, List<List<String>> variants) {
  final words = _norm(pageText).split(' ').where((w) => w.length >= 2).toSet();
  var best = 0;
  for (final v in variants) {
    final hits = v.where((t) => t.length >= 3 && words.any((w) => _near(w, t))).length;
    final sc = hits >= 2 || (v.length == 1 && hits == 1) ? 2 : hits;
    if (sc > best) best = sc;
  }
  return best;
}

class _Page {
  final String path;
  final String text;
  final Set<String> who = {};
  bool unsure = false;
  _Page(this.path, this.text);
}

/// Гид: разложить билеты брони по людям.
class TicketsSplitScreen extends StatefulWidget {
  const TicketsSplitScreen({super.key, required this.b, required this.booking, this.saveOnSend = false});
  final TripBundle b;
  final Booking booking;

  /// Бронь ещё не сохранена («Новые билеты»): в журнал она попадает только после первой удачной рассылки,
  /// чтобы при выходе без билетов у всех не оставалась пустая бронь.
  final bool saveOnSend;
  @override
  State<TicketsSplitScreen> createState() => _TicketsSplitScreenState();
}

class _TicketsSplitScreenState extends State<TicketsSplitScreen> {
  final _pages = <_Page>[];
  bool _busy = false;
  String _status = '';
  bool _sending = false;

  TripBundle get b => widget.b;

  Future<void> _load() async {
    final files = await pickDocFiles(context);
    if (files.isEmpty || !mounted) return;
    final s = App.read(context);
    setState(() {
      _busy = true;
      _status = tr('Режу на страницы и читаю имена…');
    });
    final dir = Directory(p.join((await getApplicationDocumentsDirectory()).path, 'org', b.trip.id, 'tickets', widget.booking.id));
    if (!dir.existsSync()) dir.createSync(recursive: true);
    final rec = TextRecognizer(script: TextRecognitionScript.latin);
    // латинские имена из анкет (паспортные данные), если гиду их прислали
    final latin = <String, String>{};
    for (final f in await s.org.forms(b.trip.id)) {
      final fld = f.fields.where((x) => x.label.toLowerCase().contains('латиниц') || x.label.toLowerCase().contains('latin')).firstOrNull;
      if (fld == null) continue;
      for (final a in await s.org.answers(b, f.id)) {
        final v = a.values[fld.id];
        if (v is String && v.isNotEmpty) latin[a.memberId] = v;
      }
    }
    final variants = {for (final m in b.members) m.id: nameVariants(m.name, latin: latin[m.id] ?? '')};
    try {
      var n = _pages.length;
      for (final f in files) {
        final images = <String>[];
        if (f.toLowerCase().endsWith('.pdf')) {
          await for (final page in Printing.raster(await File(f).readAsBytes(), dpi: 150)) {
            final out = File(p.join(dir.path, 'page_${n++}.png'));
            await out.writeAsBytes(await page.toPng());
            images.add(out.path);
            if (mounted) setState(() => _status = trf('Страница {0}…', [n]));
          }
        } else {
          final out = File(p.join(dir.path, 'page_${n++}${p.extension(f)}'));
          await File(f).copy(out.path);
          images.add(out.path);
        }
        for (final img in images) {
          final text = (await rec.processImage(InputImage.fromFilePath(img))).text;
          final pg = _Page(img, text);
          final scores = {for (final e in variants.entries) e.key: matchScore(text, e.value)};
          final best = scores.values.fold(0, (a, x) => x > a ? x : a);
          if (best > 0) {
            pg.who.addAll(scores.entries.where((e) => e.value == best).map((e) => e.key));
            pg.unsure = best < 2 || pg.who.length > 1;
          }
          _pages.add(pg);
        }
      }
    } catch (e) {
      if (mounted) ScaffoldMessenger.of(context).showSnackBar(SnackBar(content: Text('$e')));
    } finally {
      await rec.close();
      if (mounted) setState(() => _busy = false);
    }
  }

  Future<void> _assign(_Page pg) async {
    final r = await pickMembers(context, b, selected: pg.who.toList(), title: tr('Чей это билет'));
    if (r == null) return;
    setState(() {
      pg.who
        ..clear()
        ..addAll(r);
      pg.unsure = false;
    });
  }

  Future<void> _send() async {
    final s = App.read(context);
    final messenger = ScaffoldMessenger.of(context);
    setState(() => _sending = true);
    final fails = <String>[];
    var sent = 0;
    try {
      final per = <String, List<String>>{};
      for (final pg in _pages) {
        for (final id in pg.who) {
          (per[id] ??= []).add(pg.path);
        }
      }
      for (final e in per.entries) {
        final m = b.member(e.key);
        if (m == null) continue;
        for (final (i, path) in e.value.indexed) {
          try {
            await s.org.sendTicket(b, bookingId: widget.booking.id, bookingTitle: widget.booking.title, m: m, path: path, part: i);
            sent++;
          } catch (err) {
            fails.add('${m.name}: $err');
            break;
          }
        }
      }
      if (sent > 0 && widget.saveOnSend) await s.repo.saveBooking(b.trip.id, widget.booking);
      messenger.showSnackBar(SnackBar(
          duration: const Duration(seconds: 6),
          content: Text(fails.isEmpty ? trf('Разослано билетов: {0}. Каждый видит только свой.', [sent]) : trf('Разослано {0}. Не ушло: {1}', [sent, fails.join('; ')]))));
      if (fails.isEmpty && mounted) Navigator.pop(context);
    } finally {
      if (mounted) setState(() => _sending = false);
    }
  }

  @override
  Widget build(BuildContext context) {
    final cs = Theme.of(context).colorScheme;
    final assigned = {for (final pg in _pages) ...pg.who};
    final without = b.members.where((m) => !assigned.contains(m.id)).toList();
    final loose = _pages.where((pg) => pg.who.isEmpty).length;
    return Scaffold(
      appBar: AppBar(title: Text(trf('Билеты: {0}', [widget.booking.title]))),
      floatingActionButton: _pages.isEmpty || _busy
          ? FloatingActionButton.extended(onPressed: _busy ? null : _load, icon: const Icon(Icons.upload_file), label: Text(tr('Загрузить билеты')))
          : FloatingActionButton.extended(
              onPressed: _sending || loose == _pages.length ? null : _send,
              icon: _sending ? const SizedBox(width: 18, height: 18, child: CircularProgressIndicator(strokeWidth: 2)) : const Icon(Icons.send),
              label: Text(tr('Разослать каждому')),
            ),
      body: _busy
          ? Center(child: Column(mainAxisSize: MainAxisSize.min, children: [const CircularProgressIndicator(), const SizedBox(height: 12), Text(_status)]))
          : _pages.isEmpty
              ? emptyHint(context, tr('Загрузите один PDF на всех, несколько файлов или фото. Телефон найдёт имя пассажира на каждой странице и разложит по людям — вы проверите. Каждый получит только свой билет, откроет без интернета.'))
              : ListView(padding: const EdgeInsets.only(bottom: 96), children: [
                  ListTile(
                    title: Text(trf('Страниц: {0} · не разложено: {1}', [_pages.length, loose])),
                    subtitle: Text(tr('Проверьте: оранжевые — не уверен. Нажмите на страницу, чтобы выбрать людей.')),
                    trailing: IconButton(icon: const Icon(Icons.add), tooltip: tr('Ещё файлы'), onPressed: _load),
                  ),
                  if (without.isNotEmpty)
                    Padding(
                      padding: const EdgeInsets.symmetric(horizontal: 16),
                      child: Text(trf('Билета нет: {0}', [without.map((m) => m.name).join(', ')]), style: TextStyle(color: cs.error)),
                    ),
                  for (final pg in _pages)
                    Card(
                      margin: const EdgeInsets.fromLTRB(12, 8, 12, 0),
                      color: pg.who.isEmpty ? cs.errorContainer : (pg.unsure ? Colors.orange.withValues(alpha: 0.18) : null),
                      child: InkWell(
                        onTap: () => _assign(pg),
                        child: Row(crossAxisAlignment: CrossAxisAlignment.start, children: [
                          SizedBox(
                            width: 90,
                            height: 120,
                            child: GestureDetector(
                              onTap: () => Navigator.push(context, MaterialPageRoute(builder: (_) => TicketView(path: pg.path, title: p.basename(pg.path)))),
                              child: Image.file(File(pg.path), fit: BoxFit.cover),
                            ),
                          ),
                          Expanded(
                            child: Padding(
                              padding: const EdgeInsets.all(10),
                              child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
                                Text(pg.who.isEmpty ? tr('Не разложено') : pg.who.map((id) => b.member(id)?.name ?? '—').join(', '),
                                    style: const TextStyle(fontWeight: FontWeight.w600)),
                                if (pg.unsure && pg.who.isNotEmpty) Text(tr('не уверен — проверьте'), style: const TextStyle(fontSize: 12, color: Colors.orange)),
                                const SizedBox(height: 4),
                                Text(pg.text.replaceAll('\n', ' '), maxLines: 3, overflow: TextOverflow.ellipsis, style: TextStyle(fontSize: 11, color: cs.onSurfaceVariant)),
                              ]),
                            ),
                          ),
                        ]),
                      ),
                    ),
                ]),
    );
  }
}

/// Мои билеты (и за детей) — открываются без интернета.
class MyTicketsScreen extends StatefulWidget {
  const MyTicketsScreen({super.key, required this.b});
  final TripBundle b;
  @override
  State<MyTicketsScreen> createState() => _MyTicketsScreenState();
}

class _MyTicketsScreenState extends State<MyTicketsScreen> with RepoListener<MyTicketsScreen> {
  List<(String, String, String, String?)> _list = [];
  List<Obj> _all = [];
  bool _staff = false;

  @override
  Future<void> reload() async {
    final org = App.read(context).org;
    final l = await org.myTickets(widget.b);
    final r = await org.roles(widget.b.trip.id);
    final all = await repo.objs(widget.b.trip.id, kTicket);
    if (mounted) {
      setState(() {
        _list = l;
        _all = all;
        _staff = amStaff(r, App.read(context).repo);
      });
    }
  }

  @override
  Widget build(BuildContext context) {
    final b = widget.b;
    return Scaffold(
      appBar: AppBar(title: Text(tr('Мои билеты'))),
      body: ListView(children: [
        if (_list.isEmpty) emptyHint(context, tr('Билетов пока нет. Когда гид разошлёт билеты, ваш появится здесь и откроется без интернета.')),
        for (final t in _list)
          ListTile(
            leading: const Icon(Icons.confirmation_number_outlined),
            title: Text(t.$3),
            subtitle: Text(t.$4 == null ? tr('скачивается…') : (b.member(t.$2)?.isMe ?? false ? tr('ваш') : trf('за {0}', [b.member(t.$2)?.name ?? '']))),
            onTap: t.$4 == null ? null : () => Navigator.push(context, MaterialPageRoute(builder: (_) => TicketView(path: t.$4!, title: t.$3))),
          ),
        if (_staff && _all.isNotEmpty) ...[
          sectionTitle(context, tr('Разослано (видно гиду и помощникам)')),
          for (final o in _all)
            ListTile(
              dense: true,
              title: Text('${o.data['title']} — ${b.member('${o.data['member']}')?.name ?? '—'}'),
              trailing: IconButton(
                icon: const Icon(Icons.delete_outline),
                tooltip: tr('Убрать билет'),
                onPressed: () async {
                  if (!await confirm(context, tr('Убрать этот билет у человека?'), ok: 'Убрать')) return;
                  if (context.mounted) await App.read(context).org.dropTicket(b.trip.id, o.id);
                },
              ),
            ),
        ],
      ]),
    );
  }
}

/// Билет на весь экран: картинка с увеличением (QR — крупно, на белом), PDF — открыть.
class TicketView extends StatelessWidget {
  const TicketView({super.key, required this.path, required this.title});
  final String path, title;
  @override
  Widget build(BuildContext context) {
    final isImg = RegExp(r'\.(png|jpe?g|webp)$', caseSensitive: false).hasMatch(path);
    return Scaffold(
      backgroundColor: Colors.white,
      appBar: AppBar(title: Text(title), actions: [IconButton(icon: const Icon(Icons.open_in_new), onPressed: () => OpenFilex.open(path))]),
      body: isImg
          ? InteractiveViewer(maxScale: 6, child: Center(child: Image.file(File(path))))
          : Center(child: FilledButton.icon(onPressed: () => OpenFilex.open(path), icon: const Icon(Icons.picture_as_pdf), label: Text(tr('Открыть')))),
    );
  }
}

