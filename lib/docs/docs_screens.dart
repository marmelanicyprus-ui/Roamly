// Экраны документов (ТЗ 6.13): «Мои документы»; «Документы» поездки — ShareDocsScreen (участник) и GuideDocsScreen (гид и помощники:
// вкладки «От участников» и «Мои»).
import 'package:roamly/i18n.dart';
import 'dart:async';
import 'dart:io';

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
import '../sync/server_sync.dart' show ServerState;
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

/// Срок действия: выбор даты (начальная дата зажата в допустимый диапазон — иначе окно падало).
Future<DateTime?> pickExpiry(BuildContext context, int current) {
  final now = DateTime.now();
  final first = DateTime(1990), last = DateTime(now.year + 30, 12, 31);
  var init = current > 0 ? DateTime.fromMillisecondsSinceEpoch(current) : DateTime(now.year + 1, now.month, now.day);
  if (init.isBefore(first)) init = first;
  if (init.isAfter(last)) init = last;
  return showDatePicker(context: context, firstDate: first, lastDate: last, initialDate: init);
}

/// Окно «Название и срок действия». true — сохранено.
Future<bool> editNameExpiry(BuildContext context, MyDoc d) async {
  final name = TextEditingController(text: d.name);
  var expires = d.expires;
  final ok = await showDialog<bool>(
    context: context,
    builder: (ctx) => StatefulBuilder(
      builder: (ctx, set) => AlertDialog(
        title: Text(tr('Название и срок действия')),
        content: Column(mainAxisSize: MainAxisSize.min, children: [
          TextField(controller: name, autofocus: true, decoration: InputDecoration(labelText: tr('Название'), hintText: tr('Паспорт, виза, билет на паром…'))),
          const SizedBox(height: 12),
          ListTile(
            contentPadding: EdgeInsets.zero,
            leading: const Icon(Icons.event_outlined),
            title: Text(expires > 0 ? trf('Действует до {0}', [_d.format(DateTime.fromMillisecondsSinceEpoch(expires))]) : tr('Срок действия — не указан')),
            subtitle: Text(tr('Предупредим, если истекает до конца поездки или меньше чем через 6 месяцев после')),
            onTap: () async {
              final v = await pickExpiry(ctx, expires);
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
  if (ok != true || !context.mounted) return false;
  if (name.text.trim().isNotEmpty) d.name = name.text.trim();
  if (expires != d.expires) DocsService.setExpires(d, expires); // и поле «Действует до», и пометка «вписано вручную»
  await App.read(context).docs.update(d);
  return true;
}

/// Удалить документ с подтверждением. true — удалён.
Future<bool> confirmDeleteDoc(BuildContext context, MyDoc d) async {
  final ok = await showDialog<bool>(
    context: context,
    builder: (ctx) => AlertDialog(
      title: Text(trf('Удалить «{0}»?', [d.name])),
      content: Text(tr('Документ удалится с телефона, а у гида и помощников, которым вы его отправляли, будет отозван: у них он исчезнет, как только их телефоны получат отзыв (нужна связь). То, что они уже успели открыть, вернуть нельзя.')),
      actions: [
        TextButton(onPressed: () => Navigator.pop(ctx), child: Text(tr('Отмена'))),
        FilledButton(onPressed: () => Navigator.pop(ctx, true), child: Text(tr('Удалить'))),
      ],
    ),
  );
  if (ok != true || !context.mounted) return false;
  await App.read(context).docs.remove(d);
  return true;
}

/// Снять документ камерой: «Снять ещё» — следующая страница в тот же документ. Пусто — отменили.
Future<List<String>> shootPages(BuildContext context) async {
  final pages = <String>[];
  while (true) {
    final x = await ImagePicker().pickImage(source: ImageSource.camera, maxWidth: 2400, maxHeight: 2400, imageQuality: 85);
    if (x == null) break;
    pages.add(x.path);
    if (!context.mounted) break;
    final more = await showDialog<bool>(
      context: context,
      barrierDismissible: false,
      builder: (ctx) => AlertDialog(
        title: Text(trf('Страниц: {0}', [pages.length])),
        content: Text(tr('Все страницы сложатся в один документ.')),
        actions: [
          TextButton(onPressed: () => Navigator.pop(ctx, false), child: Text(tr('Готово'))),
          FilledButton(onPressed: () => Navigator.pop(ctx, true), child: Text(tr('Снять ещё'))),
        ],
      ),
    );
    if (more != true) break;
  }
  return pages;
}

/// Добавить документы: галерея / файлы — по одному документу на файл, камера — страницы в один документ.
/// Показывает ход распознавания; возвращает добавленные документы (null — отменили).
Future<List<MyDoc>> addDocsFlow(BuildContext context, {void Function(String? progress)? onProgress}) async {
  final s = App.read(context);
  if (!s.features.check(context, 'docs')) return [];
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
        ListTile(
          leading: const Icon(Icons.photo_camera_outlined),
          title: Text(tr('Сфотографировать')),
          subtitle: Text(tr('Можно снять несколько страниц в один документ')),
          onTap: () => Navigator.pop(ctx, 'c'),
        ),
        ListTile(leading: const Icon(Icons.picture_as_pdf_outlined), title: Text(tr('PDF или другой файл')), onTap: () => Navigator.pop(ctx, 'f')),
      ]),
    ),
  );
  if (src == null || !context.mounted) return [];
  List<String> paths;
  var oneDoc = false;
  if (src == 'c') {
    paths = await shootPages(context);
    oneDoc = true;
  } else if (src == 'f') {
    paths = [for (final f in await openFiles(acceptedTypeGroups: [XTypeGroup(label: tr('Документы'), extensions: ['pdf', 'jpg', 'jpeg', 'png', 'webp', 'heic'])])) f.path];
  } else {
    paths = [for (final x in await ImagePicker().pickMultiImage(maxWidth: 2400, maxHeight: 2400, imageQuality: 85, limit: 20)) x.path];
  }
  if (paths.isEmpty) return [];
  final out = <MyDoc>[];
  final units = oneDoc ? [paths] : [for (final p in paths) [p]];
  try {
    for (var i = 0; i < units.length; i++) {
      onProgress?.call(trf('Распознаю: {0} из {1}…', [i + 1, units.length]));
      final d = await s.docs.addPages(units[i]);
      await s.docs.recognize(d, sources: units[i]);
      out.add(d);
    }
  } finally {
    onProgress?.call(null);
  }
  return out;
}

/// Цвет и текст предупреждения под документом в списке.
String? _docNote(MyDoc d) {
  final w = expirySoon(d.expires);
  if (w != null) return w;
  if (d.guessed.contains('expiry') && d.expires > 0) return tr('срок угадан по дате в документе — проверьте');
  return null;
}

class MyDocsScreen extends StatefulWidget {
  const MyDocsScreen({super.key});
  @override
  State<MyDocsScreen> createState() => _MyDocsScreenState();
}

class _MyDocsScreenState extends State<MyDocsScreen> {
  List<MyDoc> _docs = [];
  String? _busy;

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
    List<MyDoc> added;
    try {
      added = await addDocsFlow(context, onProgress: (p) {
        if (mounted) setState(() => _busy = p);
      });
    } catch (e) {
      if (mounted) {
        setState(() => _busy = null);
        ScaffoldMessenger.of(context).showSnackBar(SnackBar(content: Text(trf('Не получилось добавить: {0}', [e]))));
      }
      return;
    }
    await _load();
    if (added.isEmpty || !mounted) return;
    final ok = added.where((d) => d.recognized).length;
    ScaffoldMessenger.of(context).showSnackBar(SnackBar(content: Text(trf('Добавлено: {0}, распознано: {1}', [added.length, ok]))));
    if (added.length == 1) {
      await Navigator.push(context, MaterialPageRoute(builder: (_) => DocDetailScreen(doc: added.first, review: true)));
      _load();
    }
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
        await editNameExpiry(context, d);
      case 'replace':
        final path = await pickDocFile(context);
        if (path == null) return;
        await s.docs.replace(d, path);
      case 'del':
        await confirmDeleteDoc(context, d);
    }
    await _load();
  }

  @override
  Widget build(BuildContext context) {
    final cs = Theme.of(context).colorScheme;
    return Scaffold(
      appBar: AppBar(title: Text(tr('Мои документы'))),
      floatingActionButton: FloatingActionButton.extended(onPressed: _busy != null ? null : _add, icon: const Icon(Icons.add), label: Text(tr('Документ'))),
      body: _busy != null
          ? Center(child: Column(mainAxisSize: MainAxisSize.min, children: [const CircularProgressIndicator(), const SizedBox(height: 16), Text(_busy!)]))
          : _docs.isEmpty
              ? Center(
                  child: Padding(
                    padding: const EdgeInsets.all(32),
                    child: Text(tr('Паспорт, виза, страховка, билеты.\nДокументы хранятся только на этом телефоне — сервер их не видит.\nГиду и помощникам поездки можно отправить нужные — в разделе «Документы» самой поездки.'), textAlign: TextAlign.center),
                  ),
                )
              : ListView(padding: const EdgeInsets.only(bottom: 90), children: [
                  for (final d in _docs)
                    Builder(builder: (context) {
                      final note = _docNote(d);
                      final expired = d.expires > 0 && DateTime.fromMillisecondsSinceEpoch(d.expires).isBefore(DateTime.now());
                      return ListTile(
                        leading: _DocIcon(path: d.path, image: d.isImage),
                        title: Text(d.name),
                        subtitle: Text.rich(TextSpan(children: [
                          TextSpan(text: [formatSize(d.size), if (d.expires > 0) trf('до {0}', [_d.format(DateTime.fromMillisecondsSinceEpoch(d.expires))])].join(' · ')),
                          if (note != null) TextSpan(text: '\n$note', style: TextStyle(color: expired || expirySoon(d.expires) != null ? cs.error : cs.onSurfaceVariant)),
                        ])),
                        isThreeLine: note != null,
                        trailing: note != null && expirySoon(d.expires) != null ? Icon(Icons.warning_amber_rounded, color: cs.error) : null,
                        onTap: () async {
                          await Navigator.push(context, MaterialPageRoute(builder: (_) => DocDetailScreen(doc: d)));
                          _load();
                        },
                        onLongPress: () => _menu(d),
                      );
                    }),
                  Padding(
                    padding: const EdgeInsets.all(16),
                    child: Text(tr('Нажмите на документ — данные, переименовать, срок действия, заменить файл, удалить. Красный значок — срок действия истёк или заканчивается меньше чем через 6 месяцев.'), style: const TextStyle(fontSize: 12)),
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
              preferredSize: const Size.fromHeight(24),
              child: Padding(padding: const EdgeInsets.only(bottom: 6), child: Text(Platform.isIOS ? tr('Только просмотр · удалится после поездки (скриншоты на iPhone не блокируются)') : tr('Только просмотр · удалится после поездки'), style: TextStyle(fontSize: 12))),
            )
          : null),
      body: body,
    );
  }
}

String _noShots() => Platform.isIOS ? tr('Только просмотр: без пересылки (на iPhone запретить скриншоты нельзя).') : tr('Только просмотр: без пересылки и скриншотов.');

/// Имена получателей с ролями: «Анна (гид), Борис (помощник)».
String _staffNames(List<Member> staff, Roles r) =>
    staff.map((m) => r.isGuide(m.id) ? trf('{0} (гид)', [m.name]) : trf('{0} (помощник)', [m.name])).join(', ');

/// Участник: отправить свои документы гиду и помощникам этой поездки (гид и помощники — коллегам).
class ShareDocsScreen extends StatelessWidget {
  const ShareDocsScreen({super.key, required this.b});
  final TripBundle b;
  @override
  Widget build(BuildContext context) => _ShareBody(b: b, standalone: true);
}

class _ShareBody extends StatefulWidget {
  const _ShareBody({required this.b, this.standalone = false});
  final TripBundle b;
  final bool standalone;
  @override
  State<_ShareBody> createState() => _ShareBodyState();
}

class _ShareBodyState extends State<_ShareBody> {
  late TripBundle _b = widget.b;
  List<MyDoc> _docs = [];
  Map<String, DocShareStatus> _st = {};
  List<DocSeen> _seen = [];
  List<Member> _staff = [];
  Roles? _roles;
  final _pick = <String>{};
  String? _forId; // null — за себя
  bool _busy = false, _finished = false;
  String? _adding;
  DateTime? _deleteAt;
  Timer? _timer;
  DocsService? _svc;

  @override
  void initState() {
    super.initState();
    _svc = App.read(context).docs;
    _svc!.addListener(_load);
    _repo = App.read(context).repo;
    // связь и ключи меняются без уведомлений: редкий опрос, только пока приложение на экране, без наложения запросов
    _timer = Timer.periodic(const Duration(seconds: 15), (_) {
      if (App.read(context).foreground) _load();
    });
    App.read(context).repo.addListener(_load);
    _load();
  }

  @override
  void dispose() {
    _timer?.cancel();
    _svc?.removeListener(_load);
    _repo?.removeListener(_load);
    super.dispose();
  }

  bool _loading = false, _again = false;
  Repo? _repo;

  /// Один _load за раз: пришло изменение во время загрузки — после неё ещё раз.
  Future<void> _load() async {
    if (!mounted) return;
    if (_loading) {
      _again = true;
      return;
    }
    _loading = true;
    try {
      await _doLoad();
    } finally {
      _loading = false;
      if (_again && mounted) {
        _again = false;
        _load();
      }
    }
  }

  Future<void> _doLoad() async {
    if (!mounted) return;
    final s = App.read(context);
    final b = await s.repo.bundle(widget.b.trip.id);
    final docs = await s.docs.list();
    final st = await s.docs.statusIn(b);
    final seen = await s.docs.seenLog(b);
    final staff = await s.docs.staffOf(b);
    final roles = await s.repo.roles(b.trip.id);
    final del = await s.docs.deleteAt(b.trip);
    final fin = await s.repo.isFinished(b.trip.id);
    if (!mounted) return;
    setState(() {
      _b = b;
      _docs = docs;
      _st = {for (final x in st) x.key: x};
      _seen = seen;
      _staff = staff;
      _roles = roles;
      _deleteAt = del;
      _finished = fin;
    });
  }

  Member? get _me => _b.me;

  /// За кого отправляю: я и дети из моего кошелька.
  List<Member> get _kids => [for (final m in _b.members) if (m.isChild && !m.isMe && _me != null && m.walletId == _me!.walletId) m];

  String get _forKey => _forId ?? _me?.id ?? '';

  String _key(MyDoc d) => DocsService.shareKey(d.id, _forKey, _me?.id ?? '');

  String _statusText(DocShareStatus st) {
    final total = st.delivered.length + st.waiting.length;
    final parts = <String>[];
    if (st.waiting.isEmpty && st.reason == DocWait.none) {
      parts.add(trf('отправлен {0} · у {1} из {2}', [_dt.format(DateTime.fromMillisecondsSinceEpoch(st.ts)), st.delivered.length, total]));
    } else {
      if (st.delivered.isNotEmpty) parts.add(trf('дошло {0} из {1}', [st.delivered.length, total]));
      if (st.waiting.isNotEmpty) parts.add(trf('ждут: {0}', [st.waiting.map((m) => m.name).join(', ')]));
      parts.add(switch (st.reason) {
        DocWait.guide => tr('гид пока неизвестен — отправится, когда появится'),
        DocWait.key => tr('у получателя ещё нет ключа телефона — отправится, как только появится'),
        DocWait.net => tr('отправится, когда появится связь'),
        DocWait.big => tr('файл слишком большой — сожмите или возьмите PDF поменьше'),
        DocWait.error => tr('сервер не принял — попробуем ещё раз'),
        DocWait.none => tr('отправляется…'),
      });
    }
    if (st.stale) parts.add(tr('у получателей старая версия'));
    return parts.join(' · ');
  }

  Future<bool> _consent() async {
    final s = App.read(context);
    final id = _b.trip.id;
    if (await s.docs.consentGiven(id)) return true;
    if (!mounted) return false;
    final who = _staff.isEmpty || _roles == null ? tr('гид и помощники поездки (пока не определены)') : _staffNames(_staff, _roles!);
    final ok = await showDialog<bool>(
      context: context,
      builder: (ctx) => AlertDialog(
        title: Text(tr('Отправить документы?')),
        content: Text(trf('Документы увидят только: {0} — и только в приложении, без пересылки, до конца поездки: потом они удалятся у них. Другие участники и сервер их не видят: копия зашифрована ключом телефона получателя, сервер удаляет её сразу после доставки. Отозвать можно в любой момент.', [who])),
        actions: [
          TextButton(onPressed: () => Navigator.pop(ctx), child: Text(tr('Отмена'))),
          FilledButton(onPressed: () => Navigator.pop(ctx, true), child: Text(tr('Согласен(на)'))),
        ],
      ),
    );
    if (ok != true) return false;
    await s.docs.giveConsent(id);
    return true;
  }

  Future<void> _send([List<MyDoc>? docs]) async {
    final s = App.read(context);
    if (!s.features.check(context, 'docs.guide')) return;
    final list = docs ?? _docs.where((d) => _pick.contains(d.id)).toList();
    if (list.isEmpty || !await _consent()) return;
    setState(() => _busy = true);
    final messenger = ScaffoldMessenger.of(context);
    try {
      final r = await s.docs.share(_b, list, forMemberId: _forId);
      _pick.clear();
      final text = r.waiting.isEmpty
          ? trf('Отправлено: {0}', [r.sent.join(', ')])
          : r.sent.isEmpty
              ? tr('Документ в очереди — отправится, как только получится')
              : trf('Отправлено: {0}. Ждут: {1}', [r.sent.join(', '), r.waiting.join(', ')]);
      messenger.showSnackBar(SnackBar(content: Text(text)));
    } catch (e) {
      messenger.showSnackBar(SnackBar(content: Text(docsErrorText(e))));
    }
    if (mounted) setState(() => _busy = false);
    await _load();
  }

  Future<void> _resend(DocShareStatus st) async {
    final s = App.read(context);
    try {
      await s.docs.resend(_b.trip.id, st.key);
    } catch (e) {
      if (mounted) ScaffoldMessenger.of(context).showSnackBar(SnackBar(content: Text(docsErrorText(e))));
    }
    await _load();
  }

  Future<void> _revoke(DocShareStatus st) async {
    final ok = await showDialog<bool>(
      context: context,
      builder: (ctx) => AlertDialog(
        title: Text(trf('Отозвать «{0}»?', [st.name])),
        content: Text(tr('У получателей документ удалится, как только их телефоны получат отзыв (нужна связь). То, что они уже успели открыть, вернуть нельзя.')),
        actions: [
          TextButton(onPressed: () => Navigator.pop(ctx), child: Text(tr('Отмена'))),
          FilledButton(onPressed: () => Navigator.pop(ctx, true), child: Text(tr('Отозвать'))),
        ],
      ),
    );
    if (ok != true || !mounted) return;
    await App.read(context).docs.unshare(_b.trip.id, st.key);
    await _load();
  }

  Future<void> _addDoc() async {
    try {
      final added = await addDocsFlow(context, onProgress: (p) {
        if (mounted) setState(() => _adding = p);
      });
      for (final d in added) {
        _pick.add(d.id);
      }
      await _load();
      if (added.length == 1 && mounted) {
        await Navigator.push(context, MaterialPageRoute(builder: (_) => DocDetailScreen(doc: added.first, review: true)));
        await _load();
      }
    } catch (e) {
      if (mounted) {
        setState(() => _adding = null);
        ScaffoldMessenger.of(context).showSnackBar(SnackBar(content: Text(trf('Не получилось добавить: {0}', [e]))));
      }
    }
  }

  @override
  Widget build(BuildContext context) {
    final cs = Theme.of(context).colorScheme;
    final s = App.of(context);
    final me = _me;
    final offline = s.traffic == TrafficMode.offline;
    final r = _roles;
    final header = me == null
        ? tr('Вы не участник этой поездки')
        : _staff.isEmpty
            ? (r != null && r.privileged(me.id)
                ? tr('Вы единственный в команде гида — отправлять документы некому')
                : tr('Гид поездки пока неизвестен — отправленные документы подождут и уйдут сами, когда он появится'))
            : trf('Получатели: {0}. Видят только они — в приложении, без пересылки, до конца поездки{1}.', [
                r == null ? '' : _staffNames(_staff, r),
                _deleteAt == null ? '' : trf(' (удалятся не позже {0})', [_d.format(_deleteAt!)]),
              ]);
    final body = ListView(children: [
      Padding(padding: const EdgeInsets.fromLTRB(16, 12, 16, 4), child: Text(header, style: TextStyle(color: cs.onSurfaceVariant))),
      Padding(padding: const EdgeInsets.fromLTRB(16, 0, 16, 4), child: Text(_noShots(), style: TextStyle(fontSize: 12, color: cs.onSurfaceVariant))),
      if (_finished)
        _Banner(icon: Icons.flag_outlined, text: tr('Поездка завершена — документы больше не отправляются, а у гида они уже удалены.'), color: cs.error),
      if (offline && !_finished)
        _Banner(icon: Icons.wifi_off, text: tr('Включён режим «Без интернета». Документы отправятся, когда вы включите «Обычный» или «Экономный».'), color: cs.error),
      if (_kids.isNotEmpty)
        Padding(
          padding: const EdgeInsets.fromLTRB(16, 8, 16, 0),
          child: Wrap(spacing: 8, children: [
            ChoiceChip(label: Text(tr('Мои')), selected: _forId == null, onSelected: (_) => setState(() => _forId = null)),
            for (final k in _kids) ChoiceChip(label: Text(trf('Документы: {0}', [k.name])), selected: _forId == k.id, onSelected: (_) => setState(() => _forId = k.id)),
          ]),
        ),
      if (_adding != null)
        ListTile(leading: const SizedBox(width: 24, height: 24, child: CircularProgressIndicator(strokeWidth: 2)), title: Text(_adding!))
      else
        ListTile(
          leading: const Icon(Icons.add),
          title: Text(tr('Добавить документ')),
          subtitle: Text(_docs.isEmpty ? tr('Пока ни одного — фото, галерея или PDF') : tr('Новый документ сразу отметится для отправки')),
          onTap: _addDoc,
        ),
      for (final d in _docs)
        Builder(builder: (context) {
          final st = _st[_key(d)];
          final warn = expiryWarning(d.expires, _b.trip.end);
          final disabled = _finished || me == null || (_staff.isEmpty && r != null && r.privileged(me.id));
          return CheckboxListTile(
            value: st != null || _pick.contains(d.id),
            onChanged: st != null || disabled ? null : (v) => setState(() => v == true ? _pick.add(d.id) : _pick.remove(d.id)),
            secondary: _DocIcon(path: d.path, image: d.isImage),
            title: Text(d.name),
            controlAffinity: ListTileControlAffinity.leading,
            isThreeLine: st != null && warn != null,
            subtitle: Text(
              [
                st != null ? _statusText(st) : tr('не отправлен'),
                if (warn != null) warn,
              ].join('\n'),
              style: TextStyle(color: warn != null || (st?.stale ?? false) ? cs.error : null),
            ),
          );
        }),
      // отправленное: «Отправить заново» / «Отозвать» прямо в строке
      for (final st in _st.values.where((x) => x.forId == _forKey))
        ListTile(
          dense: true,
          leading: Icon(st.waiting.isEmpty ? Icons.check_circle_outline : Icons.schedule, size: 20),
          title: Text(st.name),
          subtitle: Text(st.stale ? tr('Файл или данные изменились — у получателей старая версия') : _statusText(st), style: TextStyle(color: st.stale ? cs.error : null)),
          trailing: Wrap(children: [
            IconButton(tooltip: tr('Отправить заново'), icon: Icon(Icons.refresh, color: st.stale ? cs.primary : null), onPressed: _finished ? null : () => _resend(st)),
            IconButton(tooltip: tr('Отозвать'), icon: const Icon(Icons.undo), onPressed: () => _revoke(st)),
          ]),
        ),
      if (_seen.isNotEmpty) ...[
        const Divider(),
        ListTile(dense: true, title: Text(tr('Журнал'), style: const TextStyle(fontWeight: FontWeight.w600))),
        for (final x in _seen.take(30))
          ListTile(
            dense: true,
            leading: const Icon(Icons.visibility_outlined, size: 20),
            title: Text(x.who == null ? trf('Открыли «{0}» · {1}', [x.name, _dt.format(x.at)]) : trf('{0} открыл(а) «{1}» · {2}', [x.who, x.name, _dt.format(x.at)])),
          ),
      ],
      const SizedBox(height: 90),
    ]);
    final fab = _pick.isEmpty
        ? null
        : FloatingActionButton.extended(
            onPressed: _busy || _finished ? null : _send,
            icon: _busy ? const SizedBox(width: 18, height: 18, child: CircularProgressIndicator(strokeWidth: 2)) : const Icon(Icons.send),
            label: Text(trf('Отправить ({0})', [_pick.length])),
          );
    return Scaffold(appBar: widget.standalone ? AppBar(title: Text(tr('Документы'))) : null, body: body, floatingActionButton: fab);
  }
}

class _Banner extends StatelessWidget {
  const _Banner({required this.icon, required this.text, required this.color});
  final IconData icon;
  final String text;
  final Color color;
  @override
  Widget build(BuildContext context) => Padding(
        padding: const EdgeInsets.fromLTRB(16, 8, 16, 0),
        child: Row(crossAxisAlignment: CrossAxisAlignment.start, children: [
          Icon(icon, size: 18, color: color),
          const SizedBox(width: 8),
          Expanded(child: Text(text, style: TextStyle(color: color, fontSize: 13))),
        ]),
      );
}

/// Гид и помощники: документы участников (кто прислал, кто нет) и вкладка «Мои» — свои документы коллегам.
class GuideDocsScreen extends StatelessWidget {
  const GuideDocsScreen({super.key, required this.b});
  final TripBundle b;
  @override
  Widget build(BuildContext context) => DefaultTabController(
        length: 2,
        child: Scaffold(
          appBar: AppBar(
            title: Text(tr('Документы')),
            bottom: TabBar(tabs: [Tab(text: tr('От участников')), Tab(text: tr('Мои'))]),
          ),
          body: TabBarView(children: [_Received(b: b), _ShareBody(b: b)]),
        ),
      );
}

class _Received extends StatefulWidget {
  const _Received({required this.b});
  final TripBundle b;
  @override
  State<_Received> createState() => _ReceivedState();
}

class _ReceivedState extends State<_Received> {
  late TripBundle _b = widget.b;
  List<GuideDoc> _docs = [];
  List<Member> _missing = [], _noApp = [];
  DateTime? _deleteAt;
  bool _retrying = false;
  DocsService? _svc;
  Timer? _timer;

  @override
  void initState() {
    super.initState();
    _svc = App.read(context).docs;
    _svc!.addListener(_load);
    _repo = App.read(context).repo;
    _repo!.addListener(_load);
    _timer = Timer.periodic(const Duration(seconds: 15), (_) {
      if (App.read(context).foreground) _load();
    });
    _load();
  }

  @override
  void dispose() {
    _timer?.cancel();
    _svc?.removeListener(_load);
    _repo?.removeListener(_load);
    super.dispose();
  }

  bool _loading = false, _again = false;
  Repo? _repo;

  Future<void> _load() async {
    if (!mounted) return;
    if (_loading) {
      _again = true;
      return;
    }
    _loading = true;
    try {
      await _doLoad();
    } finally {
      _loading = false;
      if (_again && mounted) {
        _again = false;
        _load();
      }
    }
  }

  Future<void> _doLoad() async {
    if (!mounted) return;
    final s = App.read(context);
    final b = await s.repo.bundle(widget.b.trip.id);
    final l = await s.docs.guideDocs(b.trip.id);
    final del = await s.docs.deleteAt(b.trip);
    final miss = await s.docs.missingDocs(b);
    if (!mounted) return;
    setState(() {
      _b = b;
      _docs = l;
      _deleteAt = del;
      _missing = miss.missing;
      _noApp = miss.noApp;
    });
  }

  Future<void> _retry() async {
    setState(() => _retrying = true);
    await App.read(context).docs.retryDownloads(_b.trip.id);
    if (mounted) setState(() => _retrying = false);
    await _load();
  }

  void _fieldsSheet(GuideDoc d) {
    final keys = [for (final k in docFieldNames.keys) if ((d.fields[k] ?? '').isNotEmpty) k];
    showModalBottomSheet<void>(
      context: context,
      showDragHandle: true,
      isScrollControlled: true,
      builder: (ctx) => SafeArea(
        child: ListView(shrinkWrap: true, children: [
          ListTile(title: Text(d.name, style: const TextStyle(fontWeight: FontWeight.w600))),
          for (final k in keys)
            ListTile(
              title: Text(tr(docFieldNames[k]!), style: const TextStyle(fontSize: 12)),
              subtitle: Text(k == 'type' ? tr(docTypes[d.fields[k]] ?? d.fields[k]!) : d.fields[k]!, style: const TextStyle(fontSize: 17)),
              trailing: const Icon(Icons.copy, size: 20),
              onTap: () {
                Clipboard.setData(ClipboardData(text: d.fields[k]!));
                ScaffoldMessenger.of(context).showSnackBar(SnackBar(content: Text(tr('Скопировано')), duration: const Duration(seconds: 1)));
              },
            ),
          ListTile(
            leading: const Icon(Icons.copy_all),
            title: Text(tr('Скопировать всё')),
            onTap: () {
              Clipboard.setData(ClipboardData(text: [for (final k in keys) '${tr(docFieldNames[k]!)}: ${k == 'type' ? tr(docTypes[d.fields[k]] ?? d.fields[k]!) : d.fields[k]}'].join('\n')));
              Navigator.pop(ctx);
              ScaffoldMessenger.of(context).showSnackBar(SnackBar(content: Text(tr('Скопировано')), duration: const Duration(seconds: 1)));
            },
          ),
        ]),
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    final s = App.of(context);
    final cs = Theme.of(context).colorScheme;
    final soon = _deleteAt != null && _deleteAt!.difference(DateTime.now()) < const Duration(days: 1);
    final waiting = _docs.where((d) => d.path == null && !d.lost).length;
    final withDocs = [for (final m in _b.members) if (_docs.any((d) => d.from == m.id)) m];
    final fin = _deleteAt != null && _deleteAt!.isBefore(DateTime.now());
    return Scaffold(
      body: ListView(children: [
        Padding(
          padding: const EdgeInsets.fromLTRB(16, 12, 16, 4),
          child: Text(
            trf('{0} Всё удалится после завершения поездки{1}.', [_noShots(), _deleteAt == null ? '' : trf(' (не позже {0})', [_d.format(_deleteAt!)])]),
            style: TextStyle(color: soon || fin ? cs.error : cs.onSurfaceVariant),
          ),
        ),
        if (waiting > 0)
          ListTile(
            leading: _retrying ? const SizedBox(width: 24, height: 24, child: CircularProgressIndicator(strokeWidth: 2)) : const Icon(Icons.cloud_download_outlined),
            title: Text(trf('Не загружено документов: {0}', [waiting])),
            subtitle: Text(s.server.state == ServerState.online ? tr('Нажмите «Повторить» — загрузим сейчас') : tr('Нет связи с сервером — загрузятся сами, когда появится интернет')),
            trailing: TextButton(onPressed: _retrying ? null : _retry, child: Text(tr('Повторить'))),
          ),
        for (final m in withDocs)
          Builder(builder: (context) {
            final mine = _docs.where((d) => d.from == m.id).toList();
            return ExpansionTile(
              initiallyExpanded: true,
              leading: Icon(Icons.check_circle, color: cs.primary),
              title: Text(m.name),
              subtitle: Text(trf('документов: {0}', [mine.length])),
              children: [
                for (final d in mine)
                  ListTile(
                    leading: _DocIcon(path: d.path, image: d.isImage),
                    title: Text(d.name),
                    subtitle: Text([
                      if (d.lost) tr('Файл устарел — попросили прислать заново') else if (d.path == null) tr('загружается…'),
                      if (d.by != d.from) trf('прислал(а) {0}', [d.byName]),
                      if (d.expires > 0) trf('до {0}', [_d.format(DateTime.fromMillisecondsSinceEpoch(d.expires))]),
                      if (expiryWarning(d.expires, _b.trip.end) case final w?) w,
                    ].join(' · ')),
                    trailing: d.fields.isEmpty ? null : IconButton(tooltip: tr('Данные документа'), icon: const Icon(Icons.copy_all_outlined), onPressed: () => _fieldsSheet(d)),
                    onTap: d.path == null
                        ? null
                        : () {
                            s.docs.opened(_b.trip.id, d);
                            Navigator.push(
                              context,
                              MaterialPageRoute(
                                builder: (_) => DocViewer(title: '${m.name}: ${d.name}', path: d.path!, pdf: d.path!.toLowerCase().endsWith('.pdf') || d.mime == 'application/pdf', secure: true),
                              ),
                            );
                          },
                  ),
              ],
            );
          }),
        if (_missing.isNotEmpty) ...[
          ListTile(dense: true, title: Text(trf('Не прислали: {0}', [_missing.length]), style: const TextStyle(fontWeight: FontWeight.w600))),
          for (final m in _missing) ListTile(dense: true, leading: Icon(Icons.hourglass_empty, color: cs.onSurfaceVariant), title: Text(m.name)),
        ],
        if (_noApp.isNotEmpty) ...[
          ListTile(dense: true, title: Text(trf('Без приложения: {0}', [_noApp.length]), style: const TextStyle(fontWeight: FontWeight.w600)), subtitle: Text(tr('У них нет Roamly — документы спросите лично'))),
          for (final m in _noApp) ListTile(dense: true, leading: Icon(Icons.phone_disabled_outlined, color: cs.onSurfaceVariant), title: Text(m.name)),
        ],
        const SizedBox(height: 90),
      ]),
      floatingActionButton: _missing.isEmpty
          ? null
          : FloatingActionButton.extended(
              icon: const Icon(Icons.campaign_outlined),
              label: Text(tr('Попросить документы')),
              onPressed: () async {
                await s.docs.ask(_b, who: _missing);
                if (context.mounted) ScaffoldMessenger.of(context).showSnackBar(SnackBar(content: Text(trf('Просьба отправлена в «Важное»: {0}', [_missing.map((m) => m.name).join(', ')]))));
              },
            ),
    );
  }
}

/// Документ: распознанные данные с кнопками «Скопировать»; переименовать, срок, заменить файл, удалить.
/// [review] — только что добавлен: «Проверьте данные».
class DocDetailScreen extends StatefulWidget {
  const DocDetailScreen({super.key, required this.doc, this.review = false});
  final MyDoc doc;
  final bool review;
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
        content: TextField(controller: c, autofocus: true, decoration: InputDecoration(helperText: const {'expiry', 'birth', 'issued'}.contains(k) ? tr('Дата: ДД.ММ.ГГГГ') : null)),
        actions: [
          TextButton(onPressed: () => Navigator.pop(ctx), child: Text(tr('Отмена'))),
          FilledButton(onPressed: () => Navigator.pop(ctx, c.text.trim()), child: Text(tr('Сохранить'))),
        ],
      ),
    );
    if (v == null || !mounted) return;
    if (const {'expiry', 'birth', 'issued'}.contains(k) && v.isNotEmpty && dmyToMs(v) == 0) {
      ScaffoldMessenger.of(context).showSnackBar(SnackBar(content: Text(tr('Не похоже на дату — впишите так: 31.12.2030'))));
      return;
    }
    final autoName = DocsService.isAutoName(d);
    setState(() {
      if (k == 'expiry') {
        DocsService.setExpires(d, dmyToMs(v)); // и срок действия, и поле, и пометка «вписано вручную»
      } else {
        v.isEmpty ? d.fields.remove(k) : d.fields[k] = v;
        DocsService.markManual(d, k);
      }
      if (autoName) d.name = docTitle(d.fields);
    });
    await App.read(context).docs.update(d);
  }

  @override
  Widget build(BuildContext context) {
    final cs = Theme.of(context).colorScheme;
    final keys = [for (final k in docFieldNames.keys) if (k != 'type' && (d.fields[k] ?? '').isNotEmpty) k];
    final all = [for (final k in docFieldNames.keys) if ((d.fields[k] ?? '').isNotEmpty) '${tr(docFieldNames[k]!)}: ${_value(k, d.fields[k]!)}'].join('\n');
    final guessed = d.guessed;
    final note = expirySoon(d.expires);
    return Scaffold(
      appBar: AppBar(title: Text(d.name), actions: [
        IconButton(
          tooltip: tr('Открыть'),
          icon: const Icon(Icons.image_outlined),
          onPressed: () => Navigator.push(context, MaterialPageRoute(builder: (_) => DocViewer(title: d.name, path: d.path, pdf: d.path.toLowerCase().endsWith('.pdf')))),
        ),
      ]),
      body: ListView(children: [
        if (widget.review)
          Container(
            margin: const EdgeInsets.fromLTRB(16, 12, 16, 0),
            padding: const EdgeInsets.all(12),
            decoration: BoxDecoration(color: cs.primaryContainer, borderRadius: BorderRadius.circular(12)),
            child: Text(d.recognized ? tr('Проверьте данные: приложение распознало их само и могло ошибиться. Долгое нажатие на поле — исправить.') : tr('Данные не распознались. Нажмите «Распознать ещё раз» или впишите их сами.'),
                style: TextStyle(color: cs.onPrimaryContainer)),
          ),
        if (d.isImage && File(d.path).existsSync())
          GestureDetector(
            onTap: () => Navigator.push(context, MaterialPageRoute(builder: (_) => DocViewer(title: d.name, path: d.path, pdf: false))),
            child: Padding(
              padding: const EdgeInsets.all(16),
              child: ClipRRect(borderRadius: BorderRadius.circular(12), child: Image.file(File(d.path), height: 200, fit: BoxFit.cover, cacheWidth: 900)),
            ),
          ),
        if (note != null)
          Padding(padding: const EdgeInsets.fromLTRB(16, 4, 16, 0), child: Text(trf('Внимание: {0}', [note]), style: TextStyle(color: cs.error))),
        if (d.fields.isEmpty && !widget.review)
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
            title: Text(tr(docFieldNames[k]!) + (guessed.contains(k) ? ' · ${tr('угадано, проверьте')}' : ''), style: TextStyle(fontSize: 12, color: guessed.contains(k) ? cs.error : cs.onSurfaceVariant)),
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
                      final ok = await App.read(context).docs.recognize(d, again: true);
                      if (!mounted) return;
                      setState(() => _busy = false);
                      if (!ok) ScaffoldMessenger.of(context).showSnackBar(SnackBar(content: Text(tr('Ничего не распознано — впишите данные сами'))));
                    },
              icon: _busy ? const SizedBox(width: 16, height: 16, child: CircularProgressIndicator(strokeWidth: 2)) : const Icon(Icons.document_scanner_outlined),
              label: Text(tr('Распознать ещё раз')),
            ),
            OutlinedButton.icon(
              onPressed: () async {
                if (await editNameExpiry(context, d) && mounted) setState(() {});
              },
              icon: const Icon(Icons.edit_outlined),
              label: Text(tr('Название и срок')),
            ),
            OutlinedButton.icon(
              onPressed: () async {
                final path = await pickDocFile(context);
                if (path == null || !context.mounted) return;
                await App.read(context).docs.replace(d, path);
                if (mounted) setState(() {});
              },
              icon: const Icon(Icons.swap_horiz),
              label: Text(tr('Заменить файл')),
            ),
            OutlinedButton.icon(
              style: OutlinedButton.styleFrom(foregroundColor: cs.error),
              onPressed: () async {
                if (await confirmDeleteDoc(context, d) && mounted) Navigator.pop(context);
              },
              icon: const Icon(Icons.delete_outline),
              label: Text(tr('Удалить')),
            ),
          ]),
        ),
        Padding(
          padding: const EdgeInsets.all(16),
          child: Text(tr('Нажатие — скопировать, долгое нажатие — исправить. Данные хранятся только на этом телефоне.'), style: TextStyle(fontSize: 12, color: cs.onSurfaceVariant)),
        ),
      ]),
    );
  }
}
