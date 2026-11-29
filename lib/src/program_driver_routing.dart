import 'dart:io';

import 'package:is_airlock_api/is_airlock_api.dart' show Suit;
import 'package:is_program_request_vocabulary/is_program_request_vocabulary.dart';

import 'driver_release.dart';
import 'program_driver.dart';

/// Builds a [ProgramDriverSocket] per suit, lazily and cached: each suit's
/// own `program-open@`/`program-contained@` process runs as that suit's own
/// OS user (infra-a5, 29 Nov), so the identity check comes straight from
/// the suit's own name — no per-suit configuration beyond the one socket
/// directory and the one release every suit's driver runs (infra deploys
/// one binary for all suits, not one per suit).
final class ProgramDriversBySuit {
  ProgramDriversBySuit(
    this._socketDir, {
    this._expectedRelease,
    this._resolveUser = userNamedBy,
  });

  final Directory _socketDir;
  final DriverRelease? _expectedRelease;
  final UserId? Function(String name) _resolveUser;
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
      checkDriver: checkDriverRelease(
        expectedUser: user,
        expected: _expectedRelease,
      ),
    );
  });
}
