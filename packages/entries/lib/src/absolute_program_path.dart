part of 'entries.dart';

/// The file an allowed run starts, as an absolute path. The program driver
/// hands it to its executor as given, so no PATH search picks a different
/// file from the one allowed.
final class AbsoluteProgramPath {
  const AbsoluteProgramPath._(this.value);

  /// [raw] as a program file's path: absolute, with no empty, `.` or `..`
  /// segment and no trailing `/`, no NUL, and only text JSON may carry.
  /// Null for anything else.
  static AbsoluteProgramPath? parse(String raw) =>
      raw.startsWith('/') &&
          !raw.contains('\u0000') &&
          isInterchangeText(raw) &&
          raw
              .substring(1)
              .split('/')
              .every((segment) => !const {'', '.', '..'}.contains(segment))
      ? AbsoluteProgramPath._(raw)
      : null;

  final String value;

  @override
  bool operator ==(Object other) =>
      other is AbsoluteProgramPath && other.value == value;

  @override
  int get hashCode => value.hashCode;

  @override
  String toString() => value;
}
