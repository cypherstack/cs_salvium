import '../models/pending_transaction.dart';

/// Used inside one wallet's serial queue. Only the exact Dart object returned
/// by prepare can own a payment, even if wallet2 reuses its pointer address.
class PendingDrafts {
  PendingDrafts(this._dispose);

  final void Function(PendingTransaction) _dispose;
  final _held = Set<PendingTransaction>.identity();

  void add(PendingTransaction tx) => _held.add(tx);

  void take(PendingTransaction tx) {
    if (!_held.remove(tx)) throw StateError('Unknown or expired draft');
  }

  void discard(PendingTransaction tx) {
    if (_held.remove(tx)) _dispose(tx);
  }

  void invalidate() {
    while (_held.isNotEmpty) {
      discard(_held.first);
    }
  }
}
