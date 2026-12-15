import 'package:flutter/material.dart';
import 'responsive_layout.dart';

/// Calm, low-arousal semantic palette designed for ADHD-I (W3C COGA).
///
/// Lavender canvas, cream surfaces and plum text follow the Melbel references.
/// Semantic roles adapt for dark and high contrast modes.
class MelbelColors {
  static bool isDark = false;
  static Color _pick(int day, int night) => Color(isDark ? night : day);

  static const Color kBrandLavender = Color(0xFF7040CB);
  static const Color kOnBrandLavender = Color(0xFFFFFCF6);
  static const Color kBrandLavenderDark = Color(0xFFD0ACF5);
  static const Color kOnBrandLavenderDark = Color(0xFF251C33);
  static const Color kBrandHoney = Color(0xFFD9AE48);
  static const Color kOnBrandHoney = Color(0xFF2B2212);
  static const Color kBrandSage = Color(0xFF3E7A5F);
  static const Color kBrandCoral = Color(0xFFB84A47);

  static Color get kBackground => _pick(0xFFF3E7FC, 0xFF251C33);
  static Color get kSurface => _pick(0xFFFFFCF6, 0xFF35283F);
  static Color get kSurfaceDim => kBackground;
  static Color get kSurfaceBright => kSurfaceContainerHigh;
  static Color get kSurfaceContainerLowest => kBackground;
  static Color get kSurfaceContainerLow => kMutedSurface;
  static Color get kSurfaceContainer => kSurface;
  static Color get kSurfaceContainerHigh => _pick(0xFFFFFCF6, 0xFF43324F);
  static Color get kSurfaceContainerHighest => kSelectedSurface;
  static Color get kOnSurface => _pick(0xFF321344, 0xFFF4F1FA);
  static Color get kOnSurfaceVariant => _pick(0xFF6B5380, 0xFFCBBAD9);
  static Color get kTextPrimary => kOnSurface;
  static Color get kTextSecondary => kOnSurfaceVariant;

  static Color get kPrimary => _pick(0xFF7040CB, 0xFFD0ACF5);
  static Color get kOnPrimary => _pick(0xFFFFFCF6, 0xFF251C33);
  static Color get kPrimaryContainer => kPrimary;
  static Color get kOnPrimaryContainer => kOnPrimary;

  static Color get kSecondary => kPrimary;
  static Color get kOnSecondary => kOnPrimary;
  static Color get kSecondaryContainer => _pick(0xFFE8DAFA, 0xFF49335F);
  static Color get kOnSecondaryContainer => _pick(0xFF321344, 0xFFF4F1FA);
  static Color get kSage => kPrimary;

  static Color get kTertiary => _pick(0xFFD9AE48, 0xFFDDB657);
  static Color get kOnTertiary => kOnBrandHoney;
  static Color get kTertiaryContainer => _pick(0xFFFFF3D4, 0xFF473725);
  static Color get kOnTertiaryContainer => _pick(0xFF3B2E14, 0xFFF5E6C4);
  static Color get kTertiaryFixedDim => kTertiary;
  static Color get kAmber => kTertiary;

  static Color get kOutline => isDark
      ? const Color.fromRGBO(255, 255, 255, 0.08)
      : const Color.fromRGBO(30, 26, 38, 0.06);
  static Color get kOutlineVariant => kOutline;
  static Color get kMutedSurface => _pick(0xFFF2E8FA, 0xFF3A2B48);
  static Color get kSelectedSurface => _pick(0xFFE3CFF8, 0xFF4F365F);
  static Color get kControlOutline => _pick(0xFF9B82B2, 0xFF8F86A3);
  static Color get kShadow => const Color(0xFF000000);

  static Color get kError => _pick(0xFFB84A47, 0xFFDF7F7B);
  static Color get kOnError => _pick(0xFFFFFCF6, 0xFF1A0D0D);
  static Color get kErrorContainer => _pick(0xFFFBECEB, 0xFF382224);
  static Color get kOnErrorContainer => _pick(0xFF4D1E1D, 0xFFFADCD9);
}

@immutable
class MelbelPalette extends ThemeExtension<MelbelPalette> {
  const MelbelPalette({
    required this.background,
    required this.surface,
    required this.elevatedSurface,
    required this.heroSurface,
    required this.mutedSurface,
    required this.selectedSurface,
    required this.onSurface,
    required this.onSurfaceVariant,
    required this.sage,
    required this.onSage,
    required this.sageSoft,
    required this.onSageSoft,
    required this.amber,
    required this.amberSoft,
    required this.onAmberSoft,
    required this.success,
    required this.onSuccess,
    required this.successSoft,
    required this.onSuccessSoft,
    required this.successInk,
    required this.softError,
    required this.onError,
    required this.softErrorSoft,
    required this.onSoftErrorSoft,
    required this.accentInk,
    required this.amberInk,
    required this.errorInk,
    required this.hairline,
    required this.controlOutline,
  });

  final Color background;
  final Color surface;
  final Color elevatedSurface;
  final Color heroSurface;
  final Color mutedSurface;
  final Color selectedSurface;
  final Color onSurface;
  final Color onSurfaceVariant;
  final Color sage;
  final Color onSage;
  final Color sageSoft;
  final Color onSageSoft;
  final Color amber;
  final Color amberSoft;
  final Color onAmberSoft;
  final Color success;
  final Color onSuccess;
  final Color successSoft;
  final Color onSuccessSoft;
  final Color successInk;
  final Color softError;
  final Color onError;
  final Color softErrorSoft;
  final Color onSoftErrorSoft;
  final Color accentInk;
  final Color amberInk;
  final Color errorInk;
  final Color hairline;
  final Color controlOutline;

  static const light = MelbelPalette(
    background: Color(0xFFF3E7FC),
    surface: Color(0xFFFFFCF6),
    elevatedSurface: Color(0xFFFFFCF6),
    heroSurface: Color(0xFFE8DAFA),
    mutedSurface: Color(0xFFF2E8FA),
    selectedSurface: Color(0xFFE3CFF8),
    onSurface: Color(0xFF321344),
    onSurfaceVariant: Color(0xFF6B5380),
    sage: Color(0xFF7040CB),
    onSage: Color(0xFFFFFCF6),
    sageSoft: Color(0xFFE8DAFA),
    onSageSoft: Color(0xFF321344),
    amber: Color(0xFFD9AE48),
    amberSoft: Color(0xFFFFF3D4),
    onAmberSoft: Color(0xFF3B2E14),
    success: Color(0xFF3E7A5F),
    onSuccess: Color(0xFFFFFCF6),
    successSoft: Color(0xFFE8F4EE),
    onSuccessSoft: Color(0xFF1D3B2D),
    successInk: Color(0xFF2F664D),
    softError: Color(0xFFB84A47),
    onError: Color(0xFFFFFCF6),
    softErrorSoft: Color(0xFFFBECEB),
    onSoftErrorSoft: Color(0xFF4D1E1D),
    accentInk: Color(0xFF5A239B),
    amberInk: Color(0xFF7D590E),
    errorInk: Color(0xFF963633),
    hairline: Color(0xFFE6D8F3),
    controlOutline: Color(0xFF9B82B2),
  );

  static const dark = MelbelPalette(
    background: Color(0xFF251C33),
    surface: Color(0xFF35283F),
    elevatedSurface: Color(0xFF43324F),
    heroSurface: Color(0xFF49335F),
    mutedSurface: Color(0xFF3A2B48),
    selectedSurface: Color(0xFF4F365F),
    onSurface: Color(0xFFF4F1FA),
    onSurfaceVariant: Color(0xFFCBBAD9),
    sage: Color(0xFFD0ACF5),
    onSage: Color(0xFF251C33),
    sageSoft: Color(0xFF49335F),
    onSageSoft: Color(0xFFF4F1FA),
    amber: Color(0xFFDDB657),
    amberSoft: Color(0xFF473725),
    onAmberSoft: Color(0xFFF5E6C4),
    success: Color(0xFF7BC4A1),
    onSuccess: Color(0xFF251C33),
    successSoft: Color(0xFF1F332B),
    onSuccessSoft: Color(0xFFDCF3E7),
    successInk: Color(0xFF8BD0AF),
    softError: Color(0xFFDF7F7B),
    onError: Color(0xFF1A0D0D),
    softErrorSoft: Color(0xFF382224),
    onSoftErrorSoft: Color(0xFFFADCD9),
    accentInk: Color(0xFFE4CEFF),
    amberInk: Color(0xFFEBC76D),
    errorInk: Color(0xFFF09B97),
    hairline: Color(0xFF523E66),
    controlOutline: Color(0xFF8F86A3),
  );

  static const lightHighContrast = MelbelPalette(
    background: Color(0xFFF3E7FC),
    surface: Color(0xFFFFFCF6),
    elevatedSurface: Color(0xFFFFFCF6),
    heroSurface: Color(0xFFE8DAFA),
    mutedSurface: Color(0xFFEDE1F5),
    selectedSurface: Color(0xFFE3CFF8),
    onSurface: Color(0xFF321344),
    onSurfaceVariant: Color(0xFF4A4456),
    sage: Color(0xFF5635AD),
    onSage: Color(0xFFFFFCF6),
    sageSoft: Color(0xFFE8DAFA),
    onSageSoft: Color(0xFF321344),
    amber: Color(0xFFD9AE48),
    amberSoft: Color(0xFFFFF2D5),
    onAmberSoft: Color(0xFF3B2E14),
    success: Color(0xFF2E664D),
    onSuccess: Color(0xFFFFFCF6),
    successSoft: Color(0xFFE8F4EE),
    onSuccessSoft: Color(0xFF1D3B2D),
    successInk: Color(0xFF22523D),
    softError: Color(0xFF9B3734),
    onError: Color(0xFFFFFCF6),
    softErrorSoft: Color(0xFFFBECEB),
    onSoftErrorSoft: Color(0xFF4D1E1D),
    accentInk: Color(0xFF492B96),
    amberInk: Color(0xFF664708),
    errorInk: Color(0xFF7D2623),
    hairline: Color(0xFF8F82A6),
    controlOutline: Color(0xFF5C546B),
  );

  static const darkHighContrast = MelbelPalette(
    background: Color(0xFF251C33),
    surface: Color(0xFF35283F),
    elevatedSurface: Color(0xFF43324F),
    heroSurface: Color(0xFF49335F),
    mutedSurface: Color(0xFF3D2D4B),
    selectedSurface: Color(0xFF4F365F),
    onSurface: Color(0xFFF4F1FA),
    onSurfaceVariant: Color(0xFFD6CFE3),
    sage: Color(0xFFE4CEFF),
    onSage: Color(0xFF251C33),
    sageSoft: Color(0xFF49335F),
    onSageSoft: Color(0xFFF4F1FA),
    amber: Color(0xFFE6C36A),
    amberSoft: Color(0xFF594424),
    onAmberSoft: Color(0xFFF5E6C4),
    success: Color(0xFF94D8B7),
    onSuccess: Color(0xFF251C33),
    successSoft: Color(0xFF1F332B),
    onSuccessSoft: Color(0xFFDCF3E7),
    successInk: Color(0xFFA7E3C6),
    softError: Color(0xFFF09B97),
    onError: Color(0xFF1A0D0D),
    softErrorSoft: Color(0xFF382224),
    onSoftErrorSoft: Color(0xFFFADCD9),
    accentInk: Color(0xFFD0C0FA),
    amberInk: Color(0xFFF5D98E),
    errorInk: Color(0xFFF7B8B5),
    hairline: Color(0xFF80749B),
    controlOutline: Color(0xFFB5ACC9),
  );

  static MelbelPalette of(BuildContext context) {
    final theme = Theme.of(context);
    final isDark = theme.brightness == Brightness.dark;
    final highContrast = MediaQuery.maybeHighContrastOf(context) ?? false;
    final ext = theme.extension<MelbelPalette>();
    if (ext != null) {
      if (highContrast && (identical(ext, light) || identical(ext, dark))) {
        return isDark ? darkHighContrast : lightHighContrast;
      }
      return ext;
    }
    if (highContrast) {
      return isDark ? darkHighContrast : lightHighContrast;
    }
    return isDark ? dark : light;
  }

  @override
  MelbelPalette copyWith({
    Color? background,
    Color? surface,
    Color? elevatedSurface,
    Color? heroSurface,
    Color? mutedSurface,
    Color? selectedSurface,
    Color? onSurface,
    Color? onSurfaceVariant,
    Color? sage,
    Color? onSage,
    Color? sageSoft,
    Color? onSageSoft,
    Color? amber,
    Color? amberSoft,
    Color? onAmberSoft,
    Color? success,
    Color? onSuccess,
    Color? successSoft,
    Color? onSuccessSoft,
    Color? successInk,
    Color? softError,
    Color? onError,
    Color? softErrorSoft,
    Color? onSoftErrorSoft,
    Color? accentInk,
    Color? amberInk,
    Color? errorInk,
    Color? hairline,
    Color? controlOutline,
  }) =>
      MelbelPalette(
        background: background ?? this.background,
        surface: surface ?? this.surface,
        elevatedSurface: elevatedSurface ?? this.elevatedSurface,
        heroSurface: heroSurface ?? this.heroSurface,
        mutedSurface: mutedSurface ?? this.mutedSurface,
        selectedSurface: selectedSurface ?? this.selectedSurface,
        onSurface: onSurface ?? this.onSurface,
        onSurfaceVariant: onSurfaceVariant ?? this.onSurfaceVariant,
        sage: sage ?? this.sage,
        onSage: onSage ?? this.onSage,
        sageSoft: sageSoft ?? this.sageSoft,
        onSageSoft: onSageSoft ?? this.onSageSoft,
        amber: amber ?? this.amber,
        amberSoft: amberSoft ?? this.amberSoft,
        onAmberSoft: onAmberSoft ?? this.onAmberSoft,
        success: success ?? this.success,
        onSuccess: onSuccess ?? this.onSuccess,
        successSoft: successSoft ?? this.successSoft,
        onSuccessSoft: onSuccessSoft ?? this.onSuccessSoft,
        successInk: successInk ?? this.successInk,
        softError: softError ?? this.softError,
        onError: onError ?? this.onError,
        softErrorSoft: softErrorSoft ?? this.softErrorSoft,
        onSoftErrorSoft: onSoftErrorSoft ?? this.onSoftErrorSoft,
        accentInk: accentInk ?? this.accentInk,
        amberInk: amberInk ?? this.amberInk,
        errorInk: errorInk ?? this.errorInk,
        hairline: hairline ?? this.hairline,
        controlOutline: controlOutline ?? this.controlOutline,
      );

  @override
  MelbelPalette lerp(ThemeExtension<MelbelPalette>? other, double t) {
    if (other is! MelbelPalette) return this;
    return MelbelPalette(
      background: Color.lerp(background, other.background, t)!,
      surface: Color.lerp(surface, other.surface, t)!,
      elevatedSurface: Color.lerp(elevatedSurface, other.elevatedSurface, t)!,
      heroSurface: Color.lerp(heroSurface, other.heroSurface, t)!,
      mutedSurface: Color.lerp(mutedSurface, other.mutedSurface, t)!,
      selectedSurface: Color.lerp(selectedSurface, other.selectedSurface, t)!,
      onSurface: Color.lerp(onSurface, other.onSurface, t)!,
      onSurfaceVariant:
          Color.lerp(onSurfaceVariant, other.onSurfaceVariant, t)!,
      sage: Color.lerp(sage, other.sage, t)!,
      onSage: Color.lerp(onSage, other.onSage, t)!,
      sageSoft: Color.lerp(sageSoft, other.sageSoft, t)!,
      onSageSoft: Color.lerp(onSageSoft, other.onSageSoft, t)!,
      amber: Color.lerp(amber, other.amber, t)!,
      amberSoft: Color.lerp(amberSoft, other.amberSoft, t)!,
      onAmberSoft: Color.lerp(onAmberSoft, other.onAmberSoft, t)!,
      success: Color.lerp(success, other.success, t)!,
      onSuccess: Color.lerp(onSuccess, other.onSuccess, t)!,
      successSoft: Color.lerp(successSoft, other.successSoft, t)!,
      onSuccessSoft: Color.lerp(onSuccessSoft, other.onSuccessSoft, t)!,
      successInk: Color.lerp(successInk, other.successInk, t)!,
      softError: Color.lerp(softError, other.softError, t)!,
      onError: Color.lerp(onError, other.onError, t)!,
      softErrorSoft: Color.lerp(softErrorSoft, other.softErrorSoft, t)!,
      onSoftErrorSoft: Color.lerp(onSoftErrorSoft, other.onSoftErrorSoft, t)!,
      accentInk: Color.lerp(accentInk, other.accentInk, t)!,
      amberInk: Color.lerp(amberInk, other.amberInk, t)!,
      errorInk: Color.lerp(errorInk, other.errorInk, t)!,
      hairline: Color.lerp(hairline, other.hairline, t)!,
      controlOutline: Color.lerp(controlOutline, other.controlOutline, t)!,
    );
  }
}

extension MelbelContextTheme on BuildContext {
  MelbelPalette get melbel => MelbelPalette.of(this);
}

/// Exact CAT STUDY / DESIGN HANDOFF v1.0 (02.12.2026) color tokens and
/// typography helpers across Day (Ban ngày) and Night (Ban đêm) themes.
class MelbelFinchColors {
  const MelbelFinchColors._();

  static Color bg(bool isDark) =>
      isDark ? const Color(0xFF251C33) : const Color(0xFFF3E7FC);

  static Color wall(bool isDark) =>
      isDark ? const Color(0xFF30213E) : const Color(0xFFEFDEFC);

  static Color surface(bool isDark) =>
      isDark ? const Color(0xFF35283F) : const Color(0xFFFFFCF6);

  static Color text(bool isDark) =>
      isDark ? const Color(0xFFF4EDF9) : const Color(0xFF321344);

  static Color secondary(bool isDark) =>
      isDark ? const Color(0xFFC5B3D6) : const Color(0xFF705582);

  static Color primary(bool isDark) =>
      isDark ? const Color(0xFFD0ACF5) : const Color(0xFF7040CB);

  static Color onPrimary(bool isDark) =>
      isDark ? const Color(0xFF28153D) : const Color(0xFFFFFFFF);

  static Color soft(bool isDark) =>
      isDark ? const Color(0xFF49335F) : const Color(0xFFE8DAFA);

  static Color gold(bool isDark) =>
      isDark ? const Color(0xFFDDB661) : const Color(0xFFF5B923);

  static Color goldSoft(bool isDark) =>
      isDark ? const Color(0xFF594424) : const Color(0xFFFFF0C8);

  static Color onGold(bool isDark) =>
      isDark ? const Color(0xFFFFE09A) : const Color(0xFF7A4B08);

  static Color track(bool isDark) =>
      isDark ? const Color(0xFF241D30) : const Color(0xFFE5DDE9);

  static Color line(bool isDark) =>
      isDark ? const Color(0xFF665174) : const Color(0xFFD4C2E2);

  /// Decorative elevation per Handoff Page 4: offset (0, 2), Gaussian 2px,
  /// opacity 0.10. Suppressed in High-Contrast mode.
  static List<BoxShadow> specShadow({bool highContrast = false}) => highContrast
      ? const []
      : const [
          BoxShadow(
            color: Color(0x1A000000),
            offset: Offset(0, 2),
            blurRadius: 4,
          ),
        ];

  static Color cardSurface(bool isDark) => surface(isDark);

  static Color homeCanvasTop(bool isDark) => bg(isDark);

  static Color homeCanvasBottom(bool isDark) => bg(isDark);

  static Color homeCardLip(bool isDark) => line(isDark);

  static Color homeInk(bool isDark) => text(isDark);

  static Color homeSubInk(bool isDark) => secondary(isDark);

  static Color homeGlassFill(bool isDark) => surface(isDark);

  static Color homeCtaFill(bool isDark) => primary(isDark);

  static Color homeCtaOnFill(bool isDark) => onPrimary(isDark);

  static Color homeCtaLip(bool isDark) =>
      isDark ? const Color(0xFF7E5EA8) : const Color(0xFF542CA6);

  static Color homePlayTileBg(bool isDark) => soft(isDark);

  static Color homePlayTileLip(bool isDark) => line(isDark);

  static Color homePlayTileFg(bool isDark) => primary(isDark);

  static List<Color> accountSky(bool isDark) => [wall(isDark), bg(isDark)];

  static List<Color> calendarSky(bool isDark) => [wall(isDark), bg(isDark)];

  static Color streakSheetBg(bool isDark) => bg(isDark);

  static Color streakCardLip(bool isDark) => line(isDark);

  static Color streakClasp(bool isDark) => gold(isDark);

  static Color streakPortraitBg(bool isDark) => soft(isDark);

  static Color streakSlotBg(bool isDark) => soft(isDark);

  static Color silhouetteColor(bool isDark) =>
      isDark ? const Color(0xFF241D30) : const Color(0xFF321344);

  /// Cycling Lavender & Gold sticker pairs `(background, foreground)`.
  /// Slot 0 (Focus) -> `(soft, primary)`; Slot 1 (Task 1) -> `(goldSoft, onGold)`;
  /// Slot 2 (Task 2) -> `(soft, primary)`.
  static (Color bg, Color fg) stickerPair(int index, {required bool isDark}) {
    final slot = index.abs() % 2;
    return slot == 0
        ? (soft(isDark), primary(isDark))
        : (goldSoft(isDark), onGold(isDark));
  }
}

class MelbelTheme {
  static ThemeData get currentTheme =>
      themeFor(isDark: MelbelColors.isDark, highContrast: false);

  static ThemeData themeFor({
    required bool isDark,
    bool highContrast = false,
  }) {
    final dark = isDark;
    final palette = highContrast
        ? (dark
            ? MelbelPalette.darkHighContrast
            : MelbelPalette.lightHighContrast)
        : (dark ? MelbelPalette.dark : MelbelPalette.light);
    final brightness = dark ? Brightness.dark : Brightness.light;
    final baseTextTheme =
        (dark ? ThemeData.dark() : ThemeData.light()).textTheme.apply(
              fontFamily: 'Be Vietnam Pro',
              bodyColor: palette.onSurface,
              displayColor: palette.onSurface,
            );

    final textTheme = baseTextTheme.copyWith(
      headlineMedium: baseTextTheme.headlineMedium?.copyWith(
        fontSize: 28,
        fontWeight: FontWeight.w700,
        letterSpacing: -0.35,
        height: 1.25,
      ),
      headlineSmall: baseTextTheme.headlineSmall?.copyWith(
        fontSize: MelbelMetrics.pageTitleSize,
        fontWeight: FontWeight.w800,
        letterSpacing: -0.35,
        height: 1.25,
      ),
      titleLarge: baseTextTheme.titleLarge?.copyWith(
        fontSize: 20.5,
        fontWeight: FontWeight.w800,
        letterSpacing: -0.25,
        height: 1.28,
      ),
      titleMedium: baseTextTheme.titleMedium?.copyWith(
        fontSize: MelbelMetrics.sectionTitleSize,
        fontWeight: FontWeight.w700,
        height: 1.32,
      ),
      titleSmall: baseTextTheme.titleSmall?.copyWith(
        fontSize: 16.5,
        fontWeight: FontWeight.w700,
        height: 1.32,
      ),
      bodyLarge: baseTextTheme.bodyLarge?.copyWith(
        fontSize: 17,
        height: 1.5,
        fontWeight: FontWeight.w500,
      ),
      bodyMedium: baseTextTheme.bodyMedium?.copyWith(
        fontSize: 16,
        height: 1.5,
        fontWeight: FontWeight.w500,
      ),
      bodySmall: baseTextTheme.bodySmall?.copyWith(
        fontSize: MelbelMetrics.detailTextSize,
        height: 1.5,
        fontWeight: FontWeight.w400,
        color: palette.onSurfaceVariant,
      ),
      labelLarge: baseTextTheme.labelLarge?.copyWith(
        fontSize: 15.5,
        fontWeight: FontWeight.w700,
        letterSpacing: 0.1,
      ),
      labelMedium: baseTextTheme.labelMedium?.copyWith(
        fontSize: 14,
        height: 1.3,
        fontWeight: FontWeight.w700,
        letterSpacing: 0.25,
        color: palette.onSurfaceVariant,
      ),
      labelSmall: baseTextTheme.labelSmall?.copyWith(
        fontSize: 13,
        height: 1.32,
        fontWeight: FontWeight.w600,
        color: palette.onSurfaceVariant,
      ),
    );

    final colorScheme = ColorScheme(
      brightness: brightness,
      surface: palette.surface,
      onSurface: palette.onSurface,
      onSurfaceVariant: palette.onSurfaceVariant,
      primary: palette.sage,
      onPrimary: palette.onSage,
      primaryContainer: palette.sageSoft,
      onPrimaryContainer: palette.onSageSoft,
      secondary: palette.sage,
      onSecondary: palette.onSage,
      secondaryContainer: palette.sageSoft,
      onSecondaryContainer: palette.onSageSoft,
      tertiary: palette.amber,
      onTertiary: MelbelColors.kOnTertiary,
      tertiaryContainer: palette.amberSoft,
      onTertiaryContainer: palette.onAmberSoft,
      error: palette.softError,
      onError: palette.onError,
      errorContainer: palette.softErrorSoft,
      onErrorContainer: palette.onSoftErrorSoft,
      surfaceContainerLowest: palette.background,
      surfaceContainerLow: palette.mutedSurface,
      surfaceContainer: palette.surface,
      surfaceContainerHigh: palette.elevatedSurface,
      surfaceContainerHighest: palette.selectedSurface,
      outline: palette.controlOutline,
      outlineVariant: palette.hairline,
      surfaceTint: Colors.transparent,
      inverseSurface: palette.onSurface,
      onInverseSurface: palette.surface,
      inversePrimary: palette.sage,
    );

    return ThemeData(
      useMaterial3: true,
      fontFamily: 'Be Vietnam Pro',
      brightness: brightness,
      scaffoldBackgroundColor: palette.background,
      canvasColor: palette.surface,
      splashFactory: InkRipple.splashFactory,
      splashColor: palette.sage.withValues(alpha: dark ? 0.14 : 0.10),
      highlightColor: palette.sage.withValues(alpha: dark ? 0.08 : 0.05),
      focusColor: palette.sage.withValues(alpha: 0.18),
      disabledColor: palette.controlOutline.withValues(alpha: 0.6),
      colorScheme: colorScheme,
      extensions: [palette],
      textTheme: textTheme,
      tooltipTheme: TooltipThemeData(
        padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 8),
        decoration: BoxDecoration(
          color: dark ? palette.elevatedSurface : palette.onSurface,
          borderRadius: BorderRadius.circular(12),
          border: highContrast
              ? Border.all(color: palette.controlOutline, width: 1)
              : null,
        ),
        textStyle: textTheme.labelSmall?.copyWith(
          color: dark ? palette.onSurface : palette.surface,
          fontWeight: FontWeight.w600,
        ),
      ),
      dialogTheme: DialogThemeData(
        backgroundColor: palette.elevatedSurface,
        surfaceTintColor: Colors.transparent,
        shape: RoundedRectangleBorder(
          borderRadius: BorderRadius.circular(24),
        ),
      ),
      datePickerTheme: DatePickerThemeData(
        backgroundColor: palette.elevatedSurface,
        surfaceTintColor: Colors.transparent,
        shape: RoundedRectangleBorder(
          borderRadius: BorderRadius.circular(24),
        ),
        headerHeadlineStyle: textTheme.headlineSmall?.copyWith(
          fontSize: 24,
          height: 1.2,
        ),
        headerHelpStyle: textTheme.labelMedium?.copyWith(
          fontSize: 13,
          height: 1.2,
        ),
        weekdayStyle: textTheme.labelMedium?.copyWith(
          fontSize: 12.5,
          height: 1.15,
        ),
        dayStyle: textTheme.bodyMedium?.copyWith(
          fontSize: 13.5,
          height: 1.15,
        ),
        yearStyle: textTheme.bodyMedium?.copyWith(
          fontSize: 14.5,
          height: 1.2,
        ),
      ),
      dividerTheme: DividerThemeData(
        color: palette.hairline,
        thickness: 1,
        space: 1,
      ),
      progressIndicatorTheme: ProgressIndicatorThemeData(
        color: palette.sage,
        linearTrackColor: palette.selectedSurface,
        circularTrackColor: palette.selectedSurface,
      ),
      inputDecorationTheme: InputDecorationTheme(
        filled: true,
        fillColor: palette.mutedSurface,
        contentPadding: const EdgeInsets.symmetric(
          horizontal: MelbelMetrics.cardPadding,
          vertical: MelbelMetrics.compactPadding,
        ),
        border: OutlineInputBorder(
          borderRadius: BorderRadius.circular(MelbelMetrics.inputRadius),
          borderSide: highContrast
              ? BorderSide(color: palette.controlOutline, width: 1.2)
              : BorderSide.none,
        ),
        enabledBorder: OutlineInputBorder(
          borderRadius: BorderRadius.circular(MelbelMetrics.inputRadius),
          borderSide: highContrast
              ? BorderSide(color: palette.controlOutline, width: 1.2)
              : BorderSide.none,
        ),
        focusedBorder: OutlineInputBorder(
          borderRadius: BorderRadius.circular(MelbelMetrics.inputRadius),
          borderSide: BorderSide(color: palette.sage, width: 1.8),
        ),
        errorBorder: OutlineInputBorder(
          borderRadius: BorderRadius.circular(MelbelMetrics.inputRadius),
          borderSide: BorderSide(color: palette.softError, width: 1.5),
        ),
        labelStyle: textTheme.bodyMedium?.copyWith(
          color: palette.onSurfaceVariant,
        ),
        floatingLabelStyle: textTheme.labelLarge?.copyWith(
          fontSize: 12.5,
          fontWeight: FontWeight.w600,
          color: palette.onSurfaceVariant,
        ),
        hintStyle: textTheme.bodyMedium?.copyWith(
          color: palette.onSurfaceVariant,
        ),
      ),
      chipTheme: ChipThemeData(
        backgroundColor: palette.mutedSurface,
        selectedColor: palette.sageSoft,
        disabledColor: palette.mutedSurface.withValues(alpha: 0.5),
        side: highContrast
            ? BorderSide(color: palette.controlOutline, width: 1.2)
            : BorderSide.none,
        shape: const StadiumBorder(),
        labelStyle: textTheme.labelMedium?.copyWith(
          fontSize: 13,
          fontWeight: FontWeight.w600,
          color: palette.onSurface,
        ),
        secondaryLabelStyle: textTheme.labelMedium?.copyWith(
          fontSize: 13,
          fontWeight: FontWeight.w700,
          color: palette.onSageSoft,
        ),
        checkmarkColor: palette.onSageSoft,
        padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 6),
      ),
      snackBarTheme: SnackBarThemeData(
        behavior: SnackBarBehavior.floating,
        backgroundColor: dark ? palette.selectedSurface : palette.onSurface,
        contentTextStyle: textTheme.bodyMedium?.copyWith(
          color: dark ? palette.onSurface : palette.surface,
        ),
        actionTextColor: palette.amber,
        closeIconColor: dark ? palette.onSurface : palette.surface,
        insetPadding: const EdgeInsets.fromLTRB(16, 0, 16, 12),
        shape: RoundedRectangleBorder(
          borderRadius: BorderRadius.circular(18),
        ),
        elevation: 2,
      ),
      bottomSheetTheme: BottomSheetThemeData(
        backgroundColor: dark
            ? const Color(0xFF2B2139)
            : const Color(0xFFFEFAF7),
        surfaceTintColor: Colors.transparent,
        dragHandleColor: palette.controlOutline.withValues(alpha: 0.55),
        shape: const RoundedRectangleBorder(
          borderRadius: BorderRadius.vertical(top: Radius.circular(25)),
        ),
      ),
      appBarTheme: AppBarTheme(
        backgroundColor: palette.background,
        foregroundColor: palette.onSurface,
        elevation: 0,
        scrolledUnderElevation: 0,
        centerTitle: false,
        titleTextStyle: textTheme.titleLarge?.copyWith(
          color: palette.onSurface,
        ),
      ),
      elevatedButtonTheme: ElevatedButtonThemeData(
        style: ElevatedButton.styleFrom(
          backgroundColor: palette.sage,
          foregroundColor: palette.onSage,
          minimumSize: const Size.fromHeight(56),
          elevation: 0,
          shape: const StadiumBorder(),
          textStyle: textTheme.titleMedium?.copyWith(
            fontWeight: FontWeight.w700,
          ),
        ),
      ),
      outlinedButtonTheme: OutlinedButtonThemeData(
        style: OutlinedButton.styleFrom(
          backgroundColor: palette.surface,
          foregroundColor: palette.onSurface,
          minimumSize: const Size(48, 48),
          side: highContrast
              ? BorderSide(color: palette.controlOutline, width: 1.5)
              : BorderSide.none,
          shape: RoundedRectangleBorder(
            borderRadius: BorderRadius.circular(20),
          ),
          textStyle: textTheme.labelLarge?.copyWith(
            fontWeight: FontWeight.w700,
          ),
        ),
      ),
      textButtonTheme: TextButtonThemeData(
        style: TextButton.styleFrom(
          foregroundColor: palette.accentInk,
          minimumSize: const Size(48, 48),
          padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 10),
          shape: RoundedRectangleBorder(
            borderRadius: BorderRadius.circular(12),
          ),
          textStyle: textTheme.labelLarge,
        ),
      ),
      iconButtonTheme: IconButtonThemeData(
        style: IconButton.styleFrom(
          minimumSize: const Size(48, 48),
          tapTargetSize: MaterialTapTargetSize.padded,
          shape: const CircleBorder(),
        ),
      ),
      pageTransitionsTheme: const PageTransitionsTheme(
        builders: {
          TargetPlatform.android: MelbelFlowPageTransitionsBuilder(),
          TargetPlatform.iOS: MelbelFlowPageTransitionsBuilder(),
          TargetPlatform.windows: MelbelFlowPageTransitionsBuilder(),
          TargetPlatform.linux: MelbelFlowPageTransitionsBuilder(),
          TargetPlatform.macOS: MelbelFlowPageTransitionsBuilder(),
        },
      ),
    );
  }
}

/// GPU-composited horizontal flow transition (`FadeTransition` + subtle
/// parallax `SlideTransition`) that stays at 60 FPS and respects reduced motion.
class MelbelFlowPageTransitionsBuilder extends PageTransitionsBuilder {
  const MelbelFlowPageTransitionsBuilder();

  static final Animatable<Offset> _primarySlide = Tween<Offset>(
    begin: const Offset(0.06, 0),
    end: Offset.zero,
  ).chain(CurveTween(curve: Curves.easeOutCubic));

  static final Animatable<Offset> _secondarySlide = Tween<Offset>(
    begin: Offset.zero,
    end: const Offset(-0.025, 0),
  ).chain(CurveTween(curve: Curves.easeOutCubic));

  static final Animatable<double> _primaryFade = Tween<double>(
    begin: 0.0,
    end: 1.0,
  ).chain(CurveTween(curve: Curves.easeOutCubic));

  @override
  Widget buildTransitions<T>(
    PageRoute<T> route,
    BuildContext context,
    Animation<double> animation,
    Animation<double> secondaryAnimation,
    Widget child,
  ) {
    if (MediaQuery.disableAnimationsOf(context)) return child;

    return RepaintBoundary(
      child: SlideTransition(
        position: secondaryAnimation.drive(_secondarySlide),
        child: SlideTransition(
          position: animation.drive(_primarySlide),
          child: FadeTransition(
            opacity: animation.drive(_primaryFade),
            child: child,
          ),
        ),
      ),
    );
  }
}
