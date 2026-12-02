// Роли в поездке (п. 3–4): значок только у тех, у кого есть права — гид и помощник.
import 'package:flutter/material.dart';

import '../app_state.dart';
import '../data.dart';
import '../i18n.dart';

/// Значок роли у имени: «Гид» / «Помощник». У остальных — ничего.
class RoleBadge extends StatelessWidget {
  const RoleBadge({super.key, required this.roles, required this.memberId, this.small = false});
  final Roles? roles;
  final String? memberId;
  final bool small;

  @override
  Widget build(BuildContext context) {
    final r = roles;
    if (r == null || !r.privileged(memberId)) return const SizedBox.shrink();
    final cs = Theme.of(context).colorScheme;
    final guide = r.isGuide(memberId);
    final bg = guide ? cs.primary : cs.secondaryContainer;
    final fg = guide ? cs.onPrimary : cs.onSecondaryContainer;
    return Container(
      margin: const EdgeInsets.only(left: 6),
      padding: EdgeInsets.symmetric(horizontal: small ? 5 : 7, vertical: small ? 1 : 2),
      decoration: BoxDecoration(color: bg, borderRadius: BorderRadius.circular(8)),
      child: Row(mainAxisSize: MainAxisSize.min, children: [
        Icon(guide ? Icons.flag : Icons.support_agent, size: small ? 11 : 13, color: fg),
        const SizedBox(width: 3),
        Text(guide ? tr('Гид') : tr('Помощник'), style: TextStyle(fontSize: small ? 10 : 11, fontWeight: FontWeight.w600, color: fg)),
      ]),
    );
  }
}

/// Имя + значок роли в одну строку.
Widget nameWithRole(String name, Roles? roles, String? memberId, {TextStyle? style, bool small = false}) => Row(
      mainAxisSize: MainAxisSize.min,
      children: [
        Flexible(child: Text(name, style: style, overflow: TextOverflow.ellipsis)),
        RoleBadge(roles: roles, memberId: memberId, small: small),
      ],
    );

/// Меню ролей для гида и помощника (долгое нажатие на участника).
Future<void> showRoleMenu(BuildContext context, TripBundle b, Roles roles, Member m) async {
  final s = App.read(context);
  if (!roles.privileged(b.me?.id) || m.isChild) return;
  final isAsst = roles.isAssistant(m.id);
  final isGuide = roles.isGuide(m.id);
  final iAmGuide = roles.isGuide(b.me?.id);
  // роль нужна только тому, у кого есть телефон с ключом: иначе он не получит приватные ответы и документы
  final reachable = m.device != null && m.pub != null;
  final canAsst = !isGuide && !isAsst && reachable;
  final canGuide = !isGuide && iAmGuide && reachable;
  if (!canAsst && !isAsst && !canGuide) {
    if (context.mounted && !isGuide) {
      ScaffoldMessenger.of(context).showSnackBar(SnackBar(content: Text(trf('{0}: ещё нет Roamly или ключа телефона — роль можно назначить, когда человек откроет приложение', [m.name]))));
    }
    return;
  }
  final v = await showModalBottomSheet<String>(
    context: context,
    showDragHandle: true,
    builder: (ctx) => SafeArea(
      child: Column(mainAxisSize: MainAxisSize.min, children: [
        ListTile(title: Text(m.name, style: const TextStyle(fontWeight: FontWeight.w600)), subtitle: Text(tr('Роль в поездке'))),
        if (canAsst)
          ListTile(
            leading: const Icon(Icons.support_agent),
            title: Text(tr('Сделать помощником')),
            subtitle: Text(tr('Может всё, что гид: план, точка сбора, приглашения, анкеты и документы')),
            onTap: () => Navigator.pop(ctx, 'assistant'),
          ),
        if (isAsst) ListTile(leading: const Icon(Icons.person_remove_outlined), title: Text(tr('Снять с помощников')), onTap: () => Navigator.pop(ctx, 'member')),
        if (canGuide)
          ListTile(
            leading: const Icon(Icons.flag_outlined),
            title: Text(tr('Передать роль гида')),
            subtitle: Text(tr('Вы станете помощником')),
            onTap: () => Navigator.pop(ctx, 'guide'),
          ),
      ]),
    ),
  );
  if (v == null || !context.mounted) return;
  if (v == 'guide') {
    final ok = await showDialog<bool>(
      context: context,
      builder: (ctx) => AlertDialog(
        title: Text(tr('Передать роль гида?')),
        content: Text(trf('Гидом станет {0}. Вы останетесь помощником.', [m.name])),
        actions: [
          TextButton(onPressed: () => Navigator.pop(ctx, false), child: Text(tr('Отмена'))),
          FilledButton(onPressed: () => Navigator.pop(ctx, true), child: Text(tr('Передать'))),
        ],
      ),
    );
    if (ok != true) return;
  }
  await s.repo.setRole(b.trip.id, m.id, v);
  final me = b.me?.name ?? s.myName;
  final text = switch (v) {
    'guide' => '$me передал(а) роль гида: ${m.name}',
    'assistant' => '$me назначил(а) помощника гида: ${m.name}',
    _ => '${m.name} больше не помощник гида',
  };
  await s.repo.addMessage(Message(id: newId(), tripId: b.trip.id, authorId: null, kind: MsgKind.system, text: text, created: DateTime.now(), channel: 1));
}
