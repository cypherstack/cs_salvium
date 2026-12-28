import 'package:cs_salvium/cs_salvium.dart';
import 'package:cs_salvium/src/isolated/pending_drafts.dart';
import 'package:test/test.dart';

PendingTransaction draft(int pointer) => PendingTransaction(
      amount: BigInt.one,
      fee: BigInt.one,
      txid: 'test',
      hex: 'test',
      pointerAddress: pointer,
      accountIndex: 1,
    );

void main() {
  test('wallet changes invalidate all held drafts exactly once', () {
    final disposed = <PendingTransaction>[];
    final drafts = PendingDrafts(disposed.add);
    final first = draft(1);
    final cancelled = draft(2);
    final other = draft(3);
    drafts.add(first);
    drafts.add(cancelled);
    drafts.add(other);
    drafts.discard(cancelled);
    drafts.invalidate();
    drafts.invalidate();
    drafts.discard(first);
    expect(disposed, [cancelled, first, other]);

    final next = draft(1); // Simulated pointer reuse.
    drafts.add(next);
    expect(() => drafts.take(first), throwsStateError);
    expect(() => drafts.take(other), throwsStateError);
    drafts.take(next);
    expect(() => drafts.take(next), throwsStateError);
    drafts.invalidate();
    expect(disposed, hasLength(3));
  });
}
