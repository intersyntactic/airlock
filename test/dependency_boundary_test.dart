/// The airlock is the security core: a module that writes requests for a
/// chat service is outside it, so `lib/` — the decide/trajectory core —
/// never depends on one by name (Nick's ruling, 28 Nov — a `*_module`
/// import ties every airlock release to a module's own tag, and puts
/// chat-service code where it must not run). This test stops that coming
/// back, the same way is_conversation_vocabulary's own
/// test/dependency_boundary_test.dart guards its own narrower boundary.
///
/// `bin/airlock_service.dart` is the one deliberate exception (task 126,
/// Nick's call, 1 Dec): it wires `is_teams_module`'s `TeamsReplyRequests`
/// directly into the `webAddressReplies` slot `runAirlockService` already
/// takes as a plain function value, so wiring it there ties only the
/// binary's own tag to teams_module's, never `lib/`'s.
library;

import 'dart:io';

import 'package:analyzer/dart/analysis/utilities.dart';
import 'package:analyzer/dart/ast/ast.dart';
import 'package:test/test.dart';
import 'package:yaml/yaml.dart';

/// Every URI a source's directives name, in every branch, as written. See
/// is_conversation_vocabulary's own copy of this for why: the parse tree
/// keeps every branch of a conditional import, which the element model
/// does not.
Iterable<StringLiteral> _directiveUris(String source) sync* {
  final unit = parseString(content: source, throwIfDiagnostics: false).unit;
  for (final directive in unit.directives) {
    yield* switch (directive) {
      NamespaceDirective(:final uri, :final configurations) => [
        uri,
        for (final branch in configurations) branch.uri,
      ],
      PartDirective(:final uri) => [uri],
      LibraryDirective() || PartOfDirective() => const <StringLiteral>[],
    };
  }
}

/// Whether [packageName] is a module's: ends in `_module`.
bool _isModulePackage(String packageName) => packageName.endsWith('_module');

/// The one module dependency task 126 deliberately added, and only here:
/// `bin/airlock_service.dart`'s wiring of `TeamsReplyRequests`.
const _allowedModuleDependency = 'is_teams_module';

void main() {
  test('pubspec.yaml names no *_module dependency beyond the one bin/ wires '
      '(task 126)', () {
    // cast-ok: pubspec.yaml's own top level is always a map.
    final pubspec =
        loadYaml(File('pubspec.yaml').readAsStringSync()) as YamlMap;
    final names = [
      for (final section in ['dependencies', 'dev_dependencies'])
        if (pubspec[section] case final YamlMap deps)
          ...deps.keys.cast<String>(),
    ];
    final violations = names.where(
      (name) => _isModulePackage(name) && name != _allowedModuleDependency,
    );
    expect(
      violations,
      isEmpty,
      reason:
          'the airlock depends on no module beyond '
          '$_allowedModuleDependency — it writes its own replies '
          'otherwise',
    );
  });

  test('no Dart file under lib/ imports a *_module package, and bin/ imports '
      'none beyond the one task 126 wires', () {
    final violations = <String>[];
    for (final dir in ['lib', 'bin']) {
      if (!Directory(dir).existsSync()) continue;
      for (final file in Directory(
        dir,
      ).listSync(recursive: true).whereType<File>()) {
        if (!file.path.endsWith('.dart')) continue;
        for (final literal in _directiveUris(file.readAsStringSync())) {
          final target = literal.stringValue;
          if (target == null) continue;
          final uri = Uri.parse(target);
          if (uri.scheme != 'package' ||
              !_isModulePackage(uri.pathSegments.first)) {
            continue;
          }
          if (dir == 'bin' &&
              uri.pathSegments.first == _allowedModuleDependency) {
            continue;
          }
          violations.add('${file.path}: $target');
        }
      }
    }
    expect(violations, isEmpty);
  });

  test('is_logbook, the logbook service the tests start, is a dev '
      'dependency only, and nothing under lib/ or bin/ imports it', () {
    // cast-ok: pubspec.yaml's own top level is always a map.
    final pubspec =
        loadYaml(File('pubspec.yaml').readAsStringSync()) as YamlMap;
    final dependencies = pubspec['dependencies'];
    expect(
      dependencies is YamlMap && dependencies.containsKey('is_logbook'),
      isFalse,
      reason: 'the airlock reaches the logbook through is_logbook_client',
    );

    final violations = <String>[];
    for (final dir in ['lib', 'bin']) {
      for (final file in Directory(
        dir,
      ).listSync(recursive: true).whereType<File>()) {
        if (!file.path.endsWith('.dart')) continue;
        for (final literal in _directiveUris(file.readAsStringSync())) {
          final target = literal.stringValue;
          if (target == null) continue;
          final uri = Uri.parse(target);
          if (uri.scheme == 'package' &&
              uri.pathSegments.first == 'is_logbook') {
            violations.add('${file.path}: $target');
          }
        }
      }
    }
    expect(violations, isEmpty);
  });
}
