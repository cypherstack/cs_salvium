import 'dart:async';
import 'dart:ffi';
import 'dart:isolate';

import 'package:meta/meta.dart';

import '../../cs_salvium.dart';
import '../deprecated/get_height_by_date.dart';
import '../isolated/account_history.dart';
import '../isolated/input_selection.dart';
import '../isolated/pending_drafts.dart';
// ignore: unnecessary_import
import '../enums/tx_type.dart'; // TODO: use directly once Output exposes typed asset/type fields
import '../ffi_bindings/salvium_wallet_bindings.dart' as sal_ffi;
import '../ffi_bindings/salvium_wallet_manager_bindings.dart' as sal_wm_ffi;

const _kTwentyFiveWordSeedCacheKey = "cs_salvium.twentyFive.seed";

class SalviumWallet extends Wallet {
  // internal constructor
  SalviumWallet._(Pointer<Void> pointer) : _walletPointer = pointer;

  // shared pointer
  static Pointer<Void>? _walletManagerPointerCached;
  static final Pointer<Void> _walletManagerPointer = Pointer.fromAddress(
    (() {
      try {
        // salvium.printStarts = true;
        _walletManagerPointerCached ??= sal_wm_ffi.getWalletManager();
        Logging.log?.i("ptr: $_walletManagerPointerCached");
      } catch (e, s) {
        Logging.log?.e("Failed to initialize wm ptr", error: e, stackTrace: s);
      }
      return _walletManagerPointerCached!.address;
    })(),
  );

  // All asynchronous native operations on one wallet share a queue. A
  // failed operation must not poison the next one or prevent closing.
  Future<void> _tail = Future.value();
  Future<T> _run<T>(FutureOr<T> Function() action) {
    if (isClosing || isClosed()) {
      return Future.error(StateError('Wallet is closed'));
    }
    final next = _tail.then((_) => action());
    _tail = next.then<void>((_) {}, onError: (Object _) {});
    return next;
  }

  final _poll = AccountPoll();
  late final _drafts = PendingDrafts(_dispose);
  bool _syncing = false;
  bool _refreshMayBeRunning = false;
  bool _paused = false;

  /// pauseRefresh prevents a new scan but doesn't wait for the current one.
  /// The pinned store implementation takes LOCK_REFRESH, so wait on it before
  /// mutating wallet2's address table, output selection or daemon connection.
  Future<T> _exclusive<T>(
    FutureOr<T> Function() operation, {
    bool payment = false,
    bool invalidateDrafts = false,
  }) =>
      _run(() async {
        final wallet = _getWalletPointer();
        // Retire old handles before an attempted change, including failures.
        if (invalidateDrafts) _drafts.invalidate();
        _paused = true;
        try {
          if (_refreshMayBeRunning) {
            sal_ffi.pauseWalletRefresh(wallet);
            try {
              await _store();
            } catch (_) {
              _drafts.invalidate();
              rethrow;
            }
            _refreshMayBeRunning = false;
          }
          return await operation();
        } finally {
          _paused = false;
          if (_syncing && !isClosing) {
            _refreshMayBeRunning = true;
            sal_ffi.startWalletRefresh(wallet);
          } else if (payment) {
            // wallet2 may restart refresh inside payment creation or commit.
            sal_ffi.pauseWalletRefresh(wallet);
            _refreshMayBeRunning = true;
          }
        }
      });

  // instance pointers
  Pointer<Void>? _coinsPointer;
  Pointer<Void>? _transactionHistoryPointer;
  Pointer<Void>? _walletPointer;
  Pointer<Void> _getWalletPointer() {
    if (_walletPointer == null) {
      throw Exception("SalviumWallet was closed!");
    }
    return _walletPointer!;
  }

  // ===========================================================================
  //  ==== private helpers =====================================================

  Transaction _transactionFrom(Pointer<Void> infoPointer) {
    final transfers = sal_ffi.transactionTransfers(infoPointer);
    return Transaction(
      isPoolPending: sal_ffi.isPoolPending(infoPointer),
      isFailed: sal_ffi.isFailed(infoPointer),
      transfers: [
        for (final entry in transfers)
          Recipient(
            address: entry['address']!,
            amount: BigInt.parse(entry['amount']!),
          ),
      ],
      asset: sal_ffi.getTransactionInfoAsset(infoPointer),
      displayLabel: sal_ffi.getTransactionInfoLabel(infoPointer),
      description: sal_ffi.getTransactionInfoDescription(infoPointer),
      fee: BigInt.from(sal_ffi.getTransactionInfoFee(infoPointer)),
      confirmations: sal_ffi.getTransactionInfoConfirmations(infoPointer),
      blockHeight: sal_ffi.getTransactionInfoBlockHeight(infoPointer),
      accountIndex: sal_ffi.getTransactionInfoAccount(infoPointer),
      addressIndexes: sal_ffi.getTransactionSubaddressIndexes(infoPointer),
      paymentId: sal_ffi.getTransactionInfoPaymentId(infoPointer),
      amount: BigInt.from(sal_ffi.getTransactionInfoAmount(infoPointer)),
      isSpend: sal_ffi.getTransactionInfoIsSpend(infoPointer),
      hash: sal_ffi.getTransactionInfoHash(infoPointer),
      key: getTxKey(sal_ffi.getTransactionInfoHash(infoPointer)),
      timeStamp: DateTime.fromMillisecondsSinceEpoch(
        sal_ffi.getTransactionInfoTimestamp(infoPointer) * 1000,
      ),
      type: TxType.values.firstWhere(
        (e) => e.value == sal_ffi.getTransactionInfoType(infoPointer),
      ),
      minConfirms: MinConfirms.salvium,
    );
  }

  // ===========================================================================
  //  ==== static factory constructor functions ================================

  /// Creates a new Salvium wallet with the specified parameters and seed type.
  ///
  /// This function initializes a new [SalviumWallet] instance at the specified path
  /// and with the provided password. The type of seed generated depends on the
  /// [SalviumSeedType] parameter. Optionally, it allows creating a deprecated
  /// 14-word seed wallet if necessary.
  ///
  /// ### Parameters:
  /// - **path** (`String`, required): The file path where the wallet will be created.
  /// - **password** (`String`, required): The password used to secure the wallet.
  /// - **language** (`String`, optional): The mnemonic language for seed generation.
  ///   Defaults to `"English"`.
  /// - **seedType** (`SalviumSeedType`, required): Specifies the seed type for the wallet:
  ///   - `fourteen`: 14-word seed (deprecated).
  ///   - `sixteen`: 16-word seed (uses polyseed).
  ///   - `twentyFive`: 25-word seed.
  /// - **networkType** (`int`, optional): Specifies the Salvium network type:
  ///   - `0`: Mainnet (default).
  ///   - `1`: Testnet.
  ///   - `2`: Stagenet.
  /// - **overrideDeprecated14WordSeedException** (`bool`, optional): If `true`, allows
  ///   creation of a 14-word seed wallet despite its deprecation. Defaults to `false`.
  ///
  /// ### Returns:
  /// A `Future` that resolves to an instance of [SalviumWallet] once the wallet
  /// is successfully created.
  ///
  /// ### Example:
  /// ```dart
  /// final wallet = await SalviumWallet.create(
  ///   path: '/path/to/new_wallet',
  ///   password: 'secure_password',
  ///   seedType: SalviumSeedType.twentyFive,
  ///   networkType: 0,
  /// );
  /// ```
  static Future<SalviumWallet> create({
    required String path,
    required String password,
    String language = "English",
    required SalviumSeedType seedType,
    int networkType = 0,
    bool overrideDeprecated14WordSeedException = false,
    String seedOffset = "",
  }) async {
    final walletManagerPointerAddress = _walletManagerPointer.address;
    final Pointer<Void> walletPointer;

    switch (seedType) {
      // case SalviumSeedType.fourteen:
      //   if (!overrideDeprecated14WordSeedException) {
      //     throw Exception(
      //       "New 14 word seed wallet creation is deprecated. "
      //       "If you really need this, "
      //       "set overrideDeprecated14WordSeedException to true.",
      //     );
      //   }
      //
      //   walletPointer = wow_ffi.create14WordSeed(
      //     path: path,
      //     password: password,
      //     language: language,
      //     networkType: networkType,
      //   );
      //
      //   // get the generated seed
      //   final seed = wow_ffi.getWalletCacheAttribute(
      //     walletPointer,
      //     key: "cake.seed",
      //   );
      //   // store generated seed with the correct cache key
      //   wow_ffi.setWalletCacheAttribute(
      //     walletPointer,
      //     key: _kFourteenWordSeedCacheKey,
      //     value: seed,
      //   );
      //   break;
      //
      case SalviumSeedType.sixteen:
        final seed = sal_ffi.createPolyseed(language: language);
        walletPointer = Pointer<Void>.fromAddress(
          await Isolate.run(
            () => sal_wm_ffi
                .createWalletFromPolyseed(
                  Pointer.fromAddress(walletManagerPointerAddress),
                  path: path,
                  password: password,
                  mnemonic: seed,
                  seedOffset: seedOffset,
                  newWallet: true,
                  restoreHeight: 0, // ignored by core underlying code
                  kdfRounds: 1,
                )
                .address,
          ),
        );
        break;

      case SalviumSeedType.twentyFive:
        walletPointer = Pointer<Void>.fromAddress(
          await Isolate.run(
            () => sal_wm_ffi
                .createWallet(
                  Pointer.fromAddress(walletManagerPointerAddress),
                  path: path,
                  password: password,
                  language: language,
                  networkType: networkType,
                )
                .address,
          ),
        );
        break;
    }

    sal_ffi.checkWalletStatus(walletPointer);

    final address = walletPointer.address;
    await Isolate.run(() {
      sal_ffi.storeWallet(Pointer.fromAddress(address), path: path);
    });

    final wallet = SalviumWallet._(walletPointer);
    return wallet;
  }

  /// Restores a Salvium wallet from a mnemonic seed phrase.
  ///
  /// ### Parameters:
  /// - **path** (`String`, required): The file path where the wallet will be stored.
  /// - **password** (`String`, required): The password used to encrypt the wallet file.
  /// - **seed** (`String`, required): The mnemonic seed phrase for restoring the wallet.
  /// - **networkType** (`int`, optional): Specifies the Salvium network type to use:
  ///   - `0`: Mainnet (default)
  ///   - `1`: Testnet
  ///   - `2`: Stagenet
  /// - **restoreHeight** (`int`, optional): The blockchain height from which to start
  ///   synchronizing the wallet. Defaults to `0`, starting from the genesis block.
  ///   NOTE: THIS IS ONLY USED BY 25 WORD SEEDS!
  ///
  /// ### Returns:
  /// A `Future` that resolves to an instance of [SalviumWallet] upon successful restoration.
  ///
  /// ### Example:
  /// ```dart
  /// final wallet = await SalviumWallet.restoreWalletFromSeed(
  ///   path: '/path/to/wallet',
  ///   password: 'secure_password',
  ///   seed: 'mnemonic seed phrase here',
  ///   networkType: 0,
  ///   restoreHeight: 200000, // Start from a specific block height
  /// );
  /// ```
  static Future<SalviumWallet> restoreWalletFromSeed({
    required String path,
    required String password,
    required String seed,
    int networkType = 0,
    int restoreHeight = 0,
    String seedOffset = "",
  }) async {
    final walletManagerPointerAddress = _walletManagerPointer.address;
    final Pointer<Void> walletPointer;
    final seedLength = seed.split(' ').length;
    if (seedLength == 25) {
      walletPointer = Pointer<Void>.fromAddress(
        await Isolate.run(
          () => sal_wm_ffi
              .recoveryWallet(
                Pointer.fromAddress(walletManagerPointerAddress),
                path: path,
                password: password,
                mnemonic: seed,
                restoreHeight: restoreHeight,
                seedOffset: seedOffset,
                networkType: networkType,
              )
              .address,
        ),
      );
    } else if (seedLength == 16) {
      walletPointer = Pointer<Void>.fromAddress(
        await Isolate.run(
          () => sal_wm_ffi
              .createWalletFromPolyseed(
                Pointer.fromAddress(walletManagerPointerAddress),
                path: path,
                password: password,
                mnemonic: seed,
                seedOffset: seedOffset,
                newWallet: false,
                restoreHeight: 0, // ignored by core underlying code
                kdfRounds: 1,
                networkType: networkType,
              )
              .address,
        ),
      );
      // } else if (seedLength == 14) {
      //   walletPointer = sal_ffi.restore14WordSeed(
      //     path: path,
      //     password: password,
      //     language: seed, // yes the "language" param is misnamed
      //     networkType: networkType,
      //   );
      //   restoreHeight = sal_ffi.getWalletRefreshFromBlockHeight(walletPointer);
      //   // store seed with the correct cache key
      //   sal_ffi.setWalletCacheAttribute(
      //     walletPointer,
      //     key: _kTwentyFiveWordSeedCacheKey,
      //     value: seed,
      //   );
    } else {
      throw Exception("Bad seed length: $seedLength");
    }

    sal_ffi.checkWalletStatus(walletPointer);

    final address = walletPointer.address;
    await Isolate.run(() {
      sal_ffi.storeWallet(Pointer.fromAddress(address), path: path);
    });

    final wallet = SalviumWallet._(walletPointer);
    return wallet;
  }

  /// Creates a view-only Salvium wallet.
  ///
  /// This function initializes a view-only [SalviumWallet] instance, which allows the
  /// user to monitor incoming transactions and view their wallet balance without
  /// having spending capabilities. This is useful for scenarios where tracking
  /// wallet activity is required without spending authority.
  ///
  /// ### Parameters:
  /// - **path** (`String`, required): The file path where the view-only wallet will be stored.
  /// - **password** (`String`, required): The password to encrypt the wallet file.
  /// - **address** (`String`, required): The public address associated with the wallet.
  /// - **viewKey** (`String`, required): The private view key, granting read access
  ///   to the wallet's transaction history.
  /// - **networkType** (`int`, optional): Specifies the Salvium network type:
  ///   - `0`: Mainnet (default)
  ///   - `1`: Testnet
  ///   - `2`: Stagenet
  /// - **restoreHeight** (`int`, optional): The blockchain height from which to start
  ///   synchronizing the wallet. Defaults to `0`, starting from the genesis block.
  ///
  /// ### Returns:
  /// A new instance of [SalviumWallet] with view-only access, allowing tracking
  /// of the specified wallet without spending permissions.
  ///
  /// ### Example:
  /// ```dart
  /// final viewOnlyWallet = SalviumWallet.createViewOnlyWallet(
  ///   path: '/path/to/view_only_wallet',
  ///   password: 'secure_password',
  ///   address: 'public_address_here',
  ///   viewKey: 'view_key_here',
  ///   networkType: 0,
  ///   restoreHeight: 50000, // Sync from a specific block height
  /// );
  /// ```
  ///
  /// ### Errors:
  /// Throws an error if the provided address or view key is invalid, or if the wallet
  /// cannot be created due to other issues.
  ///
  /// ### Notes:
  /// - This wallet type allows viewing incoming transactions and balance but
  ///   does not grant spending capability.
  static Future<SalviumWallet> createViewOnlyWallet({
    required String path,
    required String password,
    required String address,
    required String viewKey,
    int networkType = 0,
    int restoreHeight = 0,
  }) async =>
      await restoreWalletFromKeys(
        path: path,
        password: password,
        language: "", // not used when the viewKey is not empty
        address: address,
        viewKey: viewKey,
        spendKey: "",
        networkType: networkType,
        restoreHeight: restoreHeight,
      );

  /// Restores a Salvium wallet from private keys and address.
  ///
  /// This function creates a new [SalviumWallet] instance from the provided
  /// address, view key, and spend key, allowing recovery of a previously
  /// existing wallet. Specify the wallet file’s path, password, and optional
  /// network type and restore height to customize the wallet creation process.
  ///
  /// ### Parameters:
  /// - **path** (`String`, required): The file path where the wallet will be stored.
  /// - **password** (`String`, required): The password to encrypt the wallet file.
  /// - **language** (`String`, required): The mnemonic language for any future
  ///   seed generation.
  /// - **address** (`String`, required): The public address of the wallet to restore.
  /// - **viewKey** (`String`, required): The private view key associated with the wallet.
  /// - **spendKey** (`String`, required): The private spend key associated with the wallet.
  /// - **networkType** (`int`, optional): Specifies the Salvium network type:
  ///   - `0`: Mainnet (default)
  ///   - `1`: Testnet
  ///   - `2`: Stagenet
  /// - **restoreHeight** (`int`, optional): The blockchain height from which to start
  ///   synchronizing the wallet. Defaults to `0`, starting from the genesis block.
  ///
  /// ### Returns:
  /// An instance of [SalviumWallet] representing the restored wallet.
  ///
  /// ### Example:
  /// ```dart
  /// final wallet = SalviumWallet.restoreWalletFromKeys(
  ///   path: '/path/to/wallet',
  ///   password: 'secure_password',
  ///   language: 'English',
  ///   address: 'public_address_here',
  ///   viewKey: 'view_key_here',
  ///   spendKey: 'spend_key_here',
  ///   networkType: 0,
  ///   restoreHeight: 100000, // Start syncing from a specific block height
  /// );
  /// ```
  ///
  /// ### Errors:
  /// Throws an error if the provided keys or address are invalid, or if the wallet
  /// cannot be restored due to other issues.
  static Future<SalviumWallet> restoreWalletFromKeys({
    required String path,
    required String password,
    required String language,
    required String address,
    required String viewKey,
    required String spendKey,
    int networkType = 0,
    int restoreHeight = 0,
  }) async {
    final walletManagerPointerAddress = _walletManagerPointer.address;
    final walletPointer = Pointer<Void>.fromAddress(
      await Isolate.run(
        () => sal_wm_ffi
            .createWalletFromKeys(
              Pointer.fromAddress(walletManagerPointerAddress),
              path: path,
              password: password,
              language: language,
              addressString: address,
              viewKeyString: viewKey,
              spendKeyString: spendKey,
              networkType: networkType,
              restoreHeight: restoreHeight,
            )
            .address,
      ),
    );

    sal_ffi.checkWalletStatus(walletPointer);

    final wallet = SalviumWallet._(walletPointer);
    return wallet;
  }

  /// Restores a Salvium wallet and creates a seed from a private spend key.
  ///
  /// ### Parameters:
  /// - **path** (`String`, required): The file path where the wallet will be stored.
  /// - **password** (`String`, required): The password to encrypt the wallet file.
  /// - **language** (`String`, required): The mnemonic language for any future
  ///   seed generation or wallet recovery prompts.
  /// - **spendKey** (`String`, required): The private spend key associated with the wallet.
  /// - **networkType** (`int`, optional): Specifies the Salvium network type:
  ///   - `0`: Mainnet (default)
  ///   - `1`: Testnet
  ///   - `2`: Stagenet
  /// - **restoreHeight** (`int`, optional): The blockchain height from which to start
  ///   synchronizing the wallet. Defaults to `0`, starting from the genesis block.
  ///
  /// ### Returns:
  /// An instance of [SalviumWallet] representing the restored wallet with full access
  /// to the funds associated with the given spend key.
  ///
  /// ### Example:
  /// ```dart
  /// final wallet = SalviumWallet.restoreDeterministicWalletFromSpendKey(
  ///   path: '/path/to/wallet',
  ///   password: 'secure_password',
  ///   language: 'English',
  ///   spendKey: 'spend_key_here',
  ///   networkType: 0,
  ///   restoreHeight: 100000, // Start syncing from a specific block height
  /// );
  /// ```
  ///
  /// ### Errors:
  /// Throws an error if the provided spend key is invalid, or if the wallet cannot be
  /// restored due to other I/O issues.
  ///
  /// ### Notes:
  /// - This method is useful for users who have lost their mnemonic seed but still have
  ///   access to their spend key. It allows for full wallet recovery, including access
  ///   to balances and transaction history.
  static Future<SalviumWallet> restoreDeterministicWalletFromSpendKey({
    required String path,
    required String password,
    required String language,
    required String spendKey,
    int networkType = 0,
    int restoreHeight = 0,
  }) async {
    final walletManagerPointerAddress = _walletManagerPointer.address;
    final walletPointer = Pointer<Void>.fromAddress(
      await Isolate.run(
        () => sal_wm_ffi
            .createDeterministicWalletFromSpendKey(
              Pointer.fromAddress(walletManagerPointerAddress),
              path: path,
              password: password,
              language: language,
              spendKeyString: spendKey,
              newWallet: true,
              restoreHeight: restoreHeight,
              networkType: networkType,
            )
            .address,
      ),
    );

    sal_ffi.checkWalletStatus(walletPointer);

    final wallet = SalviumWallet._(walletPointer);
    await wallet.save();
    return wallet;
  }

  /// Loads an existing Salvium wallet from the specified path with the provided password.
  ///
  /// ### Parameters:
  /// - **path** (`String`, required): The file path to the existing wallet file to be loaded.
  /// - **password** (`String`, required): The password used to decrypt the wallet file.
  /// - **networkType** (`int`, optional): Specifies the Salvium network type:
  ///   - `0`: Mainnet (default)
  ///   - `1`: Testnet
  ///   - `2`: Stagenet
  ///
  /// ### Returns:
  /// An instance of [SalviumWallet] representing the loaded wallet.
  ///
  /// ### Example:
  /// ```dart
  /// final wallet = SalviumWallet.loadWallet(
  ///   path: '/path/to/existing_wallet',
  ///   password: 'secure_password',
  ///   networkType: 0,
  /// );
  /// ```
  ///
  /// ### Errors:
  /// Throws an error if the wallet file cannot be found, the password is incorrect,
  /// or the file cannot be read due to other I/O issues.
  static Future<SalviumWallet> loadWallet({
    required String path,
    required String password,
    int networkType = 0,
  }) async {
    final walletManagerPointerAddress = _walletManagerPointer.address;
    final walletPointer = Pointer<Void>.fromAddress(
      await Isolate.run(
        () => sal_wm_ffi
            .openWallet(
              Pointer.fromAddress(walletManagerPointerAddress),
              path: path,
              password: password,
              networkType: networkType,
            )
            .address,
      ),
    );

    sal_ffi.checkWalletStatus(walletPointer);

    final wallet = SalviumWallet._(walletPointer);

    return wallet;
  }

  // ===========================================================================
  // special check to see if wallet exists
  static bool isWalletExist(String path) =>
      sal_wm_ffi.walletExists(_walletManagerPointer, path);

  // ===========================================================================
  // === Internal overrides ====================================================

  @override
  @protected
  Future<void> refreshOutputs() => _run(_refreshOutputs);

  Future<void> _refreshOutputs() async {
    _coinsPointer = sal_ffi.getCoinsPointer(_getWalletPointer());
    final pointerAddress = _coinsPointer!.address;
    await Isolate.run(() {
      sal_ffi.refreshCoins(Pointer.fromAddress(pointerAddress));
    });
  }

  @override
  @protected
  Future<void> refreshTransactions() => _run(_refreshTransactions);

  Future<void> _refreshTransactions() async {
    _transactionHistoryPointer = sal_ffi.getTransactionHistoryPointer(
      _getWalletPointer(),
    );
    final pointerAddress = _transactionHistoryPointer!.address;

    await Isolate.run(() {
      sal_ffi.refreshTransactionHistory(Pointer.fromAddress(pointerAddress));
    });
  }

  @override
  @protected
  int transactionCount() =>
      sal_ffi.getTransactionHistoryCount(_transactionHistoryPointer!);

  // ===========================================================================
  // === Overrides =============================================================

  @override
  int getCurrentWalletSyncingHeight() =>
      sal_ffi.getWalletBlockChainHeight(_getWalletPointer());

  @override
  int getBlockChainHeightByDate(DateTime date) {
    // TODO: find something not hardcoded
    return getSalviumHeightByDate(date: date);
  }

  @override
  Future<void> connect({
    required String daemonAddress,
    required bool trusted,
    String? daemonUsername,
    String? daemonPassword,
    bool useSSL = false,
    bool isLightWallet = false,
    String? socksProxyAddress,
  }) =>
      _exclusive(
        () => _connect(
          daemonAddress: daemonAddress,
          trusted: trusted,
          daemonUsername: daemonUsername,
          daemonPassword: daemonPassword,
          useSSL: useSSL,
          isLightWallet: isLightWallet,
          socksProxyAddress: socksProxyAddress,
        ),
        invalidateDrafts: true,
      );

  Future<void> _connect({
    required String daemonAddress,
    required bool trusted,
    String? daemonUsername,
    String? daemonPassword,
    bool useSSL = false,
    bool isLightWallet = false,
    String? socksProxyAddress,
  }) async {
    final pointerAddress = _getWalletPointer().address;

    final initialized = await Isolate.run(() {
      return sal_ffi.initWallet(
        Pointer.fromAddress(pointerAddress),
        daemonAddress: daemonAddress,
        daemonUsername: daemonUsername ?? "",
        daemonPassword: daemonPassword ?? "",
        proxyAddress: socksProxyAddress ?? "",
        useSsl: useSSL,
        lightWallet: isLightWallet,
      );
    });

    sal_ffi.checkWalletStatus(_getWalletPointer());

    if (!initialized) {
      throw StateError('Failed to initialize daemon connection');
    }
    sal_ffi.setTrustedDaemon(_getWalletPointer(), arg: trusted);
  }

  // @override
  // Future<bool> createViewOnlyWalletFromCurrentWallet({
  //   required String path,
  //   required String password,
  //   String language = "English",
  // }) async {
  //   return await Isolate.run(
  //     () => salvium.Wallet_createWatchOnly(
  //       _getWalletPointer(),
  //       path: path,
  //       password: password,
  //       language: language,
  //     ),
  //   );
  // }

  @override
  bool isViewOnly() {
    final isWatchOnly = sal_ffi.isWatchOnly(_getWalletPointer());
    return isWatchOnly;
  }

  // @override
  // void setProxyUri(String proxyUri) {
  //   salvium.Wallet_setProxy(_getWalletPointer(), address: proxyUri);
  // }

  @override
  Future<bool> isConnectedToDaemon() => _run(_isConnectedToDaemon);

  Future<bool> _isConnectedToDaemon() async {
    final address = _getWalletPointer().address;
    final result = await Isolate.run(() {
      return sal_ffi.isConnected(Pointer.fromAddress(address));
    });
    return result == 1;
  }

  @override
  Future<bool> isSynced() => _run(_isSynced);

  Future<bool> _isSynced() async {
    // So `Wallet_synchronized` will return true even if doing a rescan.
    // As such, we'll just do an approximation and assume (probably wrongly so)
    // that current sync/scan height and daemon height calls will return sane
    // values.
    final current = getCurrentWalletSyncingHeight();
    final daemonHeight = getDaemonHeight();

    // if difference is less than an arbitrary low but non zero value, then make
    // the call to `Wallet_synchronized`
    if (daemonHeight > 0 && daemonHeight - current < 10) {
      final address = _getWalletPointer().address;
      final result = await Isolate.run(() {
        return sal_ffi.isSynchronized(Pointer.fromAddress(address));
      });
      return result;
    }

    return false;
  }

  @override
  String getPath() {
    final path = sal_ffi.getWalletPath(_getWalletPointer());
    return path;
  }

  @override
  String getSeed({String seedOffset = ""}) {
    final fourteen = sal_ffi.getWalletCacheAttribute(
      _getWalletPointer(),
      key: _kTwentyFiveWordSeedCacheKey,
    );
    if (fourteen != "") {
      return fourteen;
    }

    final polySeed = sal_ffi.getWalletPolyseed(
      _getWalletPointer(),
      passphrase: seedOffset,
    );
    if (polySeed != "") {
      return polySeed;
    }
    final legacy = sal_ffi.getWalletSeed(
      _getWalletPointer(),
      seedOffset: seedOffset,
    );
    return legacy;
  }

  @override
  String getSeedLanguage() {
    final language = sal_ffi.getWalletSeedLanguage(_getWalletPointer());
    return language;
  }

  @override
  String getPrivateSpendKey() {
    return sal_ffi.getWalletSecretSpendKey(_getWalletPointer());
  }

  @override
  String getPrivateViewKey() {
    return sal_ffi.getWalletSecretViewKey(_getWalletPointer());
  }

  @override
  String getPublicSpendKey() {
    return sal_ffi.getWalletPublicSpendKey(_getWalletPointer());
  }

  @override
  String getPublicViewKey() {
    return sal_ffi.getWalletPublicViewKey(_getWalletPointer());
  }

  @override
  Address getAddress({int accountIndex = 0, int addressIndex = 0}) {
    final wallet = _account(accountIndex);
    RangeError.checkValueInInterval(
      addressIndex,
      0,
      0xffffffff,
      'addressIndex',
    );
    return Address(
      value: sal_ffi.getWalletAddress(
        wallet,
        accountIndex: accountIndex,
        addressIndex: addressIndex,
      ),
      account: accountIndex,
      index: addressIndex,
      label: addressIndex < sal_ffi.addressCount(wallet, accountIndex)
          ? sal_ffi.addressLabel(wallet, accountIndex, addressIndex)
          : '',
    );
  }

  @override
  int getDaemonHeight() {
    return sal_ffi.getDaemonBlockChainHeight(_getWalletPointer());
  }

  @override
  int getRefreshFromBlockHeight() =>
      sal_ffi.getWalletRefreshFromBlockHeight(_getWalletPointer());

  @override
  void setRefreshFromBlockHeight(int startHeight) {
    sal_ffi.setWalletRefreshFromBlockHeight(
      _getWalletPointer(),
      refreshFromBlockHeight: startHeight,
    );
  }

  @override
  void startSyncing({Duration interval = const Duration(seconds: 10)}) {
    _syncing = true;
    if (_paused) return;
    _refreshMayBeRunning = true;
    sal_ffi.setWalletAutoRefreshInterval(
      _getWalletPointer(),
      millis: interval.inMilliseconds,
    );
    sal_ffi.refreshWalletAsync(_getWalletPointer());
    sal_ffi.startWalletRefresh(_getWalletPointer());
  }

  @override
  void stopSyncing() {
    _syncing = false;
    if (_paused) return;
    sal_ffi.pauseWalletRefresh(_getWalletPointer());
    sal_ffi.stopWallet(_getWalletPointer());
  }

  // /// returns true on success
  // @override
  // Future<bool> rescanSpent() async {
  //   final address = _getWalletPointer().address;
  //   final result = await Isolate.run(() {
  //     return salvium.Wallet_rescanSpent(Pointer.fromAddress(address));
  //   });
  //   return result;
  // }

  /// returns true on success
  @override
  Future<bool> rescanBlockchain() =>
      _exclusive(_rescanBlockchain, invalidateDrafts: true);

  Future<bool> _rescanBlockchain() async {
    final address = _getWalletPointer().address;
    final result = await Isolate.run(() {
      return sal_ffi.rescanWalletBlockchain(Pointer.fromAddress(address));
    });
    return result;
  }

  @override
  BigInt getBalance({int accountIndex = 0}) => BigInt.from(
        sal_ffi.getWalletBalance(
          _account(accountIndex),
          accountIndex: accountIndex,
        ),
      );

  @override
  BigInt getUnlockedBalance({int accountIndex = 0}) => BigInt.from(
        sal_ffi.getWalletUnlockedBalance(
          _account(accountIndex),
          accountIndex: accountIndex,
        ),
      );

  Pointer<Void> _account(int index) {
    final wallet = _getWalletPointer();
    RangeError.checkValueInInterval(
      index,
      0,
      sal_ffi.accountCount(wallet) - 1,
      'accountIndex',
    );
    return wallet;
  }

  Account _readAccount(int index) {
    final wallet = _account(index);
    return Account(
      index: index,
      label: sal_ffi.addressLabel(wallet, index, 0),
      primaryAddress: sal_ffi.getWalletAddress(wallet, accountIndex: index),
      addressCount: sal_ffi.addressCount(wallet, index),
      balance: getBalance(accountIndex: index),
      unlockedBalance: getUnlockedBalance(accountIndex: index),
    );
  }

  @override
  Future<List<Account>> getAccounts() => _run(
        () => List.generate(
          sal_ffi.accountCount(_getWalletPointer()),
          _readAccount,
          growable: false,
        ),
      );

  Future<T> _write<T>(T Function(Pointer<Void>) change) => _exclusive(() async {
        final wallet = _getWalletPointer();
        final value = change(wallet);
        sal_ffi.checkWalletStatus(wallet);
        await _store();
        return value;
      });

  @override
  Future<Account> createAccount({String label = ''}) => _write((wallet) {
        final i = sal_ffi.accountCount(wallet);
        sal_ffi.addAccount(wallet, label);
        if (sal_ffi.accountCount(wallet) != i + 1) {
          throw StateError('Account was not registered');
        }
        return _readAccount(i);
      });

  @override
  Future<void> setAccountLabel(int accountIndex, String label) =>
      setSubaddressLabel(accountIndex, 0, label);

  @override
  Future<Address> createSubaddress(int accountIndex, {String label = ''}) =>
      _write((wallet) {
        _account(accountIndex);
        final i = sal_ffi.addressCount(wallet, accountIndex);
        sal_ffi.addSubaddress(wallet, accountIndex, label);
        if (sal_ffi.addressCount(wallet, accountIndex) != i + 1) {
          throw StateError('Address was not registered');
        }
        return getAddress(accountIndex: accountIndex, addressIndex: i);
      });

  @override
  Future<void> setSubaddressLabel(
    int accountIndex,
    int addressIndex,
    String label,
  ) =>
      _write((wallet) {
        _account(accountIndex);
        RangeError.checkValueInInterval(
          addressIndex,
          0,
          sal_ffi.addressCount(wallet, accountIndex) - 1,
          'addressIndex',
        );
        sal_ffi.setAddressLabel(wallet, accountIndex, addressIndex, label);
      });

  @override
  String getTxKey(String txid) {
    return sal_ffi.getTxKey(_getWalletPointer(), txid: txid);
  }

  @override
  Future<Transaction> getTx(String txid, {bool refresh = false}) async =>
      (await getTxs(txids: {txid}, refresh: refresh)).first;

  @override
  Future<List<Transaction>> getTxs({
    required Set<String> txids,
    bool refresh = false,
  }) =>
      _readTransactions(refresh, Set.of(txids));

  @override
  Future<List<Transaction>> getAllTxs({bool refresh = false}) =>
      _readTransactions(refresh, null);

  Future<List<Transaction>> _readTransactions(bool refresh, Set<String>? ids) =>
      _run(() async {
        if (refresh || _transactionHistoryPointer == null) {
          await _refreshTransactions();
        }
        return _historyRows(
          _getWalletPointer(),
          refresh: false,
          txids: ids,
          decode: (row, _) => _transactionFrom(row),
        );
      });

  @override
  Future<List<String>> getAllTxids({bool refresh = false}) => _run(() async {
        if (refresh || _transactionHistoryPointer == null) {
          await _refreshTransactions();
        }
        return _historyRows(
          _getWalletPointer(),
          refresh: false,
          decode: (_, hash) => hash,
        );
      });

  @override
  Future<(bool, BigInt, BigInt)> pollAccounts() => _run(_pollAccounts);

  Future<(bool, BigInt, BigInt)> _pollAccounts() async {
    final address = _getWalletPointer().address;
    final (accounts, history, outputs) = await Isolate.run(() {
      final walletPointer = Pointer<Void>.fromAddress(address);
      final accounts = List.generate(
        sal_ffi.accountCount(walletPointer),
        (i) => (
          sal_ffi.addressCount(walletPointer, i),
          sal_ffi.getWalletBalance(walletPointer, accountIndex: i),
          sal_ffi.getWalletUnlockedBalance(walletPointer, accountIndex: i),
        ),
      );
      final history = _historyRows<HistoryState>(
        walletPointer,
        refresh: true,
        decode: (row, hash) => (
          hash,
          sal_ffi.getTransactionInfoAccount(row),
          sal_ffi.getTransactionInfoAmount(row),
          sal_ffi.getTransactionInfoIsSpend(row),
          sal_ffi.getTransactionInfoBlockHeight(row),
          sal_ffi.isPoolPending(row),
          sal_ffi.isFailed(row),
        ),
      );
      final coins = sal_ffi.getCoinsPointer(walletPointer);
      sal_ffi.refreshCoins(coins);
      final outputs = List.generate(sal_ffi.getCoinsCount(coins), (index) {
        final row = sal_ffi.getCoinInfoPointer(coins, index);
        if (row == nullptr) throw StateError('Missing output row');
        return (
          sal_ffi.getHashForCoinsInfo(row),
          sal_ffi.getInternalOutputIndexForCoinsInfo(row),
          sal_ffi.coinAccount(row),
          sal_ffi.coinAddressIndex(row),
          sal_ffi.getSpentHeightForCoinsInfo(row),
          sal_ffi.isSpentCoinsInfo(row),
          sal_ffi.isUnlockedCoinsInfo(row),
          sal_ffi.isFrozenCoinsInfo(row),
        );
      });

      return (accounts, history, outputs);
    });
    return (
      _poll.changed(accounts, history, outputs),
      accounts.fold<BigInt>(
        BigInt.zero,
        (sum, a) => sum + BigInt.from(a.$2),
      ),
      accounts.fold<BigInt>(
        BigInt.zero,
        (sum, a) => sum + BigInt.from(a.$3),
      ),
    );
  }

  @override
  Future<List<Output>> getOutputs({
    bool includeSpent = false,
    bool refresh = false,
  }) =>
      _run(() => _outputs(includeSpent: includeSpent, refresh: refresh));

  Future<List<Output>> _outputs({
    bool includeSpent = false,
    bool refresh = false,
  }) async {
    try {
      if (refresh || _coinsPointer == null) {
        await _refreshOutputs();
      }
      final count = sal_ffi.getCoinsCount(_coinsPointer!);

      Logging.log?.i("salvium outputs found=$count");

      final List<Output> result = [];

      for (int i = 0; i < count; i++) {
        final coinInfoPointer = sal_ffi.getCoinInfoPointer(_coinsPointer!, i);

        // ignore: unused_local_variable
        final assetType = sal_ffi.getAssetForCoinsInfo(
          coinInfoPointer,
        ); // TODO: populate Output.asset when field is added
        // ignore: unused_local_variable
        final txType = sal_ffi.getTypeForCoinsInfo(
          coinInfoPointer,
        ); // TODO: populate Output.type when field is added
        final hash = sal_ffi.getHashForCoinsInfo(coinInfoPointer);

        if (hash.isNotEmpty) {
          final spent = sal_ffi.isSpentCoinsInfo(coinInfoPointer);

          if (includeSpent || !spent) {
            final utxo = Output(
              accountIndex: sal_ffi.coinAccount(coinInfoPointer),
              addressIndex: sal_ffi.coinAddressIndex(coinInfoPointer),
              address: sal_ffi.getAddressForCoinsInfo(coinInfoPointer),
              hash: hash,
              keyImage: sal_ffi.getKeyImageForCoinsInfo(coinInfoPointer),
              value: BigInt.from(
                sal_ffi.getAmountForCoinsInfo(coinInfoPointer),
              ),
              isFrozen: sal_ffi.isFrozenCoinsInfo(coinInfoPointer),
              isUnlocked: sal_ffi.isUnlockedCoinsInfo(coinInfoPointer),
              vout: sal_ffi.getInternalOutputIndexForCoinsInfo(coinInfoPointer),
              spent: spent,
              spentHeight: spent
                  ? sal_ffi.getSpentHeightForCoinsInfo(coinInfoPointer)
                  : null,
              height: sal_ffi.getBlockHeightForCoinsInfo(coinInfoPointer),
              coinbase: sal_ffi.isCoinbaseCoinsInfo(coinInfoPointer),
            );

            result.add(utxo);
          }
        } else {
          Logging.log?.w("Found empty hash in monero utxo?!");
        }
      }

      return result;
    } catch (e, s) {
      Logging.log?.w("getOutputs failed", error: e, stackTrace: s);
      rethrow;
    }
  }

  @override
  Future<bool> exportKeyImages({required String filename, bool all = false}) =>
      _run(() => _exportKeyImages(filename: filename, all: all));

  Future<bool> _exportKeyImages({
    required String filename,
    bool all = false,
  }) async {
    final pointerAddress = _getWalletPointer().address;
    return await Isolate.run(() {
      return sal_ffi.exportWalletKeyImages(
        Pointer<Void>.fromAddress(pointerAddress),
        filename,
        all: all,
      );
    });
  }

  @override
  Future<bool> importKeyImages({required String filename}) => _exclusive(
        () => _importKeyImages(filename: filename),
        invalidateDrafts: true,
      );

  Future<bool> _importKeyImages({required String filename}) async {
    final pointerAddress = _getWalletPointer().address;
    return await Isolate.run(() {
      return sal_ffi.importWalletKeyImages(
        Pointer<Void>.fromAddress(pointerAddress),
        filename,
      );
    });
  }

  @override
  Future<void> freezeOutput(String keyImage) => _setFrozen(keyImage, true);

  @override
  Future<void> thawOutput(String keyImage) => _setFrozen(keyImage, false);

  Future<void> _setFrozen(String image, bool frozen) => _exclusive(
        () async {
          if (image.isEmpty) throw ArgumentError('Missing key image');
          await _refreshOutputs();
          final coins = _coinsPointer!;
          final count = sal_ffi.getCoinsCount(coins);
          int? index;
          for (var i = 0; i < count; i++) {
            final row = sal_ffi.getCoinInfoPointer(coins, i);
            if (row == nullptr) throw StateError('Missing output row');
            if (image != sal_ffi.getKeyImageForCoinsInfo(row)) continue;
            if (index != null) throw StateError('Ambiguous key image');
            index = i;
          }
          if (index == null) throw StateError('No matching output');
          if (frozen) {
            sal_ffi.freezeCoin(coins, index: index);
          } else {
            sal_ffi.thawCoin(coins, index: index);
          }
          final updated = sal_ffi.getCoinInfoPointer(coins, index);
          if (updated == nullptr ||
              sal_ffi.getKeyImageForCoinsInfo(updated) != image ||
              sal_ffi.isFrozenCoinsInfo(updated) != frozen) {
            throw StateError('Could not update output freeze state');
          }
        },
        invalidateDrafts: true,
      );

  @override
  Future<PendingTransaction> createTx({
    required Recipient output,
    required TransactionPriority priority,
    required int accountIndex,
    List<Output>? preferredInputs,
    String paymentId = "",
    bool sweep = false,
  }) =>
      _prepare(
        [output],
        priority,
        accountIndex,
        paymentId,
        preferredInputs == null ? null : List.unmodifiable(preferredInputs),
        sweep,
      );

  @override
  Future<PendingTransaction> createStakeTx({
    required Recipient output,
    required TransactionPriority priority,
    required int accountIndex,
    List<Output>? preferredInputs,
    String paymentId = "",
  }) =>
      _prepare(
        [output],
        priority,
        accountIndex,
        paymentId,
        preferredInputs == null ? null : List.unmodifiable(preferredInputs),
        false,
        stake: true,
      );

  @override
  Future<PendingTransaction> createTxMultiDest({
    required List<Recipient> outputs,
    required TransactionPriority priority,
    required int accountIndex,
    String paymentId = "",
    List<Output>? preferredInputs,
    bool sweep = false,
  }) =>
      _prepare(
        List.unmodifiable(outputs),
        priority,
        accountIndex,
        paymentId,
        preferredInputs == null ? null : List.unmodifiable(preferredInputs),
        sweep,
      );

  Future<PendingTransaction> _prepare(
    List<Recipient> outputs,
    TransactionPriority priority,
    int account,
    String paymentId,
    List<Output>? selected,
    bool sweep, {
    bool stake = false,
  }) =>
      _exclusive(
        () => _makeDraft(
          outputs,
          priority,
          account,
          paymentId,
          selected,
          sweep,
          stake: stake,
        ),
        payment: true,
      );

  Future<PendingTransaction> _makeDraft(
    List<Recipient> outputs,
    TransactionPriority priority,
    int account,
    String paymentId,
    List<Output>? selected,
    bool sweep, {
    bool stake = false,
  }) async {
    final wallet = _account(account);
    if (isViewOnly()) throw StateError('View-only wallets cannot spend');
    if (outputs.isEmpty || (sweep && outputs.length != 1)) {
      throw ArgumentError('Invalid recipient count');
    }
    if (outputs.any(
      (r) =>
          r.address.isEmpty ||
          r.address.contains('\x00') ||
          r.address.contains(';') ||
          r.amount.isNegative ||
          !r.amount.isValidInt ||
          (!sweep && r.amount == BigInt.zero),
    )) {
      throw ArgumentError('Invalid destination or amount');
    }
    final total = outputs.fold<BigInt>(BigInt.zero, (sum, e) => sum + e.amount);
    if (!total.isValidInt) throw ArgumentError('Amount out of range');
    final inputs = selected != null || sweep
        ? selectInputs(
            accountIndex: account,
            selected: selected,
            live: await _outputs(refresh: true),
            sendAmount: total,
            sweep: sweep,
          )
        : const <String>[];
    if (!sweep && total >= getUnlockedBalance(accountIndex: account)) {
      throw StateError('Source account cannot cover the amount and fee');
    }
    final address = wallet.address;
    final pointer = Pointer<Void>.fromAddress(
      await Isolate.run(() {
        final w = Pointer<Void>.fromAddress(address);
        if (stake) {
          return sal_ffi
              .createStakeTransaction(
                w,
                address: outputs.single.address,
                paymentId: paymentId,
                amount: total.toInt(),
                pendingTransactionPriority: priority.value,
                subaddressAccount: account,
                preferredInputs: inputs,
              )
              .address;
        }
        if (outputs.length == 1) {
          return sal_ffi
              .createTransaction(
                w,
                address: outputs.single.address,
                paymentId: paymentId,
                amount: sweep ? 0 : total.toInt(),
                pendingTransactionPriority: priority.value,
                subaddressAccount: account,
                preferredInputs: inputs,
              )
              .address;
        }
        return sal_ffi
            .createTransactionMultiDest(
              w,
              addresses: outputs.map((r) => r.address).toList(),
              paymentId: paymentId,
              amounts: outputs.map((r) => r.amount.toInt()).toList(),
              isSweepAll: false,
              pendingTransactionPriority: priority.value,
              subaddressAccount: account,
              preferredInputs: inputs,
            )
            .address;
      }),
    );
    if (pointer == nullptr) throw StateError('No pending transaction');
    try {
      sal_ffi.checkPendingTransactionStatus(pointer);
      final count = sal_ffi.pendingCount(pointer);
      verifyPendingAccounts(
        account,
        count,
        sal_ffi.pendingAccounts(pointer),
      );
      final pending = PendingTransaction(
        accountIndex: account,
        amount: BigInt.from(sal_ffi.getPendingTransactionAmount(pointer)),
        fee: BigInt.from(sal_ffi.getPendingTransactionFee(pointer)),
        txid: sal_ffi.getPendingTransactionTxid(pointer, separator: ';'),
        hex: sal_ffi.getPendingTransactionHex(pointer, separator: ';'),
        pointerAddress: pointer.address,
      );
      if (pending.txids.length != count ||
          pending.hexes.length != count ||
          pending.txids.any((e) => e.isEmpty) ||
          pending.hexes.any((e) => e.isEmpty)) {
        throw StateError('Missing split payment details');
      }
      _drafts.add(pending);
      return pending;
    } catch (_) {
      sal_ffi.disposeTransaction(wallet, pointer);
      rethrow;
    }
  }

  void _dispose(PendingTransaction tx) => sal_ffi.disposeTransaction(
        _getWalletPointer(),
        Pointer.fromAddress(tx.pointerAddress),
      );

  @override
  Future<void> discardTx(PendingTransaction tx) =>
      _run(() => _drafts.discard(tx));

  @override
  Future<void> commitTx(PendingTransaction tx) =>
      _exclusive(() => _commitTx(tx), payment: true);

  Future<void> _commitTx(PendingTransaction tx) async {
    _drafts.take(tx);
    final pointer = Pointer<Void>.fromAddress(tx.pointerAddress);
    try {
      _account(tx.accountIndex);
      verifyPendingAccounts(
        tx.accountIndex,
        sal_ffi.pendingCount(pointer),
        sal_ffi.pendingAccounts(pointer),
      );
      final address = tx.pointerAddress;
      final sent = await Isolate.run(
        () => sal_ffi.commitPendingTransaction(Pointer.fromAddress(address)),
      );
      sal_ffi.checkPendingTransactionStatus(pointer);
      if (!sent) throw StateError('Payment was not committed');
    } finally {
      sal_ffi.disposeTransaction(_getWalletPointer(), pointer);
    }
  }

  @override
  Future<String> signMessage(String message, String address) =>
      _run(() => _signMessage(message, address));

  Future<String> _signMessage(String message, String address) async {
    final pointerAddress = _getWalletPointer().address;
    return await Isolate.run(() {
      return sal_ffi.signMessageWith(
        Pointer.fromAddress(pointerAddress),
        message: message,
        address: address,
      );
    });
  }

  @override
  Future<bool> verifyMessage(
    String message,
    String address,
    String signature,
  ) =>
      _run(() => _verifyMessage(message, address, signature));

  Future<bool> _verifyMessage(
    String message,
    String address,
    String signature,
  ) async {
    final pointerAddress = _getWalletPointer().address;
    return await Isolate.run(() {
      return sal_ffi.verifySignedMessageWithWallet(
        Pointer.fromAddress(pointerAddress),
        message: message,
        address: address,
        signature: signature,
      );
    });
  }

  // @override
  // String getPaymentUri(TxConfig request) {
  //   throw UnimplementedError("TODO");
  // }

  @override
  BigInt? amountFromString(String value) {
    try {
      // not sure what protections or validation is done internally
      // so lets do some extra for now
      double.parse(value);

      // if that parse succeeded the following should produce a valid result

      return BigInt.from(sal_ffi.amountFromString(value));
    } catch (e, s) {
      Logging.log?.w(
        "amountFromString failed to parse \"$value\"",
        error: e,
        stackTrace: s,
      );
      return null;
    }
  }

  @override
  String getPassword() {
    return sal_ffi.getWalletPassword(_getWalletPointer());
  }

  @override
  void changePassword(String newPassword) {
    sal_ffi.setWalletPassword(_getWalletPointer(), password: newPassword);
  }

  @override
  Future<void> save() => _run(_store);

  Future<void> _store() async {
    final address = _getWalletPointer().address;
    final saved = await Isolate.run(
      () => sal_ffi.storeWallet(Pointer.fromAddress(address), path: ''),
    );
    if (!saved) throw StateError('Unable to save wallet');
  }

  bool get isClosing => _closing != null;
  Future<void>? _closing;

  @override
  Future<void> close({bool save = false}) {
    if (isClosed()) return Future.value();
    return _closing ??= _close(save).whenComplete(() => _closing = null);
  }

  Future<void> _close(bool save) async {
    stopListeners();
    stopAutoSaving();
    await _tail;
    stopSyncing();
    _drafts.invalidate();
    if (save) await _store();
    if (!sal_wm_ffi.closeWallet(
      _walletManagerPointer,
      _getWalletPointer(),
      false,
    )) {
      throw StateError('Failed to close wallet');
    }
    _walletPointer = null;
    _coinsPointer = _transactionHistoryPointer = null;
  }

  @override
  bool isClosed() {
    return _walletPointer == null;
  }
}

List<T> _historyRows<T>(
  Pointer<Void> wallet, {
  required bool refresh,
  required T Function(Pointer<Void>, String) decode,
  Set<String>? txids,
}) {
  final history = sal_ffi.getTransactionHistoryPointer(wallet);
  if (refresh) sal_ffi.refreshTransactionHistory(history);
  return readHistoryRows(
    count: sal_ffi.getTransactionHistoryCount(history),
    read: (index) {
      final row = sal_ffi.getTransactionInfoPointer(history, index: index);
      if (row == nullptr) {
        throw StateError('History row is no longer available');
      }
      return row;
    },
    hash: sal_ffi.getTransactionInfoHash,
    decode: decode,
    txids: txids,
  );
}
