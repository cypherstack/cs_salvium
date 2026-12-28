import 'package:cs_salvium/src/isolated/account_history.dart';
import 'package:test/test.dart';

void main() {
  test('full and filtered history retain every owned row of a hash', () {
    const rows = [
      ('shared', 1, 0, true),
      ('shared', 2, 1, false),
      ('other', 1, 1, false),
      ('shared', 1, 1, false),
      ('shared', 2, 2, false),
    ];
    for (final filter in [
      null,
      {'shared'},
      <String>{},
    ]) {
      final result = readHistoryRows(
        count: rows.length,
        read: (index) => rows[index],
        hash: (row) => row.$1,
        decode: (row, id) => row,
        txids: filter,
      );
      expect(
        result,
        rows.where((row) => filter == null || filter.contains(row.$1)),
      );
    }
  });

  test(
    'poll detects transfers with unchanged totals, discovery, unlock and reorg',
    () {
      final poll = AccountPoll();
      bool changed(
        List<(int, int, int)> balances, [
        String id = 'a',
        int height = 90,
      ]) =>
          poll.changed(balances, [(id, 1, 1, false, height, false, false)], []);
      expect(changed([(1, 0, 0), (2, 70, 50)]), isTrue);
      expect(changed([(1, 0, 0), (2, 70, 50)]), isFalse);
      expect(changed([(1, 0, 0), (2, 70, 50), (1, 0, 0)]), isTrue);
      expect(changed([(1, 0, 0), (2, 40, 20), (1, 30, 30)]), isTrue);
      expect(changed([(1, 0, 0), (2, 40, 40), (1, 30, 30)]), isTrue);
      expect(
        changed([(1, 0, 0), (2, 40, 40), (1, 30, 30)], 'replacement'),
        isTrue,
      );
      expect(
        changed([(1, 0, 0), (2, 40, 40), (1, 30, 30)], 'replacement', 87),
        isTrue,
      );
    },
  );
  test(
    'output transitions trigger refresh independently of totals and rows',
    () {
      final poll = AccountPoll();
      bool changed(bool spent, bool unlocked, bool frozen) => poll.changed(
            [(1, 10, 0)],
            [],
            [('hash', 0, 0, 1, spent ? 40 : 0, spent, unlocked, frozen)],
          );
      expect(changed(false, false, false), isTrue);
      expect(changed(false, false, false), isFalse);
      expect(changed(false, true, false), isTrue);
      expect(changed(false, true, true), isTrue);
      expect(changed(true, true, false), isTrue);
      expect(changed(false, true, false), isTrue);
    },
  );
}
