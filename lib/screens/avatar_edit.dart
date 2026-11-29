// Аватарка: фото из галереи или камеры, обрезка в круг (двигать и увеличивать пальцами).
// Готовая картинка 192×192 JPEG (~8–12 КБ) уходит записью «avatar» во все беседы — рядом и через сервер.
import 'dart:convert';
import 'dart:io';
import 'dart:ui' as ui;

import 'package:flutter/material.dart';
import 'package:flutter/rendering.dart';
import 'package:flutter_image_compress/flutter_image_compress.dart';
import 'package:image_picker/image_picker.dart';

import '../app_state.dart';
import '../data.dart';

/// Меню «Аватарка»: галерея, камера, убрать.
Future<void> editAvatar(BuildContext context) async {
  final s = App.read(context);
  if (!s.features.check(context, 'avatar')) return;
  final has = Avatars.of(s.repo.deviceId) != null;
  final src = await showModalBottomSheet<String>(
    context: context,
    showDragHandle: true,
    builder: (ctx) => SafeArea(
      child: Column(mainAxisSize: MainAxisSize.min, children: [
        ListTile(leading: const Icon(Icons.photo_library_outlined), title: const Text('Выбрать из галереи'), onTap: () => Navigator.pop(ctx, 'g')),
        ListTile(leading: const Icon(Icons.photo_camera_outlined), title: const Text('Сделать фото'), onTap: () => Navigator.pop(ctx, 'c')),
        if (has) ListTile(leading: const Icon(Icons.delete_outline), title: const Text('Убрать аватарку'), onTap: () => Navigator.pop(ctx, 'x')),
      ]),
    ),
  );
  if (src == null || !context.mounted) return;
  if (src == 'x') {
    await s.setAvatar(null);
    return;
  }
  final x = await ImagePicker().pickImage(
    source: src == 'c' ? ImageSource.camera : ImageSource.gallery,
    preferredCameraDevice: CameraDevice.front,
    maxWidth: 1600,
    maxHeight: 1600,
  );
  if (x == null || !context.mounted) return;
  final b64 = await Navigator.push<String>(context, MaterialPageRoute(builder: (_) => _CropScreen(path: x.path)));
  if (b64 != null) await s.setAvatar(b64);
}

class _CropScreen extends StatefulWidget {
  const _CropScreen({required this.path});
  final String path;
  @override
  State<_CropScreen> createState() => _CropScreenState();
}

class _CropScreenState extends State<_CropScreen> {
  final _key = GlobalKey();
  bool _busy = false;

  Future<void> _save(double side) async {
    setState(() => _busy = true);
    try {
      final boundary = _key.currentContext!.findRenderObject() as RenderRepaintBoundary;
      final img = await boundary.toImage(pixelRatio: 192 / side);
      final png = await img.toByteData(format: ui.ImageByteFormat.png);
      final jpg = await FlutterImageCompress.compressWithList(png!.buffer.asUint8List(), minWidth: 192, minHeight: 192, quality: 70, format: CompressFormat.jpeg);
      if (mounted) Navigator.pop(context, base64Encode(jpg));
    } catch (e) {
      if (mounted) {
        setState(() => _busy = false);
        ScaffoldMessenger.of(context).showSnackBar(SnackBar(content: Text('Не получилось: $e')));
      }
    }
  }

  @override
  Widget build(BuildContext context) {
    final side = MediaQuery.of(context).size.width - 48;
    return Scaffold(
      backgroundColor: Colors.black,
      appBar: AppBar(
        backgroundColor: Colors.black,
        foregroundColor: Colors.white,
        title: const Text('Аватарка'),
        actions: [
          TextButton(
            onPressed: _busy ? null : () => _save(side),
            child: const Text('Готово', style: TextStyle(color: Colors.white, fontWeight: FontWeight.w600)),
          ),
        ],
      ),
      body: Column(children: [
        const Spacer(),
        Center(
          child: SizedBox(
            width: side,
            height: side,
            child: Stack(children: [
              RepaintBoundary(
                key: _key,
                child: ClipRect(
                  child: InteractiveViewer(
                    minScale: 1,
                    maxScale: 6,
                    constrained: false,
                    boundaryMargin: EdgeInsets.zero,
                    child: SizedBox(
                      width: side,
                      height: side,
                      child: Image.file(File(widget.path), fit: BoxFit.cover),
                    ),
                  ),
                ),
              ),
              IgnorePointer(child: CustomPaint(size: Size(side, side), painter: _CircleMask())),
            ]),
          ),
        ),
        const SizedBox(height: 20),
        const Text('Двигайте и увеличивайте фото пальцами', style: TextStyle(color: Colors.white70)),
        const Spacer(),
      ]),
    );
  }
}

class _CircleMask extends CustomPainter {
  @override
  void paint(Canvas canvas, Size size) {
    final r = Rect.fromLTWH(0, 0, size.width, size.height);
    final path = Path()
      ..fillType = PathFillType.evenOdd
      ..addRect(r)
      ..addOval(r);
    canvas.drawPath(path, Paint()..color = Colors.black.withValues(alpha: 0.6));
    canvas.drawOval(r, Paint()
      ..color = Colors.white
      ..style = PaintingStyle.stroke
      ..strokeWidth = 2);
  }

  @override
  bool shouldRepaint(covariant CustomPainter oldDelegate) => false;
}
