// «Резервная копия и перенос» (ТЗ 10А): копия в файл с паролем, восстановление, перенос на новый телефон по QR.
import 'dart:async';
import 'dart:io';

import 'package:file_selector/file_selector.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:intl/intl.dart';
import 'package:mobile_scanner/mobile_scanner.dart';
import 'package:qr_flutter/qr_flutter.dart';
import 'package:share_plus/share_plus.dart';

import '../app_state.dart';
import 'backup.dart';

Future<String?> _askPassword(BuildContext context, {required bool create}) async {
  final a = TextEditingController(), b = TextEditingController();
  String? err;
  return showDialog<String>(
    context: context,
    builder: (ctx) => StatefulBuilder(
      builder: (ctx, set) => AlertDialog(
        title: Text(create ? 'Пароль копии' : 'Пароль от копии'),
        content: Column(mainAxisSize: MainAxisSize.min, children: [
          if (create) const Text('Без пароля копию не открыть — запишите его. Мы его не знаем и восстановить не сможем.'),
          TextField(controller: a, obscureText: true, autofocus: true, decoration: const InputDecoration(labelText: 'Пароль')),
          if (create) TextField(controller: b, obscureText: true, decoration: const InputDecoration(labelText: 'Ещё раз')),
          if (err != null) Padding(padding: const EdgeInsets.only(top: 8), child: Text(err!, style: TextStyle(color: Theme.of(ctx).colorScheme.error))),
        ]),
        actions: [
          TextButton(onPressed: () => Navigator.pop(ctx), child: const Text('Отмена')),
          FilledButton(
            onPressed: () {
              if (create && a.text.length < 6) return set(() => err = 'Не короче 6 символов');
              if (create && a.text != b.text) return set(() => err = 'Пароли не совпадают');
              Navigator.pop(ctx, a.text);
            },
            child: const Text('Готово'),
          ),
        ],
      ),
    ),
  );
}

/// Копия применится при следующем запуске: закрываем приложение.
Future<void> _restartNotice(BuildContext context) async {
  await showDialog<void>(
    context: context,
    barrierDismissible: false,
    builder: (ctx) => AlertDialog(
      title: const Text('Данные готовы'),
      content: const Text('Откройте Roamly снова — данные из копии появятся при запуске.'),
      actions: [FilledButton(onPressed: () => exit(0), child: const Text('Закрыть приложение'))],
    ),
  );
}

class BackupScreen extends StatefulWidget {
  const BackupScreen({super.key});
  @override
  State<BackupScreen> createState() => _BackupScreenState();
}

class _BackupScreenState extends State<BackupScreen> {
  bool _media = false;
  String? _busy;
  DateTime? _last;

  @override
  void initState() {
    super.initState();
    App.read(context).repo.getSetting('backup_last').then((v) {
      final ms = int.tryParse(v ?? '');
      if (ms != null && mounted) setState(() => _last = DateTime.fromMillisecondsSinceEpoch(ms));
    });
  }

  Future<void> _run(String label, Future<void> Function() f) async {
    setState(() => _busy = label);
    try {
      await f();
    } catch (e) {
      if (mounted) ScaffoldMessenger.of(context).showSnackBar(SnackBar(content: Text('$e')));
    }
    if (mounted) setState(() => _busy = null);
  }

  Future<void> _backup() async {
    final s = App.read(context);
    if (!s.features.check(context, 'backup')) return;
    final pass = await _askPassword(context, create: true);
    if (pass == null) return;
    await _run('Собираю копию…', () async {
      final path = await makeBackupFile(s.repo, pass, media: _media);
      await SharePlus.instance.share(ShareParams(files: [XFile(path)], text: 'Резервная копия Roamly'));
      if (mounted) setState(() => _last = DateTime.now());
    });
  }

  Future<void> _restore() async {
    final f = await openFile();
    if (f == null || !mounted) return;
    final pass = await _askPassword(context, create: false);
    if (pass == null) return;
    await _run('Проверяю копию…', () async {
      await stageRestore(await f.readAsBytes(), password: pass);
      if (mounted) await _restartNotice(context);
    });
  }

  @override
  Widget build(BuildContext context) {
    final cs = Theme.of(context).colorScheme;
    return Scaffold(
      appBar: AppBar(title: const Text('Копия и перенос')),
      body: _busy != null
          ? Center(child: Column(mainAxisSize: MainAxisSize.min, children: [const CircularProgressIndicator(), const SizedBox(height: 16), Text(_busy!)]))
          : ListView(children: [
              ListTile(
                leading: const Icon(Icons.phonelink_setup),
                title: const Text('Перенести на новый телефон'),
                subtitle: const Text('QR-код: новый телефон сканирует его при первом запуске. Нужен интернет'),
                onTap: () => Navigator.push(context, MaterialPageRoute(builder: (_) => const TransferOutScreen())),
              ),
              const Divider(),
              ListTile(
                leading: const Icon(Icons.backup_outlined),
                title: const Text('Сделать копию в файл'),
                subtitle: Text('Поездки, чаты, расходы, документы и ключ телефона — под паролем. Сохраните на Google Диск, в Telegram или «Файлы»'
                    '${_last == null ? '' : '\nПоследняя: ${DateFormat('d MMM y, HH:mm', 'ru').format(_last!)}'}'),
                onTap: _backup,
              ),
              SwitchListTile(
                value: _media,
                onChanged: (v) => setState(() => _media = v),
                title: const Text('С фото и файлами'),
                subtitle: const Text('Файл будет большим (до 300 МБ)'),
              ),
              const Divider(),
              ListTile(
                leading: const Icon(Icons.settings_backup_restore),
                title: const Text('Восстановить из копии'),
                subtitle: Text('Данные на этом телефоне заменятся данными копии', style: TextStyle(color: cs.error)),
                onTap: _restore,
              ),
            ]),
    );
  }
}

/// Старый телефон: QR для переноса, ждём, пока новый заберёт копию, потом стираем данные здесь.
class TransferOutScreen extends StatefulWidget {
  const TransferOutScreen({super.key});
  @override
  State<TransferOutScreen> createState() => _TransferOutScreenState();
}

class _TransferOutScreenState extends State<TransferOutScreen> {
  Transfer? _t;
  bool _noMedia = false;
  String? _err;
  bool _started = false;
  Timer? _poll;

  Future<void> _start() async {
    setState(() {
      _started = true;
      _err = null;
    });
    try {
      final (t, noMedia) = await startTransfer(App.read(context).repo);
      if (!mounted) return;
      setState(() {
        _t = t;
        _noMedia = noMedia;
      });
      _poll = Timer.periodic(const Duration(seconds: 3), (_) async {
        if (await transferTaken(t)) {
          _poll?.cancel();
          if (mounted) _done();
        }
      });
    } catch (e) {
      if (mounted) setState(() => _err = '$e');
    }
  }

  Future<void> _done() async {
    final s = App.read(context);
    await showDialog<void>(
      context: context,
      barrierDismissible: false,
      builder: (ctx) => AlertDialog(
        title: const Text('Перенесено'),
        content: const Text('Данные на новом телефоне. С этого телефона они сейчас удалятся — '
            'иначе два телефона с одним ключом будут мешать друг другу.'),
        actions: [
          FilledButton(
            onPressed: () async {
              await wipeThisPhone(s.repo);
              exit(0);
            },
            child: const Text('Удалить здесь и закрыть'),
          ),
        ],
      ),
    );
  }

  @override
  void dispose() {
    _poll?.cancel();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final cs = Theme.of(context).colorScheme;
    final t = _t;
    Widget body;
    if (!_started) {
      body = Column(mainAxisSize: MainAxisSize.min, children: [
        const Text('На новом телефоне установите Roamly и на первом экране нажмите «Перенести с другого телефона».\n\n'
            'Копия уйдёт через сервер в зашифрованном виде (ключ — только в QR-коде) и удалится, как только новый телефон её заберёт. '
            'После переноса данные с этого телефона удалятся.', textAlign: TextAlign.center),
        const SizedBox(height: 24),
        FilledButton(onPressed: _start, child: const Text('Показать QR-код')),
      ]);
    } else if (_err != null) {
      body = Column(mainAxisSize: MainAxisSize.min, children: [
        Text(_err!, textAlign: TextAlign.center, style: TextStyle(color: cs.error)),
        const SizedBox(height: 16),
        OutlinedButton(onPressed: _start, child: const Text('Ещё раз')),
      ]);
    } else if (t == null) {
      body = const Column(mainAxisSize: MainAxisSize.min, children: [CircularProgressIndicator(), SizedBox(height: 16), Text('Готовлю и отправляю копию…')]);
    } else {
      body = Column(mainAxisSize: MainAxisSize.min, children: [
        Container(
          padding: const EdgeInsets.all(16),
          decoration: BoxDecoration(color: Colors.white, borderRadius: BorderRadius.circular(20)),
          child: QrImageView(data: t.link, size: 240, backgroundColor: Colors.white),
        ),
        const SizedBox(height: 16),
        const Text('Отсканируйте новым телефоном. Ждём…', textAlign: TextAlign.center),
        if (_noMedia)
          Padding(
            padding: const EdgeInsets.only(top: 8),
            child: Text('Фото слишком много для переноса через интернет — перенесутся данные и документы; фото догрузятся от группы',
                textAlign: TextAlign.center, style: TextStyle(color: cs.onSurfaceVariant, fontSize: 12)),
          ),
      ]);
    }
    return Scaffold(
      appBar: AppBar(title: const Text('Перенос на новый телефон')),
      body: Center(child: Padding(padding: const EdgeInsets.all(24), child: body)),
    );
  }
}

/// Новый телефон: сканировать QR со старого.
class TransferInScreen extends StatefulWidget {
  const TransferInScreen({super.key});
  @override
  State<TransferInScreen> createState() => _TransferInScreenState();
}

class _TransferInScreenState extends State<TransferInScreen> {
  final _c = MobileScannerController(formats: const [BarcodeFormat.qrCode]);
  bool _busy = false;
  String? _msg;

  Future<void> _got(Transfer t) async {
    setState(() {
      _busy = true;
      _msg = 'Скачиваю данные…';
    });
    await _c.stop();
    try {
      await receiveTransfer(t);
      HapticFeedback.mediumImpact();
      if (mounted) await _restartNotice(context);
    } catch (e) {
      if (mounted) {
        setState(() {
          _busy = false;
          _msg = '$e';
        });
        await _c.start();
      }
    }
  }

  @override
  void dispose() {
    _c.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    return Scaffold(
      appBar: AppBar(title: const Text('Перенести с другого телефона')),
      body: Column(children: [
        Padding(
          padding: const EdgeInsets.all(16),
          child: Text(_msg ?? 'На старом телефоне: меню → «Копия и перенос» → «Перенести на новый телефон», и отсканируйте QR-код'),
        ),
        Expanded(
          child: _busy
              ? const Center(child: CircularProgressIndicator())
              : MobileScanner(
                  controller: _c,
                  onDetect: (cap) {
                    if (_busy) return;
                    for (final b in cap.barcodes) {
                      final t = Transfer.parse(b.rawValue ?? '');
                      if (t != null) {
                        _got(t);
                        return;
                      }
                    }
                  },
                ),
        ),
        Padding(
          padding: const EdgeInsets.all(12),
          child: TextButton(
            onPressed: _busy
                ? null
                : () async {
                    final f = await openFile();
                    if (f == null || !context.mounted) return;
                    final pass = await _askPassword(context, create: false);
                    if (pass == null) return;
                    setState(() => _busy = true);
                    try {
                      await stageRestore(await f.readAsBytes(), password: pass);
                      if (context.mounted) await _restartNotice(context);
                    } catch (e) {
                      if (mounted) {
                        setState(() {
                          _busy = false;
                          _msg = '$e';
                        });
                      }
                    }
                  },
            child: const Text('Или восстановить из файла копии'),
          ),
        ),
      ]),
    );
  }
}
