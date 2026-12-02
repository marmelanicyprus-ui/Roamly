// Фотокнига поездки (ТЗ 6.12): PDF собирает сам телефон из фото, которые у него есть.
// Обложка → по странице на день (фото по времени, подписи из «Важного» и плана) → итоги.
// Готовый файл уходит в «Важное» обычным вложением — рядом и через сервер, как любой файл.
import 'dart:io';

import 'package:flutter/services.dart' show rootBundle;
import 'package:flutter_image_compress/flutter_image_compress.dart';
import 'package:intl/intl.dart';
import 'package:path/path.dart' as p;
import 'package:path_provider/path_provider.dart';
import 'package:pdf/pdf.dart';
import 'package:pdf/widgets.dart' as pw;

import '../data.dart';
import '../i18n.dart';
import '../money.dart';

/// Больше фото в книге — тяжелее файл; лучшие выбираются по реакциям, поровну по дням.
const _maxPhotos = 160;

// MultiPage сам переносит ряды фото и пункты на новые страницы; одна страница-день может стать несколькими.

/// Убрать эмодзи и знаки, которых нет в шрифте.
String _clean(String s) => s
    .replaceAll(RegExp('[\u{1F000}-\u{1FFFF}\u{2600}-\u{27BF}\u{FE0F}\u{200D}]', unicode: true), '')
    .replaceAll(RegExp(r'\s+'), ' ')
    .trim();

class PhotobookResult {
  final String path;
  final int photos;
  final int missing; // фото, которых нет на этом телефоне (ещё не скачались)
  PhotobookResult(this.path, this.photos, this.missing);
}

Future<PhotobookResult> buildPhotobook(Repo repo, TripBundle b) async {
  final t = b.trip;
  final regular = pw.Font.ttf(await rootBundle.load('assets/fonts/Roboto-Regular.ttf'));
  final bold = pw.Font.ttf(await rootBundle.load('assets/fonts/Roboto-Bold.ttf'));
  final theme = pw.ThemeData.withFont(base: regular, bold: bold);
  const accent = PdfColor.fromInt(0xFF0F766E);
  const muted = PdfColor.fromInt(0xFF5B6762);

  final local = await repo.localMediaFiles();
  final all = (await repo.mediaList(tripId: t.id, kinds: {MediaKind.photo})).reversed.toList(); // по времени
  final reactions = await repo.reactions(t.id);
  final score = {for (final m in all) m.id: (reactions['m-${m.id}']?.length ?? 0)};
  final have = [for (final m in all) if (local[m.id]?['p'] != null || local[m.id]?['o'] != null) m];
  final missing = all.length - have.length;

  // лучшие фото, если их слишком много: поровну по дням, внутри дня — по реакциям
  var chosen = have;
  if (have.length > _maxPhotos) {
    final byDay = <String, List<Media>>{};
    for (final m in have) {
      (byDay[DateFormat('yyyy-MM-dd').format(m.created)] ??= []).add(m);
    }
    final perDay = (_maxPhotos / byDay.length).floor().clamp(1, _maxPhotos);
    final keep = <String>{};
    for (final list in byDay.values) {
      final sorted = [...list]..sort((a, c) => (score[c.id] ?? 0).compareTo(score[a.id] ?? 0));
      keep.addAll(sorted.take(perDay).map((m) => m.id));
    }
    chosen = have.where((m) => keep.contains(m.id)).toList();
  }

  // картинки: уменьшаем до 1000 px, чтобы книга была 10–20 МБ, а не сотни
  final images = <String, pw.MemoryImage>{};
  for (final m in chosen) {
    final path = local[m.id]?['p'] ?? local[m.id]?['o'];
    if (path == null) continue;
    try {
      final bytes = await FlutterImageCompress.compressWithFile(path, minWidth: 1000, minHeight: 1000, quality: 72);
      if (bytes != null) images[m.id] = pw.MemoryImage(bytes);
    } catch (_) {}
  }
  final photos = chosen.where((m) => images.containsKey(m.id)).toList();

  // подписи: «Важное» и план по дням
  final msgs = (await repo.messages(t.id)).where((m) => m.channel == 1 && m.kind != MsgKind.system && m.refId == null).toList();
  final plan = await repo.plan(t.id);
  final expenses = await repo.expenses(t.id);
  final total = expenses.fold<int>(0, (a, e) => a + e.tripCents);

  final dayFmt = DateFormat('d MMMM, EEEE', lang);
  final days = <DateTime>[];
  for (var d = DateTime(t.start.year, t.start.month, t.start.day);
      !d.isAfter(DateTime(t.end.year, t.end.month, t.end.day)) && days.length < 60;
      d = DateTime(d.year, d.month, d.day + 1)) {
    days.add(d);
  }
  // фото вне дат поездки (сделали позже) — на последний день
  bool sameDay(DateTime a, DateTime c) => a.year == c.year && a.month == c.month && a.day == c.day;
  List<Media> photosOf(DateTime d) => photos.where((m) {
        if (sameDay(m.created, d)) return true;
        if (d == days.last && m.created.isAfter(d)) return true;
        if (d == days.first && m.created.isBefore(d)) return true;
        return false;
      }).toList();

  final doc = pw.Document(title: '${tr('Фотокнига')} — ${_clean(t.name)}', author: 'Roamly Rest', theme: theme);
  final dates = '${DateFormat('d MMMM', lang).format(t.start)} — ${DateFormat('d MMMM yyyy', lang).format(t.end)}';
  final best = [...photos]..sort((a, c) => (score[c.id] ?? 0).compareTo(score[a.id] ?? 0));

  // обложка
  doc.addPage(pw.Page(
    pageFormat: PdfPageFormat.a4,
    margin: const pw.EdgeInsets.all(36),
    build: (_) => pw.Column(crossAxisAlignment: pw.CrossAxisAlignment.start, children: [
      if (best.isNotEmpty)
        pw.ClipRRect(
          horizontalRadius: 12,
          verticalRadius: 12,
          child: pw.Container(height: 430, width: double.infinity, child: pw.Image(images[best.first.id]!, fit: pw.BoxFit.cover)),
        ),
      pw.SizedBox(height: 28),
      pw.Text(_clean(t.name), style: pw.TextStyle(fontSize: 34, fontWeight: pw.FontWeight.bold, color: accent)),
      pw.SizedBox(height: 6),
      pw.Text(dates, style: const pw.TextStyle(fontSize: 16, color: muted)),
      pw.SizedBox(height: 18),
      pw.Text(b.members.map((m) => _clean(m.name)).join(' · '), style: const pw.TextStyle(fontSize: 13)),
      pw.Spacer(),
      pw.Text('Roamly Rest', style: const pw.TextStyle(fontSize: 10, color: muted)),
    ]),
  ));

  // по дням
  for (var i = 0; i < days.length; i++) {
    final d = days[i];
    final dayPhotos = photosOf(d);
    final notes = [
      for (final it in plan.where((x) => sameDay(x.localDay, d))) '${it.hm} ${_clean(it.title)}',
      for (final m in msgs.where((x) => sameDay(x.created, d))) _clean(m.text),
    ].where((x) => x.isNotEmpty).toList();
    if (dayPhotos.isEmpty && notes.isEmpty) continue;
    doc.addPage(pw.MultiPage(
      pageFormat: PdfPageFormat.a4,
      margin: const pw.EdgeInsets.all(32),
      build: (_) => [
        pw.Text(trf('День {0}', [i + 1]), style: const pw.TextStyle(fontSize: 12, color: muted)),
        pw.Text(dayFmt.format(d), style: pw.TextStyle(fontSize: 22, fontWeight: pw.FontWeight.bold, color: accent)),
        pw.SizedBox(height: 8),
        for (final n in notes.take(12)) pw.Bullet(text: n, style: const pw.TextStyle(fontSize: 11)),
        pw.SizedBox(height: 10),
        // ряды по два фото — каждый ряд может уйти на следующую страницу
        if (dayPhotos.length == 1)
          pw.Container(
            width: 531,
            height: 380,
            child: pw.ClipRRect(horizontalRadius: 6, verticalRadius: 6, child: pw.Image(images[dayPhotos.first.id]!, fit: pw.BoxFit.cover)),
          )
        else
          for (var k = 0; k < dayPhotos.length; k += 2)
            pw.Padding(
              padding: const pw.EdgeInsets.only(bottom: 8),
              child: pw.Row(children: [
                for (final m in dayPhotos.skip(k).take(2)) ...[
                  pw.Container(
                    width: 261,
                    height: 190,
                    child: pw.ClipRRect(horizontalRadius: 6, verticalRadius: 6, child: pw.Image(images[m.id]!, fit: pw.BoxFit.cover)),
                  ),
                  pw.SizedBox(width: 9),
                ],
              ]),
            ),
      ],
    ));
  }

  // итоги
  doc.addPage(pw.Page(
    pageFormat: PdfPageFormat.a4,
    margin: const pw.EdgeInsets.all(36),
    build: (_) => pw.Column(crossAxisAlignment: pw.CrossAxisAlignment.start, children: [
      pw.Text(tr('Итоги'), style: pw.TextStyle(fontSize: 26, fontWeight: pw.FontWeight.bold, color: accent)),
      pw.SizedBox(height: 14),
      for (final (k, v) in [
        (tr('Дней'), '${days.length}'),
        (tr('Участников'), '${b.members.length}'),
        (tr('Фото'), '${all.length}'),
        if (total > 0) (tr('Общие траты'), money(total, t.currency)),
      ])
        pw.Padding(
          padding: const pw.EdgeInsets.symmetric(vertical: 3),
          child: pw.Row(children: [
            pw.SizedBox(width: 160, child: pw.Text(k, style: const pw.TextStyle(fontSize: 14, color: muted))),
            pw.Text(v, style: pw.TextStyle(fontSize: 14, fontWeight: pw.FontWeight.bold)),
          ]),
        ),
      if (best.length > 1) ...[
        pw.SizedBox(height: 20),
        pw.Text(tr('Лучшие фото'), style: pw.TextStyle(fontSize: 16, fontWeight: pw.FontWeight.bold)),
        pw.SizedBox(height: 8),
        pw.Wrap(spacing: 8, runSpacing: 8, children: [
          for (final m in best.take(6))
            pw.Container(
              width: 170,
              height: 130,
              child: pw.ClipRRect(horizontalRadius: 6, verticalRadius: 6, child: pw.Image(images[m.id]!, fit: pw.BoxFit.cover)),
            ),
        ]),
      ],
      pw.Spacer(),
      pw.Text('${tr('Собрано в Roamly Rest')} · ${DateFormat('d MMMM yyyy', lang).format(DateTime.now())}',
          style: const pw.TextStyle(fontSize: 10, color: muted)),
    ]),
  ));

  final dir = Directory(p.join((await getApplicationDocumentsDirectory()).path, 'photobooks'));
  await dir.create(recursive: true);
  final safe = _clean(t.name).replaceAll(RegExp(r'[^\p{L}\p{N} _-]', unicode: true), '').trim();
  // имя по-русски: по нему фотокнигу находят у остальных (Repo.photobook)
  final path = p.join(dir.path, 'Фотокнига — ${safe.isEmpty ? 'поездка' : safe}.pdf');
  await File(path).writeAsBytes(await doc.save());
  return PhotobookResult(path, photos.length, missing);
}
