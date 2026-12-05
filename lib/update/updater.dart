// Обновление приложения прямо из Roamly.
// CI кладёт рядом с APK файл version.json {version, build, notes, size, sha256}.
// Приложение проверяет его при запуске и раз в 6 часов; новую версию скачивает по кнопке
// и открывает системную установку (Android вне Google Play всегда спрашивает «Установить?»).
import 'dart:async';
import 'dart:convert';

import 'package:flutter/foundation.dart';
import 'package:http/http.dart' as http;
import 'package:ota_update/ota_update.dart';
import 'package:package_info_plus/package_info_plus.dart';

import '../i18n.dart';

const _base = 'https://github.com/marmelanicyprus-ui/Roamly/releases/download/android';

/// Подходит ли сборка телефону: [deviceAbi] — основная архитектура телефона (Build.SUPPORTED_ABIS[0]),
/// [apkAbis] — для каких архитектур собран APK (с 1.2.4 — только arm64). Архитектуру узнать не удалось —
/// не мешаем (пусть решает системный установщик).
bool abiSupported(String? deviceAbi, List<String> apkAbis) {
  final abi = (deviceAbi ?? '').trim().toLowerCase();
  if (abi.isEmpty || apkAbis.isEmpty) return true;
  return apkAbis.any((a) => a.toLowerCase() == abi);
}

/// Архитектуры сборки из version.json (поле `abis`); поля нет — сборка только для arm64 [Решено 05.12.2026].
List<String> apkAbisOf(Map j) {
  final a = j['abis'];
  if (a is List && a.isNotEmpty) return [for (final x in a) '$x'];
  return const ['arm64-v8a'];
}

/// Текст для телефона, которому новая сборка не подходит.
String abiUnsupportedText(String version) =>
    trf('Версия {0} не подходит этому телефону: она только для 64-битных телефонов (arm64). Установленная версия продолжит работать.', [version]);

class UpdateInfo {
  final String version;
  final int build;
  final String notes;
  final int size;
  final String? sha256;
  UpdateInfo(this.version, this.build, this.notes, this.size, this.sha256);
}

class Updater extends ChangeNotifier {
  Updater({required this.isRoaming});
  final bool Function() isRoaming;

  String current = '';
  int currentBuild = 0;
  UpdateInfo? available; // новее установленной
  double? progress; // 0..1 — качается
  String? error;
  bool installing = false;
  DateTime? _lastCheck;
  bool dismissed = false; // «позже» — до следующего запуска

  /// Есть новее, но не для этого телефона (32-битный) — плашку не показываем, по кнопке объясняем.
  UpdateInfo? unsupported;
  String? _abi;
  bool _abiAsked = false;

  Future<String?> _deviceAbi() async {
    if (_abiAsked) return _abi;
    try {
      _abi = await OtaUpdate().getAbi();
      _abiAsked = true;
    } catch (e) {
      debugPrint('update: abi: $e'); // не узнали — спросим в следующий раз
    }
    return _abi;
  }

  /// Проверить, есть ли новая версия. [force] — вручную из меню (и в роуминге тоже).
  Future<bool> check({bool force = false}) async {
    // на iPhone обновления — через App Store / TestFlight, APK не нужен
    if (defaultTargetPlatform != TargetPlatform.android) return false;
    if (!force) {
      if (isRoaming()) return false;
      if (_lastCheck != null && DateTime.now().difference(_lastCheck!) < const Duration(hours: 6)) return available != null;
    }
    _lastCheck = DateTime.now();
    try {
      if (currentBuild == 0) {
        final p = await PackageInfo.fromPlatform();
        current = p.version;
        currentBuild = int.tryParse(p.buildNumber) ?? 0;
      }
      final r = await http
          .get(Uri.parse('$_base/version.json?t=${DateTime.now().millisecondsSinceEpoch}'))
          .timeout(const Duration(seconds: 15));
      if (r.statusCode != 200) throw 'сервер ответил ${r.statusCode}';
      final j = jsonDecode(utf8.decode(r.bodyBytes)) as Map;
      final info = UpdateInfo(
        j['version'] as String? ?? '',
        (j['build'] as num?)?.toInt() ?? 0,
        j['notes'] as String? ?? '',
        (j['size'] as num?)?.toInt() ?? 0,
        j['sha256'] as String?,
      );
      final newer = info.build > currentBuild;
      if (newer && !abiSupported(await _deviceAbi(), apkAbisOf(j))) {
        available = null;
        unsupported = info;
        error = force ? abiUnsupportedText(info.version) : null;
      } else {
        available = newer ? info : null;
        unsupported = null;
        error = null;
      }
    } catch (e) {
      debugPrint('update: $e');
      if (force) error = tr('Не удалось проверить: нет связи');
    }
    notifyListeners();
    return available != null;
  }

  /// Скачать и открыть установку.
  void install() {
    final info = available;
    if (info == null || progress != null) return;
    progress = 0;
    error = null;
    notifyListeners();
    try {
      OtaUpdate()
          .execute('$_base/roamly-${info.version}.apk', destinationFilename: 'roamly.apk', sha256checksum: info.sha256)
          .listen(
        (OtaEvent e) {
          switch (e.status) {
            case OtaStatus.DOWNLOADING:
              progress = (double.tryParse(e.value ?? '') ?? 0) / 100;
            case OtaStatus.INSTALLING:
              progress = null;
              installing = true;
            case OtaStatus.INSTALLATION_DONE:
              progress = null;
              installing = false;
            default:
              progress = null;
              installing = false;
              error = switch (e.status) {
                OtaStatus.PERMISSION_NOT_GRANTED_ERROR => tr('Разрешите Roamly устанавливать приложения (спросит Android)'),
                OtaStatus.CHECKSUM_ERROR => tr('Файл скачался с ошибкой, попробуйте ещё раз'),
                OtaStatus.DOWNLOAD_ERROR => tr('Не скачалось: нет связи'),
                // установщик отказал из-за архитектуры (INSTALL_FAILED_NO_MATCHING_ABIS) — объясняем по-человечески
                _ when (e.value ?? '').toUpperCase().contains('ABI') => abiUnsupportedText(info.version),
                _ => trf('Не получилось обновить: {0}', [e.value ?? e.status.name]),
              };
          }
          notifyListeners();
        },
        onError: (Object err) {
          progress = null;
          error = trf('Не получилось обновить: {0}', [err]);
          notifyListeners();
        },
      );
    } catch (e) {
      progress = null;
      error = trf('Не получилось обновить: {0}', [e]);
      notifyListeners();
    }
  }

  void later() {
    dismissed = true;
    notifyListeners();
  }
}
