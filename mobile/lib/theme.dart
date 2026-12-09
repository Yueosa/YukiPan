import 'package:flutter/material.dart';

/// YukiPan 暖纸墨韵设计系统：宣纸底、徽墨字、朱红点缀、柔和细线。
class YukiColors {
  static const paper = Color(0xFFF3EFE7);
  static const paperRaised = Color(0xFFFAF7F0);
  static const ink = Color(0xFF181712);
  static const red = Color(0xFFE43C4A);
  static const blue = Color(0xFF3453F4);
  static const soft = Color(0xFFD7D0C3);
  static const softer = Color(0xFFE6E0D3);
  static const muted = Color(0xFF777064);
}

ThemeData buildYukiTheme() {
  final scheme = ColorScheme.fromSeed(
    seedColor: YukiColors.red,
    brightness: Brightness.light,
    primary: YukiColors.ink,
    onPrimary: YukiColors.paper,
    secondary: YukiColors.red,
    onSecondary: Colors.white,
    surface: YukiColors.paperRaised,
    onSurface: YukiColors.ink,
    error: YukiColors.red,
  );

  return ThemeData(
    useMaterial3: true,
    colorScheme: scheme,
    scaffoldBackgroundColor: YukiColors.paper,
    appBarTheme: const AppBarTheme(
      backgroundColor: YukiColors.paper,
      foregroundColor: YukiColors.ink,
      elevation: 0,
      scrolledUnderElevation: 0,
      centerTitle: false,
      titleSpacing: 16,
      toolbarHeight: 56,
      titleTextStyle: TextStyle(
        color: YukiColors.ink,
        fontSize: 19,
        fontWeight: FontWeight.w800,
        letterSpacing: -0.35,
      ),
      shape: Border(
        bottom: BorderSide(color: YukiColors.softer, width: 1),
      ),
    ),
    cardTheme: CardThemeData(
      color: YukiColors.paperRaised,
      elevation: 0,
      margin: EdgeInsets.zero,
      shape: RoundedRectangleBorder(
        borderRadius: BorderRadius.circular(12),
        side: const BorderSide(color: YukiColors.soft, width: 1),
      ),
    ),
    chipTheme: ChipThemeData(
      backgroundColor: YukiColors.paperRaised,
      selectedColor: YukiColors.ink,
      secondarySelectedColor: YukiColors.ink,
      labelStyle: const TextStyle(fontSize: 12.5, color: YukiColors.ink),
      secondaryLabelStyle: const TextStyle(fontSize: 12.5, color: YukiColors.paper),
      side: const BorderSide(color: YukiColors.soft),
      shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(999)),
      padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 2),
      showCheckmark: false,
    ),
    navigationBarTheme: NavigationBarThemeData(
      height: 64,
      backgroundColor: YukiColors.paperRaised,
      surfaceTintColor: Colors.transparent,
      indicatorColor: YukiColors.red.withValues(alpha: 0.13),
      indicatorShape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(14)),
      labelTextStyle: WidgetStateProperty.resolveWith((states) {
        final selected = states.contains(WidgetState.selected);
        return TextStyle(
          fontSize: 11.5,
          fontWeight: selected ? FontWeight.w700 : FontWeight.w500,
          color: selected ? YukiColors.ink : YukiColors.muted,
        );
      }),
      iconTheme: WidgetStateProperty.resolveWith((states) {
        final selected = states.contains(WidgetState.selected);
        return IconThemeData(
          color: selected ? YukiColors.red : YukiColors.muted,
          size: 22,
        );
      }),
    ),
    segmentedButtonTheme: SegmentedButtonThemeData(
      style: ButtonStyle(
        backgroundColor: WidgetStateProperty.resolveWith((states) =>
            states.contains(WidgetState.selected) ? YukiColors.ink : YukiColors.paperRaised),
        foregroundColor: WidgetStateProperty.resolveWith((states) =>
            states.contains(WidgetState.selected) ? YukiColors.paper : YukiColors.muted),
        side: WidgetStateProperty.all(const BorderSide(color: YukiColors.soft)),
        shape: WidgetStateProperty.all(
          RoundedRectangleBorder(borderRadius: BorderRadius.circular(10)),
        ),
        visualDensity: VisualDensity.compact,
      ),
    ),
    inputDecorationTheme: InputDecorationTheme(
      filled: true,
      fillColor: YukiColors.paperRaised,
      contentPadding: const EdgeInsets.symmetric(horizontal: 12, vertical: 11),
      border: OutlineInputBorder(
        borderRadius: BorderRadius.circular(10),
        borderSide: const BorderSide(color: YukiColors.soft),
      ),
      enabledBorder: OutlineInputBorder(
        borderRadius: BorderRadius.circular(10),
        borderSide: const BorderSide(color: YukiColors.soft),
      ),
      focusedBorder: OutlineInputBorder(
        borderRadius: BorderRadius.circular(10),
        borderSide: const BorderSide(color: YukiColors.ink, width: 1.4),
      ),
      hintStyle: const TextStyle(color: YukiColors.muted, fontSize: 13.5),
    ),
    filledButtonTheme: FilledButtonThemeData(
      style: FilledButton.styleFrom(
        backgroundColor: YukiColors.ink,
        foregroundColor: YukiColors.paper,
        shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(10)),
        padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 11),
      ),
    ),
    outlinedButtonTheme: OutlinedButtonThemeData(
      style: OutlinedButton.styleFrom(
        foregroundColor: YukiColors.ink,
        side: const BorderSide(color: YukiColors.soft),
        backgroundColor: YukiColors.paperRaised,
        shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(10)),
        padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 10),
      ),
    ),
    dividerTheme: const DividerThemeData(
      color: YukiColors.softer,
      thickness: 1,
      space: 1,
    ),
    snackBarTheme: const SnackBarThemeData(
      backgroundColor: YukiColors.ink,
      contentTextStyle: TextStyle(color: YukiColors.paper, fontSize: 13.5),
      behavior: SnackBarBehavior.floating,
    ),
  );
}

/// 顶部紧凑圆形/胶囊功能按钮容器，统一 AppBar 视觉质感。
class YukiHeaderAction extends StatelessWidget {
  final IconData icon;
  final String tooltip;
  final VoidCallback onPressed;
  final bool active;
  final int badgeCount;

  const YukiHeaderAction({
    super.key,
    required this.icon,
    required this.tooltip,
    required this.onPressed,
    this.active = false,
    this.badgeCount = 0,
  });

  @override
  Widget build(BuildContext context) {
    return Padding(
      padding: const EdgeInsets.only(right: 6),
      child: Tooltip(
        message: tooltip,
        child: InkWell(
          onTap: onPressed,
          borderRadius: BorderRadius.circular(10),
          child: Container(
            width: 36,
            height: 36,
            decoration: BoxDecoration(
              color: active ? YukiColors.ink : YukiColors.paperRaised,
              borderRadius: BorderRadius.circular(10),
              border: Border.all(
                color: active ? YukiColors.ink : YukiColors.soft,
              ),
            ),
            child: Center(
              child: Badge(
                isLabelVisible: badgeCount > 0,
                backgroundColor: YukiColors.red,
                label: Text('$badgeCount', style: const TextStyle(fontSize: 10)),
                child: Icon(
                  icon,
                  size: 19,
                  color: active ? YukiColors.paper : YukiColors.ink,
                ),
              ),
            ),
          ),
        ),
      ),
    );
  }
}
