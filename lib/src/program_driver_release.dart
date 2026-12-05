/// Confirming the program driver's own connection is the confirmed runner
/// for its suit, not a program that suit's driver started and left
/// running.
///
/// The program driver's release check
/// ([checkDriverRelease]'s `expected` parameter, in `driver_release.dart`)
/// is a no-op in production: the runner's cgroup is
/// `program-contained@<suit>.service` or `program-open@<suit>.service`,
/// not `intersyntactic-<unit>.service`, so there is no per-release slice
/// name a release var could pin. So a connection to a suit's `driver.sock`
/// is only ever checked for its OS user, which a started program run
/// shares with its own driver. A program left running after its own
/// request finished can delete `driver.sock`, listen there itself, and
/// answer the airlock's next `Starts` for that trajectory — forging the
/// outcome written for it. Confined to one trajectory (the unit stop that
/// ends the program's run takes the squatter with it), but real.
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

import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:is_airlock_api/is_airlock_api.dart' show Suit;
import 'package:is_driver_release_check/is_driver_release_check.dart';

import 'driver_release.dart';

/// Which of a suit's two program-driver units a [MainPidOf] read is about.
enum ProgramDriverUnitKind { contained, open }

/// One suit's `program-contained@<suit>` or `program-open@<suit>` systemd
/// unit, built only from a [Suit] — never from an arbitrary string, so a
/// caller can't ask about a unit that was never resolved as a real suit.
/// [serviceName] turns it into the literal systemd unit name, and that
/// happens only at the subprocess boundary ([systemctlMainPid]).
final class ProgramDriverUnit {
  const ProgramDriverUnit(this.suit, this.kind);

  final Suit suit;
  final ProgramDriverUnitKind kind;

  String get serviceName => switch (kind) {
    ProgramDriverUnitKind.contained =>
      'program-contained@${suit.name}.service',
    ProgramDriverUnitKind.open => 'program-open@${suit.name}.service',
  };

  @override
  String toString() => serviceName;
}

/// What asking `systemctl` for a unit's `MainPID` found.
sealed class SystemdUnitMainPid {
  const SystemdUnitMainPid();
}

/// The unit is active, with [pid] as its `MainPID`.
final class MainPidRunning extends SystemdUnitMainPid {
  const MainPidRunning(this.pid);
  final int pid;
}

/// The unit is inactive: `systemctl show` answers `MainPID=0`, with exit
/// code 0 — not an error, a plain "nothing running". A unit systemd has
/// never heard of at all answers the same way: `--value` prints `0`, exit
/// 0, same as a known unit that's merely stopped.
final class MainPidInactive extends SystemdUnitMainPid {
  const MainPidInactive();
}

/// The read itself failed, for [reason]: `systemctl` missing or timed out,
/// a non-zero exit, or output that doesn't parse as a pid at all.
/// Distinct from [MainPidInactive] on purpose: a check that couldn't run
/// must never be read as "nothing is running there".
final class MainPidUnreadable extends SystemdUnitMainPid {
  const MainPidUnreadable(this.reason);
  final String reason;
}

/// Turns `systemctl show -p MainPID --value <unit>`'s exit code and stdout
/// into a [SystemdUnitMainPid], with no process of its own — so the parse
/// is testable without a real `systemctl`.
SystemdUnitMainPid parseSystemctlMainPid(int exitCode, Object? stdout) {
  if (exitCode != 0) {
    return MainPidUnreadable('systemctl exited $exitCode');
  }
  final out = stdout is String ? stdout.trim() : null;
  final pid = out == null ? null : int.tryParse(out);
  if (pid == null) {
    return MainPidUnreadable('unparseable MainPID output: ${out ?? stdout}');
  }
  return pid <= 0 ? const MainPidInactive() : MainPidRunning(pid);
}

/// [unit]'s own `MainPID`, by asking `systemctl` — by its absolute path,
/// since a systemd-sandboxed unit's own `PATH` can't be relied on. Runs
/// asynchronously: this runs on every program-driver connection, and a
/// blocking subprocess spawn here would block the whole airlock service's
/// isolate — every other suit's connection, trajectory and timer — on one
/// `systemctl` call for as long as that call takes, with no bound if
/// systemd or the system bus is slow. [timeout] bounds the whole call,
/// the process launch included, not only the wait after it starts; a
/// `systemctl` call that outlasts it is [MainPidUnreadable], the same as
/// any other failed read, and the process is killed and reaped rather
/// than left running: a timeout under a wedged system bus is exactly the
/// condition in which this runs often, and a leaked `systemctl` per
/// connection would compound. Both stdout and stderr are drained: if
/// `systemctl` ever writes enough to stderr to fill its pipe while
/// nothing reads it, the write blocks, and a perfectly readable unit
/// would time out for no reason but this code's own neglect.
typedef MainPidOf = Future<SystemdUnitMainPid> Function(ProgramDriverUnit unit);

Future<SystemdUnitMainPid> systemctlMainPid(
  ProgramDriverUnit unit, {
  Duration timeout = const Duration(seconds: 5),
}) async {
  Process? process;
  try {
    return await Future(() async {
      process = await Process.start('/usr/bin/systemctl', [
        'show',
        '-p',
        'MainPID',
        '--value',
        unit.serviceName,
      ]);
      final out = process!.stdout.transform(utf8.decoder).join();
      final stderrDrained = process!.stderr.drain<void>();
      final stdoutText = await out;
      await stderrDrained;
      final exitCode = await process!.exitCode;
      return parseSystemctlMainPid(exitCode, stdoutText);
    }).timeout(timeout);
  } on TimeoutException {
    await _killAndReap(process);
    return MainPidUnreadable('systemctl timed out after $timeout');
  } on ProcessException catch (e) {
    // No /usr/bin/systemctl at all (off Linux, or a misconfigured box):
    // failing this read closed, the same as any other unreadable MainPID,
    // rather than letting the exception crash the whole connection check.
    return MainPidUnreadable('systemctl unavailable: ${e.message}');
  } on Object catch (e) {
    // Anything else (an undecodable stdout stream, a process-handling
    // error this function didn't name in advance): fail closed the same
    // way, never let it escape past a CheckDriver's refusal-string
    // contract as a thrown exception.
    await _killAndReap(process);
    return MainPidUnreadable('systemctl failed: $e');
  }
}

Future<void> _killAndReap(Process? process) async {
  if (process == null) return;
  process.kill(ProcessSignal.sigkill);
  await process.exitCode;
}

/// Builds a [CheckDriver] that refuses a program driver connection unless
/// the peer process is confirmed as [suit]'s own runner — the `MainPID` of
/// whichever of `program-contained@<suit>` / `program-open@<suit>` systemd
/// reports active, never both at once. Meant to run after
/// [checkDriverRelease] (which keeps the user check), not instead of it:
/// see [chainedCheckDriver]. Takes the whole [Suit], not its name alone, so
/// a caller can't pass an arbitrary string that was never resolved as a
/// real suit.
///
/// [onConfirmed], when given, is called once on an allowed connection with
/// which unit and pid were matched — the detail the generic per-connection
/// log line can't carry, since a refusal is the only thing [CheckDriver]
/// itself can report.
CheckDriver checkProgramDriverIsRunner({
  required Suit suit,
  MainPidOf mainPidOf = systemctlMainPid,
  void Function(String detail)? onConfirmed,
}) {
  final containedUnit = ProgramDriverUnit(suit, ProgramDriverUnitKind.contained);
  final openUnit = ProgramDriverUnit(suit, ProgramDriverUnitKind.open);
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
    final contained = await mainPidOf(containedUnit);
    final open = await mainPidOf(openUnit);
    final refusal = verdictOnRunner(
      suit: suit,
      peerPid: peerPid,
      contained: contained,
      open: open,
    );
    if (refusal == null) {
      final matchedUnit = contained is MainPidRunning ? containedUnit : openUnit;
      onConfirmed?.call('runner pid $peerPid = MainPID of $matchedUnit');
    }
    return refusal;
  };
}

/// The refusal for [peerPid] against [suit]'s own `MainPID` reads, or null
/// to allow — the decision [checkProgramDriverIsRunner] makes once it
/// already has the kernel-confirmed peer pid, pulled out on its own so it
/// can be tested without a real pidfd or a real `systemctl`.
///
/// Either read being [MainPidUnreadable] refuses outright, before looking
/// at the other: a unit whose state couldn't be read might also be active,
/// so accepting on the strength of the OTHER unit's state alone would miss
/// a genuine both-active case whenever one read merely failed.
String? verdictOnRunner({
  required Suit suit,
  required int peerPid,
  required SystemdUnitMainPid contained,
  required SystemdUnitMainPid open,
}) {
  final suitName = suit.name;
  if (contained case MainPidUnreadable(reason: final reason)) {
    return 'suit $suitName\'s program-contained unit could not be read '
        '($reason) — refusing rather than risk it being active and '
        'unaccounted for';
  }
  if (open case MainPidUnreadable(reason: final reason)) {
    return 'suit $suitName\'s program-open unit could not be read '
        '($reason) — refusing rather than risk it being active and '
        'unaccounted for';
  }
  return switch ((contained, open)) {
    (MainPidRunning(), MainPidRunning()) =>
      'suit $suitName has both program-contained and program-open active '
          'at once; refusing rather than guessing which one owns '
          'driver.sock',
    (MainPidInactive(), MainPidInactive()) =>
      'suit $suitName has no program driver unit active right now — no '
          'driver to confirm against',
    (MainPidRunning(pid: final runnerPid), MainPidInactive()) ||
    (MainPidInactive(), MainPidRunning(pid: final runnerPid)) =>
      peerPid == runnerPid
          ? null
          : 'connection from pid $peerPid does not match suit '
                '$suitName\'s confirmed runner (pid $runnerPid) — '
                'refusing a possible socket takeover',
    (MainPidUnreadable(), _) || (_, MainPidUnreadable()) =>
      throw StateError('unreachable: handled above'),
  };
}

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
