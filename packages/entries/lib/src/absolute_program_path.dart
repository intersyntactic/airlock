part of 'entries.dart';

/// Whether [raw] is an absolute path with no empty, `.` or `..` segment and
/// no trailing `/`, holding no NUL or whitespace and only text JSON may
/// carry.
bool _isCleanAbsolutePath(String raw) =>
    raw.startsWith('/') &&
    !raw.contains('\u0000') &&
    !raw.contains(RegExp(r'\s')) &&
    isInterchangeText(raw) &&
    raw
        .substring(1)
        .split('/')
        .every((segment) => !const {'', '.', '..'}.contains(segment));

/// The folder a run's program is started from: a [GrantRun] names it, and
/// the file run is always this folder and the proposal's program name.
final class ProgramsFolder {
  const ProgramsFolder._(this.value);

  /// [raw] as a folder, under the same rules as [AbsoluteProgramPath.parse];
  /// null for anything else.
  static ProgramsFolder? parse(String raw) =>
      _isCleanAbsolutePath(raw) ? ProgramsFolder._(raw) : null;

  final String value;

  /// The file [program] names in this folder. A [ProgramName] is one clean
  /// segment, so the result is always a clean path.
  AbsoluteProgramPath fileFor(ProgramName program) =>
      AbsoluteProgramPath._('$value/${program.value}');

  @override
  bool operator ==(Object other) =>
      other is ProgramsFolder && other.value == value;

  @override
  int get hashCode => value.hashCode;

  @override
  String toString() => value;
}

/// The file an allowed run starts, as an absolute path. The program driver
/// hands it to its executor as given, so no PATH search picks a different
/// file from the one allowed.
final class AbsoluteProgramPath {
  const AbsoluteProgramPath._(this.value);

  /// [raw] as a program file's path: absolute, with no empty, `.` or `..`
  /// segment and no trailing `/`, no NUL or whitespace, and only text JSON
  /// may carry. Null for anything else.
  static AbsoluteProgramPath? parse(String raw) =>
      _isCleanAbsolutePath(raw) ? AbsoluteProgramPath._(raw) : null;

  /// [json] as a path: a string [parse] accepts, or a [FormatException].
  factory AbsoluteProgramPath.fromJson(Object? json) => switch (json) {
    final String s =>
      parse(s) ?? (throw const FormatException('not an absolute program path')),
    _ => throw const FormatException('not a string'),
  };

  final String value;

  /// Whether this is the file [program] names: its last segment is the name.
  bool isNamedFor(ProgramName program) => value.endsWith('/${program.value}');

  String toJson() => value;

  @override
  bool operator ==(Object other) =>
      other is AbsoluteProgramPath && other.value == value;

  @override
  int get hashCode => value.hashCode;

  @override
  String toString() => value;
}
