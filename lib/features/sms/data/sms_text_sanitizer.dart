/// Returns a safe short Persian description for an SMS suggestion, or null
/// when the value is empty, too long, contains digits, or mentions secrets.
String? sanitizeSmsDescription(Object? raw) {
  final label = raw is String ? raw.trim() : '';
  if (label.isEmpty || label.runes.length > 60) return null;
  if (!RegExp(r'^[؀-ۿ‌ ]+$').hasMatch(label)) return null;
  if (RegExp(r'[۰-۹٠-٩]|رمز|محرمانه').hasMatch(label)) return null;
  return label;
}
