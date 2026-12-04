import 'dart:io';
import 'dart:math';

import '../create_framework.dart';
import '../create_ios_xcframework.dart';
import '../env.dart';
import '../util.dart';

void main(List<String> args) async {
  const platforms = ["android", "ios", "macos", "linux", "windows"];
  const coins = ["salvium" /*, "wownero"*/];

  if (args.length != 1) {
    throw ArgumentError(
      "Missing platform argument. Expected one of $platforms",
    );
  }
  final platform = args.first;
  if (!platforms.contains(args.first)) {
    throw ArgumentError(args.first);
  }

  // Always run: prepares monero_c if needed (or again, when the patches changed) and, when it is
  // prepared already, checks that the patched files are still the tested ones.
  await runAsync("dart", [
    "$envToolsDir"
        "${Platform.pathSeparator}dart"
        "${Platform.pathSeparator}bin"
        "${Platform.pathSeparator}prepare_monero_c.dart",
  ]);
  final moneroCDir = Directory(envMoneroCDir);

  final thisDir = Directory.current;
  Directory.current = moneroCDir;

  final nProc = _getNProc(platform);
  final triples = _getTriples(platform);
  final bt = _getBinType(platform);

  for (final triple in triples) {
    // build_single.sh reuses a dependency directory that exists, whoever built it and with whatever
    // sources. Only one that this tool finished itself (marked below) is accepted.
    final depends = Directory(
      "$envMoneroCDir${Platform.pathSeparator}contrib"
      "${Platform.pathSeparator}depends${Platform.pathSeparator}$triple",
    );
    final dependsMark = File(
      "${depends.path}${Platform.pathSeparator}.cs_salvium_built",
    );
    if (depends.existsSync() && !dependsMark.existsSync()) {
      l(
        "${depends.path} was not built by this tool (or its build did not finish). "
        "Delete it and run again.",
      );
      exit(1);
    }
    for (final coin in coins) {
      await runAsync(
        "./build_single.sh",
        [coin, triple, "-j$nProc"],
        // dependencies are built from their pinned source archives, never downloaded prebuilt
        environment: {
          "DEPENDS_UNTRUSTED_FAST_BUILDS": "",
          // libsodium comes from the dependency build for the same triple (iOS and macOS only)
          // (never a value from the caller's environment)
          "EXTRA_CMAKE_FLAGS": (platform == "ios" || platform == "macos")
              ? "-DSODIUM_LIBRARY=$envMoneroCDir/contrib/depends/$triple/lib/libsodium.a "
                    "-DSODIUM_INCLUDE_PATH=$envMoneroCDir/contrib/depends/$triple/include"
              : "",
        },
      );
      dependsMark.createSync();
      final path =
          "$envMoneroCDir"
          "${Platform.pathSeparator}release"
          "${Platform.pathSeparator}$coin"
          "${Platform.pathSeparator}${triple}_libwallet2_api_c.$bt";
      await runAsync("unxz", ["-f", "$path.xz"]);
    }
  }

  Directory.current = thisDir;

  final builtOutputsDirPath =
      "$envOutputsDir"
      "${Platform.pathSeparator}$platform";

  // copy to built_outputs as required
  switch (platform) {
    case "android":
      final triples = _getTriples("android");
      final basePath =
          "$builtOutputsDirPath"
          "${Platform.pathSeparator}jniLibs";

      for (final triple in triples) {
        final mapping = _mapAndroid(triple);
        final dir = Directory(
          "$basePath"
          "${Platform.pathSeparator}$mapping",
        )..createSync(recursive: true);
        for (final coin in coins) {
          await runAsync("cp", [
            "$envMoneroCDir"
                "${Platform.pathSeparator}release"
                "${Platform.pathSeparator}$coin"
                "${Platform.pathSeparator}${triple}_libwallet2_api_c.so",
            "${dir.path}"
                "${Platform.pathSeparator}lib${coin}_libwallet2_api_c.so",
          ]);
        }
      }

      break;

    case "ios":
      final triples = _getTriples("ios");
      final fwName = "SalviumWallet";

      final dir = Directory(
        "$builtOutputsDirPath"
        "${Platform.pathSeparator}Frameworks",
      )..createSync(recursive: true);

      // assume only 2 triples, one of which is simulator
      for (final triple in triples) {
        final salDylib =
            "$envMoneroCDir"
            "${Platform.pathSeparator}release"
            "${Platform.pathSeparator}salvium"
            "${Platform.pathSeparator}${triple}_libwallet2_api_c.dylib";

        final isSim = triple.endsWith("ios");
        await createIosFramework(
          frameworkName: fwName,
          pathToDylib: salDylib,
          targetDirFrameworks:
              dir.path + Platform.pathSeparator + (isSim ? "sim" : "ios"),
          isSim: isSim,
        );
      }

      await createIosXCFramework(
        dir,
        fwName,
        Directory(
          "${dir.path}"
          "${Platform.pathSeparator}ios"
          "${Platform.pathSeparator}$fwName.framework",
        ),
        Directory(
          "${dir.path}"
          "${Platform.pathSeparator}sim"
          "${Platform.pathSeparator}$fwName.framework",
        ),
      );

      break;

    case "macos":
      final dir = Directory(
        "$builtOutputsDirPath"
        "${Platform.pathSeparator}Frameworks",
      )..createSync(recursive: true);

      final String salDylib;
      if (platform == "ios") {
        salDylib =
            "$envMoneroCDir"
            "${Platform.pathSeparator}release"
            "${Platform.pathSeparator}salvium"
            "${Platform.pathSeparator}aarch64-apple-ios_libwallet2_api_c.dylib";
      } else {
        salDylib =
            "$envMoneroCDir"
            "${Platform.pathSeparator}release"
            "${Platform.pathSeparator}salvium"
            "${Platform.pathSeparator}aarch64-apple-darwin_libwallet2_api_c.dylib";
      }

      await createMacosFramework(
        frameworkName: "SalviumWallet",
        pathToDylib: salDylib,
        targetDirFrameworks: dir.path,
      );

      break;

    case "linux":
      final dir = Directory(builtOutputsDirPath)..createSync(recursive: true);
      for (final coin in coins) {
        await runAsync("cp", [
          "$envMoneroCDir"
              "${Platform.pathSeparator}release"
              "${Platform.pathSeparator}$coin"
              "${Platform.pathSeparator}x86_64-linux-gnu_libwallet2_api_c.so",
          "${dir.path}"
              "${Platform.pathSeparator}${coin}_libwallet2_api_c.so",
        ]);
      }
      break;

    case "windows":
      final dir = Directory(builtOutputsDirPath)..createSync(recursive: true);
      await runAsync("cp", [
        "$envMoneroCDir"
            "${Platform.pathSeparator}release"
            "${Platform.pathSeparator}salvium"
            "${Platform.pathSeparator}x86_64-w64-mingw32_libwallet2_api_c.dll",
        "${dir.path}"
            "${Platform.pathSeparator}salvium_libwallet2_api_c.dll",
      ]);

    default:
      throw Exception("Not sure how you got this far tbh");
  }
}

String _mapAndroid(String triple) {
  switch (triple) {
    case "x86_64-linux-android":
      return "x86_64";
    case "aarch64-linux-android":
      return "arm64-v8a";
    case "armv7a-linux-androideabi":
      return "armeabi-v7a";
    default:
      throw ArgumentError("Unsupported triple: $triple");
  }
}

List<String> _getTriples(String platform) {
  switch (platform) {
    case "android":
      return [
        "x86_64-linux-android",
        "armv7a-linux-androideabi",
        "aarch64-linux-android",
      ];

    case "ios":
      return ["aarch64-apple-ios", "aarch64-apple-iossimulator"];

    case "macos":
      return ["aarch64-apple-darwin"];

    case "linux":
      return ["x86_64-linux-gnu"];

    case "windows":
      return ["x86_64-w64-mingw32"];

    default:
      throw ArgumentError(platform, "platform");
  }
}

String _getNProc(String platform) {
  final int nProc;
  if (platform == "ios" || platform == "macos") {
    final result = Process.runSync("sysctl", ["-n", "hw.physicalcpu"]);
    if (result.exitCode != 0) {
      throw Exception("code=${result.exitCode}, stderr=${result.stderr}");
    }
    nProc = int.parse(result.stdout.toString());
  } else {
    final result = Process.runSync("nproc", []);
    if (result.exitCode != 0) {
      throw Exception("code=${result.exitCode}, stderr=${result.stderr}");
    }
    nProc = int.parse(result.stdout.toString());
  }

  switch (platform) {
    case "android":
    case "linux":
      return max(1, (nProc * 0.8).floor()).toString();

    case "ios":
    case "macos":
    case "windows":
      return nProc.toString();

    default:
      throw ArgumentError(platform, "platform");
  }
}

String _getBinType(String platform) {
  switch (platform) {
    case "android":
    case "linux":
      return "so";

    case "windows":
      return "dll";

    case "ios":
    case "macos":
      return "dylib";

    default:
      throw ArgumentError(platform, "platform");
  }
}
