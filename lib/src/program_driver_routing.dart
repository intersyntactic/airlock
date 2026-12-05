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
/// squatting on `driver.sock`, task 179). [_say] gets one line per
/// connection, allowed or refused, distinguishable for infra's own
/// post-deploy check that a real `Starts` still runs with both checks on.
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
            suitName: suit.name,
            mainPidOf: _mainPidOf,
          ),
        ]),
        suitName: suit.name,
        say: _say,
      ),
    );
  });
}

void _stderrSay(String line) => stderr.writeln(line);

CheckDriver _logged(
  CheckDriver check, {
  required String suitName,
  required void Function(String line) say,
}) {
  return (Socket driver) async {
    final refusal = await check(driver);
    say(
      refusal == null
          ? 'program driver suit $suitName: connection accepted'
          : 'program driver suit $suitName: connection refused: $refusal',
    );
    return refusal;
  };
}
