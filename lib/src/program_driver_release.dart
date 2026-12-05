/// Confirming the program driver's own connection is the confirmed runner
/// for its suit, not a program that suit's driver started and left
/// running.
///
/// The program driver's release check
/// ([checkDriverRelease]'s `expected` parameter, in `driver_release.dart`)
/// is a no-op in production: `AIRLOCK_PROGRAM_DRIVER_RELEASE` is set
/// nowhere in infra, and couldn't be, since the runner's cgroup is
/// `program-contained@<suit>.service` or `program-open@<suit>.service`,
/// not `intersyntactic-<unit>.service` — infra's per-release slice naming
/// only covers one unit per suit's programs, not a shared one. So a
/// connection to a suit's `driver.sock` is only ever checked for its OS
/// user, which a started program run shares with its own driver. A
/// program left running after its own request finished can delete
/// `driver.sock`, listen there itself, and answer the airlock's next
/// `Starts` for that trajectory — forging the outcome written for it.
/// Confined to one trajectory (the unit stop that ends the program's run
/// takes the squatter with it), but real (task 179, Nick's call 5 Dec,
/// the same check `program_driver`#36 designs for after the
/// dispatch-through-logbook cutover).
///
/// This closes it directly: the peer that answers on `driver.sock` must be
/// the pid systemd itself names as whichever of `program-contained@<suit>`
/// / `program-open@<suit>` is active — read fresh on every connection,
/// since the active one can change between runs, and compared against the
/// kernel-reported peer pid ([Pidfd], never [Socket.getRawOption] trusted
/// a second time once read). A started program is a child of the runner
/// in the same cgroup, with a different pid, so this separates them even
/// though both run as the suit's own user.
library;

import 'dart:io';

import 'package:is_driver_release_check/is_driver_release_check.dart';

import 'driver_release.dart';

/// [unit]'s own `MainPID`, by asking `systemctl` — by its absolute path,
/// since a systemd-sandboxed unit's own `PATH` can't be relied on
/// (infra-a5's own check on syd, 5 Dec). Null for anything unreadable,
/// including an inactive unit's `MainPID=0` (printed with exit 0, not an
/// error — infra-a5 confirmed `systemctl show` never fails for "no such
/// process", it just answers zero).
typedef MainPidOf = int? Function(String unit);

int? systemctlMainPid(String unit) {
  final ProcessResult result;
  try {
    result = Process.runSync('/usr/bin/systemctl', [
      'show',
      '-p',
      'MainPID',
      '--value',
      unit,
    ]);
  } on ProcessException {
    // No /usr/bin/systemctl at all (off Linux, or a misconfigured box):
    // failing this read closed, the same as any other unreadable MainPID,
    // rather than letting the exception crash the whole connection check.
    return null;
  }
  if (result.exitCode != 0) return null;
  final out = result.stdout;
  final pid = out is String ? int.tryParse(out.trim()) : null;
  return (pid == null || pid <= 0) ? null : pid;
}

/// Builds a [CheckDriver] that refuses a program driver connection unless
/// the peer process is confirmed as [suitName]'s own runner — the
/// `MainPID` of whichever of `program-contained@<suitName>` /
/// `program-open@<suitName>` systemd reports active, never both at once.
/// Meant to run after [checkDriverRelease] (which keeps the user check),
/// not instead of it: see [chainedCheckDriver].
CheckDriver checkProgramDriverIsRunner({
  required String suitName,
  MainPidOf mainPidOf = systemctlMainPid,
}) {
  return (Socket driver) async {
    final int peerPid;
    switch (Pidfd.ofSocket(driver)) {
      case PeerPidfdUnsupported():
        return 'cannot confirm the connecting process on this machine '
            '(pidfd read unsupported)';
      case PeerPidfdUnreadable(error: final error):
        return 'cannot confirm the connecting process: $error';
      case PeerPidfdOpened(pidfd: final pidfd):
        try {
          switch (pidfd.state()) {
            case Running(pid: final pid):
              peerPid = pid;
            case Exited():
            case Reaped():
              return 'the connecting process has already exited';
            case Unobservable(cause: final cause):
              return 'cannot confirm the connecting process '
                  '(${cause.name})';
          }
        } finally {
          pidfd.close();
        }
    }
    final contained = mainPidOf('program-contained@$suitName.service');
    final open = mainPidOf('program-open@$suitName.service');
    return verdictOnRunner(
      suitName: suitName,
      peerPid: peerPid,
      containedMainPid: contained,
      openMainPid: open,
    );
  };
}

/// The refusal for [peerPid] against [suitName]'s own `MainPID` reads, or
/// null to allow — the decision [checkProgramDriverIsRunner] makes once it
/// already has the kernel-confirmed peer pid, pulled out on its own so it
/// can be tested without a real pidfd or a real `systemctl`.
String? verdictOnRunner({
  required String suitName,
  required int peerPid,
  required int? containedMainPid,
  required int? openMainPid,
}) => switch ((containedMainPid, openMainPid)) {
  (int(), int()) =>
    'suit $suitName has both program-contained and program-open active '
        'at once; refusing rather than guessing which one owns '
        'driver.sock',
  (null, null) =>
    'suit $suitName has no program driver unit active right now (MainPID '
        'unreadable or 0) — no driver to confirm against',
  (final int? contained, final int? open) =>
    peerPid == (contained ?? open)
        ? null
        : 'connection from pid $peerPid does not match suit '
              '$suitName\'s confirmed runner (pid ${contained ?? open}) '
              '— refusing a possible socket takeover',
};

/// Runs [checks] in order, returning the first refusal, or null once every
/// one has passed. [checkProgramDriverIsRunner] is meant to chain after
/// [checkDriverRelease] this way: the user check stays exactly as it was,
/// and the pid confirmation is additional, not a replacement.
CheckDriver chainedCheckDriver(List<CheckDriver> checks) {
  return (Socket driver) async {
    for (final check in checks) {
      final refusal = await check(driver);
      if (refusal != null) return refusal;
    }
    return null;
  };
}
