import 'package:is_airlock_api/is_airlock_api.dart' show Allow;

/// When an allow stops letting anything act on it: nothing may be
/// dispatched or granted for it from its own `validUntil` on.
extension AllowExpiry on Allow<Object?> {
  bool hasExpiredAt(DateTime now) => !now.isBefore(validUntil);
}
