# storage_module for iOS (mobile plan §4, M2.5; DECISIONS G937, G938), on aarch64-darwin. Xcode is
# the one input Nix does not pin (D31, I47), so the builds happen when the apps run, as core's
# `build-ios-runtime` and logos-sdk-common's `test-ios` do.
#
# - `storage-module-ios-kit`: what the app needs that Nix can build: the tree, nimble.paths naming
#   the locked dependencies (G651's layout) and the two SDKs, and LevelDB's package with the stub
#   that skips its cmake configure (see below).
# - the app `build-ios-storage-module [DIR]`: LogosStorageModule.framework for arm64 iOS devices
#   and for the arm64 simulator, iOS 15.0, each audited (G910), with what each one's tables say of
#   BoringSSL's allocator hooks (G934: Mach-O has none to close).
# - the app `test-ios`: the suites of `tests/mobile.list`, by logos-sdk-common's runner (its
#   nix/ios.nix).
{
  lib,
  pkgs,
  common,
  commonPackages,
  storageModule,
  logosSdkCommon,
  logosSdk,
  src,
}:
let
  nim = pkgs.buildPackages.nim-2_2; # storage's compiler (nix/default.nix), 2.2.14 by the overlay
  revision = lib.substring 0 8 (src.rev or "dirty");
  lockDeps = storageModule.lockDeps;

  # [G937] LevelDB's package runs `cmake` on its vendored tree when it is compiled, unless its
  # build/Makefile exists (leveldbstatic/raw.nim, `buildLevelDb`). Its result, port_config.h, is
  # never on the include path, so the configure decides nothing; outside a derivation its tree is
  # read-only and the host's cmake would need Xcode's macOS SDK. The stub skips it, as storage's own
  # Windows build does (nix/default.nix, preBuild).
  leveldbstatic = pkgs.runCommand "leveldbstatic-ios-${lockDeps.leveldbstatic.dirName}" { } ''
    cp -r ${lockDeps.leveldbstatic.src} $out
    chmod -R u+w $out
    mkdir -p $out/build
    echo '# [storage_module G937] stands in for the cmake configure; nothing reads it' > $out/build/Makefile
  '';
  deps =
    lockDeps
    // {
      leveldbstatic = lockDeps.leveldbstatic // {
        src = leveldbstatic;
      };
    };
  # The locked dependencies, then the two SDKs: nimble.paths' lines.
  pathLines = lib.concatStringsSep "\n" (
    lib.mapAttrsToList (_: d: ''--path:"${d.src}${d.srcDir}"'') deps
    ++ [
      ''--path:"${logosSdkCommon}"''
      ''--path:"${logosSdk}"''
    ]
  );

  # [G937] Storage's switches for an iOS library, the caller's as on Android (nix/android.nix):
  # refc, release, storage's own NIMFLAGS, and SQLite without runtime loadable extensions so
  # sqlite3.c does not reference `dlopen`/`dlsym` (G910's audit refuses them). Nim's `macosx`
  # holds for iOS, so storage's config.nims takes its macOS branches (no libbacktrace, no
  # `--debugger:native`) and logos_module/config.nims links the system's libc++.
  nimFlags = [
    "--mm:refc"
    "-d:release"
    "-d:disableMarchNative"
    "-d:git_revision_override=${revision}"
    "--passC:-DSQLITE_OMIT_LOAD_EXTENSION"
  ];

  kit = pkgs.runCommand "storage-module-ios-kit" { } ''
    mkdir -p $out
    cp -r ${src} $out/src
    chmod -R u+w $out/src
    {
      echo '--noNimblePath'
      cat <<'EOF'
    ${pathLines}
    EOF
    } > $out/src/nimble.paths
    echo ${lib.escapeShellArg (lib.concatStringsSep " " nimFlags)} > $out/nim-flags
  '';

  refuse = lib.escapeShellArgs (
    map (s: "--refuse=${s}") [
      "dlopen"
      "dlsym"
      "dlvsym"
      "posix_spawn*"
      "fork"
      "vfork"
      "exec*"
      "fexecve"
      "system"
      "popen"
    ]
  );

  buildIos = pkgs.writeShellApplication {
    name = "build-ios-storage-module";
    runtimeInputs = [
      nim
      commonPackages.mobile-audit
      pkgs.coreutils
      pkgs.gnused
      pkgs.gnugrep
    ];
    text = ''
      kit=${kit}
      version=${storageModule.version}
      refuse=(${refuse})
      ${builtins.readFile ./build-ios-storage-module.sh}
    '';
    meta.description = "Build storage_module as LogosStorageModule.framework for arm64 iOS devices and the arm64 simulator with Xcode";
  };

  # [G938] The suites, by logos-sdk-common's runner. Its nimble.paths comes from `deps` alone, so
  # storage itself is one of them (storage.nimble's srcDir is the root, where `pkg/storage/…` is).
  runner = common.ios {
    inherit nim;
    deps = deps // {
      logos_sdk_common = {
        dirName = "logos_sdk_common";
        src = logosSdkCommon;
      };
      logos_sdk = {
        dirName = "logos_sdk";
        src = logosSdk;
      };
      storage = {
        dirName = "storage";
        inherit src;
      };
    };
    nimSources = src;
    testFiles = [ "logos_module/tests/test_storage_module.nim" ];
    mobileList = ../tests/mobile.list;
    variants = [
      {
        suffix = "refc-release";
        flags = lib.concatStringsSep " " nimFlags;
      }
    ];
  };
in
{
  packages.storage-module-ios-kit = kit;
  apps = {
    build-ios-storage-module = {
      type = "app";
      program = lib.getExe buildIos;
      inherit (buildIos) meta;
    };
    test-ios = {
      type = "app";
      program = lib.getExe runner.testIos;
    };
  };
}
