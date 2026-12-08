import 'package:flutter/material.dart';

/// Shared layout rules for every Melbel screen.
///
/// The app keeps a phone-sized reading column on wide displays while page
/// gutters shrink on compact devices. Screen content should use flexible
/// constraints instead of fixed pixel positions.
abstract final class MelbelMetrics {
  // Home is the visual reference; keep functional layouts (timer, mic,
  // calendar grid) independent from the shared reading and control scale.
  static const double pageTop = 10;
  static const double pageBottom = 20;
  static const double pageTitleSize = 25;
  static const double sectionTitleSize = 18;
  static const double detailTextSize = 14.5;
  static const double iconSize = 20;
  static const double mascotWidth = 112;
  static const double mascotHeight = 102;
  static const double sceneWidth = 220;
  static const double sceneHeight = 140;
  static const double headerHeight = 56;
  static const double headerActionSize = 40;
  static const double cardRadius = 20;
  static const double miniCardRadius = 18;
  static const double buttonRadius = 16;
  static const double inputRadius = 16;
  static const double cardPadding = 13;
  static const double compactPadding = 9;
  static const double itemGap = 9;
  static const double sectionGap = 12;
  static const double primaryButtonHeight = 48;
  static const double rowMinHeight = 52;
  static const double rowBadgeSize = 38;
}

abstract final class MelbelLayout {
  static const double maxContentWidth = 430;

  static double pageGutter(BuildContext context) {
    final width = MediaQuery.sizeOf(context).width;
    if (width < 600) return 16;
    return 20;
  }

  static EdgeInsets pageInsets(
    BuildContext context, {
    double top = MelbelMetrics.pageTop,
    double bottom = MelbelMetrics.pageBottom,
  }) {
    final gutter = pageGutter(context);
    return EdgeInsets.fromLTRB(gutter, top, gutter, bottom);
  }
}
