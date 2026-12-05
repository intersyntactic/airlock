/// Checking the driver on the other end of a connection before a request
/// is sent to it: which user it is (`is_unix_socket_user_check`) and,
/// where readable, which release (`is_driver_release_check`) — never
/// trusted from the driver's own say-so.
///
/// The user check is `is_unix_socket_user_check`'s own (Nick's brief,
/// `verified-wall` `docs/PEER-UID-BRIEF.md`: one package for every peer-uid
/// read instead of each caller's own copy) — never a hardcoded or
/// socket-file-derived uid, which would trust whoever created the file
/// first rather than something independent of the driver it checks.
///
/// The release check (`DriverRelease`, `driverReleaseOf`) moved into
/// `is_driver_release_check`, shared with the logbook, which checks a pool
/// member's release the same way before taking its connection.
library;

import 'dart:io';

import 'package:is_driver_release_check/is_driver_release_check.dart';
import 'package:is_unix_socket_user_check/is_unix_socket_user_check.dart';

export 'package:is_driver_release_check/is_driver_release_check.dart'
    show
        DriverRelease,
        DriverReleaseRead,
        NotAReleaseSlice,
        PeerGone,
        PeerUnobservable,
        ReleaseRead,
        Unsupported,
        driverReleaseOf;
// [UserId] is part of [checkDriverRelease]'s own signature, so a caller
// building one needs it without a second direct dependency on this
// package.
export 'package:is_unix_socket_user_check/is_unix_socket_user_check.dart'
    show UserId;

/// [value] as a [UserId]: a numeric uid as itself, a name resolved the
/// same way every driver's own `bin/` resolves its `*_CALLER` (`id -u`).
/// Null for anything `id` or [UserId.parse] refuses, or a value shaped
/// like a command-line option — starting with `-` — which `id` could
/// otherwise read as a flag instead of a name, same guard as
/// `is_logbook`'s own `_uidOfUser`.
UserId? userNamedBy(String value) {
  if (value.startsWith('-')) return null;
  final uid = int.tryParse(value) ?? _resolveUid(value);
  return uid == null ? null : UserId.parse(uid);
}

int? _resolveUid(String user) {
  final result = Process.runSync('id', ['-u', user]);
  final out = result.stdout;
  return result.exitCode == 0 && out is String ? int.tryParse(out.trim()) : null;
}

/// Looks at the driver on the other end of a connected socket, such as
/// which release the kernel says it is, before any call is written to it.
/// Returns why to refuse it, or null to go on.
typedef CheckDriver = Future<String?> Function(Socket driver);

/// Builds a [CheckDriver] that refuses a driver connection unless
/// `is_unix_socket_user_check` says it's running as [expectedUser] — an
/// unreadable peer user is refused, never skipped — and, when [expected]
/// is given, that its release's sha and digest match. A driver this can't
/// read any release for at all (a peer whose cgroup isn't a per-release
/// slice, or off Linux, where there's nothing to read) is refused whenever
/// [expected] is given, and passed through untouched otherwise: release
/// matching is opt-in per driver, so it's a no-op until something actually
/// sets an expectation.
CheckDriver checkDriverRelease({
  required UserId expectedUser,
  DriverRelease? expected,
}) {
  final userCheck = SocketUserCheck.only(expectedUser);
  return (Socket driver) async {
    switch (userCheck.decide(driver)) {
      case Allowed():
        break;
      case final NotAllowed refused:
        return 'not connected as the driver\'s own user $expectedUser: $refused';
      case final Unread refused:
        return 'not connected as the driver\'s own user $expectedUser: $refused';
    }
    if (expected == null) return null;
    switch (driverReleaseOf(driver)) {
      case ReleaseRead(release: final release):
        return expected.matches(release)
            ? null
            : 'release $release does not match expected $expected';
      case Unsupported():
        return 'no readable release identity (unsupported on this '
            'machine), and $expected was expected';
      case PeerGone():
        return 'no readable release identity (the peer is already gone), '
            'and $expected was expected';
      case PeerUnobservable():
        return 'no readable release identity (the peer could not be '
            'observed), and $expected was expected';
      case NotAReleaseSlice():
        return 'no readable release identity (not a per-release slice), '
            'and $expected was expected';
    }
  };
}
