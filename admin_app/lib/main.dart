// Roamly Админка: веб-админка сервера (https://<сервер>/admin) в отдельном приложении.
// Вход тот же: логин, пароль, код TOTP. Куки сессии хранит WebView, поэтому входить каждый раз не нужно.
import 'package:flutter/material.dart';
import 'package:url_launcher/url_launcher.dart';
import 'package:webview_flutter/webview_flutter.dart';

const adminUrl = 'https://88-218-76-167.sslip.io/admin';
const _host = '88-218-76-167.sslip.io';

void main() => runApp(const AdminApp());

class AdminApp extends StatelessWidget {
  const AdminApp({super.key});
  @override
  Widget build(BuildContext context) {
    ThemeData theme(Brightness b) => ThemeData(
          useMaterial3: true,
          colorScheme: ColorScheme.fromSeed(seedColor: const Color(0xFF0F766E), brightness: b),
        );
    return MaterialApp(
      title: 'Roamly Админка',
      debugShowCheckedModeBanner: false,
      theme: theme(Brightness.light),
      darkTheme: theme(Brightness.dark),
      home: const AdminScreen(),
    );
  }
}

class AdminScreen extends StatefulWidget {
  const AdminScreen({super.key});
  @override
  State<AdminScreen> createState() => _AdminScreenState();
}

class _AdminScreenState extends State<AdminScreen> {
  late final WebViewController _c;
  int _progress = 0;
  String? _error;
  String _title = 'Админка';

  @override
  void initState() {
    super.initState();
    _c = WebViewController()
      ..setJavaScriptMode(JavaScriptMode.unrestricted)
      ..setNavigationDelegate(NavigationDelegate(
        onProgress: (p) => setState(() => _progress = p),
        onPageStarted: (_) => setState(() => _error = null),
        onPageFinished: (_) async {
          final t = await _c.getTitle();
          if (mounted && t != null && t.isNotEmpty) setState(() => _title = t.replaceFirst(RegExp(r'\s*·\s*Roamly.*$'), ''));
        },
        onWebResourceError: (e) {
          if (e.isForMainFrame ?? true) setState(() => _error = 'Нет связи с сервером');
        },
        // чужие ссылки — во внешнем браузере
        onNavigationRequest: (r) {
          final u = Uri.tryParse(r.url);
          if (u != null && u.host != _host && (u.scheme == 'http' || u.scheme == 'https')) {
            launchUrl(u, mode: LaunchMode.externalApplication);
            return NavigationDecision.prevent;
          }
          return NavigationDecision.navigate;
        },
      ))
      ..loadRequest(Uri.parse(adminUrl));
  }

  Future<bool> _back() async {
    if (await _c.canGoBack()) {
      await _c.goBack();
      return false;
    }
    return true;
  }

  @override
  Widget build(BuildContext context) {
    final cs = Theme.of(context).colorScheme;
    return PopScope(
      canPop: false,
      onPopInvokedWithResult: (didPop, _) async {
        if (didPop) return;
        final nav = Navigator.of(context);
        if (await _back()) nav.maybePop();
      },
      child: Scaffold(
        appBar: AppBar(
          title: Text(_title, overflow: TextOverflow.ellipsis),
          actions: [
            IconButton(tooltip: 'Главная', icon: const Icon(Icons.dashboard_outlined), onPressed: () => _c.loadRequest(Uri.parse(adminUrl))),
            IconButton(tooltip: 'Обновить', icon: const Icon(Icons.refresh), onPressed: () => _c.reload()),
            PopupMenuButton<String>(
              onSelected: (v) {
                if (v == 'browser') launchUrl(Uri.parse(adminUrl), mode: LaunchMode.externalApplication);
              },
              itemBuilder: (_) => const [PopupMenuItem(value: 'browser', child: Text('Открыть в браузере (для выгрузки данных)'))],
            ),
          ],
          bottom: _progress < 100
              ? PreferredSize(preferredSize: const Size.fromHeight(2), child: LinearProgressIndicator(value: _progress / 100, minHeight: 2))
              : null,
        ),
        body: _error != null
            ? Center(
                child: Column(mainAxisSize: MainAxisSize.min, children: [
                  Icon(Icons.cloud_off, size: 48, color: cs.onSurfaceVariant),
                  const SizedBox(height: 12),
                  Text(_error!),
                  const SizedBox(height: 12),
                  FilledButton(onPressed: () => _c.loadRequest(Uri.parse(adminUrl)), child: const Text('Повторить')),
                ]),
              )
            : WebViewWidget(controller: _c),
      ),
    );
  }
}
