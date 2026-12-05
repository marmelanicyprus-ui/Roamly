// Аватарка: фото из галереи или камеры, обрезка в круг (двигать и увеличивать пальцами).
// Готовая картинка 192×192 JPEG (~8–12 КБ) уходит записью «avatar» во все беседы — рядом и через сервер.
import 'package:roamly/i18n.dart';
import 'dart:convert';
import 'dart:io';
import 'dart:ui' as ui;

import 'package:flutter/material.dart';
import 'package:flutter/rendering.dart';
import 'package:flutter_image_compress/flutter_image_compress.dart';
import 'package:image_picker/image_picker.dart';

import '../app_state.dart';
import '../data.dart';

/// Выбрать фото (галерея или камера) и обрезать в круг. null — отмена, '' — «убрать».
Future<String?> pickAvatarImage(BuildContext context, {required bool canRemove, String? title, List<Widget> extra = const []}) async {
  final src = await showModalBottomSheet<String>(
    context: context,
    showDragHandle: true,
    builder: (ctx) => SafeArea(
      child: Column(mainAxisSize: MainAxisSize.min, children: [
        ListTile(title: Text(title ?? tr('Аватарка'), style: const TextStyle(fontWeight: FontWeight.w600))),
        ...extra,
        ListTile(leading: const Icon(Icons.photo_library_outlined), title: Text(tr('Выбрать из галереи')), onTap: () => Navigator.pop(ctx, 'g')),
        ListTile(leading: const Icon(Icons.photo_camera_outlined), title: Text(tr('Сделать фото')), onTap: () => Navigator.pop(ctx, 'c')),
        if (canRemove) ListTile(leading: const Icon(Icons.delete_outline), title: Text(tr('Убрать')), onTap: () => Navigator.pop(ctx, 'x')),
      ]),
    ),
  );
  if (src == null || !context.mounted) return null;
  if (src == 'x') return '';
  final x = await ImagePicker().pickImage(
    source: src == 'c' ? ImageSource.camera : ImageSource.gallery,
    preferredCameraDevice: CameraDevice.front,
    maxWidth: 1600,
    maxHeight: 1600,
  );
  if (x == null || !context.mounted) return null;
  return Navigator.push<String>(context, MaterialPageRoute(builder: (_) => _CropScreen(path: x.path)));
}

/// Меню «Аватарка»: галерея, камера, убрать.
Future<void> editAvatar(BuildContext context) async {
  final s = App.read(context);
  if (!s.features.check(context, 'avatar')) return;
  final b64 = await pickAvatarImage(context, canRemove: Avatars.of(s.repo.deviceId) != null);
  if (b64 == null) return;
  await s.setAvatar(b64.isEmpty ? null : b64);
}

/// Фото чата (ТЗ 5): создатель ставит общее (у всех), любой — своё «только для меня».
Future<void> editTripAvatar(BuildContext context, Trip t, String myName) async {
  final s = App.read(context);
  if (!s.features.check(context, 'trip.avatar')) return;
  final organizer = await s.repo.isPrivileged(t.id);
  final mine = await s.repo.getSetting('my_trip_avatar:${t.id}');
  if (!context.mounted) return;
  var forAll = organizer;
  final b64 = await pickAvatarImage(
    context,
    title: tr('Фото чата'),
    canRemove: (mine != null && mine.isNotEmpty) || (organizer && t.avatar != null),
    extra: [
      if (organizer)
        StatefulBuilder(
          builder: (ctx, set) => SwitchListTile(
            value: forAll,
            onChanged: (v) => set(() => forAll = v),
            title: Text(forAll ? tr('Для всех участников') : tr('Только для меня')),
            subtitle: Text(tr('Вы создатель чата — можете сменить фото у всех')),
          ),
        )
      else
        ListTile(dense: true, title: Text(tr('Фото будет видно только вам: общее фото ставит создатель чата'))),
    ],
  );
  if (b64 == null) return;
  if (forAll) {
    await s.repo.setTripAvatar(t.id, b64, myName);
  } else {
    await s.repo.setMyTripAvatar(t.id, b64.isEmpty ? null : b64);
  }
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
        ScaffoldMessenger.of(context).showSnackBar(SnackBar(content: Text(trf('Не получилось: {0}', [e]))));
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
        title: Text(tr('Аватарка')),
        actions: [
          TextButton(
            onPressed: _busy ? null : () => _save(side),
            child: Text(tr('Готово'), style: TextStyle(color: Colors.white, fontWeight: FontWeight.w600)),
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
        Text(tr('Двигайте и увеличивайте фото пальцами'), style: TextStyle(color: Colors.white70)),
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
