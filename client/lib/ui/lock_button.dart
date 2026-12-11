import 'dart:async';
import 'dart:ui';

import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../state/providers.dart';
import 'screens/unlock_screen.dart';

/// Принудительная блокировка (замочек на тулбаре): роняем MK из памяти и
/// накладываем гейт разблокировки ПОВЕРХ текущего окна — стек не пересобирается,
/// контент под маршрутом остаётся на экране и размывается «жёстким блюром»
/// (BackdropFilter в UnlockScreen(overlay:true)) до ввода кредов.
class LockButton extends ConsumerWidget {
  const LockButton({super.key});

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    return IconButton(
      key: const Key('lock-now'),
      icon: const Icon(Icons.lock_outline),
      tooltip: 'Заблокировать',
      onPressed: () {
        final session = ref.read(mkSessionProvider);
        if (session.mk == null) return; // уже заблокировано
        // та же дисциплина, что у автоблокировки (v1.7): микротask даёт
        // синхронной части автосейва редактора отработать до сброса MK
        scheduleMicrotask(session.lockInMemory);
        Navigator.of(context).push(PageRouteBuilder(
          opaque: false, // фон рисуется под нами → BackdropFilter блюрит окно
          transitionDuration: const Duration(milliseconds: 180),
          reverseTransitionDuration: const Duration(milliseconds: 120),
          pageBuilder: (_, __, ___) => const UnlockScreen(overlay: true),
          transitionsBuilder: (_, a, __, c) =>
              FadeTransition(opacity: a, child: c),
        ));
      },
    );
  }
}
