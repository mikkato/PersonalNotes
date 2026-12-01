import 'package:flutter/material.dart';

/// M3 theme per docs/UI_ANDROID_BEST_PRACTICES.md §1.4 token table (FROZEN).
/// Single seed 0xFF2F6FED; AMOLED = dark scheme with surface roles replaced by
/// near-black containers, elevation shadows off (lightness carries elevation).
abstract final class AppTheme {
  static const Color seed = Color(0xFF2F6FED); // = --accent, ThemeSeed FROZEN

  // §1.4 light/dark/AMOLED values
  static const _canvasLight = Color(0xFFF7F7F5);
  static const _canvasDark = Color(0xFF17171A);
  static const _canvasAmoled = Color(0xFF000000);

  static ThemeData light() {
    final scheme =
        ColorScheme.fromSeed(seedColor: seed).copyWith(
      primary: const Color(0xFF2F6FED),
      // MINOR (UX-8): contrast tokens bumped per UI_ANDROID_BEST_PRACTICES
      // re-audit — onSurfaceVariant ≥4.5:1 on canvas, error AA in light.
      error: const Color(0xFFC93B3B),
      onSurface: const Color(0xFF1C1C1E),
      onSurfaceVariant: const Color(0xFF6E6E73),
      outlineVariant: const Color(0xFFC9C9C6),
      surfaceContainerLow: const Color(0xFFFFFFFF),
      surfaceContainerHigh: const Color(0xFFFFFFFF),
    );
    return ThemeData(
      useMaterial3: true,
      colorScheme: scheme,
      scaffoldBackgroundColor: _canvasLight,
      // UI/UX Pro Max рой (v1.8.2): elevation-6 surfaceTint overlay сдвигал
      // фон диалогов к #EBEDF3 и ронял «Отмена» (primary) до 3.89:1 — flat
      // диалоги, как в AMOLED-схеме.
      dialogTheme: const DialogThemeData(
        elevation: 0,
        surfaceTintColor: Colors.transparent,
      ),
    );
  }

  static ThemeData dark() {
    final scheme =
        ColorScheme.fromSeed(seedColor: seed, brightness: Brightness.dark)
            .copyWith(
      primary: const Color(0xFF5B8DEF),
      error: const Color(0xFFE06C6C),
      onSurface: const Color(0xFFE6E6E9), // text cap — never #FFFFFF
      // UI/UX Pro Max рой (v1.8.1): secondary text must clear 4.5:1 on the
      // *containers* (#1E1E22/#26262B), not just the canvas.
      onSurfaceVariant: const Color(0xFF8A8A93),
      outlineVariant: const Color(0xFF2E2E34),
      // UI/UX Pro Max рой (v1.8.2): seed-derived onPrimary #172E60 на
      // primary #5B8DEF = 4.07:1 (<4.5 AA) — текст FilledButton в тёмной
      // теме. #0B1C44 даёт 5.14:1.
      onPrimary: const Color(0xFF0B1C44),
      surfaceContainerLow: const Color(0xFF1E1E22),
      surfaceContainerHigh: const Color(0xFF26262B),
    );
    return ThemeData(
      useMaterial3: true,
      colorScheme: scheme,
      scaffoldBackgroundColor: _canvasDark,
      // см. light(): flat-диалоги без tint (иначе «Отмена» 3.66:1)
      dialogTheme: const DialogThemeData(
        elevation: 0,
        surfaceTintColor: Colors.transparent,
      ),
    );
  }

  /// AMOLED: #000 canvas, containers step up in lightness, no tint/shadows
  /// (surfaceTintColor transparent, card elevation 0) — brief §1.4/§6.7.
  static ThemeData amoled() {
    final scheme = dark().colorScheme.copyWith(
      onSurface: const Color(0xFFDEDEE2),
      // UI/UX Pro Max рой: #6B6B73 was 3.4–4.0:1 on #0C0C0E/#161619 —
      // below AA for 12sp meta text everywhere. #8A8A93 ≥5:1 on both.
      onSurfaceVariant: const Color(0xFF8A8A93),
      outlineVariant: const Color(0xFF212126),
      surfaceContainerLow: const Color(0xFF0C0C0E),
      surfaceContainerHigh: const Color(0xFF161619),
      surface: const Color(0xFF000000),
      surfaceContainer: const Color(0xFF000000),
      surfaceContainerHighest: const Color(0xFF161619),
    );
    return ThemeData(
      useMaterial3: true,
      colorScheme: scheme,
      scaffoldBackgroundColor: _canvasAmoled,
      // elevation must read as lightness, not drop-shadows/tint on OLED
      appBarTheme: AppBarTheme(
        backgroundColor: const Color(0xFF0C0C0E),
        surfaceTintColor: Colors.transparent,
        scrolledUnderElevation: 0,
      ),
      cardTheme: const CardThemeData(
        elevation: 0,
        surfaceTintColor: Colors.transparent,
        shadowColor: Colors.transparent,
      ),
      dialogTheme: const DialogThemeData(
        surfaceTintColor: Colors.transparent,
        elevation: 0,
        backgroundColor: Color(0xFF0C0C0E),
      ),
      bottomSheetTheme: const BottomSheetThemeData(
        surfaceTintColor: Colors.transparent,
        backgroundColor: Color(0xFF0C0C0E),
      ),
      snackBarTheme: const SnackBarThemeData(
        backgroundColor: Color(0xFF161619),
        actionTextColor: Color(0xFF5B8DEF),
      ),
    );
  }
}
