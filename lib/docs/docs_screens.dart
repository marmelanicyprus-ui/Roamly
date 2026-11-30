// Экраны документов (ТЗ 6.13): «Мои документы», «Документы для гида» (участник), «Документы участников» (гид).
import 'dart:io';
import 'dart:typed_data';

import 'package:file_selector/file_selector.dart';
import 'package:flutter/material.dart';
import 'package:image_picker/image_picker.dart';
import 'package:intl/intl.dart';
import 'package:printing/printing.dart';
import 'package:roamly_net/roamly_net.dart';

import '../app_state.dart';
import '../data.dart';
import '../media/media_service.dart' show formatSize;
import 'docs_service.dart';

final _d = DateFormat('d MMM y', 'ru');
final _dt = DateFormat('d MMM HH:mm', 'ru');

/// Выбрать файл документа: фото с камеры, из галереи или PDF/файл.
Future<String?> pickDocFile(BuildContext context) async {
  final src = await showModalBottomSheet<String>(
    context: context,
    showDragHandle: true,
    builder: (ctx) => SafeArea(
      child: Column(mainAxisSize: MainAxisSize.min, children: [
        ListTile(leading: const Icon(Icons.photo_camera_outlined), title: const Text('Сфотографировать'), onTap: () => Navigator.pop(ctx, 'c')),
        ListTile(leading: const Icon(Icons.photo_library_outlined), title: const Text('Из галереи'), onTap: () => Navigator.pop(ctx, 'g')),
        ListTile(leading: const Icon(Icons.picture_as_pdf_outlined), title: const Text('PDF или другой файл'), onTap: () => Navigator.pop(ctx, 'f')),
      ]),
    ),
  );
  if (src == null) return null;
  if (src == 'f') {
    final f = await openFile(acceptedTypeGroups: const [
      XTypeGroup(label: 'Документы', extensions: ['pdf', 'jpg', 'jpeg', 'png', 'webp', 'heic']),
    ]);
    return f?.path;
  }
  final x = await ImagePicker().pickImage(source: src == 'c' ? ImageSource.camera : ImageSource.gallery, maxWidth: 2400, maxHeight: 2400, imageQuality: 85);
  return x?.path;
}

class MyDocsScreen extends StatefulWidget {
  const MyDocsScreen({super.key});
  @override
  State<MyDocsScreen> createState() => _MyDocsScreenState();
}

class _MyDocsScreenState extends State<MyDocsScreen> {
  List<MyDoc> _docs = [];

  @override
  void initState() {
    super.initState();
    _load();
  }

  Future<void> _load() async {
    final l = await App.read(context).docs.list();
    if (mounted) setState(() => _docs = l);
  }

  Future<void> _add() async {
    final s = App.read(context);
    if (!s.features.check(context, 'docs')) return;
    final path = await pickDocFile(context);
    if (path == null) return;
    final d = await s.docs.add(path);
    await _load();
    if (mounted) await _edit(d);
  }

  Future<void> _edit(MyDoc d) async {
    final name = TextEditingController(text: d.name);
    var expires = d.expires;
    final ok = await showDialog<bool>(
      context: context,
      builder: (ctx) => StatefulBuilder(
        builder: (ctx, set) => AlertDialog(
          title: const Text('Документ'),
          content: Column(mainAxisSize: MainAxisSize.min, children: [
            TextField(controller: name, autofocus: true, decoration: const InputDecoration(labelText: 'Название', hintText: 'Паспорт, виза, билет на паром…')),
            const SizedBox(height: 12),
            ListTile(
              contentPadding: EdgeInsets.zero,
              leading: const Icon(Icons.event_outlined),
              title: Text(expires > 0 ? 'Действует до ${_d.format(DateTime.fromMillisecondsSinceEpoch(expires))}' : 'Срок действия — не указан'),
              subtitle: const Text('Предупредим, если истекает до конца поездки или меньше чем через 6 месяцев после'),
              onTap: () async {
                final now = DateTime.now();
                final v = await showDatePicker(
                  context: ctx,
                  firstDate: DateTime(now.year - 1),
                  lastDate: DateTime(now.year + 20),
                  initialDate: expires > 0 ? DateTime.fromMillisecondsSinceEpoch(expires) : DateTime(now.year + 1, now.month, now.day),
                );
                if (v != null) set(() => expires = v.millisecondsSinceEpoch);
              },
              trailing: expires > 0 ? IconButton(icon: const Icon(Icons.close), onPressed: () => set(() => expires = 0)) : null,
            ),
          ]),
          actions: [
            TextButton(onPressed: () => Navigator.pop(ctx), child: const Text('Отмена')),
            FilledButton(onPressed: () => Navigator.pop(ctx, true), child: const Text('Сохранить')),
          ],
        ),
      ),
    );
    if (ok != true || !mounted) return;
    d
      ..name = name.text.trim().isEmpty ? d.name : name.text.trim()
      ..expires = expires;
    await App.read(context).docs.update(d);
    await _load();
  }

  Future<void> _menu(MyDoc d) async {
    final s = App.read(context);
    final v = await showModalBottomSheet<String>(
      context: context,
      showDragHandle: true,
      builder: (ctx) => SafeArea(
        child: Column(mainAxisSize: MainAxisSize.min, children: [
          ListTile(title: Text(d.name, style: const TextStyle(fontWeight: FontWeight.w600))),
          ListTile(leading: const Icon(Icons.visibility_outlined), title: const Text('Открыть'), onTap: () => Navigator.pop(ctx, 'open')),
          ListTile(leading: const Icon(Icons.edit_outlined), title: const Text('Название и срок действия'), onTap: () => Navigator.pop(ctx, 'edit')),
          ListTile(leading: const Icon(Icons.swap_horiz), title: const Text('Заменить файл'), onTap: () => Navigator.pop(ctx, 'replace')),
          ListTile(leading: const Icon(Icons.delete_outline), title: const Text('Удалить'), onTap: () => Navigator.pop(ctx, 'del')),
        ]),
      ),
    );
    if (!mounted) return;
    switch (v) {
      case 'open':
        await Navigator.push(context, MaterialPageRoute(builder: (_) => DocViewer(title: d.name, path: d.path, pdf: !d.isImage && d.path.toLowerCase().endsWith('.pdf'))));
      case 'edit':
        await _edit(d);
      case 'replace':
        final path = await pickDocFile(context);
        if (path == null) return;
        await s.docs.replace(d, path);
        await _load();
      case 'del':
        final ok = await showDialog<bool>(
          context: context,
          builder: (ctx) => AlertDialog(
            title: Text('Удалить «${d.name}»?'),
            content: const Text('Документ удалится с телефона и у гидов, которым вы его отправляли.'),
            actions: [
              TextButton(onPressed: () => Navigator.pop(ctx), child: const Text('Отмена')),
              FilledButton(onPressed: () => Navigator.pop(ctx, true), child: const Text('Удалить')),
            ],
          ),
        );
        if (ok == true) {
          await s.docs.remove(d);
          await _load();
        }
    }
  }

  @override
  Widget build(BuildContext context) {
    final cs = Theme.of(context).colorScheme;
    return Scaffold(
      appBar: AppBar(title: const Text('Мои документы')),
      floatingActionButton: FloatingActionButton.extended(onPressed: _add, icon: const Icon(Icons.add), label: const Text('Документ')),
      body: _docs.isEmpty
          ? const Center(
              child: Padding(
                padding: EdgeInsets.all(32),
                child: Text('Паспорт, виза, страховка, билеты.\nДокументы хранятся только на этом телефоне — сервер их не видит.\n'
                    'Гиду поездки можно отправить нужные: меню поездки → «Документы для гида».', textAlign: TextAlign.center),
              ),
            )
          : ListView(padding: const EdgeInsets.only(bottom: 90), children: [
              for (final d in _docs)
                ListTile(
                  leading: _DocIcon(path: d.path, image: d.isImage),
                  title: Text(d.name),
                  subtitle: Text([
                    formatSize(d.size),
                    if (d.expires > 0) 'до ${_d.format(DateTime.fromMillisecondsSinceEpoch(d.expires))}',
                  ].join(' · ')),
                  trailing: d.expires > 0 && DateTime.fromMillisecondsSinceEpoch(d.expires).isBefore(DateTime.now().add(const Duration(days: 183)))
                      ? Icon(Icons.warning_amber_rounded, color: cs.error)
                      : null,
                  onTap: () => Navigator.push(context, MaterialPageRoute(builder: (_) => DocViewer(title: d.name, path: d.path, pdf: d.path.toLowerCase().endsWith('.pdf')))),
                  onLongPress: () => _menu(d),
                ),
              const Padding(
                padding: EdgeInsets.all(16),
                child: Text('Долгое нажатие — переименовать, указать срок действия, заменить или удалить.', style: TextStyle(fontSize: 12)),
              ),
            ]),
    );
  }
}

class _DocIcon extends StatelessWidget {
  const _DocIcon({required this.path, required this.image});
  final String? path;
  final bool image;
  @override
  Widget build(BuildContext context) {
    if (image && path != null && File(path!).existsSync()) {
      return ClipRRect(borderRadius: BorderRadius.circular(6), child: Image.file(File(path!), width: 44, height: 44, fit: BoxFit.cover, cacheWidth: 120));
    }
    return const SizedBox(width: 44, height: 44, child: Icon(Icons.description_outlined, size: 32));
  }
}

/// Просмотр документа внутри приложения (фото или PDF). [secure] — у гида: без скриншотов, без «Переслать».
class DocViewer extends StatefulWidget {
  const DocViewer({super.key, required this.title, required this.path, required this.pdf, this.secure = false});
  final String title, path;
  final bool pdf, secure;
  @override
  State<DocViewer> createState() => _DocViewerState();
}

class _DocViewerState extends State<DocViewer> {
  List<Uint8List>? _pages;
  String? _error;

  @override
  void initState() {
    super.initState();
    if (widget.secure) RoamlyNet.secure(true);
    if (widget.pdf) _render();
  }

  Future<void> _render() async {
    try {
      final bytes = await File(widget.path).readAsBytes();
      final out = <Uint8List>[];
      await for (final page in Printing.raster(bytes, dpi: 150)) {
        out.add(await page.toPng());
        if (out.length >= 30) break;
      }
      if (mounted) setState(() => _pages = out);
    } catch (e) {
      if (mounted) setState(() => _error = 'PDF не открылся: $e');
    }
  }

  @override
  void dispose() {
    if (widget.secure) RoamlyNet.secure(false);
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    Widget body;
    if (!File(widget.path).existsSync()) {
      body = const Center(child: Text('Файла нет на телефоне'));
    } else if (!widget.pdf) {
      body = InteractiveViewer(maxScale: 6, child: Center(child: Image.file(File(widget.path))));
    } else if (_error != null) {
      body = Center(child: Padding(padding: const EdgeInsets.all(24), child: Text(_error!)));
    } else if (_pages == null) {
      body = const Center(child: CircularProgressIndicator());
    } else {
      body = InteractiveViewer(
        maxScale: 5,
        child: ListView(padding: const EdgeInsets.all(8), children: [
          for (final p in _pages!) Padding(padding: const EdgeInsets.only(bottom: 8), child: Image.memory(p)),
        ]),
      );
    }
    return Scaffold(
      appBar: AppBar(title: Text(widget.title), bottom: widget.secure
          ? const PreferredSize(
              preferredSize: Size.fromHeight(24),
              child: Padding(padding: EdgeInsets.only(bottom: 6), child: Text('Только просмотр · удалится после поездки', style: TextStyle(fontSize: 12))),
            )
          : null),
      body: body,
    );
  }
}

/// Участник: какие документы отправить гиду этой поездки.
class ShareDocsScreen extends StatefulWidget {
  const ShareDocsScreen({super.key, required this.b});
  final TripBundle b;
  @override
  State<ShareDocsScreen> createState() => _ShareDocsScreenState();
}

class _ShareDocsScreenState extends State<ShareDocsScreen> {
  List<MyDoc> _docs = [];
  Map<String, Map> _shared = {};
  List<(String, DateTime)> _seen = [];
  Member? _guide;
  final _pick = <String>{};
  bool _busy = false;
  DateTime? _deleteAt;

  @override
  void initState() {
    super.initState();
    _load();
  }

  Future<void> _load() async {
    final s = App.read(context);
    final docs = await s.docs.list();
    final shared = await s.docs.sharedIn(widget.b.trip.id);
    final seen = await s.docs.seenLog(widget.b);
    final g = await s.docs.guideOf(widget.b);
    final del = await s.docs.deleteAt(widget.b.trip);
    if (mounted) {
      setState(() {
        _docs = docs;
        _shared = shared;
        _seen = seen;
        _guide = g;
        _deleteAt = del;
      });
    }
  }

  Future<void> _send() async {
    final s = App.read(context);
    if (!s.features.check(context, 'docs.guide')) return;
    if (!await s.docs.consentGiven()) {
      if (!mounted) return;
      final ok = await showDialog<bool>(
        context: context,
        builder: (ctx) => AlertDialog(
          title: const Text('Отправить документы гиду?'),
          content: Text('Документы увидит только гид поездки (${_guide?.name ?? 'организатор'}) и только до её конца — потом они удалятся у него. '
              'Другие участники и сервер их не видят: копия зашифрована ключом телефона гида, сервер удаляет её сразу после доставки. '
              'Отозвать можно в любой момент.'),
          actions: [
            TextButton(onPressed: () => Navigator.pop(ctx), child: const Text('Отмена')),
            FilledButton(onPressed: () => Navigator.pop(ctx, true), child: const Text('Согласен(на)')),
          ],
        ),
      );
      if (ok != true) return;
      await s.docs.giveConsent();
    }
    setState(() => _busy = true);
    final messenger = ScaffoldMessenger.of(context);
    try {
      await s.docs.share(widget.b, _docs.where((d) => _pick.contains(d.id)).toList());
      _pick.clear();
      messenger.showSnackBar(const SnackBar(content: Text('Отправлено гиду')));
    } catch (e) {
      messenger.showSnackBar(SnackBar(content: Text('$e')));
    }
    if (mounted) setState(() => _busy = false);
    await _load();
  }

  @override
  Widget build(BuildContext context) {
    final cs = Theme.of(context).colorScheme;
    final g = _guide;
    return Scaffold(
      appBar: AppBar(title: const Text('Документы для гида')),
      body: ListView(children: [
        Padding(
          padding: const EdgeInsets.fromLTRB(16, 12, 16, 4),
          child: Text(
            g == null
                ? 'Гид поездки пока неизвестен'
                : g.isMe
                    ? 'Вы гид этой поездки — документы участников: меню ⋮ → «Документы участников»'
                    : 'Гид: ${g.name}. Видит только он, только до конца поездки'
                        '${_deleteAt == null ? '' : ' (удалится не позже ${_d.format(_deleteAt!)})'}.',
            style: TextStyle(color: cs.onSurfaceVariant),
          ),
        ),
        if (_docs.isEmpty)
          ListTile(
            leading: const Icon(Icons.add),
            title: const Text('Добавить документы'),
            subtitle: const Text('Пока ни одного'),
            onTap: () async {
              await Navigator.push(context, MaterialPageRoute(builder: (_) => const MyDocsScreen()));
              _load();
            },
          ),
        for (final d in _docs)
          Builder(builder: (context) {
            final sh = _shared[d.id];
            final warn = expiryWarning(d.expires, widget.b.trip.end);
            return CheckboxListTile(
              value: sh != null || _pick.contains(d.id),
              onChanged: sh != null || g == null || g.isMe
                  ? null
                  : (v) => setState(() => v == true ? _pick.add(d.id) : _pick.remove(d.id)),
              secondary: _DocIcon(path: d.path, image: d.isImage),
              title: Text(d.name),
              subtitle: Text(
                [
                  if (sh != null) 'отправлен ${_dt.format(DateTime.fromMillisecondsSinceEpoch((sh['ts'] as num).toInt()))}',
                  if (warn != null) warn,
                ].join(' · ').ifEmpty('не отправлен'),
                style: TextStyle(color: warn != null ? cs.error : null),
              ),
            );
          }),
        if (_shared.isNotEmpty) ...[
          const Divider(),
          for (final e in _shared.entries)
            ListTile(
              dense: true,
              leading: const Icon(Icons.undo),
              title: Text('Отозвать «${e.value['name']}»'),
              subtitle: const Text('У гида удалится сразу'),
              onTap: () async {
                await App.read(context).docs.unshare(widget.b.trip.id, e.key);
                _load();
              },
            ),
        ],
        if (_seen.isNotEmpty) ...[
          const Divider(),
          const ListTile(dense: true, title: Text('Журнал', style: TextStyle(fontWeight: FontWeight.w600))),
          for (final x in _seen.take(30)) ListTile(dense: true, leading: const Icon(Icons.visibility_outlined, size: 20), title: Text('Гид открыл «${x.$1}» ${_dt.format(x.$2)}')),
        ],
        const SizedBox(height: 90),
      ]),
      floatingActionButton: _pick.isEmpty
          ? null
          : FloatingActionButton.extended(
              onPressed: _busy ? null : _send,
              icon: _busy ? const SizedBox(width: 18, height: 18, child: CircularProgressIndicator(strokeWidth: 2)) : const Icon(Icons.send),
              label: Text('Отправить гиду (${_pick.length})'),
            ),
    );
  }
}

extension on String {
  String ifEmpty(String v) => isEmpty ? v : this;
}

/// Гид: документы участников — кто отправил, кто нет.
class GuideDocsScreen extends StatefulWidget {
  const GuideDocsScreen({super.key, required this.b});
  final TripBundle b;
  @override
  State<GuideDocsScreen> createState() => _GuideDocsScreenState();
}

class _GuideDocsScreenState extends State<GuideDocsScreen> {
  List<GuideDoc> _docs = [];
  DateTime? _deleteAt;

  @override
  void initState() {
    super.initState();
    App.read(context).docs.addListener(_load);
    _load();
  }

  @override
  void dispose() {
    App.read(context).docs.removeListener(_load);
    super.dispose();
  }

  Future<void> _load() async {
    final s = App.read(context);
    final l = await s.docs.guideDocs(widget.b.trip.id);
    final del = await s.docs.deleteAt(widget.b.trip);
    if (mounted) {
      setState(() {
        _docs = l;
        _deleteAt = del;
      });
    }
  }

  @override
  Widget build(BuildContext context) {
    final s = App.of(context);
    final cs = Theme.of(context).colorScheme;
    final others = widget.b.members.where((m) => !m.isMe && !m.isChild).toList();
    final soon = _deleteAt != null && _deleteAt!.difference(DateTime.now()) < const Duration(days: 1);
    return Scaffold(
      appBar: AppBar(title: const Text('Документы участников')),
      body: ListView(children: [
        Padding(
          padding: const EdgeInsets.fromLTRB(16, 12, 16, 4),
          child: Text(
            'Только просмотр: без пересылки и скриншотов. Всё удалится после завершения поездки'
            '${_deleteAt == null ? '' : ' (не позже ${_d.format(_deleteAt!)})'}.',
            style: TextStyle(color: soon ? cs.error : cs.onSurfaceVariant),
          ),
        ),
        for (final m in others) ...[
          Builder(builder: (context) {
            final mine = _docs.where((d) => d.from == m.id).toList();
            return ExpansionTile(
              initiallyExpanded: mine.isNotEmpty,
              leading: Icon(mine.isEmpty ? Icons.hourglass_empty : Icons.check_circle, color: mine.isEmpty ? cs.onSurfaceVariant : cs.primary),
              title: Text(m.name),
              subtitle: Text(mine.isEmpty ? 'не отправил(а)' : 'документов: ${mine.length}'),
              children: [
                for (final d in mine)
                  ListTile(
                    leading: _DocIcon(path: d.path, image: d.isImage),
                    title: Text(d.name),
                    subtitle: Text([
                      if (d.path == null) 'загружается…',
                      if (d.expires > 0) 'до ${_d.format(DateTime.fromMillisecondsSinceEpoch(d.expires))}',
                      if (expiryWarning(d.expires, widget.b.trip.end) case final w?) w,
                    ].join(' · ')),
                    onTap: d.path == null
                        ? null
                        : () {
                            s.docs.opened(widget.b.trip.id, d);
                            Navigator.push(
                              context,
                              MaterialPageRoute(
                                builder: (_) => DocViewer(
                                  title: '${m.name}: ${d.name}',
                                  path: d.path!,
                                  pdf: d.path!.toLowerCase().endsWith('.pdf') || d.mime == 'application/pdf',
                                  secure: true,
                                ),
                              ),
                            );
                          },
                  ),
              ],
            );
          }),
        ],
        const SizedBox(height: 90),
      ]),
      floatingActionButton: FloatingActionButton.extended(
        icon: const Icon(Icons.campaign_outlined),
        label: const Text('Попросить документы'),
        onPressed: () async {
          await s.docs.ask(widget.b);
          if (context.mounted) ScaffoldMessenger.of(context).showSnackBar(const SnackBar(content: Text('Просьба отправлена в «Важное»')));
        },
      ),
    );
  }
}
