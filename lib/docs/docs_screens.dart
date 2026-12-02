// Экраны документов (ТЗ 6.13): «Мои документы», «Документы для гида» (участник), «Документы участников» (гид).
import 'package:roamly/i18n.dart';
import 'dart:io';
import 'dart:typed_data';

import 'package:file_selector/file_selector.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:image_picker/image_picker.dart';
import 'package:intl/intl.dart';
import 'package:printing/printing.dart';
import 'package:roamly_net/roamly_net.dart';

import '../app_state.dart';
import '../data.dart';
import '../media/media_service.dart' show formatSize;
import 'doc_recognize.dart';
import 'docs_service.dart';

DateFormat get _d => DateFormat('d MMM y', lang);
DateFormat get _dt => DateFormat('d MMM HH:mm', lang);

/// Выбрать файл документа: фото с камеры, из галереи или PDF/файл.
Future<String?> pickDocFile(BuildContext context, {List<String> extra = const []}) async {
  final src = await showModalBottomSheet<String>(
    context: context,
    showDragHandle: true,
    builder: (ctx) => SafeArea(
      child: Column(mainAxisSize: MainAxisSize.min, children: [
        ListTile(leading: const Icon(Icons.photo_camera_outlined), title: Text(tr('Сфотографировать')), onTap: () => Navigator.pop(ctx, 'c')),
        ListTile(leading: const Icon(Icons.photo_library_outlined), title: Text(tr('Из галереи')), onTap: () => Navigator.pop(ctx, 'g')),
        ListTile(leading: const Icon(Icons.picture_as_pdf_outlined), title: Text(tr('PDF или другой файл')), onTap: () => Navigator.pop(ctx, 'f')),
      ]),
    ),
  );
  if (src == null) return null;
  if (src == 'f') {
    final f = await openFile(acceptedTypeGroups: [
      XTypeGroup(label: tr('Документы'), extensions: ['pdf', 'jpg', 'jpeg', 'png', 'webp', 'heic', ...extra]),
    ]);
    return f?.path;
  }
  final x = await ImagePicker().pickImage(source: src == 'c' ? ImageSource.camera : ImageSource.gallery, maxWidth: 2400, maxHeight: 2400, imageQuality: 85);
  return x?.path;
}

/// Несколько документов сразу: из галереи — сколько угодно, файлы — несколько, камера — по одному.
Future<List<String>> pickDocFiles(BuildContext context) async {
  final src = await showModalBottomSheet<String>(
    context: context,
    showDragHandle: true,
    builder: (ctx) => SafeArea(
      child: Column(mainAxisSize: MainAxisSize.min, children: [
        ListTile(
          leading: const Icon(Icons.photo_library_outlined),
          title: Text(tr('Из галереи')),
          subtitle: Text(tr('Можно выбрать сразу несколько: паспорт, ID, права…')),
          onTap: () => Navigator.pop(ctx, 'g'),
        ),
        ListTile(leading: const Icon(Icons.photo_camera_outlined), title: Text(tr('Сфотографировать')), onTap: () => Navigator.pop(ctx, 'c')),
        ListTile(leading: const Icon(Icons.picture_as_pdf_outlined), title: Text(tr('PDF или другой файл')), onTap: () => Navigator.pop(ctx, 'f')),
      ]),
    ),
  );
  if (src == null) return [];
  if (src == 'f') {
    final fs = await openFiles(acceptedTypeGroups: [
      XTypeGroup(label: tr('Документы'), extensions: ['pdf', 'jpg', 'jpeg', 'png', 'webp', 'heic']),
    ]);
    return [for (final f in fs) f.path];
  }
  if (src == 'g') {
    final xs = await ImagePicker().pickMultiImage(maxWidth: 2400, maxHeight: 2400, imageQuality: 85, limit: 20);
    return [for (final x in xs) x.path];
  }
  final x = await ImagePicker().pickImage(source: ImageSource.camera, maxWidth: 2400, maxHeight: 2400, imageQuality: 85);
  return x == null ? [] : [x.path];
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
    final paths = await pickDocFiles(context);
    if (paths.isEmpty || !mounted) return;
    setState(() => _busy = trf('Распознаю документы: {0}…', [paths.length]));
    for (final path in paths) {
      final d = await s.docs.add(path);
      await s.docs.recognize(d);
    }
    if (mounted) setState(() => _busy = null);
    await _load();
  }

  String? _busy;

  Future<void> _edit(MyDoc d) async {
    final name = TextEditingController(text: d.name);
    var expires = d.expires;
    final ok = await showDialog<bool>(
      context: context,
      builder: (ctx) => StatefulBuilder(
        builder: (ctx, set) => AlertDialog(
          title: Text(tr('Документ')),
          content: Column(mainAxisSize: MainAxisSize.min, children: [
            TextField(controller: name, autofocus: true, decoration: InputDecoration(labelText: tr('Название'), hintText: tr('Паспорт, виза, билет на паром…'))),
            const SizedBox(height: 12),
            ListTile(
              contentPadding: EdgeInsets.zero,
              leading: const Icon(Icons.event_outlined),
              title: Text(expires > 0 ? trf('Действует до {0}', [_d.format(DateTime.fromMillisecondsSinceEpoch(expires))]) : tr('Срок действия — не указан')),
              subtitle: Text(tr('Предупредим, если истекает до конца поездки или меньше чем через 6 месяцев после')),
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
            TextButton(onPressed: () => Navigator.pop(ctx), child: Text(tr('Отмена'))),
            FilledButton(onPressed: () => Navigator.pop(ctx, true), child: Text(tr('Сохранить'))),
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
          ListTile(leading: const Icon(Icons.visibility_outlined), title: Text(tr('Открыть')), onTap: () => Navigator.pop(ctx, 'open')),
          ListTile(leading: const Icon(Icons.edit_outlined), title: Text(tr('Название и срок действия')), onTap: () => Navigator.pop(ctx, 'edit')),
          ListTile(leading: const Icon(Icons.swap_horiz), title: Text(tr('Заменить файл')), onTap: () => Navigator.pop(ctx, 'replace')),
          ListTile(leading: const Icon(Icons.delete_outline), title: Text(tr('Удалить')), onTap: () => Navigator.pop(ctx, 'del')),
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
            title: Text(trf('Удалить «{0}»?', [d.name])),
            content: Text(tr('Документ удалится с телефона и у гидов, которым вы его отправляли.')),
            actions: [
              TextButton(onPressed: () => Navigator.pop(ctx), child: Text(tr('Отмена'))),
              FilledButton(onPressed: () => Navigator.pop(ctx, true), child: Text(tr('Удалить'))),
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
      appBar: AppBar(title: Text(tr('Мои документы'))),
      floatingActionButton: FloatingActionButton.extended(onPressed: _add, icon: const Icon(Icons.add), label: Text(tr('Документ'))),
      body: _busy != null
          ? Center(child: Column(mainAxisSize: MainAxisSize.min, children: [const CircularProgressIndicator(), const SizedBox(height: 16), Text(_busy!)]))
          : _docs.isEmpty
          ? Center(
              child: Padding(
                padding: EdgeInsets.all(32),
                child: Text(tr('Паспорт, виза, страховка, билеты.\nДокументы хранятся только на этом телефоне — сервер их не видит.\nГиду поездки можно отправить нужные: меню поездки → «Документы для гида».'), textAlign: TextAlign.center),
              ),
            )
          : ListView(padding: const EdgeInsets.only(bottom: 90), children: [
              for (final d in _docs)
                ListTile(
                  leading: _DocIcon(path: d.path, image: d.isImage),
                  title: Text(d.name),
                  subtitle: Text([
                    formatSize(d.size),
                    if (d.expires > 0) trf('до {0}', [_d.format(DateTime.fromMillisecondsSinceEpoch(d.expires))]),
                  ].join(' · ')),
                  trailing: d.expires > 0 && DateTime.fromMillisecondsSinceEpoch(d.expires).isBefore(DateTime.now().add(const Duration(days: 183)))
                      ? Icon(Icons.warning_amber_rounded, color: cs.error)
                      : null,
                  onTap: () async {
                    await Navigator.push(context, MaterialPageRoute(builder: (_) => DocDetailScreen(doc: d)));
                    _load();
                  },
                  onLongPress: () => _menu(d),
                ),
              Padding(
                padding: EdgeInsets.all(16),
                child: Text(tr('Долгое нажатие — переименовать, указать срок действия, заменить или удалить.'), style: TextStyle(fontSize: 12)),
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
      if (mounted) setState(() => _error = trf('PDF не открылся: {0}', [e]));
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
      body = Center(child: Text(tr('Файла нет на телефоне')));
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
          ? PreferredSize(
              preferredSize: Size.fromHeight(24),
              child: Padding(padding: EdgeInsets.only(bottom: 6), child: Text(tr('Только просмотр · удалится после поездки'), style: TextStyle(fontSize: 12))),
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
          title: Text(tr('Отправить документы гиду?')),
          content: Text(trf('Документы увидит только гид поездки ({0}) и только до её конца — потом они удалятся у него. Другие участники и сервер их не видят: копия зашифрована ключом телефона гида, сервер удаляет её сразу после доставки. Отозвать можно в любой момент.', [_guide?.name ?? 'организатор'])),
          actions: [
            TextButton(onPressed: () => Navigator.pop(ctx), child: Text(tr('Отмена'))),
            FilledButton(onPressed: () => Navigator.pop(ctx, true), child: Text(tr('Согласен(на)'))),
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
      messenger.showSnackBar(SnackBar(content: Text(tr('Отправлено гиду'))));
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
      appBar: AppBar(title: Text(tr('Документы для гида'))),
      body: ListView(children: [
        Padding(
          padding: const EdgeInsets.fromLTRB(16, 12, 16, 4),
          child: Text(
            g == null
                ? tr('Гид поездки пока неизвестен')
                : g.isMe
                    ? tr('Вы гид этой поездки — документы участников: меню ⋮ → «Документы участников»')
                    : trf('Гид: {0}. Видит только он, только до конца поездки{1}.', [g.name, _deleteAt == null ? '' : ' (удалится не позже ${_d.format(_deleteAt!)})']),
            style: TextStyle(color: cs.onSurfaceVariant),
          ),
        ),
        if (_docs.isEmpty)
          ListTile(
            leading: const Icon(Icons.add),
            title: Text(tr('Добавить документы')),
            subtitle: Text(tr('Пока ни одного')),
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
                  if (sh != null) trf('отправлен {0}', [_dt.format(DateTime.fromMillisecondsSinceEpoch((sh['ts'] as num).toInt()))]),
                  if (warn != null) warn,
                ].join(' · ').ifEmpty(tr('не отправлен')),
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
              title: Text(trf('Отозвать «{0}»', [e.value['name']])),
              subtitle: Text(tr('У гида удалится сразу')),
              onTap: () async {
                await App.read(context).docs.unshare(widget.b.trip.id, e.key);
                _load();
              },
            ),
        ],
        if (_seen.isNotEmpty) ...[
          const Divider(),
          ListTile(dense: true, title: Text(tr('Журнал'), style: TextStyle(fontWeight: FontWeight.w600))),
          for (final x in _seen.take(30)) ListTile(dense: true, leading: const Icon(Icons.visibility_outlined, size: 20), title: Text(trf('Гид открыл «{0}» {1}', [x.$1, _dt.format(x.$2)]))),
        ],
        const SizedBox(height: 90),
      ]),
      floatingActionButton: _pick.isEmpty
          ? null
          : FloatingActionButton.extended(
              onPressed: _busy ? null : _send,
              icon: _busy ? const SizedBox(width: 18, height: 18, child: CircularProgressIndicator(strokeWidth: 2)) : const Icon(Icons.send),
              label: Text(trf('Отправить гиду ({0})', [_pick.length])),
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
      appBar: AppBar(title: Text(tr('Документы участников'))),
      body: ListView(children: [
        Padding(
          padding: const EdgeInsets.fromLTRB(16, 12, 16, 4),
          child: Text(
            trf('Только просмотр: без пересылки и скриншотов. Всё удалится после завершения поездки{0}.', [_deleteAt == null ? '' : ' (не позже ${_d.format(_deleteAt!)})']),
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
              subtitle: Text(mine.isEmpty ? tr('не отправил(а)') : trf('документов: {0}', [mine.length])),
              children: [
                for (final d in mine)
                  ListTile(
                    leading: _DocIcon(path: d.path, image: d.isImage),
                    title: Text(d.name),
                    subtitle: Text([
                      if (d.path == null) tr('загружается…'),
                      if (d.expires > 0) trf('до {0}', [_d.format(DateTime.fromMillisecondsSinceEpoch(d.expires))]),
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
        label: Text(tr('Попросить документы')),
        onPressed: () async {
          await s.docs.ask(widget.b);
          if (context.mounted) ScaffoldMessenger.of(context).showSnackBar(SnackBar(content: Text(tr('Просьба отправлена в «Важное»'))));
        },
      ),
    );
  }
}


/// Документ: распознанные данные с кнопками «Скопировать» (для поиска билетов, брони и т. п.).
class DocDetailScreen extends StatefulWidget {
  const DocDetailScreen({super.key, required this.doc});
  final MyDoc doc;
  @override
  State<DocDetailScreen> createState() => _DocDetailScreenState();
}

class _DocDetailScreenState extends State<DocDetailScreen> {
  bool _busy = false;

  MyDoc get d => widget.doc;

  void _copy(String text) {
    Clipboard.setData(ClipboardData(text: text));
    ScaffoldMessenger.of(context).showSnackBar(SnackBar(content: Text(tr('Скопировано')), duration: const Duration(seconds: 1)));
  }

  String _value(String k, String v) => k == 'type' ? tr(docTypes[v] ?? v) : v;

  Future<void> _editField(String k) async {
    final c = TextEditingController(text: d.fields[k] ?? '');
    final v = await showDialog<String>(
      context: context,
      builder: (ctx) => AlertDialog(
        title: Text(tr(docFieldNames[k] ?? k)),
        content: TextField(controller: c, autofocus: true),
        actions: [
          TextButton(onPressed: () => Navigator.pop(ctx), child: Text(tr('Отмена'))),
          FilledButton(onPressed: () => Navigator.pop(ctx, c.text.trim()), child: Text(tr('Сохранить'))),
        ],
      ),
    );
    if (v == null) return;
    final autoName = DocsService.isAutoName(d);
    setState(() {
      v.isEmpty ? d.fields.remove(k) : d.fields[k] = v;
      DocsService.markManual(d, k);
      if (autoName) d.name = docTitle(d.fields);
    });
    if (k == 'expiry') d.expires = dmyToMs(v);
    await App.read(context).docs.update(d);
  }

  @override
  Widget build(BuildContext context) {
    final cs = Theme.of(context).colorScheme;
    final keys = [for (final k in docFieldNames.keys) if (k != 'type' && (d.fields[k] ?? '').isNotEmpty) k];
    final all = [for (final k in docFieldNames.keys) if ((d.fields[k] ?? '').isNotEmpty) '${tr(docFieldNames[k]!)}: ${_value(k, d.fields[k]!)}'].join('\n');
    return Scaffold(
      appBar: AppBar(title: Text(d.name), actions: [
        IconButton(
          tooltip: tr('Открыть'),
          icon: const Icon(Icons.image_outlined),
          onPressed: () => Navigator.push(context, MaterialPageRoute(builder: (_) => DocViewer(title: d.name, path: d.path, pdf: d.path.toLowerCase().endsWith('.pdf')))),
        ),
      ]),
      body: ListView(children: [
        if (d.isImage && File(d.path).existsSync())
          GestureDetector(
            onTap: () => Navigator.push(context, MaterialPageRoute(builder: (_) => DocViewer(title: d.name, path: d.path, pdf: false))),
            child: Padding(
              padding: const EdgeInsets.all(16),
              child: ClipRRect(borderRadius: BorderRadius.circular(12), child: Image.file(File(d.path), height: 200, fit: BoxFit.cover, cacheWidth: 900)),
            ),
          ),
        if (d.fields.isEmpty)
          Padding(
            padding: const EdgeInsets.all(16),
            child: Text(tr('Данные не распознались. Нажмите «Распознать ещё раз» или впишите их сами.'), style: TextStyle(color: cs.onSurfaceVariant)),
          ),
        ListTile(
          leading: const Icon(Icons.category_outlined),
          title: Text(tr('Тип')),
          subtitle: Text(_value('type', d.fields['type'] ?? 'other')),
          onTap: () async {
            final v = await showDialog<String>(
              context: context,
              builder: (ctx) => SimpleDialog(children: [
                for (final e in docTypes.entries) SimpleDialogOption(onPressed: () => Navigator.pop(ctx, e.key), child: Text(tr(e.value))),
              ]),
            );
            if (v == null) return;
            final autoName = DocsService.isAutoName(d);
            setState(() {
              d.fields['type'] = v;
              DocsService.markManual(d, 'type');
              if (autoName) d.name = docTitle(d.fields); // «Свидетельство — …» → «Паспорт — …»
            });
            if (!mounted) return;
            await App.read(context).docs.update(d);
          },
        ),
        for (final k in keys)
          ListTile(
            title: Text(tr(docFieldNames[k]!), style: TextStyle(fontSize: 12, color: cs.onSurfaceVariant)),
            subtitle: Text(d.fields[k]!, style: const TextStyle(fontSize: 17)),
            trailing: IconButton(icon: const Icon(Icons.copy, size: 20), tooltip: tr('Скопировать'), onPressed: () => _copy(d.fields[k]!)),
            onTap: () => _copy(d.fields[k]!),
            onLongPress: () => _editField(k),
          ),
        Padding(
          padding: const EdgeInsets.fromLTRB(16, 8, 16, 0),
          child: Wrap(spacing: 8, runSpacing: 8, children: [
            if (all.isNotEmpty) FilledButton.icon(onPressed: () => _copy(all), icon: const Icon(Icons.copy_all), label: Text(tr('Скопировать всё'))),
            OutlinedButton.icon(
              onPressed: () async {
                final v = await showDialog<String>(
                  context: context,
                  builder: (ctx) => SimpleDialog(title: Text(tr('Добавить поле')), children: [
                    for (final k in docFieldNames.keys)
                      if (k != 'type' && (d.fields[k] ?? '').isEmpty) SimpleDialogOption(onPressed: () => Navigator.pop(ctx, k), child: Text(tr(docFieldNames[k]!))),
                  ]),
                );
                if (v != null) _editField(v);
              },
              icon: const Icon(Icons.add),
              label: Text(tr('Добавить поле')),
            ),
            OutlinedButton.icon(
              onPressed: _busy
                  ? null
                  : () async {
                      setState(() => _busy = true);
                      await App.read(context).docs.recognize(d, again: true);
                      if (mounted) setState(() => _busy = false);
                    },
              icon: _busy ? const SizedBox(width: 16, height: 16, child: CircularProgressIndicator(strokeWidth: 2)) : const Icon(Icons.document_scanner_outlined),
              label: Text(tr('Распознать ещё раз')),
            ),
          ]),
        ),
        Padding(
          padding: const EdgeInsets.all(16),
          child: Text(tr('Нажатие — скопировать, долгое нажатие — исправить. Данные хранятся только на этом телефоне.'),
              style: TextStyle(fontSize: 12, color: cs.onSurfaceVariant)),
        ),
      ]),
    );
  }
}
