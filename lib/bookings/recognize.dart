// Текст с фото или PDF брони — на телефоне, без интернета (ML Kit, латиница; PDF — страницы в картинки).
import 'dart:io';

import 'package:flutter/foundation.dart';
import 'package:google_mlkit_text_recognition/google_mlkit_text_recognition.dart';
import 'package:path/path.dart' as p;
import 'package:path_provider/path_provider.dart';
import 'package:printing/printing.dart';

import 'pdf_text.dart';

Future<String> recognizeText(String path) async {
  if (path.toLowerCase().endsWith('.pdf')) {
    try {
      final layer = pdfTextLayer(await File(path).readAsBytes(), maxPages: 6);
      // достаточно букв — это настоящий текст, а не пустые страницы-картинки
      if (RegExp(r'[A-Za-zА-Яа-яЁё]').allMatches(layer).length >= 30) return layer;
    } catch (_) {}
  }
  final rec = TextRecognizer(script: TextRecognitionScript.latin);
  final tmp = <File>[];
  try {
    final images = <String>[];
    if (path.toLowerCase().endsWith('.pdf')) {
      final dir = await getTemporaryDirectory();
      var i = 0;
      await for (final page in Printing.raster(await File(path).readAsBytes(), dpi: 200)) {
        final f = File(p.join(dir.path, 'ocr_${DateTime.now().millisecondsSinceEpoch}_$i.png'));
        await f.writeAsBytes(await page.toPng());
        tmp.add(f);
        images.add(f.path);
        if (++i >= 3) break; // первых страниц хватает
      }
    } else {
      images.add(path);
    }
    final out = StringBuffer();
    for (final img in images) {
      final r = await rec.processImage(InputImage.fromFilePath(img));
      out.writeln(r.text);
    }
    return out.toString();
  } catch (e) {
    debugPrint('ocr: $e');
    return '';
  } finally {
    await rec.close();
    for (final f in tmp) {
      try {
        await f.delete();
      } catch (_) {}
    }
  }
}
