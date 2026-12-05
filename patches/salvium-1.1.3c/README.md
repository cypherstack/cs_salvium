# Salvium v1.1.3c

Until this change the libraries were built from Salvium v1.1.1b (what `salvium/monero_c` pins). The Salvium
network has hard forks 12 and 13 since, so a wallet with such a library cannot sync.
`tools/dart/bin/prepare_monero_c.dart` therefore builds from v1.1.3c, in this order:

1. `monero_c/`: 18 patches. 0001 to 0017 are monero_c's own Salvium patches, rebased onto v1.1.3c; 0018 is new (a build fix:
   static Boost runtime on every target).
   Applied with `git am` inside the Salvium submodule.
2. `wrapper-find-boost.patch`, then `../fix-av.patch`.
3. `wallet/`: eleven wallet patches, in name order (`01` to `11`):
   `01` reads wallet files written before 1.1.2 (without it, every existing wallet opens empty) and keeps
   an unreadable cache from being replaced, `02` an empty list no longer crashes the app,
   `03` "send all" covers every subaddress with funds and does not report success for part of them,
   `04` selected coins (`preferred_inputs`) are honoured, `05` payments to subaddresses beyond index 200 are seen (also
   several of them in one block or one transaction; the rest of a batch of blocks is scanned again after a widening),
   `06` the kept copies of an unreadable cache are written once and atomically, the oldest copy and the three newest are kept, empty
   number lists no longer return garbage, and a cache with a known header is not fed to the fallback readers,
   `07` a "send all" spends its coins in groups of 64, one transaction per group, and each transaction pays its own fee: the
   coins are exchanged between the groups until every group can pay, and a group that cannot pay stays in the wallet instead
   of the send failing with an unbalanced transaction,
   `08` a partly committed multi-transaction send names the transactions that were sent, staking with selected
   coins is refused instead of spending other coins, and a send to several destinations without any
   destination or with amount 0 is refused. The list and amount arguments of the three transaction functions of the C API
   (`createTransaction`, `createTransactionMultDest`, `createStakeTransaction`) are checked
   (an empty separator or a NULL string means "none"; empty elements, amounts that are not plain digits below 2^64 and a
   stake of 0 are rejected),
   so that wrong input gives an error status instead of aborting the app,
   `09` "send all" makes one set of transactions per subaddress again (no transaction has inputs from several subaddresses,
   which would link them on chain; every subaddress pays its own fee; with selected coins there is one call), `10` after a failed commit the failed transaction is tried
   last on a retry, `11` a cache that is dropped as unreadable leaves almost nothing of the partial read behind (notes,
   attributes, `has_ever_refreshed_from_node`, ...; they stay in the kept copy; not reset: the RPC client key, see the limits).

`tools/verify_salvium_sources.sh` stops the build unless the result is the tested sources (`expected-*`), as they are when
the preparation ends. It is a consistency check against the hashes in this repository (patches, scripts and `expected-*` change
together in one pull request), not a signature.
Right after steps 1 and 2 (before the wallet patches) the check is byte for byte: file contents, symbolic links and
executable files of the prepared tree (without `.git`, `contrib/depends/sources` and `__pycache__` folders). After the wallet
patches the 10 patched files and the tree ids (below) are checked. A preparation that
stopped half way, or a tree whose patched files changed, is never used again: `prepare_monero_c.dart` writes
`build/monero_c/.salvium-prepared` only after both checks passed. It holds a hash of the pinned commits, the patches and
the expected hashes; if any of them changed, the next run removes `build/monero_c` and prepares it again. Every
`build_libs.dart` run checks the patched files again before it builds, but not again while it builds (it can take hours),
and not after it. The hash also covers the scripts that prepare, build and
verify (`tools/dart/{env,salvium_env,util}.dart`, `bin/prepare_monero_c.dart`, `bin/build_libs.dart`, the verify script), so
changing one of them prepares again.

The preparation needs `bash`, `git`, `patch` and `sha256sum` (Linux) or `shasum` (macOS); the path of the repository may
contain only letters, digits and `. _ / + : @ -`. On Windows run it inside WSL (in the Linux file system, not under `/mnt/c`) or Docker, as
monero_c's own build does. Build outputs may sit around the prepared tree; what is checked on every run is the 10 patched
files and the tree id of monero_c, of Salvium and of each submodule inside it: their pinned commit plus everything in
the working directory (changed, staged or new files; `expected-source-trees.txt`). Git runs without user and system
configuration, without line-ending conversion and without the `GIT_*` variables of the caller; the check fails if a
repository has `info/attributes`, an `include` of other configuration files or a `filter` set up, or ignored files other
than the build folders (`contrib/depends/{built,sources,work,<triple>}`, `release`,
`salvium_libwallet2_api_c/build`). The built dependency folder `contrib/depends/<triple>` (Boost, OpenSSL, libsodium
headers and libraries) is not covered by any hash: it is only reused when `build_libs.dart` built it to the end itself,
and whoever changes files in it changes the library. The other build folders that may exist (`contrib/depends/{built,sources,work}`,
`release`, `salvium_libwallet2_api_c/build`: downloaded and compiled dependencies, CMake cache) are not covered either.
Delete `build/monero_c` to be sure. The preparation runs git without hooks, without line-ending conversion and without
recursion into submodules; other settings of the machine (url rewriting, credentials) still apply. The check itself runs git
with hooks, sparse checkout and `core.filemode`/`core.symlinks` set on the command line, so that the repository's own settings
cannot hide a change. Attribute files that are tracked in a repository (rapidjson has `* text=auto`) still apply: for such
files the line endings are compared after git's normalization. After the wallet patches only SHA-1 tree ids stand for the
roughly 7000 files and the submodules; the SHA-256 hash of file contents covers the prepared tree before them.

## Known limits (not changed)

- `PendingTransaction_commit` after `closeWallet` crashes; committing the same transaction twice returns true the second
  time; `UnsignedTransaction_sign` returns true when the unsigned transaction failed to load (check `status()`).
- "Send all" sweeps every coin of a subaddress as long as the coins of each group of 64 can pay the fee of their transaction
  together, also coins worth less than the fee of their own input; the fee for those inputs comes out of the larger coins (a
  small loss, at most one input fee per such coin). A group that cannot pay even after the exchange of coins between the groups
  (patch `07`) stays in the wallet as a whole, up to 64 coins, among them coins that could have paid for themselves: a coin that
  is worth little more than its own fee, in a group with many coins that are worth less than the fee of their input, is not
  swept. A set that is not larger than 64 coins is one group: if it cannot pay its fee, nothing is sent ("coins too small to
  pay their fee").
- A multi-destination payment from a wallet with a single coin gives an opaque error; `amount_sweep_all` together with an
  amount list sweeps everything.
- The exchange of coins between the groups (patch `07`) is a heuristic, not a search for the best split: it can leave a group
  out where another split would have paid. Coins that stay in the wallet are only logged (a warning); the amount of the
  pending transaction shows what is sent. Where the sum of a group is barely above its fee, an output of the transaction can
  have the amount 0 (not tried on the network). For assets other than SAL1 patch `07` arranges nothing
  (the fee of a token transfer is paid separately; the C API only sends SAL1).
- Outputs read from a cache written before 1.1.2 cannot be used for `return_payment` until the wallet is rescanned (the
  same as Salvium's own reader of old caches).
- Writes to the subaddress tables by the refresh thread (as in Monero) are not locked against building a transaction
  at the same moment.
- A cache whose last bytes are damaged is read without complaint (the cache is encrypted but not authenticated): no copy is
  made and the damaged bytes are stored again (upstream behaviour, not changed).
- Copies of an unreadable cache (`<wallet>.unreadable-<time>`): the oldest copy and the three newest are kept; a wallet
  whose file name is 232 bytes or longer is not opened if its cache is unreadable (the copy could not be named).
- Leftover temporary copies (`<wallet>.unreadable-tmp-*`, left when an antivirus program blocks the rename) are renamed to
  numbered copies by a later open whose cache is unreadable again, once they have been idle for 5 seconds.
- Before hard fork 12 (no Carrot; the mainnet is past it, only an older testnet is not) "send all" from several subaddresses
  fails as a whole when one of them holds only locked, dust or already spent coins ("No unlocked balance ..."); after fork
  12 such a subaddress is skipped.
- A cold-signed (hardware device) multi-transaction set that was only partly committed cannot be committed again (the data
  of the device is not trimmed with the transactions; upstream, and patch `10` does not reorder those sets).
- Only a failed read of the cache keeps `store()` from replacing it. After another failed `open()` (a wrong password, say)
  `close(true)` does not store, but a direct `store()` is not refused: an app must not store a wallet whose open failed.
- Strings that the C API returns for non-empty lists (some `vectorToString` overloads and about 70 other `new char[]`
  results of `wallet2_api_c.cpp`) are allocated with `new[]` but freed by `SALVIUM_free` with `free()` (upstream; only
  the empty-list case was changed by patch `02`).
- A cache whose first bytes are damaged is tried with the older readers and copied to `<wallet>.unportable` (upstream,
  not atomic); a clock that jumps backwards can make the copy rules (patch `06`) delete a different old copy.
- Patch `11` does not reset the RPC client key (`m_rpc_client_secret_key`); a dropped cache keeps the key it read before
  the damage. It is a random per-wallet value that the app does not use.
- A payment to a subaddress beyond the lookahead is seen once it is in a block (patch `05`); in the pool (unconfirmed) only
  within the lookahead known at that time.
- Arguments that are NULL are checked only by the three transaction functions of the C API; the other functions
  (`makeMultisig`, `PendingTransaction_commit`, ...) still abort on NULL.
- `cs_salvium` reads the ids (`txid`) and hex strings of a pending transaction with an empty separator, so several
  transactions are glued together into one string. "Send all" (patch `09`) now makes one transaction per subaddress, so
  this happens more often: an app has to pass a separator (`getPendingTransactionTxid(ptr, separator: ",")`) and split.
- The tooling: the CI workflow uses the macOS image's current Homebrew tools (not pinned), two runs in the same checkout at
  the same time are not locked against each other, the symbolic links and the line endings of a checkout on Windows are
  not what the tests used (use WSL there), and the same inputs give the same sources and the same git commit ids, not
  necessarily the same library bytes (compiler and tool versions of the machine are part of the build).

- The refresh thread is paused, not stopped, while a transaction is built or committed (`pauseRefresh()` only clears a flag; the
  API has a `TODO synchronize access` for it): a refresh batch that is running writes to the transfer lists, subaddress tables
  and unconfirmed transactions at the same time as the transaction code reads them. Upstream behaviour, not changed (patch `03`
  adds one more read of the transfer list there: `unlocked_balance_per_subaddress` in `createTransactionMultDest`). The API's
  `LOCK_REFRESH()` would stop the refresh and wait for it; the transaction code does not use it.
- A dropped cache (patches `01`, `06`, `11`) also drops the subaddress tables, labels, notes and the address book; they stay
  only in the kept copy `<wallet>.unreadable-<time>`, nothing restores them. The rescan after it finds payments to subaddresses
  again only along a chain of indices whose gaps are at most the lookahead (200 for the account, 50 for subaddresses).
- Patch `09`: the transactions of one "send all" are separate on chain at the input level; they go out together to the same
  destination, so timing and destination can link them. Each subaddress pays a base fee of its own, and there is no upper bound
  on the number of subaddresses (each one builds and proves a transaction one after the other, inside one blocking call).
- After a partly committed multi-transaction send (patches `08`, `10`): the error that names the transactions already sent is
  returned by that call only; a retry that sends nothing and fails again gives just the error. After a failed commit patch `10`
  moves the failed transaction to the end of the list, so the order of `txid()` and `hex()` changes: read them again after a
  failed commit instead of keeping a list by index.
- Not tried: a wallet whose path has characters outside ASCII on Windows with patch `06` (boost::filesystem; a failure would
  stop the open, as an unreadable cache is never dropped without a copy), cold-signed transactions, the pool path of patch
  `05`, "send all" from an account other than 0, the upgrade (`01`) on Android and iPhone.
- The version string of the library holds the git commit id of the Salvium sources after monero_c's patches; the wallet patches
  are applied with `patch(1)` and not committed, so a library without them has the same id. Do not read it as proof of the patch set.
- The check is strict about what it finds: any file in the prepared tree that it does not know (`.DS_Store`, an editor's folder,
  a `clangd` index) stops the next run, as does a missing marker `contrib/depends/<triple>/.cs_salvium_built` after a build that
  stopped (delete the folder and run again; the dependencies are built again, which takes hours). A tree with another owner
  (a Docker bind mount, `sudo`) can make git refuse to read it ("dubious ownership").
- Not part of this change, found while checking: `build_libs.dart` takes the folder `ios` for the simulator and `sim` for the
  device (`triple.endsWith("ios")`; upstream, unchanged), and both iOS frameworks get `iPhoneOS` in `Info.plist`; the
  XCFramework is made by `xcodebuild` from the binaries (the CI workflow builds it that way). `_getNProc` calls `nproc` for the
  Android, Linux and Windows targets, so those cannot be built on macOS with it.

## How the patches were checked

There is no automated wallet test in this repository (the wallet library needs a Salvium daemon). By hand, against an
offline Salvium testnet with a v1.1.3c daemon (hard fork 12 at height 1200, 13 at 1400), on Linux, Windows and macOS. The
Android libraries (three ABIs, emulators) and an iPhone only ran load, connect, create and restore, and the iPhone also
synchronized to the top of the mainnet (a library built with the final patch set; the published one reported "wrong version" and
stayed at height 1); no upgrade test (`01`) ran there:

- patch `01`: wallet files created with a library built from v1.1.1b are opened with the new library and show the same
  balance and transfers; a half-cut cache is not overwritten and a copy of it is kept.
- patches `02`–`05`, `07`, `08`: sends, "send all", coin selection, receive addresses beyond index 200 and the rejected
  inputs of the C functions, before and after fork 12.
- patches `05` and `07` in their final form: checked as stand-alone changes to a Salvium v1.1.3c source tree (not this prepared
  tree) with unit tests (17 tests of the wallet scan and the transaction builder, among them the exchange of a medium coin,
  three groups that have to be repaired one after the other, a group dropped in the middle and the fee of the real output count)
  and an offline testnet with a "send all" of 65 and 128 coins in several shapes. The Linux library built from this prepared
  tree (fresh preparation and build, 315 exports, the markers of patches 01, 06, 07 and 08) then ran through the C API against
  an offline testnet: payments to subaddresses 150 to 320 are seen and found again after a restore from the seed, also two in one
  transaction and two in one block; a "send all" of 65 coins on one subaddress where the last two coins are worth 0.3 and 1.0
  SAL and the 63 before them 0.001 SAL, and of 128 coins of four sizes, makes two transactions and sweeps everything (the same
  shapes on a Salvium source tree without the patch fail with an unbalanced transaction; the library of the previous patch set was not
  run through these cases); 151 block rewards make three transactions that cover
  the unlocked balance. Windows, Android and iOS/macOS libraries of this patch set were not run.

Anyone changing a patch should repeat the check for the old wallet file (`01`) first: without it, existing wallets open
empty.
