import 'dart:io';

import '../env.dart';
import '../salvium_env.dart';
import '../util.dart';

void main() async {
  if (!RegExp(r'^[A-Za-z0-9._/+:@-]+$').hasMatch(envProjectDir)) {
    // monero_c's build scripts and the CMake flags built from this path do not quote it
    l(
      'the path of this repository may only contain letters, digits and . _ / + : @ -: $envProjectDir',
    );
    exit(1);
  }
  await createBuildDirs();

  final moneroCDir = Directory(envMoneroCDir);
  final verify =
      '$envToolsDir${Platform.pathSeparator}verify_salvium_sources.sh';
  // everything the preparation is built from: the two pinned commits, all patches and expected hashes
  final fp = await Process.run('bash', [
    verify,
    '-',
    'inputs',
    kMoneroCHash,
    kSalviumCommit,
  ]);
  final fingerprint = fp.stdout.toString().trim();
  if (fp.exitCode != 0 || fingerprint.length != 64) {
    l('could not compute the fingerprint of the patch set: ${fp.stderr}');
    exit(1);
  }

  if (moneroCDir.existsSync()) {
    final stamp = File(envPreparedStamp);
    if (stamp.existsSync() && stamp.readAsStringSync().trim() == fingerprint) {
      // prepared earlier from this very patch set; the build has added files since, so what is checked
      // is the patched files and the source trees (verify_salvium_sources.sh patched)
      l("monero_c dir already prepared");
      await runAsync('bash', [verify, envMoneroCDir, 'patched']);
      return;
    }
    // an earlier preparation stopped half way, or the patches or pinned commits have changed since
    l(
      stamp.existsSync()
          ? "monero_c dir was prepared from other patches or commits; removing it"
          : "monero_c dir was not fully prepared; removing it",
    );
    moneroCDir.deleteSync(recursive: true);
  }
  {
    // Change directory to BUILD_DIR
    Directory.current = envBuildDir;

    // Clone the monero_c repository
    await _git(['clone', kMoneroCRepo, '--branch', 'salvium_two']);

    // Change directory to MONERO_C_DIR
    Directory.current = moneroCDir;

    // Checkout specific commit and reset
    await _git(['checkout', kMoneroCHash]);
    await _git(['reset', '--hard']);

    // Configure submodules
    // await runAsync('git', [
    //   'config',
    //   'submodule.libs/wownero.url',
    //   'https://git.cypherstack.com/cypherstack/wownero',
    // ]);
    // await runAsync('git', [
    //   'config',
    //   'submodule.libs/wownero-seed.url',
    //   'https://git.cypherstack.com/cypherstack/wownero-seed',
    // ]);

    // Update submodules
    // (this checks out the submodules of the Salvium version monero_c pins; those of v1.1.3c follow below)
    await _git([
      'submodule',
      'update',
      '--init',
      '--force',
      '--recursive',
      '--',
      'salvium',
    ]);

    // Move Salvium from the version monero_c pins (v1.1.1b) to $kSalviumTag and apply monero_c's
    // patches, rebased onto it (patches/salvium-1.1.3c/monero_c), instead of ./apply_patches.sh.
    final salviumDir = '$envMoneroCDir${Platform.pathSeparator}salvium';
    final patchesDir =
        '$envProjectDir${Platform.pathSeparator}patches'
        '${Platform.pathSeparator}salvium-1.1.3c';

    // (without the submodules: older Salvium commits point to submodule commits that are gone)
    // the commit itself, not the tag: a moved or deleted tag changes nothing
    await _git([
      '-C',
      salviumDir,
      'fetch',
      '--no-recurse-submodules',
      'origin',
      kSalviumCommit,
    ]);
    await _git(['-C', salviumDir, 'checkout', '--force', kSalviumCommit]);
    final head = (await Process.run('git', [
      '-C',
      salviumDir,
      'rev-parse',
      'HEAD',
    ])).stdout.toString().trim();
    if (head != kSalviumCommit) {
      l('Salvium $kSalviumTag is $head, expected $kSalviumCommit');
      exit(1);
    }
    await _git(
      [
        '-C',
        salviumDir,
        '-c',
        'user.name=build',
        '-c',
        'user.email=build@localhost',
        '-c',
        'commit.gpgsign=false',
        '-c',
        'mailinfo.scissors=false',
        '-c',
        'i18n.commitEncoding=UTF-8',
        'am',
        '-q',
        '--whitespace=nowarn',
        ..._patchFiles('$patchesDir${Platform.pathSeparator}monero_c'),
      ],
      environment: {
        // the commit hash ends up in the library's version string: it does not depend on the time or the user
        'GIT_COMMITTER_DATE': '2026-01-01T00:00:00Z',
        'GIT_COMMITTER_NAME': 'build',
        'GIT_COMMITTER_EMAIL': 'build@localhost',
      },
    );
    await _git([
      '-C',
      salviumDir,
      'submodule',
      'update',
      '--init',
      '--recursive',
      '--force',
      '-q',
    ]);
    File('$salviumDir${Platform.pathSeparator}.patch-applied').createSync();

    // The wrapper needs Boost's CMake config (monero_c's depends build a static Boost).
    l('Applying wrapper-find-boost.patch...');
    await _git([
      'apply',
      '--ignore-whitespace',
      '--whitespace=nowarn',
      '$patchesDir${Platform.pathSeparator}wrapper-find-boost.patch',
    ]);

    // Apply fix-av.patch to salvium_c.
    final patchPath = '$envProjectDir/patches/fix-av.patch';

    l('Applying fix-av.patch to salvium_c...');
    await _git(['apply', '--whitespace=nowarn', patchPath]);

    // Everything so far must be the sources that were tested.
    await runAsync('bash', [verify, envMoneroCDir, 'tree']);

    // The wallet patches (upgrade of old wallet files, sweep, coin control, receive addresses),
    // in order.  They change files inside the Salvium submodule, hence patch(1) and not git apply.
    for (final patch in _patchFiles(
      '$patchesDir${Platform.pathSeparator}wallet',
    )) {
      l('Applying ${patch.split(Platform.pathSeparator).last}...');
      await runAsync('patch', [
        '-p1',
        '-F0',
        '-N',
        '-t',
        '-s',
        '--no-backup-if-mismatch',
        '-i',
        patch,
      ]);
    }
    await runAsync('bash', [verify, envMoneroCDir, 'patched']);
    File(envPreparedStamp).writeAsStringSync('$fingerprint\n');
  }
}

/// git without hooks, line-ending conversion, recursion into submodules and a renamed remote; the other settings of
/// the machine (url rewriting, credentials) still apply
Future<void> _git(List<String> args, {Map<String, String>? environment}) =>
    runAsync('git', [
      '-c',
      'core.hooksPath=/dev/null',
      '-c',
      'core.autocrlf=false',
      '-c',
      'submodule.recurse=false',
      '-c',
      'clone.defaultRemoteName=origin',
      '-c',
      'init.templateDir=',
      ...args,
    ], environment: environment);

/// the *.patch files of a directory, in name order
List<String> _patchFiles(String dir) {
  final files =
      Directory(dir)
          .listSync()
          .whereType<File>()
          .map((f) => f.path)
          .where(
            (p) =>
                p.endsWith('.patch') &&
                !p.split(Platform.pathSeparator).last.startsWith('.'),
          )
          .toList()
        ..sort();
  if (files.isEmpty) {
    l('No patches in $dir');
    exit(1);
  }
  return files;
}
