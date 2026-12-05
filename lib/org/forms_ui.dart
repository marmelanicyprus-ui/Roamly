// Анкеты от гида (п. 6) и прибытие/отъезд (п. 7).
// Гид собирает запрос из полей (название — свободным текстом, вид — из списка), шлёт всем / выбранным /
// старшим в распределениях. Ответы «только гиду» шифруются для гида и помощников.
import 'dart:io';

import 'package:flutter/material.dart';
import 'package:intl/intl.dart';
import 'package:latlong2/latlong.dart' show LatLng;
import 'package:open_filex/open_filex.dart';
import 'package:path/path.dart' as p;
import 'package:share_plus/share_plus.dart';
import 'package:url_launcher/url_launcher.dart';

import '../app_state.dart';
import '../data.dart';
import '../docs/doc_recognize.dart' show dmyToMs;
import '../docs/docs_screens.dart' show pickDocFile;
import '../docs/docs_service.dart' show MyDoc, docFieldsByKey;
import '../i18n.dart';
import '../screens/meeting.dart' show MapPickerScreen;
import '../screens/trip.dart' show RepoListener;
import '../theme.dart';
import 'common_ui.dart';
import 'org.dart';

// ======================= список анкет =======================

class FormsScreen extends StatefulWidget {
  const FormsScreen({super.key, required this.b});
  final TripBundle b;
  @override
  State<FormsScreen> createState() => _FormsScreenState();
}

class _FormsScreenState extends State<FormsScreen> with RepoListener<FormsScreen> {
  List<FormDef> _forms = [];
  Map<String, List<Answer>> _ans = {};
  Set<String> _leaders = {};
  bool _staff = false;

  @override
  Future<void> reload() async {
    final org = App.read(context).org;
    final b = widget.b;
    final forms = await org.forms(b.trip.id);
    final ans = {for (final f in forms) f.id: await org.answers(b, f.id)};
    final leaders = await org.leaders(b.trip.id);
    final r = await org.roles(b.trip.id);
    if (mounted) {
      setState(() {
        _forms = forms;
        _ans = ans;
        _leaders = leaders;
        _staff = amStaff(r, App.read(context).repo);
      });
    }
  }

  /// За кого я отвечаю: я и дети моего кошелька.
  List<Member> get _mine {
    final me = widget.b.me;
    if (me == null) return [];
    return [me, ...widget.b.members.where((m) => m.isChild && m.walletId == me.walletId)];
  }

  Future<void> _add() async {
    final s = App.read(context);
    if (!s.features.check(context, 'org.forms')) return;
    final mine = await s.org.templates(kForm);
    if (!mounted) return;
    final t = await pickTemplate(context, mine, [for (final f in starterForms()) (f.title, f.toJson())],
        onDelete: (n) => s.org.deleteTemplate(kForm, n), emptyTitle: tr('Пустая анкета'));
    if (t == null || !mounted) return;
    final f = t.isEmpty ? FormDef(title: '') : FormDef.fromJson(t);
    f.title = tr(f.title);
    for (final x in f.fields) {
      x.label = tr(x.label);
      x.hint = tr(x.hint);
      x.options = [for (final o in x.options) tr(o)];
    }
    Navigator.push(context, MaterialPageRoute(builder: (_) => FormEditScreen(b: widget.b, form: f, isNew: true)));
  }

  @override
  Widget build(BuildContext context) {
    final b = widget.b;
    final cs = Theme.of(context).colorScheme;
    final mine = _mine;
    return Scaffold(
      appBar: AppBar(title: Text(tr('Анкеты'))),
      floatingActionButton: _staff ? FloatingActionButton.extended(onPressed: _add, icon: const Icon(Icons.add), label: Text(tr('Анкета'))) : null,
      body: _forms.isEmpty
          ? emptyHint(context, _staff ? tr('Спросите у участников что угодно: паспортные данные, экстренный контакт, прилёт, права водителя. Ответы — в одной таблице.') : tr('Гид пока ничего не просил заполнить'))
          : ListView(padding: const EdgeInsets.only(bottom: 90), children: [
              for (final f in _forms) ...[
                Card(
                  margin: const EdgeInsets.fromLTRB(12, 8, 12, 0),
                  child: Column(children: [
                    ListTile(
                      leading: const Icon(Icons.assignment_outlined),
                      title: Text(f.title, style: const TextStyle(fontWeight: FontWeight.w600)),
                      subtitle: Text([
                        if (_staff) trf('Ответили {0} из {1}', [(_ans[f.id] ?? []).length, _targets(f).length]),
                        if (f.due > 0) trf('до {0}', [fmtMs(f.due)]),
                      ].join(' · ')),
                      trailing: _staff ? const Icon(Icons.table_chart_outlined) : null,
                      onTap: _staff ? () => Navigator.push(context, MaterialPageRoute(builder: (_) => FormTableScreen(b: b, form: f))) : null,
                      onLongPress: _staff ? () => Navigator.push(context, MaterialPageRoute(builder: (_) => FormEditScreen(b: b, form: f))) : null,
                    ),
                    for (final m in mine)
                      if (f.isFor(m.id, _leaders) || (_ans[f.id] ?? []).any((a) => a.memberId == m.id))
                        ListTile(
                          dense: true,
                          leading: Icon(
                            (_ans[f.id] ?? []).any((a) => a.memberId == m.id) ? Icons.check_circle : Icons.radio_button_unchecked,
                            color: (_ans[f.id] ?? []).any((a) => a.memberId == m.id) ? cs.primary : cs.error,
                          ),
                          title: Text(m.isMe ? tr('Мой ответ') : trf('За {0}', [m.name])),
                          subtitle: Text((_ans[f.id] ?? []).any((a) => a.memberId == m.id) ? tr('заполнено — можно изменить') : tr('нужно заполнить')),
                          onTap: () => Navigator.push(context, MaterialPageRoute(builder: (_) => FormFillScreen(b: b, form: f, member: m))),
                        ),
                  ]),
                ),
              ],
              if (_staff)
                Padding(
                  padding: const EdgeInsets.all(16),
                  child: Text(tr('Нажмите на анкету — таблица ответов; долгое нажатие — изменить анкету.'), style: TextStyle(fontSize: 12, color: cs.onSurfaceVariant)),
                ),
            ]),
    );
  }

  List<Member> _targets(FormDef f) => [for (final m in widget.b.members) if (f.isFor(m.id, _leaders)) m];
}

// ======================= правка анкеты =======================

class FormEditScreen extends StatefulWidget {
  const FormEditScreen({super.key, required this.b, required this.form, this.isNew = false});
  final TripBundle b;
  final FormDef form;
  final bool isNew;
  @override
  State<FormEditScreen> createState() => _FormEditScreenState();
}

class _FormEditScreenState extends State<FormEditScreen> {
  late final FormDef f = FormDef.fromJson(widget.form.toJson(), id: widget.form.id);
  late final _title = TextEditingController(text: f.title);
  late final String _was = widget.form.toJson().toString();
  bool _leave = false;

  bool get _dirty => !_leave && '${(FormDef.fromJson({...f.toJson(), 'title': _title.text.trim().isEmpty ? f.title : _title.text.trim()})).toJson()}' != _was;

  Future<void> _save() async {
    final s = App.read(context);
    final b = widget.b;
    f.title = _title.text.trim().isEmpty ? tr('Анкета') : _title.text.trim();
    if (f.fields.isEmpty) {
      ScaffoldMessenger.of(context).showSnackBar(SnackBar(content: Text(tr('Добавьте хотя бы одно поле'))));
      return;
    }
    final changed = widget.isNew || f.toJson().toString() != _was;
    if (changed) await s.repo.putObj(b.trip.id, kForm, f.id, f.toJson());
    final leaders = await s.org.leaders(b.trip.id);
    final staff = await s.org.staffIds(b.trip.id);
    final to = [for (final m in b.members) if (!m.isMe && f.isFor(m.id, leaders, staff: staff)) m.id];
    final me = b.me?.name ?? s.myName;
    if (changed) {
      await s.repo.sendText(
      Message(
        id: newId(),
        tripId: b.trip.id,
        authorId: b.me?.id,
        kind: MsgKind.text,
        created: DateTime.now(),
        channel: 1,
        text: widget.isNew
            ? '📝 $me просит заполнить «${f.title}»${f.due > 0 ? ' до ${fmtMs(f.due)}' : ''}: вверху «Важного» — строка «Мне сделать»'
            : '📝 $me изменил(а) анкету «${f.title}» — проверьте, нет ли новых вопросов',
      ),
      at: s.org.devicesOf(b, to),
    );
    }
    if (mounted) {
      _leave = true;
      Navigator.pop(context);
    }
  }

  Future<void> _field([QField? x]) async {
    final fld = x?.copy() ?? QField(label: '');
    final r = await Navigator.push<Object>(context, MaterialPageRoute(builder: (_) => FieldEditScreen(field: fld, canDelete: x != null)));
    if (r == null) return;
    setState(() {
      if (r == 'del') {
        f.fields.remove(x);
      } else if (x == null) {
        f.fields.add(fld);
      } else {
        f.fields[f.fields.indexOf(x)] = fld;
      }
    });
  }

  @override
  Widget build(BuildContext context) {
    final b = widget.b;
    return PopScope(
      canPop: !_dirty,
      onPopInvokedWithResult: (didPop, _) async {
        if (didPop) return;
        final ok = await confirm(context, tr('Выйти без сохранения?'), text: tr('Изменения не сохранятся.'), ok: 'Выйти');
        if (ok && mounted) {
          setState(() => _leave = true);
          if (mounted) Navigator.pop(context);
        }
      },
      child: Scaffold(
      appBar: AppBar(
        title: Text(widget.isNew ? tr('Новый запрос') : tr('Анкета')),
        actions: [
          PopupMenuButton<String>(
            onSelected: (v) async {
              final s = App.read(context);
              if (v == 'tpl') {
                final n = await askText(context, tr('Название шаблона'), initial: _title.text);
                if (n == null || n.isEmpty) return;
                f.title = _title.text.trim();
                await s.org.saveTemplate(kForm, n, {...f.toJson(), 'some': <String>[]});
                if (context.mounted) ScaffoldMessenger.of(context).showSnackBar(SnackBar(content: Text(tr('Сохранено в «Мои шаблоны»'))));
              } else if (v == 'del') {
                if (!await confirm(context, tr('Удалить анкету у всех?'), text: tr('Ответы тоже пропадут.'), ok: 'Удалить')) return;
                await s.org.deleteForm(b.trip.id, f.id);
                if (context.mounted) {
                  setState(() => _leave = true);
                  Navigator.pop(context);
                }
              }
            },
            itemBuilder: (_) => [
              PopupMenuItem(value: 'tpl', child: Text(tr('Сохранить как шаблон'))),
              if (!widget.isNew) PopupMenuItem(value: 'del', child: Text(tr('Удалить у всех'))),
            ],
          ),
          TextButton(onPressed: _save, child: Text(widget.isNew ? tr('Отправить') : tr('Сохранить'))),
        ],
      ),
      body: ListView(padding: const EdgeInsets.fromLTRB(16, 8, 16, 96), children: [
        TextField(controller: _title, decoration: InputDecoration(labelText: tr('Название запроса'), hintText: tr('Данные для парома'))),
        const SizedBox(height: 8),
        ListTile(
          contentPadding: EdgeInsets.zero,
          leading: const Icon(Icons.group_outlined),
          title: Text(switch (f.to) {
            'leaders' => tr('От старших в распределениях (водители, шкиперы…)'),
            'some' => trf('От выбранных: {0}', [f.some.map((i) => b.member(i)?.name ?? '—').join(', ')]),
            _ => tr('От всех'),
          }),
          onTap: () async {
            final v = await showModalBottomSheet<String>(
              context: context,
              showDragHandle: true,
              builder: (ctx) => SafeArea(
                child: Column(mainAxisSize: MainAxisSize.min, children: [
                  ListTile(title: Text(tr('От всех')), onTap: () => Navigator.pop(ctx, 'all')),
                  ListTile(title: Text(tr('От выбранных')), onTap: () => Navigator.pop(ctx, 'some')),
                  ListTile(title: Text(tr('От старших в распределениях')), onTap: () => Navigator.pop(ctx, 'leaders')),
                ]),
              ),
            );
            if (v == null || !context.mounted) return;
            if (v == 'some') {
              final l = await pickMembers(context, b, selected: f.some);
              if (l == null) return;
              f.some = l;
            }
            setState(() => f.to = v);
          },
        ),
        if (f.to != 'some')
          SwitchListTile(
            contentPadding: EdgeInsets.zero,
            secondary: const Icon(Icons.person_outline),
            title: Text(tr('И мне тоже (гид и помощники)')),
            subtitle: Text(tr('По умолчанию гид и помощники не отвечают на свои запросы')),
            value: f.staffToo,
            onChanged: (v) => setState(() => f.staffToo = v),
          ),
        ListTile(
          contentPadding: EdgeInsets.zero,
          leading: const Icon(Icons.event),
          title: Text(f.due > 0 ? trf('Ответить до {0}', [fmtMs(f.due)]) : tr('Срок — не указан')),
          trailing: f.due > 0 ? IconButton(icon: const Icon(Icons.close), onPressed: () => setState(() => f.due = 0)) : null,
          onTap: () async {
            final v = await pickDateTime(context, initial: f.due);
            if (v != null) setState(() => f.due = v);
          },
        ),
        const Divider(),
        Text(tr('Поля'), style: const TextStyle(fontWeight: FontWeight.w600)),
        ReorderableListView(
          shrinkWrap: true,
          physics: const NeverScrollableScrollPhysics(),
          buildDefaultDragHandles: false,
          onReorder: (a, z) => setState(() {
            final x = f.fields.removeAt(a);
            f.fields.insert(z > a ? z - 1 : z, x);
          }),
          children: [
            for (final (i, x) in f.fields.indexed)
              ListTile(
                key: ValueKey(x.id),
                contentPadding: EdgeInsets.zero,
                leading: ReorderableDragStartListener(index: i, child: const Icon(Icons.drag_indicator)),
                title: Text('${x.label}${x.required ? ' *' : ''}'),
                subtitle: Text([tr(fieldTypeNames[x.type]!), x.public ? tr('видят все') : tr('только гиду'), if (x.emergency) tr('экстренный')].join(' · ')),
                onTap: () => _field(x),
              ),
          ],
        ),
        OutlinedButton.icon(onPressed: () => _field(), icon: const Icon(Icons.add), label: Text(tr('Поле'))),
      ]),
    ));
  }
}

class FieldEditScreen extends StatefulWidget {
  const FieldEditScreen({super.key, required this.field, this.canDelete = false});
  final QField field;
  final bool canDelete;
  @override
  State<FieldEditScreen> createState() => _FieldEditScreenState();
}

class _FieldEditScreenState extends State<FieldEditScreen> {
  late final x = widget.field;
  late final _label = TextEditingController(text: x.label);
  late final _hint = TextEditingController(text: x.hint);
  late final _opts = TextEditingController(text: x.options.join('\n'));

  @override
  Widget build(BuildContext context) {
    return Scaffold(
      appBar: AppBar(title: Text(tr('Поле')), actions: [
        if (widget.canDelete) IconButton(icon: const Icon(Icons.delete_outline), onPressed: () => Navigator.pop(context, 'del')),
        TextButton(
          onPressed: () {
            if (_label.text.trim().isEmpty) return;
            x.label = _label.text.trim();
            x.hint = _hint.text.trim();
            x.options = [for (final o in _opts.text.split('\n')) if (o.trim().isNotEmpty) o.trim()];
            Navigator.pop(context, 'ok');
          },
          child: Text(tr('Готово')),
        ),
      ]),
      body: ListView(padding: const EdgeInsets.all(16), children: [
        TextField(controller: _label, autofocus: x.label.isEmpty, decoration: InputDecoration(labelText: tr('Вопрос'), hintText: tr('Телефон для экстренной связи'))),
        const SizedBox(height: 12),
        DropdownButtonFormField<FieldType>(
          initialValue: x.type,
          decoration: InputDecoration(labelText: tr('Вид ответа')),
          items: [for (final t in FieldType.values) DropdownMenuItem(value: t, child: Text(tr(fieldTypeNames[t]!)))],
          onChanged: (v) => setState(() => x.type = v ?? x.type),
        ),
        if (x.type == FieldType.choice) ...[
          TextField(controller: _opts, maxLines: 6, minLines: 2, decoration: InputDecoration(labelText: tr('Варианты — каждый с новой строки'))),
          SwitchListTile(contentPadding: EdgeInsets.zero, value: x.other, onChanged: (v) => setState(() => x.other = v), title: Text(tr('Можно «свой вариант»'))),
        ],
        TextField(controller: _hint, decoration: InputDecoration(labelText: tr('Подсказка (не обязательно)'))),
        SwitchListTile(contentPadding: EdgeInsets.zero, value: x.required, onChanged: (v) => setState(() => x.required = v), title: Text(tr('Обязательно'))),
        SwitchListTile(
          contentPadding: EdgeInsets.zero,
          value: x.public,
          onChanged: (v) => setState(() => x.public = v),
          title: Text(tr('Ответ видят все участники')),
          subtitle: Text(x.public ? tr('Например, аллергия или размер гидрокостюма') : tr('Только гид и помощники; зашифровано, сервер не читает')),
        ),
        if (x.type == FieldType.phone || x.type == FieldType.text)
          SwitchListTile(
            contentPadding: EdgeInsets.zero,
            value: x.emergency,
            onChanged: (v) => setState(() => x.emergency = v),
            title: Text(tr('Экстренный контакт')),
            subtitle: Text(tr('Гид увидит его без интернета в карточке участника и при SOS')),
          ),
      ]),
    );
  }
}

// ======================= заполнение =======================

/// Что подставить в поле анкеты с подписью [label] из распознанного документа [k] (ключи docFieldsByKey).
/// Осторожно: «Номер телефона», «Срок оплаты», «Имя контакта» паспортом не заполняются.
String? passportFieldValue(String label, Map<String, String> k) {
  final l = label.toLowerCase();
  bool any(Iterable<String> w) => w.any(l.contains);
  final isDoc = any(['паспорт', 'passport', 'документ', 'document', 'удостовер']);
  if (any(['телефон', 'phone', 'брон', 'рейс', 'билет', 'карт', 'ticket', 'flight', 'booking', 'оплат', 'экстрен', 'контакт', 'emergency', 'user', 'отел', 'hotel', 'названи'])) {
    // служебные слова: не трогаем, кроме явных «дата рождения» и «гражданство»
    if (l.contains('рожд') || l.contains('birth')) return k['birth'];
    if (l.contains('граждан') || l.contains('national')) return k['nationality'] ?? k['country'];
    return null;
  }
  if (l.contains('рожд') || l.contains('birth')) return k['birth'];
  if (l.contains('граждан') || l.contains('national')) return k['nationality'] ?? k['country'];
  if (l.contains('действ') || l.contains('expir') || (l.contains('срок') && isDoc)) return k['expiry'];
  if ((l.contains('номер') || l.contains('number') || l.contains('серия')) && isDoc) return k['number'];
  final full = [k['given'], k['surname']].where((x) => (x ?? '').isNotEmpty).join(' ');
  if ((l.contains('фамил') || l.contains('surname')) && !(l.contains('имя') || RegExp(r'\bname\b').hasMatch(l))) return k['surname'];
  if (l.contains('имя') || l.contains('фио') || RegExp(r'\bname\b').hasMatch(l)) return full;
  return null;
}

class FormFillScreen extends StatefulWidget {
  const FormFillScreen({super.key, required this.b, required this.form, required this.member});
  final TripBundle b;
  final FormDef form;
  final Member member;
  @override
  State<FormFillScreen> createState() => _FormFillScreenState();
}

class _FormFillScreenState extends State<FormFillScreen> {
  final Map<String, dynamic> _v = {};
  final Map<String, TextEditingController> _c = {};
  bool _loaded = false, _ready = false, _had = false, _saving = false;
  TripTz _tz = const TripTz();

  FormDef get f => widget.form;

  @override
  void dispose() {
    for (final c in _c.values) {
      c.dispose();
    }
    super.dispose();
  }

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    if (!_loaded) {
      _loaded = true;
      _load();
    }
  }

  /// «Заполнить из паспорта»: данные уже распознаны в «Моих документах» — не перепечатывать.
  Future<void> _fillFromDoc() async {
    final docs = (await App.read(context).docs.list()).where((d) => docFieldsByKey(d).length > 1).toList();
    if (!mounted) return;
    if (docs.isEmpty) {
      ScaffoldMessenger.of(context).showSnackBar(SnackBar(content: Text(tr('В «Моих документах» пока нет распознанных документов'))));
      return;
    }
    final d = docs.length == 1
        ? docs.first
        : await showModalBottomSheet<MyDoc>(
            context: context,
            showDragHandle: true,
            builder: (ctx) => SafeArea(
              child: ListView(shrinkWrap: true, children: [
                for (final x in docs) ListTile(leading: const Icon(Icons.description_outlined), title: Text(x.name), onTap: () => Navigator.pop(ctx, x)),
              ]),
            ),
          );
    if (d == null || !mounted) return;
    final k = docFieldsByKey(d);
    var n = 0;
    setState(() {
      for (final x in f.fields) {
        if (x.type != FieldType.text && x.type != FieldType.date) continue; // телефон, число и выбор паспортом не заполняем
        final v = passportFieldValue(x.label, k);
        if (v == null || v.isEmpty) continue;
        if (x.type == FieldType.date) {
          final ms = dmyToMs(v);
          if (ms > 0) {
            _v[x.id] = ms;
            n++;
          }
        } else if (_c[x.id] != null) {
          _c[x.id]!.text = v;
          n++;
        }
      }
    });
    if (!mounted) return;
    ScaffoldMessenger.of(context).showSnackBar(SnackBar(content: Text(n == 0 ? tr('Подходящих полей не нашлось') : trf('Заполнено полей: {0} — проверьте', [n]))));
  }

  bool get _canFillFromDoc => f.fields.any((x) {
        final l = x.label.toLowerCase();
        return (x.type == FieldType.text || x.type == FieldType.date) && (l.contains('паспорт') || l.contains('рожд') || l.contains('граждан') || l.contains('passport'));
      });

  Future<void> _load() async {
    final org = App.read(context).org;
    _tz = await org.tripTz(widget.b.trip.id);
    final prev = (await org.answers(widget.b, f.id)).where((a) => a.memberId == widget.member.id).firstOrNull;
    final my = widget.member.isMe ? await org.myData() : <String, dynamic>{};
    for (final x in f.fields) {
      final v = prev?.values[x.id] ?? my[x.label.trim().toLowerCase()];
      if (v != null) _v[x.id] = v;
      if (const {FieldType.text, FieldType.phone, FieldType.number}.contains(x.type)) _c[x.id] = TextEditingController(text: v == null ? '' : '$v');
    }
    if (mounted) {
      setState(() {
        _had = prev != null;
        _ready = true;
      });
    }
  }

  Future<void> _save() async {
    final s = App.read(context);
    for (final e in _c.entries) {
      final t = e.value.text.trim();
      if (t.isEmpty) {
        _v.remove(e.key);
      } else {
        _v[e.key] = t;
      }
    }
    bool empty(Object? v) => v == null || (v is Iterable && v.isEmpty) || (v is Map && v.isEmpty) || '$v'.isEmpty;
    final miss = f.fields.where((x) => x.required && empty(_v[x.id])).toList();
    if (miss.isNotEmpty) {
      ScaffoldMessenger.of(context).showSnackBar(SnackBar(content: Text(trf('Заполните: {0}', [miss.map((x) => x.label).join(', ')]))));
      return;
    }
    setState(() => _saving = true);
    try {
      final noKey = await s.org.saveAnswer(widget.b, f, widget.member.id, Map.of(_v));
      if (!mounted) return;
      ScaffoldMessenger.of(context).showSnackBar(SnackBar(
          content: Text(noKey.isEmpty ? tr('Отправлено') : trf('Отправлено. {0} — ключ телефона ещё не пришёл, увидит позже', [noKey.join(', ')]))));
      Navigator.pop(context);
    } catch (e) {
      if (mounted) ScaffoldMessenger.of(context).showSnackBar(SnackBar(content: Text('$e')));
    } finally {
      if (mounted) setState(() => _saving = false);
    }
  }

  /// Файл: «видят все» — обычным вложением; «только гиду» — копия гиду и каждому помощнику.
  Future<void> _file(QField x, {String? path, String? name, Map<String, String>? docFields}) async {
    final s = App.read(context);
    final b = widget.b;
    path ??= await pickDocFile(context);
    if (path == null || !mounted) return;
    name ??= '${x.label}${p.extension(path)}';
    try {
      if (x.public) {
        final id = await s.media.addFile(b, path, name, mime: path.toLowerCase().endsWith('.pdf') ? 'application/pdf' : 'image/jpeg', channel: mediaAlbumOnly);
        if (!mounted) return;
        setState(() => _v[x.id] = {'name': name, 'media': id, if (docFields != null) 'fields': docFields});
      } else {
        final staff = [for (final id in (await s.org.roles(b.trip.id)).staff) if (!(b.member(id)?.isMe ?? true)) id];
        final up = staff.isEmpty ? <String, Map<String, String>>{} : await s.org.uploadPrivate(b.trip.id, path, staff);
        if (!mounted) return;
        setState(() => _v[x.id] = {'name': name, 'files': up, if (docFields != null) 'fields': docFields});
      }
    } catch (e) {
      if (mounted) ScaffoldMessenger.of(context).showSnackBar(SnackBar(content: Text('$e')));
    }
  }

  Future<void> _doc(QField x) async {
    final s = App.read(context);
    final docs = await s.docs.list();
    if (!mounted) return;
    final d = await showModalBottomSheet<int>(
      context: context,
      showDragHandle: true,
      builder: (ctx) => SafeArea(
        child: ListView(shrinkWrap: true, children: [
          ListTile(title: Text(tr('Мои документы'), style: const TextStyle(fontWeight: FontWeight.w600))),
          for (final (i, doc) in docs.indexed) ListTile(leading: const Icon(Icons.description_outlined), title: Text(doc.name), onTap: () => Navigator.pop(ctx, i)),
          ListTile(leading: const Icon(Icons.add_a_photo_outlined), title: Text(tr('Сфотографировать или выбрать файл')), onTap: () => Navigator.pop(ctx, -1)),
        ]),
      ),
    );
    if (d == null || !mounted) return;
    if (d == -1) return _file(x);
    final doc = docs[d];
    final how = await showModalBottomSheet<String>(
      context: context,
      showDragHandle: true,
      builder: (ctx) => SafeArea(
        child: Column(mainAxisSize: MainAxisSize.min, children: [
          ListTile(leading: const Icon(Icons.attach_file), title: Text(tr('Весь документ (файл)')), onTap: () => Navigator.pop(ctx, 'file')),
          if (doc.fields.isNotEmpty)
            ListTile(
              leading: const Icon(Icons.short_text),
              title: Text(tr('Только данные')),
              subtitle: Text(doc.fields.entries.take(3).map((e) => '${e.key}: ${e.value}').join(' · '), maxLines: 2, overflow: TextOverflow.ellipsis),
              onTap: () => Navigator.pop(ctx, 'fields'),
            ),
        ]),
      ),
    );
    if (how == null || !mounted) return;
    if (how == 'fields') {
      setState(() => _v[x.id] = {'name': doc.name, 'fields': {for (final e in doc.fields.entries) if (!e.key.startsWith('_')) e.key: e.value}});
    } else {
      await _file(x, path: doc.path, name: '${doc.name}${p.extension(doc.path)}', docFields: {for (final e in doc.fields.entries) if (!e.key.startsWith('_')) e.key: e.value});
    }
  }

  Widget _input(QField x) {
    final v = _v[x.id];
    final label = '${x.label}${x.required ? ' *' : ''}';
    final helper = [if (x.hint.isNotEmpty) x.hint, if (!x.public) tr('видят только гид и помощники')].join(' · ');
    switch (x.type) {
      case FieldType.text:
        return TextField(controller: _c[x.id], maxLines: 4, minLines: 1, decoration: InputDecoration(labelText: label, helperText: helper));
      case FieldType.phone:
        return TextField(controller: _c[x.id], keyboardType: TextInputType.phone, decoration: InputDecoration(labelText: label, helperText: helper, prefixIcon: const Icon(Icons.phone)));
      case FieldType.number:
        return TextField(controller: _c[x.id], keyboardType: TextInputType.number, decoration: InputDecoration(labelText: label, helperText: helper));
      case FieldType.date:
        return ListTile(
          contentPadding: EdgeInsets.zero,
          title: Text(label),
          subtitle: Text(v is num ? fmtMs(v.toInt(), time: false) : (helper.isEmpty ? tr('не указано') : helper)),
          trailing: const Icon(Icons.event),
          onTap: () async {
            final r = await pickDateTime(context, initial: v is num ? v.toInt() : 0, time: false, first: DateTime(1920));
            if (r != null) setState(() => _v[x.id] = r);
          },
        );
      case FieldType.yesno:
        return ListTile(
          contentPadding: EdgeInsets.zero,
          title: Text(label),
          subtitle: helper.isEmpty ? null : Text(helper),
          trailing: SegmentedButton<bool>(
            emptySelectionAllowed: true,
            segments: [ButtonSegment(value: true, label: Text(tr('Да'))), ButtonSegment(value: false, label: Text(tr('Нет')))],
            selected: v is bool ? {v} : {},
            onSelectionChanged: (s) => setState(() => s.isEmpty ? _v.remove(x.id) : _v[x.id] = s.first),
          ),
        );
      case FieldType.choice:
        final own = v is String && v.isNotEmpty && !x.options.contains(v);
        return Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
          Padding(padding: const EdgeInsets.only(top: 12), child: Text(label)),
          if (helper.isNotEmpty) Text(helper, style: const TextStyle(fontSize: 12)),
          Wrap(spacing: 6, children: [
            for (final o in x.options) ChoiceChip(label: Text(o), selected: v == o, onSelected: (_) => setState(() => _v[x.id] = o)),
            if (x.other)
              ChoiceChip(
                label: Text(own ? v : tr('Свой вариант…')),
                selected: own,
                onSelected: (_) async {
                  final t = await askText(context, x.label, initial: own ? v : '');
                  if (t != null && t.isNotEmpty) setState(() => _v[x.id] = t);
                },
              ),
          ]),
        ]);
      case FieldType.file:
      case FieldType.doc:
        return ListTile(
          contentPadding: EdgeInsets.zero,
          title: Text(label),
          subtitle: Text(v is Map ? '${v['name']}${v['fields'] is Map && v['files'] == null && v['media'] == null ? ' · ${tr('только данные')}' : ''}' : (helper.isEmpty ? tr('не прикреплено') : helper)),
          trailing: Icon(v is Map ? Icons.check_circle : Icons.attach_file, color: v is Map ? Theme.of(context).colorScheme.primary : null),
          onTap: () => x.type == FieldType.doc ? _doc(x) : _file(x),
        );
      case FieldType.place:
        return ListTile(
          contentPadding: EdgeInsets.zero,
          title: Text(label),
          subtitle: Text(v is Map ? '${(v['lat'] as num).toStringAsFixed(5)}, ${(v['lng'] as num).toStringAsFixed(5)}' : tr('не отмечено')),
          trailing: const Icon(Icons.place_outlined),
          onTap: () async {
            final pnt = await Navigator.push<LatLng>(context, MaterialPageRoute(builder: (_) => MapPickerScreen(initial: v is Map ? LatLng((v['lat'] as num).toDouble(), (v['lng'] as num).toDouble()) : null)));
            if (pnt != null) setState(() => _v[x.id] = {'lat': pnt.latitude, 'lng': pnt.longitude});
          },
        );
      case FieldType.arrive:
      case FieldType.depart:
        final legs = Leg.listOf(v);
        return Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
          Padding(padding: const EdgeInsets.only(top: 12), child: Text(label, style: const TextStyle(fontWeight: FontWeight.w600))),
          for (final (i, l) in legs.indexed)
            ListTile(
              contentPadding: EdgeInsets.zero,
              leading: Icon(x.type == FieldType.arrive ? Icons.flight_land : Icons.flight_takeoff),
              title: Text([l.how, l.no, '${l.from} → ${l.to}'].where((t) => t.trim().isNotEmpty && t != ' → ').join(' · ')),
              subtitle: Text([legTime(l.at, _tz), l.note].where((t) => t.isNotEmpty).join(' · ')),
              onTap: () async {
                final r = await editLeg(context, l, arrive: x.type == FieldType.arrive, tz: _tz);
                if (r == null) return;
                setState(() {
                  if (r == 'del') {
                    legs.removeAt(i);
                  }
                  _v[x.id] = [for (final q in legs) q.toJson()];
                });
              },
            ),
          Wrap(spacing: 8, children: [
            OutlinedButton.icon(
              icon: const Icon(Icons.add),
              label: Text(legs.isEmpty ? tr('Указать') : tr('Ещё отрезок')),
              onPressed: () async {
                final l = Leg();
                final r = await editLeg(context, l, arrive: x.type == FieldType.arrive, tz: _tz);
                if (r == 'ok') setState(() => _v[x.id] = [...legs.map((q) => q.toJson()), l.toJson()]);
              },
            ),
            OutlinedButton.icon(
              icon: const Icon(Icons.confirmation_number_outlined),
              label: Text(tr('Из моей брони')),
              onPressed: () async {
                final l = await legFromBooking(context, widget.b, arrive: x.type == FieldType.arrive);
                if (l != null) setState(() => _v[x.id] = [...legs.map((q) => q.toJson()), l.toJson()]);
              },
            ),
          ]),
        ]);
    }
  }

  @override
  Widget build(BuildContext context) {
    return Scaffold(
      appBar: AppBar(
        title: Text(f.title),
        actions: [
          if (_had)
            IconButton(
              tooltip: tr('Отозвать ответ'),
              icon: const Icon(Icons.undo),
              onPressed: () async {
                if (!await confirm(context, tr('Отозвать ответ?'), text: tr('Гид больше не увидит ваши данные из этой анкеты.'))) return;
                if (!context.mounted) return;
                await App.read(context).org.withdrawAnswer(widget.b.trip.id, f.id, widget.member.id);
                if (context.mounted) Navigator.pop(context);
              },
            ),
        ],
      ),
      body: !_ready
          ? const Center(child: CircularProgressIndicator())
          : ListView(padding: const EdgeInsets.fromLTRB(16, 8, 16, 100), children: [
              if (!widget.member.isMe) Text(trf('Заполняете за {0}', [widget.member.name]), style: TextStyle(color: Theme.of(context).colorScheme.primary)),
              if (f.due > 0) Text(trf('Ответить до {0}', [fmtMs(f.due)]), style: TextStyle(color: Theme.of(context).colorScheme.onSurfaceVariant)),
              if (_canFillFromDoc && widget.member.isMe)
                Align(
                  alignment: Alignment.centerLeft,
                  child: OutlinedButton.icon(onPressed: _fillFromDoc, icon: const Icon(Icons.badge_outlined), label: Text(tr('Заполнить из паспорта'))),
                ),
              for (final x in f.fields) Padding(padding: const EdgeInsets.only(bottom: 8), child: _input(x)),
              const SizedBox(height: 12),
              FilledButton.icon(
                onPressed: _saving ? null : _save,
                icon: _saving ? const SizedBox(width: 18, height: 18, child: CircularProgressIndicator(strokeWidth: 2)) : const Icon(Icons.send),
                label: Text(tr('Отправить')),
              ),
              const SizedBox(height: 8),
              Text(tr('Ответы запоминаются на телефоне («Мои данные») и подставятся в следующих поездках.'),
                  style: TextStyle(fontSize: 12, color: Theme.of(context).colorScheme.onSurfaceVariant)),
            ]),
    );
  }
}

/// Отрезок пути: правка. 'ok' / 'del' / null.
/// Время отрезка — по поясу поездки ([tz]), если он известен: там и встречают трансфер.
String legTime(int ms, TripTz tz) {
  if (ms <= 0) return '';
  final d = DateTime.fromMillisecondsSinceEpoch(ms);
  return DateFormat('d MMM, HH:mm', lang).format(tz.known ? tz.tripTime(d) : d);
}

Future<String?> editLeg(BuildContext context, Leg l, {required bool arrive, TripTz tz = const TripTz()}) {
  final how = TextEditingController(text: l.how), from = TextEditingController(text: l.from), to = TextEditingController(text: l.to);
  final no = TextEditingController(text: l.no), note = TextEditingController(text: l.note);
  var at = l.at;
  return showModalBottomSheet<String>(
    context: context,
    isScrollControlled: true,
    showDragHandle: true,
    builder: (ctx) => StatefulBuilder(
      builder: (ctx, setS) => Padding(
        padding: EdgeInsets.only(bottom: MediaQuery.of(ctx).viewInsets.bottom),
        child: SafeArea(
          child: SingleChildScrollView(
            padding: const EdgeInsets.fromLTRB(16, 0, 16, 16),
            child: Column(mainAxisSize: MainAxisSize.min, children: [
              HintField(controller: how, label: tr('Как добираетесь'), hints: [tr('Самолёт'), tr('Поезд'), tr('Автобус'), tr('Своя машина'), tr('Паром'), tr('Уже на месте')]),
              TextField(controller: from, decoration: InputDecoration(labelText: tr('Откуда'))),
              TextField(controller: to, decoration: InputDecoration(labelText: tr('Куда'), hintText: tr('Аэропорт, вокзал, город'))),
              TextField(controller: no, textCapitalization: TextCapitalization.characters, decoration: InputDecoration(labelText: tr('Рейс / поезд (не обязательно)'))),
              ListTile(
                contentPadding: EdgeInsets.zero,
                leading: const Icon(Icons.schedule),
                title: Text(at > 0 ? legTime(at, tz) : (arrive ? tr('Время прибытия') : tr('Время отправления'))),
                subtitle: Text(tz.known ? trf('по времени поездки ({0})', [tz.name]) : tr('по часам телефона')),
                onTap: () async {
                  // в выборе показываем время поездки; введённое считаем временем поездки
                  final shown = at > 0 && tz.known ? tz.tripTime(DateTime.fromMillisecondsSinceEpoch(at)) : null;
                  final init = shown == null ? at : DateTime(shown.year, shown.month, shown.day, shown.hour, shown.minute).millisecondsSinceEpoch;
                  final v = await pickDateTime(ctx, initial: init);
                  if (v == null) return;
                  final w = DateTime.fromMillisecondsSinceEpoch(v);
                  setS(() => at = tz.known ? tripMoment(tz, DateTime(w.year, w.month, w.day), hhmm(w)) : v);
                },
              ),
              TextField(controller: note, decoration: InputDecoration(labelText: tr('Примечание'), hintText: tr('С пересадкой в Сантьяго'))),
              const SizedBox(height: 12),
              Row(children: [
                TextButton.icon(onPressed: () => Navigator.pop(ctx, 'del'), icon: const Icon(Icons.delete_outline), label: Text(tr('Удалить'))),
                const Spacer(),
                FilledButton(
                  onPressed: () {
                    l
                      ..how = how.text.trim()
                      ..from = from.text.trim()
                      ..to = to.text.trim()
                      ..no = no.text.trim()
                      ..note = note.text.trim()
                      ..at = at;
                    Navigator.pop(ctx, 'ok');
                  },
                  child: Text(tr('Готово')),
                ),
              ]),
            ]),
          ),
        ),
      ),
    ),
  );
}

/// Отрезок из своей брони (рейс, поезд): «Это мой прилёт».
Future<Leg?> legFromBooking(BuildContext context, TripBundle b, {required bool arrive}) async {
  final list = (await App.read(context).repo.bookings(b.trip.id)).where((x) => x.start != null && x.kind != BookingKind.hotel).toList();
  if (!context.mounted) return null;
  if (list.isEmpty) {
    ScaffoldMessenger.of(context).showSnackBar(SnackBar(content: Text(tr('Броней пока нет — загрузите билет в «Брони и билеты»'))));
    return null;
  }
  final x = await showModalBottomSheet<Booking>(
    context: context,
    showDragHandle: true,
    builder: (ctx) => SafeArea(
      child: ListView(shrinkWrap: true, children: [
        ListTile(title: Text(arrive ? tr('Это мой прилёт') : tr('Это мой отлёт'), style: const TextStyle(fontWeight: FontWeight.w600))),
        for (final x in list) ListTile(title: Text(x.title), subtitle: Text([fmtMs(x.start!.millisecondsSinceEpoch), x.place].where((t) => t.isNotEmpty).join(' · ')), onTap: () => Navigator.pop(ctx, x)),
      ]),
    ),
  );
  if (x == null) return null;
  final route = RegExp(r'\b([A-Z]{3})\s*[-–→>]\s*([A-Z]{3})\b').firstMatch(x.place);
  return Leg(
    how: bookingKindNames[x.kind] ?? '',
    no: x.title,
    from: route?.group(1) ?? x.place,
    to: route?.group(2) ?? '',
    at: (arrive ? (x.end ?? x.start)! : x.start!).millisecondsSinceEpoch,
  );
}

// ======================= таблица ответов =======================

String answerText(QField x, Object? v) {
  if (v == null) return '';
  switch (x.type) {
    case FieldType.date:
      return v is num ? fmtMs(v.toInt(), time: false) : '$v';
    case FieldType.yesno:
      return v == true ? tr('да') : tr('нет');
    case FieldType.file:
    case FieldType.doc:
      if (v is! Map) return '$v';
      final fields = v['fields'] is Map ? (v['fields'] as Map).entries.map((e) => '${e.key}: ${e.value}').join('; ') : '';
      return [if (v['files'] != null || v['media'] != null) '📎 ${v['name']}', fields].where((t) => t.isNotEmpty).join(' · ');
    case FieldType.place:
      return v is Map ? '${v['lat']}, ${v['lng']}' : '$v';
    case FieldType.arrive:
    case FieldType.depart:
      return Leg.listOf(v).map((l) => [l.how, l.no, '${l.from}→${l.to}', fmtMs(l.at), l.note].where((t) => t.isNotEmpty && t != '→').join(' ')).join(' | ');
    default:
      return '$v';
  }
}

class FormTableScreen extends StatefulWidget {
  const FormTableScreen({super.key, required this.b, required this.form});
  final TripBundle b;
  final FormDef form;
  @override
  State<FormTableScreen> createState() => _FormTableScreenState();
}

class _FormTableScreenState extends State<FormTableScreen> with RepoListener<FormTableScreen> {
  List<Answer> _ans = [];
  Set<String> _leaders = {};
  bool _onlyMissing = false;

  @override
  Future<void> reload() async {
    final org = App.read(context).org;
    final a = await org.answers(widget.b, widget.form.id);
    final l = await org.leaders(widget.b.trip.id);
    if (mounted) {
      setState(() {
        _ans = a;
        _leaders = l;
      });
    }
  }

  FormDef get f => widget.form;
  List<Member> get _targets => [for (final m in widget.b.members) if (f.isFor(m.id, _leaders)) m];

  Future<void> _remind(List<Member> who) async {
    final s = App.read(context);
    final b = widget.b;
    await s.repo.sendText(
      Message(
        id: newId(),
        tripId: b.trip.id,
        authorId: b.me?.id,
        kind: MsgKind.text,
        created: DateTime.now(),
        channel: 1,
        text: '📝 Напоминание: заполните «${f.title}» — ${who.map((m) => '@${m.name}').join(' ')}',
      ),
      at: s.org.devicesOf(b, who.map((m) => m.id)),
    );
    if (mounted) ScaffoldMessenger.of(context).showSnackBar(SnackBar(content: Text(tr('Напомнили'))));
  }

  Future<void> _export() async {
    final b = widget.b;
    final rows = <String>[
      [tr('Участник'), ...f.fields.map((x) => x.label)].map(_csv).join(';'),
      for (final m in _targets)
        [m.name, ...f.fields.map((x) => answerText(x, _ans.where((a) => a.memberId == m.id).firstOrNull?.values[x.id]))].map(_csv).join(';'),
    ];
    await SharePlus.instance.share(ShareParams(text: rows.join('\n'), subject: '${b.trip.name} — ${f.title}'));
  }

  String _csv(String s) => s.contains(';') || s.contains('"') || s.contains('\n') ? '"${s.replaceAll('"', '""')}"' : s;

  Future<void> _openFile(Map v) async {
    final s = App.read(context);
    final messenger = ScaffoldMessenger.of(context);
    String? path;
    if (v['media'] != null) {
      path = await s.repo.mediaPath('${v['media']}', 'f');
      if (path == null) {
        final m = await s.repo.media('${v['media']}');
        if (m != null) await s.media.request(m, 'f');
        messenger.showSnackBar(SnackBar(content: Text(tr('Файл ещё не скачан — загружаю'))));
        return;
      }
    } else {
      final mine = (v['files'] as Map?)?[widget.b.me?.id];
      if (mine is! Map) {
        messenger.showSnackBar(SnackBar(content: Text(tr('Файл отправлен не вам'))));
        return;
      }
      path = await s.org.fetchPrivate(widget.b.trip.id, '${mine['share']}', '${mine['key']}', '${v['name']}');
      if (path == null) {
        messenger.showSnackBar(SnackBar(content: Text(tr('Нужен интернет, чтобы скачать файл в первый раз'))));
        return;
      }
    }
    if (File(path).existsSync()) await OpenFilex.open(path);
  }

  @override
  Widget build(BuildContext context) {
    final cs = Theme.of(context).colorScheme;
    final targets = _targets;
    final answered = {for (final a in _ans) a.memberId: a};
    final missing = targets.where((m) => !answered.containsKey(m.id)).toList();
    final show = _onlyMissing ? missing : targets;
    return Scaffold(
      appBar: AppBar(title: Text(f.title), actions: [
        IconButton(icon: const Icon(Icons.ios_share), tooltip: tr('Выгрузить таблицу'), onPressed: _export),
        IconButton(
          icon: const Icon(Icons.edit_outlined),
          tooltip: tr('Изменить анкету'),
          onPressed: () => Navigator.push(context, MaterialPageRoute(builder: (_) => FormEditScreen(b: widget.b, form: f))),
        ),
      ]),
      body: ListView(padding: const EdgeInsets.only(bottom: 40), children: [
        ListTile(
          title: Text(trf('Ответили {0} из {1}', [targets.length - missing.length, targets.length])),
          trailing: missing.isEmpty ? null : FilledButton.tonal(onPressed: () => _remind(missing), child: Text(tr('Напомнить'))),
        ),
        Padding(
          padding: const EdgeInsets.symmetric(horizontal: 16),
          child: Wrap(spacing: 8, children: [
            ChoiceChip(label: Text(tr('Все')), selected: !_onlyMissing, onSelected: (_) => setState(() => _onlyMissing = false)),
            ChoiceChip(label: Text(trf('Не ответили · {0}', [missing.length])), selected: _onlyMissing, onSelected: (_) => setState(() => _onlyMissing = true)),
          ]),
        ),
        for (final m in show)
          Card(
            margin: const EdgeInsets.fromLTRB(12, 8, 12, 0),
            child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
              ListTile(
                leading: Avatar(m.name, size: 36, device: m.device),
                title: Text(m.name),
                trailing: answered[m.id] == null
                    ? Icon(Icons.hourglass_empty, color: cs.error)
                    : (answered[m.id]!.hasPrivate && !answered[m.id]!.sealedForMe ? Tooltip(message: tr('Ответ зашифрован не для вас'), child: const Icon(Icons.lock_outline)) : Icon(Icons.check_circle, color: cs.primary)),
              ),
              if (answered[m.id] != null)
                for (final x in f.fields)
                  if (answered[m.id]!.values[x.id] != null)
                    ListTile(
                      dense: true,
                      title: Text(x.label, style: TextStyle(fontSize: 12, color: cs.onSurfaceVariant)),
                      subtitle: Text(answerText(x, answered[m.id]!.values[x.id]), style: const TextStyle(fontSize: 14)),
                      trailing: switch (x.type) {
                        FieldType.phone => IconButton(
                            icon: const Icon(Icons.call),
                            onPressed: () => launchUrl(Uri.parse('tel:${'${answered[m.id]!.values[x.id]}'.replaceAll(RegExp(r'[^0-9+]'), '')}')),
                          ),
                        FieldType.file || FieldType.doc when answered[m.id]!.values[x.id] is Map && ((answered[m.id]!.values[x.id] as Map)['files'] != null || (answered[m.id]!.values[x.id] as Map)['media'] != null) =>
                          IconButton(icon: const Icon(Icons.open_in_new), onPressed: () => _openFile(answered[m.id]!.values[x.id] as Map)),
                        _ => null,
                      },
                    ),
            ]),
          ),
      ]),
    );
  }
}

// ======================= прибытие и отъезд =======================

class ArrivalsScreen extends StatefulWidget {
  const ArrivalsScreen({super.key, required this.b});
  final TripBundle b;
  @override
  State<ArrivalsScreen> createState() => _ArrivalsScreenState();
}

class _ArrivalsScreenState extends State<ArrivalsScreen> with RepoListener<ArrivalsScreen> {
  // (участник, отрезок, прибытие?)
  List<(String, Leg, bool)> _legs = [];
  Set<String> _filled = {};
  bool _hasForm = false;
  int _window = 60;
  bool _arrive = true;
  TripTz _tz = const TripTz();
  Set<String> _staff = {};

  /// Время по поясу поездки (а не по часам телефона гида): трансфер встречают там.
  String _fmt(int ms, {bool time = true}) {
    if (ms <= 0) return '';
    final d = DateTime.fromMillisecondsSinceEpoch(ms);
    return DateFormat(time ? 'd MMM, HH:mm' : 'd MMM', lang).format(_tz.known ? _tz.tripTime(d) : d);
  }

  /// Один и тот же аэропорт: «ayt», «AYT Анталья» и «Antalya (AYT)» — одно место.
  String _placeKey(String p) {
    final t = p.trim();
    final iata = RegExp(r'\b([A-Z]{3})\b').firstMatch(t);
    return iata != null ? iata.group(1)! : t.toLowerCase();
  }

  @override
  Future<void> reload() async {
    final org = App.read(context).org;
    final b = widget.b;
    final tz = await org.tripTz(b.trip.id);
    final staff = await org.staffIds(b.trip.id);
    final out = <(String, Leg, bool)>[];
    final filled = <String>{};
    var has = false;
    for (final f in await org.forms(b.trip.id)) {
      final legFields = f.fields.where((x) => x.type == FieldType.arrive || x.type == FieldType.depart).toList();
      if (legFields.isEmpty) continue;
      has = true;
      for (final a in await org.answers(b, f.id)) {
        for (final x in legFields) {
          final legs = Leg.listOf(a.values[x.id]);
          if (legs.isNotEmpty && x.type == (_arrive ? FieldType.arrive : FieldType.depart)) filled.add(a.memberId);
          // для прибытия важен последний отрезок (куда прилетает), для отъезда — первый
          final l = x.type == FieldType.arrive ? legs.lastOrNull : legs.firstOrNull;
          if (l != null) out.add((a.memberId, l, x.type == FieldType.arrive));
        }
      }
    }
    if (mounted) {
      setState(() {
        _legs = out;
        _filled = filled;
        _hasForm = has;
        _tz = tz;
        _staff = staff;
      });
    }
  }

  /// Группы «в одно место в пределах окна» — один трансфер.
  List<List<(String, Leg, bool)>> get _groups {
    final l = _legs.where((x) => x.$3 == _arrive && x.$2.at > 0).toList()..sort((a, b) => a.$2.at.compareTo(b.$2.at));
    final out = <List<(String, Leg, bool)>>[];
    for (final x in l) {
      final place = _placeKey(_arrive ? x.$2.to : x.$2.from);
      final g = out.where((g) {
        final first = g.first.$2;
        final gp = _placeKey(_arrive ? first.to : first.from);
        return gp == place && (x.$2.at - g.last.$2.at).abs() <= _window * 60000;
      }).lastOrNull;
      if (g != null) {
        g.add(x);
      } else {
        out.add([x]);
      }
    }
    return out;
  }

  String _text() {
    final b = widget.b;
    return [
      '${b.trip.name} — ${_arrive ? tr('Прибытие') : tr('Отъезд')}',
      for (final g in _groups)
        '${_fmt(g.first.$2.at)}${g.length > 1 ? '–${_fmt(g.last.$2.at).split(', ').last}' : ''} · ${_arrive ? g.first.$2.to : g.first.$2.from}: '
            '${g.map((x) => '${b.member(x.$1)?.name ?? ''}${x.$2.no.isNotEmpty ? ' (${x.$2.no})' : ''}').join(', ')}',
    ].join('\n');
  }

  @override
  Widget build(BuildContext context) {
    final b = widget.b;
    final cs = Theme.of(context).colorScheme;
    final missing = b.members.where((m) => !m.isChild && m.device != null && !_staff.contains(m.id) && !_filled.contains(m.id)).toList();
    final noTime = _legs.where((x) => x.$3 == _arrive && x.$2.at <= 0).toList();
    return Scaffold(
      appBar: AppBar(title: Text(tr('Прибытие и отъезд')), actions: [
        IconButton(icon: const Icon(Icons.ios_share), tooltip: tr('Выгрузить для трансфера'), onPressed: () => SharePlus.instance.share(ShareParams(text: _text()))),
      ]),
      body: !_hasForm
          ? Column(mainAxisSize: MainAxisSize.min, children: [
              emptyHint(context, tr('Попросите участников указать, как они добираются: анкета «Прибытие и отъезд».')),
              FilledButton(
                onPressed: () {
                  final f = starterForms().firstWhere((f) => f.fields.any((x) => x.type == FieldType.arrive));
                  f.title = tr(f.title);
                  for (final x in f.fields) {
                    x.label = tr(x.label);
                  }
                  Navigator.push(context, MaterialPageRoute(builder: (_) => FormEditScreen(b: b, form: f, isNew: true)));
                },
                child: Text(tr('Создать анкету')),
              ),
            ])
          : ListView(padding: const EdgeInsets.only(bottom: 40), children: [
              Padding(
                padding: const EdgeInsets.fromLTRB(16, 12, 16, 0),
                child: SegmentedButton<bool>(
                  segments: [ButtonSegment(value: true, label: Text(tr('Прибытие'))), ButtonSegment(value: false, label: Text(tr('Отъезд')))],
                  selected: {_arrive},
                  onSelectionChanged: (s) {
                    setState(() => _arrive = s.first);
                    reload();
                  },
                ),
              ),
              Padding(
                padding: const EdgeInsets.fromLTRB(16, 8, 16, 0),
                child: Wrap(spacing: 6, crossAxisAlignment: WrapCrossAlignment.center, children: [
                  Text(tr('Один трансфер, если разница до:')),
                  for (final w in [30, 60, 120, 180]) ChoiceChip(label: Text(w < 60 ? trf('{0} мин', [w]) : trf('{0} ч', [w ~/ 60])), selected: _window == w, onSelected: (_) => setState(() => _window = w)),
                ]),
              ),
              for (final g in _groups)
                Card(
                  margin: const EdgeInsets.fromLTRB(12, 8, 12, 0),
                  child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
                    ListTile(
                      leading: Icon(_arrive ? Icons.flight_land : Icons.flight_takeoff, color: cs.primary),
                      title: Text('${_arrive ? g.first.$2.to : g.first.$2.from} · ${_fmt(g.first.$2.at)}${g.length > 1 ? '–${_fmt(g.last.$2.at).split(', ').last}' : ''}'),
                      subtitle: Text(g.length > 1 ? trf('{0} чел. — один трансфер', [g.length]) : tr('1 чел.')),
                    ),
                    for (final x in g)
                      ListTile(
                        dense: true,
                        leading: Avatar(b.member(x.$1)?.name ?? '?', size: 28, device: b.member(x.$1)?.device),
                        title: Text(b.member(x.$1)?.name ?? '—'),
                        subtitle: Text([x.$2.how, x.$2.no, '${x.$2.from} → ${x.$2.to}', x.$2.note].where((t) => t.isNotEmpty && t != ' → ').join(' · ')),
                        trailing: Text(_fmt(x.$2.at).split(', ').last),
                      ),
                  ]),
                ),
              if (noTime.isNotEmpty)
                Card(
                  margin: const EdgeInsets.fromLTRB(12, 8, 12, 0),
                  child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
                    ListTile(leading: Icon(Icons.schedule, color: cs.error), title: Text(tr('Без времени')), subtitle: Text(tr('Время не указано — в трансферы не попали'))),
                    for (final x in noTime)
                      ListTile(
                        dense: true,
                        leading: Avatar(b.member(x.$1)?.name ?? '?', size: 28, device: b.member(x.$1)?.device),
                        title: Text(b.member(x.$1)?.name ?? '—'),
                        subtitle: Text([x.$2.how, x.$2.no, '${x.$2.from} → ${x.$2.to}', x.$2.note].where((t) => t.isNotEmpty && t != ' → ').join(' · ')),
                      ),
                  ]),
                ),
              if (missing.isNotEmpty)
                ListTile(
                  title: Text(trf('Не указали: {0}', [missing.map((m) => m.name).join(', ')])),
                  textColor: cs.error,
                ),
            ]),
    );
  }
}
