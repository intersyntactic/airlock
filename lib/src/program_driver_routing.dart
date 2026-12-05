import 'dart:io';

import 'package:is_airlock_api/is_airlock_api.dart' show Suit;
import 'package:is_program_request_vocabulary/is_program_request_vocabulary.dart';

import 'driver_release.dart';
import 'program_driver.dart';
import 'program_driver_release.dart';

/// Builds a [ProgramDriverSocket] per suit, lazily and cached: each suit's
/// own `program-open@`/`program-contained@` process runs as that suit's own
/// OS user, so the identity check comes straight from the suit's own name
/// — no per-suit configuration beyond the one socket directory and the one
/// release every suit's driver runs (infra deploys one binary for all
/// suits, not one per suit).
///
/// Every connection is checked twice: [checkDriverRelease] (the user, and
/// an opt-in release match, a no-op here — see `program_driver_release.dart`
/// for why) and [checkProgramDriverIsRunner] (the peer process is
/// confirmed as the suit's own runner, closing a program left running
/// squatting on `driver.sock`). [_say] gets one line per connection: the
/// specific match on an allow (via [checkProgramDriverIsRunner]'s
/// `onConfirmed`), or the refusal reason on a refusal — distinguishable
/// for infra's own post-deploy check that a real `Starts` still runs with
/// both checks on.
final class ProgramDriversBySuit {
  ProgramDriversBySuit(
    this._socketDir, {
    this._expectedRelease,
    this._resolveUser = userNamedBy,
    this._mainPidOf = systemctlMainPid,
    this._say = _stderrSay,
  });

  final Directory _socketDir;
  final DriverRelease? _expectedRelease;
  final UserId? Function(String name) _resolveUser;
  final MainPidOf _mainPidOf;
  final void Function(String line) _say;
  final _bySuit = <Suit, RunsPrograms?>{};

  /// [suit]'s own program driver, or null when its own OS user cannot be
  /// resolved (a misconfigured box, not a release to retry past) — cached
  /// after the first call, since a suit's identity never changes within
  /// one run.
  RunsPrograms? forSuit(Suit suit) => _bySuit.putIfAbsent(suit, () {
    final user = _resolveUser(suit.name);
    if (user == null) return null;
    return ProgramDriverSocket(
      File('${_socketDir.path}/${suit.name}/driver.sock'),
      checkDriver: _logged(
        chainedCheckDriver([
          checkDriverRelease(expectedUser: user, expected: _expectedRelease),
          checkProgramDriverIsRunner(
            suit: suit,
            mainPidOf: _mainPidOf,
            onConfirmed: (detail) => _say(
              'program driver suit ${suit.name}: connection accepted '
              '(user $user, $detail)',
            ),
          ),
        ]),
        suitName: suit.name,
        say: _say,
      ),
    );
  });
}

void _stderrSay(String line) => stderr.writeln(line);

/// Logs only a REFUSAL generically: an allow is already logged, with more
/// detail than this wrapper has, by [checkProgramDriverIsRunner]'s own
/// `onConfirmed` callback.
CheckDriver _logged(
  CheckDriver check, {
  required String suitName,
  required void Function(String line) say,
}) {
  return (Socket driver) async {
    final refusal = await check(driver);
    if (refusal != null) {
      say('program driver suit $suitName: connection refused: $refusal');
    }
    return refusal;
  };
}
