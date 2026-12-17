/// The flight director is the security core: a connector's acting half,
/// which draws requests for a chat service, is outside it. So `lib/`, the
/// deciding core, never imports one: an import would tie every release to
/// that connector's tag and put chat-service code where it must not run.
/// A connector's acting half is named for what it does, so a package
/// ending in `_posting` is one.
///
/// `bin/flight_director_service.dart` is the one place that wires them:
/// it hands `is_teams_posting`'s `TeamsPostRequests` to
/// `runFlightDirectorService`'s `webAddressPosts` and `is_slack_posting`'s
/// `SlackPostRequests` to its `pinnedBodyPosts`, which ties only the
/// binary's tag to the connectors'.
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

/// Whether [packageName] is a connector's acting half: ends in `_posting`.
bool _isPostingPackage(String packageName) => packageName.endsWith('_posting');

/// The posting packages bin/ wires, and nothing else imports.
const _postingWiredByBin = {'is_slack_posting', 'is_teams_posting'};

void main() {
  test('pubspec.yaml names no *_posting dependency beyond those bin/ '
      'wires', () {
    // cast-ok: pubspec.yaml's own top level is always a map.
    final pubspec =
        loadYaml(File('pubspec.yaml').readAsStringSync()) as YamlMap;
    final names = [
      for (final section in ['dependencies', 'dev_dependencies'])
        if (pubspec[section] case final YamlMap deps)
          ...deps.keys.cast<String>(),
    ];
    final violations = names.where(
      (name) => _isPostingPackage(name) && !_postingWiredByBin.contains(name),
    );
    expect(
      violations,
      isEmpty,
      reason:
          'the flight director depends on no posting package beyond '
          '$_postingWiredByBin',
    );
  });

  test('no Dart file under lib/ imports a *_posting package, and bin/ '
      'imports none beyond those it wires', () {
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
              !_isPostingPackage(uri.pathSegments.first)) {
            continue;
          }
          if (dir == 'bin' &&
              _postingWiredByBin.contains(uri.pathSegments.first)) {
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
      reason:
          'the flight director reaches the logbook through '
          'is_logbook_client',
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
