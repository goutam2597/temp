import 'package:material_ui/material_ui.dart';

/// App-specific colors that Material's scheme has no slot for.
@immutable
class PulseColors extends ThemeExtension<PulseColors> {
  const PulseColors({
    required this.card,
    required this.border,
    required this.muted,
    required this.success,
    required this.warning,
    required this.danger,
  });

  final Color card;
  final Color border;
  final Color muted;
  final Color success;
  final Color warning;
  final Color danger;

  static const dark = PulseColors(
    card: Color(0xFF161922),
    border: Color(0xFF262B37),
    muted: Color(0xFF8B93A7),
    success: Color(0xFF4ADE80),
    warning: Color(0xFFFBBF24),
    danger: Color(0xFFF87171),
  );

  static const light = PulseColors(
    card: Color(0xFFFFFFFF),
    border: Color(0xFFE3E6ED),
    muted: Color(0xFF5F6677),
    success: Color(0xFF16A34A),
    warning: Color(0xFFD97706),
    danger: Color(0xFFDC2626),
  );

  static PulseColors of(BuildContext context) =>
      Theme.of(context).extension<PulseColors>() ?? dark;

  @override
  PulseColors copyWith({
    Color? card,
    Color? border,
    Color? muted,
    Color? success,
    Color? warning,
    Color? danger,
  }) =>
      PulseColors(
        card: card ?? this.card,
        border: border ?? this.border,
        muted: muted ?? this.muted,
        success: success ?? this.success,
        warning: warning ?? this.warning,
        danger: danger ?? this.danger,
      );

  @override
  PulseColors lerp(PulseColors? other, double t) {
    if (other == null) return this;
    return PulseColors(
      card: Color.lerp(card, other.card, t)!,
      border: Color.lerp(border, other.border, t)!,
      muted: Color.lerp(muted, other.muted, t)!,
      success: Color.lerp(success, other.success, t)!,
      warning: Color.lerp(warning, other.warning, t)!,
      danger: Color.lerp(danger, other.danger, t)!,
    );
  }
}

const _accent = Color(0xFF6366F1);

ThemeData buildPulseTheme(Brightness brightness) {
  final dark = brightness == Brightness.dark;
  final pulse = dark ? PulseColors.dark : PulseColors.light;
  final scheme = ColorScheme.fromSeed(seedColor: _accent, brightness: brightness).copyWith(
    primary: dark ? const Color(0xFF818CF8) : _accent,
    onPrimary: Colors.white,
    surface: dark ? const Color(0xFF0E1015) : const Color(0xFFF5F6FA),
    onSurface: dark ? const Color(0xFFECEEF3) : const Color(0xFF12141A),
    outline: pulse.border,
    outlineVariant: pulse.border,
    error: pulse.danger,
  );
  final shape = RoundedRectangleBorder(borderRadius: BorderRadius.circular(10));
  const pad = EdgeInsets.symmetric(horizontal: 16, vertical: 14);

  return ThemeData(
    useMaterial3: true,
    brightness: brightness,
    colorScheme: scheme,
    scaffoldBackgroundColor: scheme.surface,
    fontFamily: 'Segoe UI',
    extensions: [pulse],
    dividerTheme: DividerThemeData(color: pulse.border, thickness: 1, space: 1),
    filledButtonTheme: FilledButtonThemeData(
      style: FilledButton.styleFrom(
        shape: shape,
        padding: pad,
        backgroundColor: _accent,
        foregroundColor: Colors.white,
        textStyle: const TextStyle(fontSize: 14, fontWeight: FontWeight.w600),
      ),
    ),
    outlinedButtonTheme: OutlinedButtonThemeData(
      style: OutlinedButton.styleFrom(
        shape: shape,
        padding: pad,
        foregroundColor: scheme.onSurface,
        side: BorderSide(color: pulse.border),
        textStyle: const TextStyle(fontSize: 14, fontWeight: FontWeight.w600),
      ),
    ),
    popupMenuTheme: PopupMenuThemeData(
      color: pulse.card,
      surfaceTintColor: Colors.transparent,
      shape: RoundedRectangleBorder(
        borderRadius: BorderRadius.circular(10),
        side: BorderSide(color: pulse.border),
      ),
      textStyle: TextStyle(fontSize: 13, color: scheme.onSurface),
    ),
    dialogTheme: DialogThemeData(
      backgroundColor: pulse.card,
      surfaceTintColor: Colors.transparent,
      shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(14)),
    ),
    tooltipTheme: const TooltipThemeData(waitDuration: Duration(milliseconds: 400)),
  );
}
