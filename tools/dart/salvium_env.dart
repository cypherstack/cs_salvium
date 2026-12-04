import 'dart:io';

import 'env.dart';

// monero_c pins Salvium v1.1.1b, which does not know hard forks 12 and 13 of the Salvium network.
// The library is built from this release instead, with the patches in patches/salvium-1.1.3c.
const kSalviumTag = "v1.1.3c";
const kSalviumCommit = "9aece4900ba42742d5957ea5ebda96478f1268b3";

/// written by prepare_monero_c.dart once every check passed; without it, monero_c is not usable
String get envPreparedStamp =>
    "$envMoneroCDir${Platform.pathSeparator}.salvium-prepared";
