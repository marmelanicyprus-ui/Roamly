import 'package:flutter/material.dart';

import 'package:roamly/i18n.dart';
import '../app_state.dart';
import '../invite_code.dart';
import '../backup/backup_screen.dart' show TransferInScreen;

/// Первый запуск: имя. Вход через Google, Apple ID, Яндекс ID — в следующих сборках.
class OnboardingScreen extends StatefulWidget {
  const OnboardingScreen({super.key});
  @override
  State<OnboardingScreen> createState() => _OnboardingScreenState();
}

class _OnboardingScreenState extends State<OnboardingScreen> {
  final _name = TextEditingController();
  InvitePayload? _invite; // нашли приглашение в буфере обмена — откроется после ввода имени

  @override
  void initState() {
    super.initState();
    // Пришли по ссылке-приглашению и сначала установили приложение: ссылка часто ещё в буфере обмена
    inviteFromClipboard().then((p) {
      if (p != null && mounted && _invite == null) setState(() => _invite = p);
    });
    // ссылка пришла прямо в приложение (нажали на неё в мессенджере) до ввода имени — main откроет её сам после имени
    _fromLink = waitingInvite.value;
    waitingInvite.addListener(_onLink);
  }

  InvitePayload? _fromLink;
  void _onLink() {
    if (mounted) setState(() => _fromLink = waitingInvite.value);
  }

  @override
  void dispose() {
    waitingInvite.removeListener(_onLink);
    _name.dispose();
    super.dispose();
  }

  void _go() {
    if (_name.text.trim().isEmpty) return;
    if (_invite != null && _invite!.trip.id != _fromLink?.trip.id) pendingInvite.value = _invite;
    App.read(context).setName(_name.text);
  }

  @override
  Widget build(BuildContext context) {
    final cs = Theme.of(context).colorScheme;
    return Scaffold(
      body: SafeArea(
        child: Padding(
          padding: const EdgeInsets.all(24),
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              const Spacer(),
              Icon(Icons.sailing_outlined, size: 64, color: cs.primary),
              const SizedBox(height: 16),
              Text('Roamly Rest',
                  textAlign: TextAlign.center,
                  style: Theme.of(context).textTheme.headlineMedium?.copyWith(fontWeight: FontWeight.w700)),
              const SizedBox(height: 8),
              Text(tr('Поездки, общие расходы и связь с группой — даже без интернета.'),
                  textAlign: TextAlign.center, style: TextStyle(color: cs.onSurfaceVariant)),
              const SizedBox(height: 32),
              if (_fromLink != null || _invite != null)
                Card(
                  child: ListTile(
                    leading: const Icon(Icons.mail_outline),
                    title: Text(trf('Приглашение в {0} «{1}»', [tr(inviteKindRu((_fromLink ?? _invite)!)), (_fromLink ?? _invite)!.trip.name])),
                    subtitle: Text(tr('Введите имя — и откроется приглашение')),
                    trailing: _fromLink != null
                        ? null
                        : IconButton(icon: const Icon(Icons.close), onPressed: () => setState(() => _invite = null)),
                  ),
                ),
              TextField(
                controller: _name,
                autofocus: true,
                textCapitalization: TextCapitalization.words,
                decoration: InputDecoration(labelText: tr('Как вас зовут')),
                onChanged: (_) => setState(() {}),
                onSubmitted: (_) => _go(),
              ),
              const SizedBox(height: 16),
              FilledButton(onPressed: _name.text.trim().isEmpty ? null : _go, child: Text(_name.text.trim().isEmpty ? tr('Введите имя') : tr('Начать'))),
              const SizedBox(height: 8),
              TextButton.icon(
                icon: const Icon(Icons.phonelink_setup),
                label: Text(tr('Перенести с другого телефона')),
                onPressed: () => Navigator.push(context, MaterialPageRoute(builder: (_) => const TransferInScreen())),
              ),
              const Spacer(),
              Text(tr('Ваши данные хранятся на этом телефоне; через сервер они идут только в зашифрованном виде'),
                  textAlign: TextAlign.center, style: TextStyle(fontSize: 12, color: cs.onSurfaceVariant)),
            ],
          ),
        ),
      ),
    );
  }
}
