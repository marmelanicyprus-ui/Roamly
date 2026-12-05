// Боковое меню, «Настройки» и «Помощь и о программе» (ТЗ: перестройка меню, 30.11.2026).
// В меню — только частое; остальное — в «Настройках»; служебное (ID телефона) — в «О программе».
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:permission_handler/permission_handler.dart';
import 'package:url_launcher/url_launcher.dart';
import 'package:roamly/i18n.dart';

import '../app_state.dart';
import '../backup/backup_screen.dart' show BackupScreen;
import '../docs/docs_screens.dart' show MyDocsScreen;
import '../theme.dart';
import 'avatar_edit.dart';
import 'contacts.dart';
import 'roaming_prep.dart';
import 'trip.dart';

const appVersion = '1.2.3';

Future<void> editMyName(BuildContext context) async {
  final s = App.read(context);
  final c = TextEditingController(text: s.myName);
  final v = await showDialog<String>(
    context: context,
    builder: (ctx) => AlertDialog(
      title: Text(tr('Моё имя')),
      content: TextField(controller: c, autofocus: true, textCapitalization: TextCapitalization.words),
      actions: [
        TextButton(onPressed: () => Navigator.pop(ctx), child: Text(tr('Отмена'))),
        FilledButton(onPressed: () => Navigator.pop(ctx, c.text), child: Text(tr('Сохранить'))),
      ],
    ),
  );
  if (v != null && v.trim().isNotEmpty) await s.setName(v);
}

class AppDrawer extends StatelessWidget {
  const AppDrawer({super.key});

  void _go(BuildContext context, Widget screen) {
    Navigator.pop(context);
    Navigator.push(context, MaterialPageRoute(builder: (_) => screen));
  }

  @override
  Widget build(BuildContext context) {
    final s = App.of(context);
    final cs = Theme.of(context).colorScheme;
    return Drawer(
      child: ListView(padding: EdgeInsets.zero, children: [
        Container(
          color: cs.primary,
          padding: EdgeInsets.fromLTRB(20, MediaQuery.of(context).padding.top + 24, 20, 18),
          child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
            // аватарка меняется нажатием на неё саму
            GestureDetector(
              onTap: () => editAvatar(context),
              child: Stack(children: [
                Avatar(s.myName, size: 56, device: s.repo.deviceId),
                Positioned(
                  right: 0,
                  bottom: 0,
                  child: CircleAvatar(radius: 10, backgroundColor: cs.onPrimary, child: Icon(Icons.photo_camera, size: 12, color: cs.primary)),
                ),
              ]),
            ),
            const SizedBox(height: 12),
            // имя — нажатием на имя
            InkWell(
              onTap: () => editMyName(context),
              child: Row(children: [
                Flexible(child: Text(s.myName, style: TextStyle(color: cs.onPrimary, fontSize: 17, fontWeight: FontWeight.w600))),
                const SizedBox(width: 6),
                Icon(Icons.edit, size: 14, color: cs.onPrimary.withValues(alpha: 0.7)),
              ]),
            ),
            Text(s.features.mePremium ? 'Premium' : 'Free', style: TextStyle(color: cs.onPrimary.withValues(alpha: 0.8), fontSize: 13)),
          ]),
        ),
        Padding(
          padding: const EdgeInsets.fromLTRB(16, 14, 16, 0),
          child: SegmentedButton<TrafficMode>(
            showSelectedIcon: false,
            segments: [for (final m in TrafficMode.values) ButtonSegment(value: m, label: Text(m.label, style: const TextStyle(fontSize: 12)))],
            selected: {s.traffic},
            onSelectionChanged: (v) => s.setTraffic(v.first),
          ),
        ),
        Padding(
          padding: const EdgeInsets.fromLTRB(20, 6, 20, 6),
          child: Text(
            [
              if (s.economyNow && s.traffic == TrafficMode.normal) trf('Сейчас экономим: {0}', [s.economyWhy]),
              trf('сегодня {0} МБ', [(TrafficMeter.today / 1048576).toStringAsFixed(1)]),
            ].join(' · '),
            style: TextStyle(fontSize: 12, color: cs.onSurfaceVariant),
          ),
        ),
        const Divider(height: 16),
        ListTile(leading: const Icon(Icons.folder_shared_outlined), title: Text(tr('Мои документы')), onTap: () => _go(context, const MyDocsScreen())),
        ListTile(leading: const Icon(Icons.people_outline), title: Text(tr('Контакты')), onTap: () => _go(context, const ContactsScreen())),
        ListTile(
          leading: const Icon(Icons.bookmark_outline),
          title: Text(tr('Мои заметки')),
          onTap: () async {
            if (!s.features.check(context, 'notes')) return;
            final nav = Navigator.of(context);
            final id = await s.repo.ensureNotes(s.myName);
            nav.pop();
            nav.push(MaterialPageRoute(builder: (_) => TripScreen(tripId: id)));
          },
        ),
        ListTile(
          leading: const Icon(Icons.download_for_offline_outlined),
          title: Text(tr('Подготовиться к поездке')),
          subtitle: Text(tr('Карты, брони, документы, курсы — без интернета')),
          onTap: () => _go(context, const RoamingPrepScreen()),
        ),
        const Divider(height: 16),
        ListTile(leading: const Icon(Icons.settings_outlined), title: Text(tr('Настройки')), onTap: () => _go(context, const SettingsScreen())),
        ListTile(leading: const Icon(Icons.help_outline), title: Text(tr('Помощь и о программе')), onTap: () => _go(context, const AboutScreen())),
        ListenableBuilder(
          listenable: s.updater,
          builder: (context, _) {
            final u = s.updater.available;
            if (u == null) return const SizedBox.shrink();
            return ListTile(
              leading: Icon(Icons.system_update, color: cs.primary),
              title: Text(trf('Доступна версия {0}{1}', [u.version, ''])),
              subtitle: Text(tr('Обновить')),
              onTap: () {
                s.updater.dismissed = false;
                s.updater.install();
              },
            );
          },
        ),
      ]),
    );
  }
}

class _Section extends StatelessWidget {
  const _Section(this.title);
  final String title;
  @override
  Widget build(BuildContext context) => Padding(
        padding: const EdgeInsets.fromLTRB(16, 20, 16, 4),
        child: Text(title, style: TextStyle(fontSize: 13, fontWeight: FontWeight.w600, color: Theme.of(context).colorScheme.primary)),
      );
}

class SettingsScreen extends StatelessWidget {
  const SettingsScreen({super.key});

  @override
  Widget build(BuildContext context) {
    final s = App.of(context);
    final cs = Theme.of(context).colorScheme;
    return Scaffold(
      appBar: AppBar(title: Text(tr('Настройки'))),
      body: ListView(children: [
        _Section(tr('Трафик и сеть')),
        for (final m in TrafficMode.values)
          RadioListTile<TrafficMode>(
            value: m,
            groupValue: s.traffic,
            onChanged: (v) => s.setTraffic(v!),
            title: Text(m.label),
            subtitle: Text(switch (m) {
              TrafficMode.normal => tr('Всё приходит само.'),
              TrafficMode.economy => tr('Само — сообщения, траты, места, голосовые, превью. Фото в хорошем качестве, видео и файлы — по нажатию. Карты и обновления — только в бесплатном Wi‑Fi.'),
              TrafficMode.offline => tr('Интернет не тратится совсем: только телефоны рядом.'),
            }),
          ),
        if (s.traffic == TrafficMode.normal)
          SwitchListTile(
            value: s.saveOnMetered,
            onChanged: s.setSaveOnMetered,
            title: Text(tr('Экономить в мобильной сети и на раздаче')),
            subtitle: Text(s.economyNow ? trf('Сейчас экономим: {0}', [s.economyWhy]) : tr('Сейчас бесплатная сеть')),
          ),
        if (s.net.wifi && s.net.ssid != null)
          CheckboxListTile(
            value: s.meteredSsids.contains(s.net.ssid),
            onChanged: (v) => s.markSsid(s.net.ssid!, v ?? false),
            title: Text(trf('«{0}» — раздача с телефона', [s.net.ssid])),
            subtitle: Text(tr('Отметьте, если телефон не понял сам')),
          ),
        ListTile(
          leading: const Icon(Icons.data_usage),
          title: Text(trf('Roamly за сегодня: {0} МБ (без карт и звонков)', [(TrafficMeter.today / 1048576).toStringAsFixed(1)])),
        ),
        _Section(tr('Внешний вид и язык')),
        ListTile(
          leading: const Icon(Icons.dark_mode_outlined),
          title: Text(tr('Тема')),
          subtitle: Text(switch (s.themeMode) {
            ThemeMode.light => tr('Светлая'),
            ThemeMode.dark => tr('Тёмная'),
            ThemeMode.system => tr('Как в системе'),
          }),
          onTap: () => s.setTheme(ThemeMode.values[(s.themeMode.index + 1) % 3]),
        ),
        ListTile(
          leading: const Icon(Icons.language),
          title: const Text('Язык · Language'),
          subtitle: Text(languages[lang] ?? lang),
          onTap: () async {
            final v = await showDialog<String>(
              context: context,
              builder: (ctx) => SimpleDialog(
                title: const Text('Язык · Language'),
                children: [
                  for (final e in languages.entries)
                    SimpleDialogOption(
                      onPressed: () => Navigator.pop(ctx, e.key),
                      child: Row(children: [Expanded(child: Text(e.value)), if (e.key == lang) const Icon(Icons.check, size: 18)]),
                    ),
                ],
              ),
            );
            if (v != null) await s.setLang(v);
          },
        ),
        _Section(tr('Уведомления и разрешения')),
        ListTile(
          leading: const Icon(Icons.notifications_outlined),
          title: Text(tr('Звук, вибрация, звонки поверх блокировки')),
          subtitle: Text(tr('Откроются настройки Android для Roamly')),
          onTap: openAppSettingsSafe,
        ),
        _Section(tr('Данные')),
        ListTile(
          leading: const Icon(Icons.backup_outlined),
          title: Text(tr('Копия и перенос')),
          subtitle: Text(tr('Резервная копия, новый телефон')),
          onTap: () => Navigator.push(context, MaterialPageRoute(builder: (_) => const BackupScreen())),
        ),
        Padding(
          padding: const EdgeInsets.all(16),
          child: Text(tr('Данные хранятся на телефонах. Сервер только передаёт зашифрованные записи.'), style: TextStyle(fontSize: 12, color: cs.onSurfaceVariant)),
        ),
      ]),
    );
  }
}

/// Открыть системные настройки приложения (разрешения, уведомления).
Future<void> openAppSettingsSafe() async {
  try {
    await openAppSettings();
  } catch (_) {}
}

class AboutScreen extends StatelessWidget {
  const AboutScreen({super.key});

  @override
  Widget build(BuildContext context) {
    final s = App.of(context);
    final cs = Theme.of(context).colorScheme;
    return Scaffold(
      appBar: AppBar(title: Text(tr('Помощь и о программе'))),
      body: ListView(children: [
        ListenableBuilder(
          listenable: s.updater,
          builder: (context, _) {
            final u = s.updater;
            return ListTile(
              leading: const Icon(Icons.system_update_outlined),
              title: Text(trf('Roamly Rest {0}', [u.current.isEmpty ? appVersion : u.current])),
              subtitle: Text(u.error ?? (u.available != null ? trf('Есть версия {0}', [u.available!.version]) : tr('Проверить обновления'))),
              onTap: () async {
                if (await u.check(force: true)) {
                  u.dismissed = false;
                  u.install();
                }
              },
            );
          },
        ),
        ExpansionTile(
          leading: const Icon(Icons.wifi_off),
          title: Text(tr('Как работает без интернета')),
          childrenPadding: const EdgeInsets.fromLTRB(16, 0, 16, 16),
          children: [
            Text(tr('Телефоны группы сами находят друг друга рядом по Bluetooth и Wi‑Fi и обмениваются чатом, тратами и планом. Интернет не нужен.')),
            const SizedBox(height: 8),
            Text(tr('Когда группа не рядом, изменения идут через сервер Roamly в ЕС. Сервер не может их прочитать: всё зашифровано ключом поездки из QR.')),
          ],
        ),
        ListTile(
          leading: const Icon(Icons.support_agent),
          title: Text(tr('Написать в поддержку')),
          subtitle: Text('support@roamly.rest'),
          onTap: () async {
            final messenger = ScaffoldMessenger.of(context);
            final info = 'Roamly ${s.updater.current.isEmpty ? appVersion : s.updater.current} · ID ${s.repo.deviceId}';
            Clipboard.setData(ClipboardData(text: info));
            // письмо в поддержку с версией и ID телефона; нет почтовой программы — данные остаются в буфере
            var ok = false;
            try {
              ok = await launchUrl(Uri(scheme: 'mailto', path: 'support@roamly.rest', query: 'subject=${Uri.encodeComponent('Roamly Rest')}&body=${Uri.encodeComponent('\n\n$info')}'));
            } catch (_) {}
            messenger.showSnackBar(SnackBar(content: Text(ok ? tr('Откроется письмо на support@roamly.rest') : tr('Скопировано — напишите на support@roamly.rest'))));
          },
        ),
        const Divider(),
        ListTile(
          dense: true,
          leading: const Icon(Icons.badge_outlined, size: 20),
          title: Text(tr('ID телефона')),
          subtitle: Text('${s.repo.deviceId}\n${tr('Нужен поддержке, чтобы выдать Premium или найти ошибку')}', style: TextStyle(fontSize: 12, color: cs.onSurfaceVariant)),
          isThreeLine: true,
          trailing: const Icon(Icons.copy, size: 18),
          onTap: () {
            Clipboard.setData(ClipboardData(text: s.repo.deviceId));
            ScaffoldMessenger.of(context).showSnackBar(SnackBar(content: Text(tr('ID скопирован — его спросит поддержка'))));
          },
        ),
        ListTile(
          dense: true,
          leading: const Icon(Icons.description_outlined, size: 20),
          title: Text(tr('Лицензии')),
          onTap: () => showLicensePage(context: context, applicationName: 'Roamly Rest', applicationVersion: appVersion),
        ),
      ]),
    );
  }
}
