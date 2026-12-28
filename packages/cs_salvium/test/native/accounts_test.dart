import 'dart:async';
import 'dart:io';

import 'package:cs_salvium/cs_salvium.dart';
import 'package:test/test.dart';

void main() {
  group(
    'offline accounts',
    () {
      late Directory root;
      late SalviumWallet wallet;
      setUp(() async {
        root = (Directory('build')..createSync()).createTempSync('accounts-');
        wallet = await SalviumWallet.create(
          path: '${root.absolute.path}/wallet',
          password: '',
          seedType: SalviumSeedType.twentyFive,
        );
      });
      tearDown(() async {
        await wallet.close();
        await root.delete(recursive: true);
      });

      test('registered addresses and empty labels survive reopening', () async {
        final primary = wallet.getAddress().value;
        final accounts = await Future.wait([
          wallet.createAccount(label: 'One'),
          wallet.createAccount(),
        ]);
        expect(accounts.map((e) => e.index), [1, 2]);
        expect(accounts.first.label, 'One');
        await wallet.setAccountLabel(1, 'Café');
        final addresses = await Future.wait([
          wallet.createSubaddress(0),
          wallet.createSubaddress(1, label: 'label'),
          wallet.createSubaddress(1),
          wallet.createSubaddress(2),
        ]);
        expect(addresses.map((e) => e.index), [1, 1, 2, 1]);
        expect(addresses.map((e) => e.value).toSet().length, 4);
        await wallet.setSubaddressLabel(1, 1, 'new');
        await wallet.close();
        wallet = await SalviumWallet.loadWallet(
          path: '${root.absolute.path}/wallet',
          password: '',
        );
        final rows = await wallet.getAccounts();
        expect(rows.map((e) => e.addressCount), [2, 3, 2]);
        expect(rows[0].primaryAddress == primary, isTrue);
        expect(rows[1].label, 'Café');
        expect(rows[2].label, isEmpty);
        expect(
          rows.every(
            (row) =>
                row.balance == BigInt.zero &&
                row.unlockedBalance == BigInt.zero,
          ),
          isTrue,
        );
        final saved = wallet.getAddress(accountIndex: 1, addressIndex: 1);
        expect(saved.value == addresses[1].value, isTrue);
        expect(saved.label, 'new');
        expect(await wallet.getAllTxs(refresh: true), isEmpty);
        expect(await wallet.getTxs(txids: {'absent'}, refresh: true), isEmpty);
        expect(await wallet.getOutputs(refresh: true), isEmpty);
      });

      test('the same seed reconstructs the same account and subaddress',
          () async {
        final seed = wallet.getSeed();
        final one = await wallet.createAccount(label: 'Local');
        final address = await wallet.createSubaddress(one.index);
        await wallet.close();
        wallet = await SalviumWallet.restoreWalletFromSeed(
          path: '${root.absolute.path}/restored',
          password: '',
          seed: seed,
        );
        final restored = await wallet.createAccount();
        expect(restored.primaryAddress == one.primaryAddress, isTrue);
        expect(restored.label, isEmpty);
        final registered = await wallet.createSubaddress(restored.index);
        expect(registered.value == address.value, isTrue);
      });

      test('rejects out of range indexes, empty sources and foreign drafts',
          () async {
        await wallet.createAccount();
        await expectLater(wallet.createSubaddress(-1), throwsRangeError);
        await expectLater(
          wallet.setSubaddressLabel(1, 1, ''),
          throwsRangeError,
        );
        await expectLater(wallet.setAccountLabel(2, ''), throwsRangeError);
        await expectLater(
          wallet.setAccountLabel(0, 'a\x00b'),
          throwsArgumentError,
        );
        final recipient =
            Recipient(address: wallet.getAddress().value, amount: BigInt.one);
        for (final account in [0, 1]) {
          await expectLater(
            wallet.createTx(
              output: recipient,
              priority: TransactionPriority.low,
              accountIndex: account,
            ),
            throwsStateError,
          );
          await expectLater(
            wallet.createTxMultiDest(
              outputs: [recipient, recipient],
              priority: TransactionPriority.low,
              accountIndex: account,
            ),
            throwsStateError,
          );
          await expectLater(
            wallet.createTx(
              output: recipient,
              priority: TransactionPriority.low,
              accountIndex: account,
              sweep: true,
            ),
            throwsStateError,
          );
        }
        await expectLater(wallet.freezeOutput('missing'), throwsStateError);
        await expectLater(wallet.thawOutput('missing'), throwsStateError);
        final forged = PendingTransaction(
          amount: BigInt.one,
          fee: BigInt.one,
          txid: 'test',
          hex: 'test',
          pointerAddress: 1,
          accountIndex: 1,
        );
        await expectLater(wallet.commitTx(forged), throwsStateError);
        await Future.wait([
          wallet.getAccounts(),
          wallet.getOutputs(refresh: true),
          wallet.close(),
        ]);
        await expectLater(wallet.getAccounts(), throwsStateError);
      });

      test('writes and reconnect do not race an active refresh', () async {
        final local = await ServerSocket.bind(InternetAddress.loopbackIPv4, 0);
        final listener = local.listen((socket) => socket.destroy());
        addTearDown(() async {
          await listener.cancel();
          await local.close();
        });
        Future<void> connect() => wallet.connect(
              daemonAddress: 'http://127.0.0.1:${local.port}',
              trusted: false,
            );
        await connect();
        wallet.startSyncing();
        await Future.wait([
          wallet.createAccount(label: 'Local'),
          connect(),
          wallet.createSubaddress(1, label: 'Registered'),
        ]);
        wallet.stopSyncing();
        expect((await wallet.getAccounts())[1].addressCount, 2);
        expect(
          wallet.getAddress(accountIndex: 1, addressIndex: 1).label,
          'Registered',
        );
      });

      test('poll detects an account change without a balance change', () async {
        final events = StreamController<int>();
        final values = StreamIterator(events.stream);
        wallet.pollingInterval = const Duration(milliseconds: 50);
        wallet.addListener(
          WalletListener(
            onBalancesChanged: ({
              required newBalance,
              required newUnlockedBalance,
            }) {
              events.add(1);
            },
            onError: (error, stack) =>
                events.addError(error ?? StateError("Unknown error"), stack),
          ),
        );
        wallet.startListeners();
        try {
          expect(await values.moveNext(), isTrue);
          await wallet.createAccount();
          expect(await values.moveNext(), isTrue);
        } finally {
          wallet.stopListeners();
          await values.cancel();
          await events.close();
        }
      });
    },
    skip: Platform.environment['CS_SALVIUM_NATIVE_TESTS'] != '1'
        ? 'Set CS_SALVIUM_NATIVE_TESTS=1 and load the native library'
        : false,
  );
}
