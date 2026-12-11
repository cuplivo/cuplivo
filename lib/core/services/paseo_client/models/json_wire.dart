/// Tolerant readers for Paseo wire JSON.
///
/// Wire schemas (`ref/paseo/packages/protocol/src/messages.ts`) are validated
/// strictly by the daemon's zod layer, but the client parses defensively:
/// a missing or mistyped field falls back to a neutral default (empty string,
/// 0, false, empty list) instead of throwing or guessing a value. Unknown
/// variants are the caller's concern (see `timeline_item.dart`).
///
/// Pure Dart: no Flutter import, so this layer runs in tests and isolates.

library;

String wireString(Object? v) => v is String ? v : '';

String? wireStringOrNull(Object? v) => v is String ? v : null;

int wireInt(Object? v) => v is num ? v.toInt() : 0;

int? wireIntOrNull(Object? v) => v is num ? v.toInt() : null;

num wireNum(Object? v) => v is num ? v : 0;

bool wireBool(Object? v) => v is bool ? v : false;

bool? wireBoolOrNull(Object? v) => v is bool ? v : null;

List<String> wireStringList(Object? v) {
  if (v is! List) return const [];
  return [
    for (final e in v)
      if (e is String) e,
  ];
}

List<T> wireList<T>(Object? v, T Function(Object? e) decode) {
  if (v is! List) return const [];
  return [for (final e in v) decode(e)];
}

/// Reads a JSON object; anything else (null, list, scalar) becomes empty.
Map<String, Object?> wireMap(Object? v) {
  if (v is! Map) return const {};
  return {for (final e in v.entries) '${e.key}': e.value};
}

Map<String, Object?>? wireMapOrNull(Object? v) => v is Map ? wireMap(v) : null;

Map<String, String> wireStringMap(Object? v) {
  if (v is! Map) return const {};
  return {
    for (final e in v.entries)
      if (e.value is String) '${e.key}': e.value as String,
  };
}
