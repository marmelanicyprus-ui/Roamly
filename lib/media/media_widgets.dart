// Экранные части вложений: пузырь в чате, просмотр фото и видео, кружок, голосовое, запись.
import 'package:roamly/i18n.dart';
import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:camera/camera.dart';
import 'package:file_selector/file_selector.dart';
import 'package:flutter/material.dart';
import 'package:gal/gal.dart';
import 'package:image_picker/image_picker.dart';
import 'package:open_filex/open_filex.dart';
import 'package:path/path.dart' as p;
import 'package:path_provider/path_provider.dart';
import 'package:video_player/video_player.dart';

import '../app_state.dart';
import '../data.dart';
import 'media_service.dart';

// ================= выбор и отправка =================

enum Attach { gallery, camera, videoGallery, videoCamera, note, file }

/// Выбрать и отправить вложение в беседу. [channel]: 0 — «Чат», 1 — «Важное», 2 — только альбом.
Future<void> pickAndSend(BuildContext context, TripBundle b, Attach what, {int channel = 0}) async {
  final s = App.read(context);
  final messenger = ScaffoldMessenger.of(context);
  final nav = Navigator.of(context);
  final picker = ImagePicker();
  void busy(String t) => messenger.showSnackBar(SnackBar(content: Text(t), duration: const Duration(seconds: 2)));
  try {
    switch (what) {
      case Attach.gallery:
      case Attach.camera:
        final List<String> paths;
        if (what == Attach.gallery) {
          paths = [for (final f in await picker.pickMultiImage()) f.path];
        } else {
          final f = await picker.pickImage(source: ImageSource.camera);
          paths = f == null ? [] : [f.path];
        }
        if (paths.isEmpty || !context.mounted) return;
        // предпросмотр: подпись и куда отправить («Чат» или «Важное»)
        final r = await nav.push<(String, int)>(MaterialPageRoute(builder: (_) => PhotoPreviewScreen(paths: paths, channel: channel, offerChannel: b.trip.isTrip || b.trip.isGroup)));
        if (r == null) return;
        busy(paths.length == 1 ? tr('Отправляю фото…') : trf('Отправляю {0} фото…', [paths.length]));
        var first = true;
        for (final path in paths) {
          await s.media.addPhoto(b, path, channel: r.$2, caption: first && r.$1.isNotEmpty ? r.$1 : null);
          first = false;
        }
      case Attach.videoGallery:
      case Attach.videoCamera:
        final f = await picker.pickVideo(
          source: what == Attach.videoCamera ? ImageSource.camera : ImageSource.gallery,
          maxDuration: const Duration(minutes: 3),
        );
        if (f == null) return;
        final size = await File(f.path).length();
        if (size > 50 * 1024 * 1024) {
          if (!context.mounted) return;
          // через интернет такое не уйдёт: честно спросить, что делать
          final ok = await showDialog<bool>(
            context: context,
            builder: (ctx) => AlertDialog(
              title: Text(trf('Видео {0}', [formatSize(size)])),
              content: Text(tr('Больше 50 МБ — через интернет оно не уйдёт, только рядом по Wi‑Fi. Можно записать видео покороче или отправить его только тем, кто рядом.')),
              actions: [
                TextButton(onPressed: () => Navigator.pop(ctx, false), child: Text(tr('Отмена'))),
                FilledButton(onPressed: () => Navigator.pop(ctx, true), child: Text(tr('Только рядом'))),
              ],
            ),
          );
          if (ok != true) return;
          busy(tr('Видео уйдёт только тем, кто рядом'));
        } else {
          busy(s.economyNow ? tr('Видео ждёт Wi‑Fi — или нажмите «Отправить» под ним') : tr('Отправляю видео…'));
        }
        await s.media.addVideo(b, f.path, durMs: await videoDuration(f.path), channel: channel);
      case Attach.note:
        final r = await nav.push<(String, int)>(MaterialPageRoute(builder: (_) => const NoteRecorderScreen()));
        if (r == null) return;
        await s.media.addVideo(b, r.$1, note: true, durMs: r.$2, channel: channel);
      case Attach.file:
        final f = await openFile();
        if (f == null) return;
        await s.media.addFile(b, f.path, f.name, mime: f.mimeType, channel: channel);
    }
  } catch (e) {
    messenger.showSnackBar(SnackBar(content: Text(trf('Не получилось: {0}', [e]))));
  }
}

/// Предпросмотр фото перед отправкой: листание, подпись, «Чат» или «Важное». Возвращает (подпись, канал).
class PhotoPreviewScreen extends StatefulWidget {
  const PhotoPreviewScreen({super.key, required this.paths, required this.channel, this.offerChannel = false});
  final List<String> paths;
  final int channel;
  final bool offerChannel;
  @override
  State<PhotoPreviewScreen> createState() => _PhotoPreviewScreenState();
}

class _PhotoPreviewScreenState extends State<PhotoPreviewScreen> {
  final _caption = TextEditingController();
  late int _channel = widget.channel;
  int _page = 0;

  @override
  void dispose() {
    _caption.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    return Scaffold(
      backgroundColor: Colors.black,
      appBar: AppBar(
        backgroundColor: Colors.black,
        foregroundColor: Colors.white,
        title: Text(widget.paths.length > 1 ? '${_page + 1} / ${widget.paths.length}' : tr('Фото')),
      ),
      body: Column(children: [
        Expanded(
          child: PageView(
            onPageChanged: (i) => setState(() => _page = i),
            children: [
              for (final path in widget.paths) InteractiveViewer(child: Center(child: Image.file(File(path), fit: BoxFit.contain))),
            ],
          ),
        ),
        Material(
          color: Theme.of(context).colorScheme.surface,
          child: SafeArea(
            top: false,
            child: Padding(
              padding: EdgeInsets.fromLTRB(12, 8, 12, 8 + MediaQuery.of(context).viewInsets.bottom),
              child: Column(mainAxisSize: MainAxisSize.min, children: [
                if (widget.offerChannel && widget.channel != 2)
                  Padding(
                    padding: const EdgeInsets.only(bottom: 8),
                    child: SegmentedButton<int>(
                      segments: [
                        ButtonSegment(value: 0, label: Text(tr('Чат')), icon: const Icon(Icons.chat_bubble_outline)),
                        ButtonSegment(value: 1, label: Text(tr('Важное')), icon: const Icon(Icons.priority_high)),
                      ],
                      selected: {_channel},
                      showSelectedIcon: false,
                      onSelectionChanged: (v) => setState(() => _channel = v.first),
                    ),
                  ),
                Row(children: [
                  Expanded(
                    child: TextField(
                      controller: _caption,
                      minLines: 1,
                      maxLines: 3,
                      textCapitalization: TextCapitalization.sentences,
                      decoration: InputDecoration(hintText: tr('Подпись'), isDense: true, border: const OutlineInputBorder()),
                    ),
                  ),
                  const SizedBox(width: 8),
                  IconButton.filled(
                    icon: const Icon(Icons.send),
                    tooltip: tr('Отправить'),
                    onPressed: () => Navigator.pop(context, (_caption.text.trim(), _channel)),
                  ),
                ]),
              ]),
            ),
          ),
        ),
      ]),
    );
  }
}

Future<int> videoDuration(String path) async {
  final c = VideoPlayerController.file(File(path));
  try {
    await c.initialize();
    return c.value.duration.inMilliseconds;
  } catch (_) {
    return 0;
  } finally {
    await c.dispose();
  }
}

/// Меню «прикрепить»: сначала сетка значков (галерея и камера — первыми), ниже дополнительные пункты беседы.
void showAttachSheet(BuildContext context, TripBundle b, {int channel = 0, List<Widget> extra = const []}) {
  showModalBottomSheet(
    context: context,
    showDragHandle: true,
    isScrollControlled: true,
    builder: (ctx) {
      Widget item(IconData icon, String title, Attach a) => InkWell(
            borderRadius: BorderRadius.circular(12),
            onTap: () {
              Navigator.pop(ctx);
              pickAndSend(context, b, a, channel: channel);
            },
            child: SizedBox(
              width: 92,
              child: Padding(
                padding: const EdgeInsets.symmetric(vertical: 8),
                child: Column(mainAxisSize: MainAxisSize.min, children: [
                  CircleAvatar(
                    radius: 24,
                    backgroundColor: Theme.of(ctx).colorScheme.primaryContainer,
                    child: Icon(icon, color: Theme.of(ctx).colorScheme.onPrimaryContainer),
                  ),
                  const SizedBox(height: 6),
                  Text(title, textAlign: TextAlign.center, maxLines: 2, overflow: TextOverflow.ellipsis, style: const TextStyle(fontSize: 12)),
                ]),
              ),
            ),
          );
      return SafeArea(
        child: SingleChildScrollView(
          child: Column(mainAxisSize: MainAxisSize.min, children: [
            Padding(
              padding: const EdgeInsets.symmetric(horizontal: 12),
              child: Wrap(alignment: WrapAlignment.center, spacing: 4, runSpacing: 4, children: [
                item(Icons.photo_library_outlined, tr('Галерея'), Attach.gallery),
                item(Icons.photo_camera_outlined, tr('Камера'), Attach.camera),
                item(Icons.video_library_outlined, tr('Видео'), Attach.videoGallery),
                item(Icons.videocam_outlined, tr('Снять видео'), Attach.videoCamera),
                item(Icons.radio_button_checked, tr('Кружок'), Attach.note),
                item(Icons.description_outlined, tr('Файл'), Attach.file),
              ]),
            ),
            if (extra.isNotEmpty) const Divider(),
            ...extra,
          ]),
        ),
      );
    },
  );
}

// ================= пузырь в чате =================

final Map<String, MemoryImage> _thumbs = {};

/// Миниатюра из журнала: base64 разбирается один раз на id, иначе при каждой пересборке — новый Uint8List,
/// кеш картинок не срабатывает и фото мигает.
MemoryImage? thumbProvider(Media m) {
  final t = m.thumb;
  if (t == null) return null;
  final key = '${m.id}:${t.length}';
  var img = _thumbs[key];
  if (img == null) {
    try {
      img = MemoryImage(base64Decode(t));
    } catch (_) {
      return null;
    }
    if (_thumbs.length > 400) _thumbs.remove(_thumbs.keys.first);
    _thumbs[key] = img;
  }
  return img;
}

Widget _thumbImage(Media m, {BoxFit fit = BoxFit.cover}) {
  if (m.thumb == null) return Container(color: Colors.black12);
  try {
    final img = thumbProvider(m);
    if (img == null) return Container(color: Colors.black12);
    return Image(image: img, fit: fit, gaplessPlayback: true);
  } catch (_) {
    return Container(color: Colors.black12);
  }
}

/// Значок загрузки поверх миниатюры: крутилка, облачко с размером или причина.
class _LoadBadge extends StatelessWidget {
  const _LoadBadge(this.m, this.part);
  final Media m;
  final String part;
  @override
  Widget build(BuildContext context) {
    final svc = App.read(context).media;
    final busy = svc.isActive(m.id, part);
    final fail = svc.failure(m.id, part);
    return Container(
      padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 4),
      decoration: BoxDecoration(color: Colors.black54, borderRadius: BorderRadius.circular(12)),
      child: Row(mainAxisSize: MainAxisSize.min, children: [
        if (busy)
          const SizedBox(width: 14, height: 14, child: CircularProgressIndicator(strokeWidth: 2, color: Colors.white))
        else
          const Icon(Icons.download, size: 16, color: Colors.white),
        const SizedBox(width: 4),
        Text(fail ?? formatSize(m.parts[part]?.size ?? 0), style: const TextStyle(color: Colors.white, fontSize: 12)),
      ]),
    );
  }
}

class MediaBubble extends StatelessWidget {
  const MediaBubble({super.key, required this.media, required this.local, required this.b});
  final Media media;
  final Map<String, String> local;
  final TripBundle b;

  @override
  Widget build(BuildContext context) {
    final svc = App.of(context).media;
    return ListenableBuilder(
      listenable: svc,
      builder: (context, _) => switch (media.kind) {
        MediaKind.photo => _photo(context),
        MediaKind.video => Column(crossAxisAlignment: CrossAxisAlignment.start, mainAxisSize: MainAxisSize.min, children: [_video(context), _holdBar(context)]),
        MediaKind.note => NoteBubble(media: media, path: local['v']),
        MediaKind.voice => VoiceBubble(media: media, path: local['a']),
        MediaKind.file => _file(context),
      },
    );
  }

  /// Экономный режим придержал своё вложение — «Отправить сейчас».
  Widget _holdBar(BuildContext context) {
    final svc = App.read(context).media;
    final mine = b.me?.id != null && b.me?.id == media.authorId;
    if (!mine || !svc.held.contains(media.id)) return const SizedBox.shrink();
    return Padding(
      padding: const EdgeInsets.only(top: 4),
      child: TextButton.icon(
        style: TextButton.styleFrom(padding: EdgeInsets.zero, visualDensity: VisualDensity.compact),
        onPressed: () => svc.sendNow(media),
        icon: const Icon(Icons.cloud_upload_outlined, size: 18),
        label: Text(tr('Экономный режим: отправить сейчас')),
      ),
    );
  }

  Widget _photo(BuildContext context) {
    final path = local['p'] ?? local['o'];
    return GestureDetector(
      onTap: () => Navigator.push(context, MaterialPageRoute(builder: (_) => PhotoViewer(media: media, b: b))),
      child: ClipRRect(
        borderRadius: BorderRadius.circular(12),
        child: SizedBox(
          width: 240,
          height: 200,
          child: Stack(fit: StackFit.expand, children: [
            path != null ? Image.file(File(path), fit: BoxFit.cover, cacheWidth: 480, gaplessPlayback: true) : _thumbImage(media),
            if (path == null) Positioned(left: 8, bottom: 8, child: _LoadBadge(media, 'p')),
          ]),
        ),
      ),
    );
  }

  Widget _video(BuildContext context) {
    final path = local['v'];
    final svc = App.read(context).media;
    return GestureDetector(
      onTap: () {
        if (path != null) {
          Navigator.push(context, MaterialPageRoute(builder: (_) => VideoScreen(media: media, path: path, b: b)));
        } else {
          svc.request(media, 'v');
        }
      },
      child: ClipRRect(
        borderRadius: BorderRadius.circular(12),
        child: SizedBox(
          width: 240,
          height: 180,
          child: Stack(fit: StackFit.expand, children: [
            _thumbImage(media),
            Center(
              child: Container(
                decoration: const BoxDecoration(color: Colors.black45, shape: BoxShape.circle),
                padding: const EdgeInsets.all(10),
                child: Icon(path != null ? Icons.play_arrow : Icons.download, color: Colors.white, size: 32),
              ),
            ),
            Positioned(
              left: 8,
              bottom: 8,
              child: path == null
                  ? _LoadBadge(media, 'v')
                  : Container(
                      padding: const EdgeInsets.symmetric(horizontal: 6, vertical: 2),
                      decoration: BoxDecoration(color: Colors.black54, borderRadius: BorderRadius.circular(8)),
                      child: Text(formatDur(media.durMs), style: const TextStyle(color: Colors.white, fontSize: 12)),
                    ),
            ),
          ]),
        ),
      ),
    );
  }

  Widget _file(BuildContext context) {
    final path = local['f'];
    final svc = App.read(context).media;
    final cs = Theme.of(context).colorScheme;
    final busy = svc.isActive(media.id, 'f');
    return InkWell(
      borderRadius: BorderRadius.circular(10),
      onTap: () async {
        if (path != null) {
          await OpenFilex.open(path);
        } else {
          await svc.request(media, 'f');
        }
      },
      child: SizedBox(
        width: 250,
        child: Row(children: [
          Container(
            width: 44,
            height: 44,
            decoration: BoxDecoration(color: cs.primaryContainer, borderRadius: BorderRadius.circular(10)),
            child: busy
                ? const Padding(padding: EdgeInsets.all(12), child: CircularProgressIndicator(strokeWidth: 2))
                : Icon(path != null ? Icons.description_outlined : Icons.download, color: cs.onPrimaryContainer),
          ),
          const SizedBox(width: 10),
          Expanded(
            child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
              Text(media.name ?? tr('Файл'), maxLines: 2, overflow: TextOverflow.ellipsis, style: const TextStyle(fontWeight: FontWeight.w500)),
              Text(svc.failure(media.id, 'f') ?? formatSize(media.mainSize), style: TextStyle(fontSize: 12, color: cs.onSurfaceVariant)),
            ]),
          ),
        ]),
      ),
    );
  }
}

// ================= кружок =================

class NoteBubble extends StatefulWidget {
  const NoteBubble({super.key, required this.media, required this.path});
  final Media media;
  final String? path;
  @override
  State<NoteBubble> createState() => _NoteBubbleState();
}

class _NoteBubbleState extends State<NoteBubble> {
  VideoPlayerController? _c;

  @override
  void dispose() {
    _c?.dispose();
    super.dispose();
  }

  Future<void> _tap() async {
    final path = widget.path;
    if (path == null) {
      await App.read(context).media.request(widget.media, 'v');
      return;
    }
    if (_c == null) {
      final c = VideoPlayerController.file(File(path));
      await c.initialize();
      c.addListener(() {
        if (c.value.position >= c.value.duration && !c.value.isPlaying && mounted) setState(() {});
      });
      if (!mounted) {
        await c.dispose();
        return;
      }
      setState(() => _c = c);
      await c.play();
      return;
    }
    final c = _c!;
    if (c.value.isPlaying) {
      await c.pause();
    } else {
      if (c.value.position >= c.value.duration) await c.seekTo(Duration.zero);
      await c.play();
    }
    if (mounted) setState(() {});
  }

  @override
  Widget build(BuildContext context) {
    final c = _c;
    final playing = c != null && c.value.isPlaying;
    return GestureDetector(
      onTap: _tap,
      child: SizedBox(
        width: 200,
        height: 200,
        child: Stack(fit: StackFit.expand, children: [
          ClipOval(
            child: c != null && c.value.isInitialized
                ? FittedBox(
                    fit: BoxFit.cover,
                    child: SizedBox(width: c.value.size.width, height: c.value.size.height, child: VideoPlayer(c)),
                  )
                : _thumbImage(widget.media),
          ),
          if (!playing)
            Center(
              child: Container(
                decoration: const BoxDecoration(color: Colors.black45, shape: BoxShape.circle),
                padding: const EdgeInsets.all(8),
                child: Icon(widget.path != null ? Icons.play_arrow : Icons.download, color: Colors.white, size: 30),
              ),
            ),
          Positioned(
            right: 12,
            bottom: 8,
            child: widget.path == null
                ? _LoadBadge(widget.media, 'v')
                : Container(
                    padding: const EdgeInsets.symmetric(horizontal: 6, vertical: 2),
                    decoration: BoxDecoration(color: Colors.black54, borderRadius: BorderRadius.circular(8)),
                    child: Text(formatDur(widget.media.durMs), style: const TextStyle(color: Colors.white, fontSize: 12)),
                  ),
          ),
        ]),
      ),
    );
  }
}

// ================= голосовое =================

class VoiceBubble extends StatefulWidget {
  const VoiceBubble({super.key, required this.media, required this.path});
  final Media media;
  final String? path;
  @override
  State<VoiceBubble> createState() => _VoiceBubbleState();
}

class _VoiceBubbleState extends State<VoiceBubble> {
  VideoPlayerController? _c;

  @override
  void dispose() {
    _c?.dispose();
    super.dispose();
  }

  Future<void> _toggle() async {
    final path = widget.path;
    if (path == null) {
      await App.read(context).media.request(widget.media, 'a');
      return;
    }
    if (_c == null) {
      final c = VideoPlayerController.file(File(path));
      await c.initialize();
      c.addListener(() {
        if (mounted) setState(() {});
      });
      if (!mounted) {
        await c.dispose();
        return;
      }
      _c = c;
    }
    final c = _c!;
    if (c.value.isPlaying) {
      await c.pause();
    } else {
      if (c.value.position >= c.value.duration) await c.seekTo(Duration.zero);
      await c.play();
    }
    if (mounted) setState(() {});
  }

  @override
  Widget build(BuildContext context) {
    final cs = Theme.of(context).colorScheme;
    final svc = App.read(context).media;
    final c = _c;
    final total = c?.value.duration.inMilliseconds ?? widget.media.durMs;
    final pos = c?.value.position.inMilliseconds ?? 0;
    final playing = c?.value.isPlaying ?? false;
    final busy = svc.isActive(widget.media.id, 'a');
    return SizedBox(
      width: 240,
      child: Row(children: [
        IconButton.filled(
          onPressed: _toggle,
          icon: busy
              ? const SizedBox(width: 18, height: 18, child: CircularProgressIndicator(strokeWidth: 2, color: Colors.white))
              : Icon(widget.path == null ? Icons.download : (playing ? Icons.pause : Icons.play_arrow)),
        ),
        const SizedBox(width: 6),
        Expanded(
          child: Column(crossAxisAlignment: CrossAxisAlignment.start, mainAxisSize: MainAxisSize.min, children: [
            LinearProgressIndicator(
              value: total > 0 ? (pos / total).clamp(0.0, 1.0) : 0,
              backgroundColor: cs.outlineVariant,
              minHeight: 3,
            ),
            const SizedBox(height: 4),
            Text(
              svc.failure(widget.media.id, 'a') ?? (playing || pos > 0 ? '${formatDur(pos)} / ${formatDur(total)}' : formatDur(total)),
              style: TextStyle(fontSize: 12, color: cs.onSurfaceVariant),
            ),
          ]),
        ),
      ]),
    );
  }
}

// ================= просмотр фото =================

class PhotoViewer extends StatefulWidget {
  const PhotoViewer({super.key, required this.media, required this.b});
  final Media media;
  final TripBundle b;
  @override
  State<PhotoViewer> createState() => _PhotoViewerState();
}

class _PhotoViewerState extends State<PhotoViewer> {
  Map<String, Map<String, String>> _all = {};
  List<Media> _items = [];
  late final PageController _page;
  int _cur = 0;
  Repo? _repo;

  @override
  void initState() {
    super.initState();
    _items = [widget.media];
    _page = PageController();
  }

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    if (_repo == null) {
      _repo = App.read(context).repo;
      _repo!.addListener(_load); // подхватить пришедший оригинал или просмотр
      _load();
    }
  }

  @override
  void dispose() {
    _repo?.removeListener(_load);
    _page.dispose();
    super.dispose();
  }

  Future<void> _load() async {
    final all = await _repo!.localMediaFiles();
    // все фото беседы по порядку — листаем пальцем влево-вправо
    final photos = await _repo!.mediaList(tripId: widget.media.tripId, kinds: {MediaKind.photo})
      ..sort((a, b) => a.created.compareTo(b.created));
    if (!mounted) return;
    final first = _items.length == 1 && photos.length > 1;
    setState(() {
      _all = all;
      if (photos.isNotEmpty) {
        final curId = _items[_cur.clamp(0, _items.length - 1)].id;
        _items = photos;
        final at = photos.indexWhere((m) => m.id == curId);
        _cur = at < 0 ? 0 : at;
      }
    });
    if (first) WidgetsBinding.instance.addPostFrameCallback((_) => _page.hasClients ? _page.jumpToPage(_cur) : null);
  }

  @override
  Widget build(BuildContext context) {
    final s = App.of(context);
    final m = _items[_cur.clamp(0, _items.length - 1)];
    final local = _all[m.id] ?? {};
    final path = local['o'] ?? local['p'];
    final mine = widget.b.me?.id != null && widget.b.me?.id == m.authorId;
    final author = widget.b.member(m.authorId)?.name ?? '';
    return ListenableBuilder(
      listenable: s.media,
      builder: (context, _) {
        return Scaffold(
          backgroundColor: Colors.black,
          appBar: AppBar(
            backgroundColor: Colors.black,
            foregroundColor: Colors.white,
            title: Text(_items.length > 1 ? '$author · ${_cur + 1} / ${_items.length}' : author, style: const TextStyle(fontSize: 16)),
            actions: [
              if (local['o'] == null && m.parts.containsKey('o'))
                IconButton(
                  tooltip: trf('Скачать оригинал ({0}) — только рядом', [formatSize(m.parts['o']!.size)]),
                  icon: s.media.isActive(m.id, 'o')
                      ? const SizedBox(width: 20, height: 20, child: CircularProgressIndicator(strokeWidth: 2, color: Colors.white))
                      : const Icon(Icons.hd_outlined),
                  onPressed: () => s.media.request(m, 'o'),
                ),
              if (path != null)
                IconButton(
                  tooltip: tr('Сохранить в галерею'),
                  icon: const Icon(Icons.save_alt),
                  onPressed: () => _save(path),
                ),
              if (mine)
                IconButton(
                  tooltip: tr('Удалить у всех'),
                  icon: const Icon(Icons.delete_outline),
                  onPressed: () => confirmDeleteMedia(context, m, closeScreen: true),
                ),
            ],
          ),
          body: Column(children: [
            Expanded(
              child: PageView.builder(
                controller: _page,
                itemCount: _items.length,
                onPageChanged: (i) => setState(() => _cur = i),
                itemBuilder: (_, i) {
                  final mi = _items[i];
                  final l = _all[mi.id] ?? {};
                  final pi = l['o'] ?? l['p'];
                  return InteractiveViewer(
                    maxScale: 5,
                    child: Center(
                      child: pi != null ? Image.file(File(pi), fit: BoxFit.contain, gaplessPlayback: true) : _thumbImage(mi, fit: BoxFit.contain),
                    ),
                  );
                },
              ),
            ),
            if (m.caption != null && m.caption!.isNotEmpty)
              Container(width: double.infinity, color: Colors.black54, padding: const EdgeInsets.fromLTRB(16, 8, 16, 8), child: Text(m.caption!, style: const TextStyle(color: Colors.white))),
            if (path == null || s.media.failure(m.id, 'o') != null)
              Padding(
                padding: const EdgeInsets.all(12),
                child: Text(
                  s.media.failure(m.id, 'o') ?? s.media.failure(m.id, 'p') ?? tr('Загружается…'),
                  style: const TextStyle(color: Colors.white70),
                ),
              ),
          ]),
        );
      },
    );
  }

  Future<void> _save(String path) async {
    final messenger = ScaffoldMessenger.of(context);
    try {
      await Gal.putImage(path, album: 'Roamly');
      messenger.showSnackBar(SnackBar(content: Text(tr('Сохранено в галерею'))));
    } catch (e) {
      messenger.showSnackBar(SnackBar(content: Text(trf('Не сохранилось: {0}', [e]))));
    }
  }
}

Future<void> confirmDeleteMedia(BuildContext context, Media m, {bool closeScreen = false}) async {
  final repo = App.read(context).repo;
  final nav = Navigator.of(context);
  final ok = await showDialog<bool>(
    context: context,
    builder: (ctx) => AlertDialog(
      title: Text(tr('Удалить у всех?')),
      content: Text(tr('Вложение пропадёт у всех участников беседы.')),
      actions: [
        TextButton(onPressed: () => Navigator.pop(ctx, false), child: Text(tr('Отмена'))),
        FilledButton(onPressed: () => Navigator.pop(ctx, true), child: Text(tr('Удалить'))),
      ],
    ),
  );
  if (ok != true) return;
  await repo.deleteMedia(m);
  if (closeScreen && nav.canPop()) nav.pop();
}

// ================= видео =================

class VideoScreen extends StatefulWidget {
  const VideoScreen({super.key, required this.media, required this.path, required this.b});
  final Media media;
  final String path;
  final TripBundle b;
  @override
  State<VideoScreen> createState() => _VideoScreenState();
}

class _VideoScreenState extends State<VideoScreen> {
  late final VideoPlayerController _c = VideoPlayerController.file(File(widget.path));

  @override
  void initState() {
    super.initState();
    _c.initialize().then((_) {
      if (!mounted) return;
      setState(() {});
      _c.play();
    });
    _c.addListener(() {
      if (mounted) setState(() {});
    });
  }

  @override
  void dispose() {
    _c.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final mine = widget.b.me?.id != null && widget.b.me?.id == widget.media.authorId;
    final v = _c.value;
    return Scaffold(
      backgroundColor: Colors.black,
      appBar: AppBar(
        backgroundColor: Colors.black,
        foregroundColor: Colors.white,
        actions: [
          IconButton(
            tooltip: tr('Сохранить в галерею'),
            icon: const Icon(Icons.save_alt),
            onPressed: () async {
              final messenger = ScaffoldMessenger.of(context);
              try {
                await Gal.putVideo(widget.path, album: 'Roamly');
                messenger.showSnackBar(SnackBar(content: Text(tr('Сохранено в галерею'))));
              } catch (e) {
                messenger.showSnackBar(SnackBar(content: Text(trf('Не сохранилось: {0}', [e]))));
              }
            },
          ),
          if (mine)
            IconButton(
              tooltip: tr('Удалить у всех'),
              icon: const Icon(Icons.delete_outline),
              onPressed: () => confirmDeleteMedia(context, widget.media, closeScreen: true),
            ),
        ],
      ),
      body: Column(children: [
        Expanded(
          child: Center(
            child: v.isInitialized
                ? AspectRatio(aspectRatio: v.aspectRatio, child: VideoPlayer(_c))
                : const CircularProgressIndicator(),
          ),
        ),
        if (v.isInitialized)
          SafeArea(
            top: false,
            child: Row(children: [
              IconButton(
                color: Colors.white,
                icon: Icon(v.isPlaying ? Icons.pause : Icons.play_arrow),
                onPressed: () => v.isPlaying ? _c.pause() : _c.play(),
              ),
              Expanded(child: VideoProgressIndicator(_c, allowScrubbing: true)),
              Padding(
                padding: const EdgeInsets.symmetric(horizontal: 12),
                child: Text('${formatDur(v.position.inMilliseconds)} / ${formatDur(v.duration.inMilliseconds)}',
                    style: const TextStyle(color: Colors.white70, fontSize: 12)),
              ),
            ]),
          ),
      ]),
    );
  }
}

// ================= запись кружка =================

class NoteRecorderScreen extends StatefulWidget {
  const NoteRecorderScreen({super.key});
  @override
  State<NoteRecorderScreen> createState() => _NoteRecorderScreenState();
}

class _NoteRecorderScreenState extends State<NoteRecorderScreen> {
  static const _max = Duration(seconds: 60);
  CameraController? _c;
  String? _error;
  bool _rec = false;
  DateTime? _start;
  Timer? _tick;

  @override
  void initState() {
    super.initState();
    _init();
  }

  Future<void> _init() async {
    try {
      final cams = await availableCameras();
      if (cams.isEmpty) throw tr('камеры нет');
      final front = cams.where((c) => c.lensDirection == CameraLensDirection.front).firstOrNull ?? cams.first;
      // без своих битрейтов: на части телефонов CameraX с ними обрывает запись (кружок 10 с выходил в полсекунды)
      final c = CameraController(front, ResolutionPreset.medium, enableAudio: true);
      await c.initialize();
      if (!mounted) {
        await c.dispose();
        return;
      }
      setState(() => _c = c);
    } catch (e) {
      if (mounted) setState(() => _error = trf('Камера не открылась: {0}', [e]));
    }
  }

  @override
  void dispose() {
    _tick?.cancel();
    _c?.dispose();
    super.dispose();
  }

  Future<void> _toggle() async {
    final c = _c;
    if (c == null) return;
    if (!_rec) {
      await c.startVideoRecording();
      _start = DateTime.now();
      _tick = Timer.periodic(const Duration(milliseconds: 250), (_) {
        if (!mounted) return;
        setState(() {});
        if (DateTime.now().difference(_start!) >= _max) _stop();
      });
      setState(() => _rec = true);
    } else {
      await _stop();
    }
  }

  Future<void> _stop() async {
    final c = _c;
    if (c == null || !_rec) return;
    _tick?.cancel();
    _rec = false;
    final wall = DateTime.now().difference(_start!).inMilliseconds;
    setState(() => _saving = true);
    try {
      final file = await c.stopVideoRecording();
      final dir = await getTemporaryDirectory();
      final dest = p.join(dir.path, 'note_${DateTime.now().millisecondsSinceEpoch}.mp4');
      await File(file.path).copy(dest);
      // проверяем, что записалось целиком: длина файла, а не время по часам
      final real = await videoDuration(dest);
      if (!mounted) return;
      if (wall > 2000 && real > 0 && real < wall * 0.7) {
        final send = await showDialog<bool>(
          context: context,
          builder: (ctx) => AlertDialog(
            title: Text(tr('Кружок записался не полностью')),
            content: Text(trf('Записалось {0} из {1}. Так бывает на некоторых телефонах — попробуйте ещё раз.', [formatDur(real), formatDur(wall)])),
            actions: [
              TextButton(onPressed: () => Navigator.pop(ctx, true), child: Text(tr('Отправить как есть'))),
              FilledButton(onPressed: () => Navigator.pop(ctx, false), child: Text(tr('Записать заново'))),
            ],
          ),
        );
        if (!mounted) return;
        if (send != true) {
          setState(() => _saving = false);
          return;
        }
      }
      Navigator.pop(context, (dest, real > 0 ? real : wall));
    } catch (e) {
      if (mounted) {
        setState(() => _saving = false);
        ScaffoldMessenger.of(context).showSnackBar(SnackBar(content: Text(trf('Не получилось: {0}', [e]))));
      }
    }
  }

  bool _saving = false;

  @override
  Widget build(BuildContext context) {
    final c = _c;
    final elapsed = _start == null || !_rec ? Duration.zero : DateTime.now().difference(_start!);
    final size = MediaQuery.of(context).size.width * 0.8;
    return Scaffold(
      backgroundColor: Colors.black,
      appBar: AppBar(backgroundColor: Colors.black, foregroundColor: Colors.white, title: Text(tr('Видеосообщение'))),
      body: Center(
        child: _error != null
            ? Text(_error!, style: const TextStyle(color: Colors.white))
            : Column(mainAxisSize: MainAxisSize.min, children: [
                SizedBox(
                  width: size,
                  height: size,
                  child: Stack(fit: StackFit.expand, children: [
                    ClipOval(
                      child: c == null || !c.value.isInitialized
                          ? Container(color: Colors.white10)
                          : FittedBox(
                              fit: BoxFit.cover,
                              child: SizedBox(
                                width: c.value.previewSize?.height ?? size,
                                height: c.value.previewSize?.width ?? size,
                                child: CameraPreview(c),
                              ),
                            ),
                    ),
                    CircularProgressIndicator(
                      value: elapsed.inMilliseconds / _max.inMilliseconds,
                      strokeWidth: 4,
                      color: Colors.redAccent,
                    ),
                  ]),
                ),
                const SizedBox(height: 24),
                Text(_rec ? formatDur(elapsed.inMilliseconds) : tr('До 60 секунд'),
                    style: const TextStyle(color: Colors.white70, fontSize: 16)),
                const SizedBox(height: 16),
                if (_saving) const Padding(padding: EdgeInsets.only(bottom: 8), child: CircularProgressIndicator()),
                GestureDetector(
                  onTap: _saving ? null : _toggle,
                  child: Container(
                    width: 76,
                    height: 76,
                    decoration: BoxDecoration(shape: BoxShape.circle, border: Border.all(color: Colors.white, width: 4)),
                    child: Center(
                      child: AnimatedContainer(
                        duration: const Duration(milliseconds: 200),
                        width: _rec ? 30 : 58,
                        height: _rec ? 30 : 58,
                        decoration: BoxDecoration(
                          color: Colors.redAccent,
                          borderRadius: BorderRadius.circular(_rec ? 6 : 29),
                        ),
                      ),
                    ),
                  ),
                ),
                const SizedBox(height: 8),
                Text(_rec ? tr('Нажмите, чтобы отправить') : tr('Нажмите, чтобы начать'),
                    style: const TextStyle(color: Colors.white54)),
              ]),
      ),
    );
  }
}
