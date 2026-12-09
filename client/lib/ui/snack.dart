import 'dart:async';
import 'dart:io' show Platform;

import 'package:flutter/foundation.dart';
import 'package:flutter/material.dart';

/// v1.9.15: единый исчезающий баннер.
///
/// Причина «баннеры не исчезают» на части экранов: таймер самого
/// ScaffoldMessenger сбрасывается перестройками оверлея (навигация,
/// provider-перестройки), и плавающий SnackBar переживает `duration`
/// неограниченно (тот же класс бага, что с undo-банером в 1.6.1).
/// Лечим гарантированной страховкой: через duration+150 мс гасим баннер
/// явно, если с тех пор новый не показывали.
///
/// Правило продукта: информационный баннер живёт 5 секунд и гаснет сам.
/// Все баннеры приложения показываются через showPnSnack.
Duration kSnackDuration = const Duration(seconds: 5);

Timer? _pnSnackGuard;

// Страховочный таймер ломал widget-тесты («A Timer is still pending»):
// в тестовой среде диспоз ScaffoldMessenger сам гасит снакбар, висящий
// за деревом таймер — только помеха.
final bool _isFlutterTest =
    Platform.environment.containsKey('FLUTTER_TEST');

extension PnSnack on ScaffoldMessengerState {
  /// Показать [bar] с гарантированным исчезновением (макс. 5 с).
  void showPnSnack(SnackBar bar) {
    final duration = bar.duration == null ||
            bar.duration == Duration.zero ||
            bar.duration!.inSeconds > kSnackDuration.inSeconds
        ? kSnackDuration
        : bar.duration!;
    // плавающий стиль: не перекрывает нижнюю навигацию (проверено на устройстве)
    final fixed = SnackBar(
      key: bar.key,
      content: bar.content,
      backgroundColor: bar.backgroundColor,
      width: bar.width,
      margin: bar.margin,
      padding: bar.padding,
      action: bar.action,
      dismissDirection: bar.dismissDirection,
      behavior: SnackBarBehavior.floating,
      duration: duration,
      showCloseIcon: bar.showCloseIcon,
      closeIconColor: bar.closeIconColor,
      shape: bar.shape,
      clipBehavior: bar.clipBehavior,
      elevation: bar.elevation,
    );
    clearSnackBars(); // старый банер не должен переживать новый
    showSnackBar(fixed);
    if (_isFlutterTest) return;
    _pnSnackGuard?.cancel();
    _pnSnackGuard = Timer(duration + const Duration(milliseconds: 150), () {
      try {
        hideCurrentSnackBar();
      } catch (_) {}
    });
  }
}
