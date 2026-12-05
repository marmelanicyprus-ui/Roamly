// Общие кусочки интерфейса для организации поездки.
import 'dart:convert';

import 'package:flutter/material.dart';
import 'package:intl/intl.dart';

import '../data.dart';
import '../i18n.dart';
import '../theme.dart';

/// Я гид или помощник? Одна проверка для всех экранов — по телефону, как в слое данных
/// (`Repo.isPrivileged`): работает и когда у гида нет строки участника с телефоном.
bool amStaff(Roles r, Repo repo) => r.privilegedDevice(repo.deviceId);

/// Поле со свободным текстом и подсказками (подсказки ничего не ограничивают).
class HintField extends StatelessWidget {
  const HintField({super.key, required this.controller, required this.label, this.hints = const [], this.hint});
  final TextEditingController controller;
  final String label;
  final List<String> hints;
  final String? hint;

  @override
  Widget build(BuildContext context) => Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
        TextField(controller: controller, decoration: InputDecoration(labelText: label, hintText: hint)),
        if (hints.isNotEmpty)
          Padding(
            padding: const EdgeInsets.only(top: 4),
            child: SizedBox(
              height: 34,
              child: ListView(scrollDirection: Axis.horizontal, children: [
                for (final h in hints)
                  Padding(
                    padding: const EdgeInsets.only(right: 6),
                    child: ActionChip(
                      visualDensity: VisualDensity.compact,
                      label: Text(h, style: const TextStyle(fontSize: 12)),
                      onPressed: () => controller.text = h,
                    ),
                  ),
              ]),
            ),
          ),
      ]);
}

/// Спросить строку.
Future<String?> askText(BuildContext context, String title, {String initial = '', String? hint, int lines = 1, List<String> hints = const [], TextInputType? keyboard}) {
  final c = TextEditingController(text: initial);
  return showDialog<String>(
    context: context,
    builder: (ctx) => AlertDialog(
      title: Text(title),
      content: Column(mainAxisSize: MainAxisSize.min, crossAxisAlignment: CrossAxisAlignment.start, children: [
        TextField(controller: c, autofocus: true, maxLines: lines, minLines: 1, keyboardType: keyboard, decoration: InputDecoration(hintText: hint)),
        if (hints.isNotEmpty)
          Wrap(spacing: 6, children: [for (final h in hints) ActionChip(label: Text(h, style: const TextStyle(fontSize: 12)), onPressed: () => c.text = h)]),
      ]),
      actions: [
        TextButton(onPressed: () => Navigator.pop(ctx), child: Text(tr('Отмена'))),
        FilledButton(onPressed: () => Navigator.pop(ctx, c.text.trim()), child: Text(tr('Сохранить'))),
      ],
    ),
  );
}

/// Выбрать людей галочками.
Future<List<String>?> pickMembers(BuildContext context, TripBundle b, {List<String> selected = const [], String? title, bool withKids = true}) async {
  final sel = {...selected};
  return showModalBottomSheet<List<String>>(
    context: context,
    isScrollControlled: true,
    showDragHandle: true,
    builder: (ctx) => StatefulBuilder(
      builder: (ctx, setS) => SafeArea(
        child: ConstrainedBox(
          constraints: BoxConstraints(maxHeight: MediaQuery.of(ctx).size.height * 0.8),
          child: Column(mainAxisSize: MainAxisSize.min, children: [
            ListTile(
              title: Text(title ?? tr('Кто'), style: const TextStyle(fontWeight: FontWeight.w600)),
              trailing: FilledButton(onPressed: () => Navigator.pop(ctx, sel.toList()), child: Text(tr('Готово'))),
            ),
            Flexible(
              child: ListView(shrinkWrap: true, children: [
                for (final m in b.members)
                  if (withKids || !m.isChild)
                    CheckboxListTile(
                      value: sel.contains(m.id),
                      onChanged: (v) => setS(() => v == true ? sel.add(m.id) : sel.remove(m.id)),
                      secondary: Avatar(m.name, size: 34, device: m.device),
                      title: Text(m.isMe ? trf('{0} (вы)', [m.name]) : m.name),
                      subtitle: m.isChild ? Text(tr('ребёнок')) : null,
                    ),
              ]),
            ),
          ]),
        ),
      ),
    ),
  );
}

/// Выбрать одного участника.
Future<String?> pickMember(BuildContext context, TripBundle b, {String? title, bool allowNone = false, Iterable<String>? only}) =>
    showModalBottomSheet<String>(
      context: context,
      isScrollControlled: true,
      showDragHandle: true,
      builder: (ctx) => SafeArea(
        child: ConstrainedBox(
          constraints: BoxConstraints(maxHeight: MediaQuery.of(ctx).size.height * 0.8),
          child: ListView(shrinkWrap: true, children: [
            ListTile(title: Text(title ?? tr('Кто'), style: const TextStyle(fontWeight: FontWeight.w600))),
            if (allowNone) ListTile(leading: const Icon(Icons.close), title: Text(tr('Никто')), onTap: () => Navigator.pop(ctx, '')),
            for (final m in b.members)
              if (only == null || only.contains(m.id))
                ListTile(
                  leading: Avatar(m.name, size: 34, device: m.device),
                  title: Text(m.isMe ? trf('{0} (вы)', [m.name]) : m.name),
                  onTap: () => Navigator.pop(ctx, m.id),
                ),
          ]),
        ),
      ),
    );

/// Дата и время (по часам телефона) → мс; null — отмена.
Future<int?> pickDateTime(BuildContext context, {int initial = 0, DateTime? first, DateTime? last, bool time = true}) async {
  final now = DateTime.now();
  final init = initial > 0 ? DateTime.fromMillisecondsSinceEpoch(initial) : now;
  final d = await showDatePicker(
    context: context,
    firstDate: first ?? now.subtract(const Duration(days: 365)),
    lastDate: last ?? now.add(const Duration(days: 3 * 365)),
    initialDate: init,
  );
  if (d == null || !context.mounted) return null;
  if (!time) return DateTime(d.year, d.month, d.day, 23, 59).millisecondsSinceEpoch;
  final t = await showTimePicker(context: context, initialTime: TimeOfDay.fromDateTime(init));
  if (t == null) return null; // отмена времени — это отмена, а не «12:00»
  return DateTime(d.year, d.month, d.day, t.hour, t.minute).millisecondsSinceEpoch;
}

String fmtMs(int ms, {bool time = true}) => ms <= 0 ? '' : DateFormat(time ? 'd MMM, HH:mm' : 'd MMM', lang).format(DateTime.fromMillisecondsSinceEpoch(ms));

/// Заголовок раздела в списке.
Widget sectionTitle(BuildContext context, String text, {Widget? trailing}) => Padding(
      padding: const EdgeInsets.fromLTRB(16, 16, 8, 4),
      child: Row(children: [
        Expanded(child: Text(text, style: TextStyle(fontWeight: FontWeight.w600, color: Theme.of(context).colorScheme.primary))),
        if (trailing != null) trailing,
      ]),
    );

/// Пустой экран с пояснением.
Widget emptyHint(BuildContext context, String text) => Padding(
      padding: const EdgeInsets.all(32),
      child: Text(text, textAlign: TextAlign.center, style: TextStyle(color: Theme.of(context).colorScheme.onSurfaceVariant)),
    );

/// Подтверждение.
Future<bool> confirm(BuildContext context, String title, {String? text, String ok = 'Да'}) async =>
    await showDialog<bool>(
      context: context,
      builder: (ctx) => AlertDialog(
        title: Text(title),
        content: text == null ? null : Text(text),
        actions: [
          TextButton(onPressed: () => Navigator.pop(ctx, false), child: Text(tr('Отмена'))),
          FilledButton(onPressed: () => Navigator.pop(ctx, true), child: Text(tr(ok))),
        ],
      ),
    ) ==
    true;

/// Выбрать шаблон из «Моих шаблонов» (+ стартовые). Возвращает данные шаблона.
Future<Map<String, dynamic>?> pickTemplate(BuildContext context, List<Map<String, dynamic>> mine, List<(String, Map<String, dynamic>)> starters,
    {required Future<void> Function(String name) onDelete, String? emptyTitle}) {
  return showModalBottomSheet<Map<String, dynamic>>(
    context: context,
    isScrollControlled: true,
    showDragHandle: true,
    builder: (ctx) => StatefulBuilder(
      builder: (ctx, setS) => SafeArea(
        child: ConstrainedBox(
          constraints: BoxConstraints(maxHeight: MediaQuery.of(ctx).size.height * 0.8),
          child: ListView(shrinkWrap: true, children: [
            if (emptyTitle != null) ListTile(leading: const Icon(Icons.add), title: Text(emptyTitle), onTap: () => Navigator.pop(ctx, <String, dynamic>{})),
            if (mine.isNotEmpty) ListTile(dense: true, title: Text(tr('Мои шаблоны'), style: const TextStyle(fontWeight: FontWeight.w600))),
            for (final t in List.of(mine))
              ListTile(
                leading: const Icon(Icons.bookmark_outline),
                title: Text('${t['name']}'),
                onTap: () => Navigator.pop(ctx, Map<String, dynamic>.from(t['data'] as Map)),
                trailing: IconButton(
                  icon: const Icon(Icons.delete_outline),
                  onPressed: () async {
                    if (!await confirm(ctx, trf('Удалить шаблон «{0}»?', ['${t['name']}']), ok: 'Удалить')) return;
                    await onDelete('${t['name']}');
                    setS(() => mine.remove(t));
                  },
                ),
              ),
            if (starters.isNotEmpty) ListTile(dense: true, title: Text(tr('Готовые'), style: const TextStyle(fontWeight: FontWeight.w600))),
            for (final st in starters)
              ListTile(leading: const Icon(Icons.auto_awesome_outlined), title: Text(tr(st.$1)), onTap: () => Navigator.pop(ctx, st.$2)),
          ]),
        ),
      ),
    ),
  );
}

/// Одинаковы ли два объекта (по JSON) — для «есть ли несохранённые изменения».
bool sameJson(Object? a, Object? b) => jsonEncode(a) == jsonEncode(b);
