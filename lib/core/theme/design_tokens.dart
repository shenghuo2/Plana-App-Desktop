import 'dart:math' as math;

import 'package:flutter/material.dart';

/// Unified spacing ladder aligned to a 4px grid.
abstract final class AppSpacing {
  static const double xs = 4;
  static const double sm = 8;
  static const double md = 12;
  static const double lg = 16;
  static const double xl = 20;
  static const double xxl = 24;
}

/// Unified corner-radius ladder with concentric inner-radius calculation.
abstract final class AppRadius {
  static const double xs = 4;
  static const double sm = 6;
  static const double control = 8;
  static const double input = 10;
  static const double md = 12;
  static const double lg = 16;
  static const double xl = 20;
  static const double dialog = 22;
  static const double pill = 28;

  /// Returns an optically concentric inner radius (`max(min, outer - padding)`).
  static double inner(double outer, double padding, {double min = sm}) =>
      math.max(min, outer - padding);

  static BorderRadius innerBorder(
    double outer,
    double padding, {
    double min = sm,
  }) => BorderRadius.circular(inner(outer, padding, min: min));
}

/// Explicit height tokens for adjacent desktop controls (Button / Input / Select).
abstract final class AppControlHeight {
  static const double compact = 32;
  static const double regular = 36;
  static const double large = 40;
}

/// Typographic measure and helper utilities.
abstract final class AppTypography {
  /// ~65ch line measure cap for multi-line prose inside dialogs, tips, and sheets.
  static const double proseMaxWidth = 640;
}

/// Returns [style] with `tabular-nums` enabled so counters and timings never jitter.
TextStyle tabular(TextStyle style) =>
    style.copyWith(fontFeatures: const [FontFeature.tabularFigures()]);

extension TextStyleTokensX on TextStyle {
  /// Enables `FontFeature.tabularFigures()` for dynamic numbers, bytes, and timestamps.
  TextStyle get tabularNums =>
      copyWith(fontFeatures: const [FontFeature.tabularFigures()]);

  /// Tightens tracking slightly (`-0.02em`) for larger titles and display headings.
  TextStyle get tightHeading =>
      copyWith(letterSpacing: -0.02 * (fontSize ?? 18));
}

/// Elevation, surface-luminance stepping, and hairline border helpers.
///
/// In dark mode, floating surfaces step up in surface luminance and use a
/// crisp `rgba(255, 255, 255, 0.07)` inner highlight border rather than heavy drop
/// shadows. Note that in standard dark mode `surfaceContainerLowest` is darker
/// than `surfaceContainerLow`, whereas `surfaceContainerHigh` is brighter;
/// in Float dark mode, `surfaceContainerLow` (card) is brighter than `surface`.
abstract final class AppElevation {
  static const Color darkHairline = Color(0x12FFFFFF);

  static Color surfaceFill(
    ColorScheme scheme,
    Brightness brightness, {
    bool float = false,
  }) {
    if (brightness != Brightness.dark) return scheme.surfaceContainerLowest;
    return float
        ? Color.alphaBlend(const Color(0x0AFFFFFF), scheme.surfaceContainerLow)
        : scheme.surfaceContainerHigh;
  }

  static Color surfaceBorder(
    ColorScheme scheme,
    Brightness brightness, {
    Color? skinEdge,
  }) {
    if (brightness == Brightness.dark) {
      return skinEdge == null
          ? darkHairline
          : Color.alphaBlend(darkHairline, skinEdge);
    }
    return skinEdge ?? scheme.outlineVariant.withValues(alpha: .72);
  }

  static double overlayElevation(
    BuildContext context, {
    double light = 4,
    double dark = 1,
  }) => Theme.of(context).brightness == Brightness.dark ? dark : light;

  static Color shadowColor(
    BuildContext context, {
    double lightAlpha = 0.10,
    double darkAlpha = 0.18,
  }) => Colors.black.withValues(
    alpha: Theme.of(context).brightness == Brightness.dark
        ? darkAlpha
        : lightAlpha,
  );

  static List<BoxShadow> ambientShadow(
    BuildContext context, {
    double blur = 10,
    double y = 3,
  }) {
    if (Theme.of(context).brightness == Brightness.dark) return const [];
    return [
      BoxShadow(
        color: const Color(0x14000000),
        blurRadius: blur,
        offset: Offset(0, y),
      ),
    ];
  }
}
