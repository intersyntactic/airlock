/// Runs a real `is_logbook:service` in-process, the way `is_logbook_client`'s
/// own tests do: a real [LogbookService] over real Unix sockets, matching
/// a8's ask (test the new wire protocol against the real thing, not a
/// reimplementation of it) without needing real OS accounts for whatever
/// [LogbookService.start]'s own `uidOf` check is given to resolve.
library;

import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:is_logbook/is_logbook.dart';
import 'package:is_logbook/service.dart';
import 'package:is_unix_socket_user_check/is_unix_socket_user_check.dart'
    show UserId;

/// A running [LogbookService], writing into its own temp directory.
final class LogbookServiceHarness {
  LogbookServiceHarness._(
    this.socketPath,
    this.readSocketPath,
    this.journalDir,
    this._service,
    this._dir,
  );

  /// The socket a [LogbookClient] connects to.
  final String socketPath;

  /// The socket `get`/`tip`/`subscribe` connect to, null unless [start] was
  /// asked for one.
  final String? readSocketPath;

  /// Where the service keeps its logbook — for tests reading its raw
  /// `entries`/`objects` directly, the way `is_logbook`'s own tests do.
  final Directory journalDir;

  final LogbookService _service;
  final Directory _dir;

  /// The [Logbook] the service itself has open — for a test that wants to
  /// read it directly (`check()`, say), since a second [Logbook.open] on
  /// the same directory, in the same process, is refused.
  Logbook get logbook => _service.logbook;

  /// Starts the service, granting this process's own user [kinds] to send
  /// and read back, and a read socket too when [withReadSocket]. [uidOf]
  /// answers [LogbookService.start]'s own check that
  /// `users-assigned-to-trajectory` names real users — a map of made-up
  /// uids for the loop/suit names a test writes, rather than real OS
  /// accounts. [now] is the service's own clock, which decides `not-yet`
  /// and `expired` against an allow's `valid-until`.
  static Future<LogbookServiceHarness> start(
    List<String> kinds, {
    bool withReadSocket = false,
    UserId? Function(String user)? uidOf,
    DateTime Function() now = DateTime.now,
  }) async {
    final dir = Directory.systemTemp.createTempSync('logbook_service_test_');
    final me = Process.runSync('id', ['-un']).stdout.toString().trim();
    // `reads: $me *` matches this harness's pre-0.7.0 behavior, when the
    // read socket didn't check who was reading at all: several tests here
    // call `LogbookReader.subscribe()` with no `kinds` (every kind) and
    // expect to see everything written during the test, not just this
    // user's own send kinds.
    final senders = SenderTable.parse(
      Uint8List.fromList(utf8.encode('$me ${kinds.join(' ')}\nreads: $me *\n')),
    );
    final socketPath = '${dir.path}/logbook.sock';
    final readSocketPath = withReadSocket
        ? '${dir.path}/logbook-read.sock'
        : null;

    // Logbook.open opens only a folder that is already there.
    final journalDir = Directory('${dir.path}/logbook')..createSync();
    final logbook = Logbook.open(journalDir)!;
    final service = await LogbookService.start(
      logbook,
      senders,
      File(socketPath),
      readSocket: readSocketPath == null ? null : File(readSocketPath),
      uidOf: uidOf ?? _uidOfUser,
      now: now,
    );

    return LogbookServiceHarness._(
      socketPath,
      readSocketPath,
      journalDir,
      service,
      dir,
    );
  }

  Future<void> stop() async {
    await _service.close();
    _dir.deleteSync(recursive: true);
  }
}

UserId? _uidOfUser(String user) {
  if (int.tryParse(user) case final uid?) return UserId.parse(uid);
  final r = Process.runSync('id', ['-u', user]);
  if (r.exitCode != 0) return null;
  final uid = int.tryParse(r.stdout.toString().trim());
  return uid == null ? null : UserId.parse(uid);
}
