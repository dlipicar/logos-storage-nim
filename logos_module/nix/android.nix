# storage_module for Android (mobile plan §4, M2.5; DECISIONS G936, G938), on x86_64 Linux, where
# logos-sdk-common has the NDK (`android-ndk`, G915) and the emulator runner (`t.android`).
#
# - `storage-module-android-{x86_64,arm64}`: liblogos_storage_module.so for one ABI, API 33 (I46),
#   the NDK's clang and lld. The same Nim build as the desktop package (nix/storage-module.nix,
#   whose configure, dependencies and compiler it reuses), for another target, with the flags of
#   each native dependency given here, by the caller (storage is wrapped as it is). Then
#   `link/closed-hooks.sh` and logos-sdk-common's audit of a library for a phone (`mobile-audit`,
#   G910). The output keeps `build.txt` and `audit.txt`.
# - `closeHooks = false` builds the same library without `link/hidden.c`: the planted control,
#   which both checks must refuse (G934).
# - the suites of `tests/mobile.list` for both ABIs, and the app `test-android`, by logos-sdk-common's
#   runner (its nix/android.nix): the x86_64 ones on the emulator, the arm64 ones built and checked.
{
  lib,
  pkgs,
  # logos-sdk-common's toolchain for this system (`lib.forSystem`) and its packages.
  common,
  commonPackages,
  # The desktop package (nix/storage-module.nix): its configure phase lays out the locked
  # dependencies, as `nimble setup -l` would.
  storageModule,
  # The split SDK flakes, as nimble.paths names them.
  logosSdkCommon,
  logosSdk,
  # Storage's whole tree, with `rev` when it is a clean checkout.
  src,
}:
let
  minApi = "33"; # [I46] the owner's floor, as core's and the SDKs' phone libraries
  ndk = "${commonPackages.android-ndk}/libexec/android-sdk/ndk-bundle/toolchains/llvm/prebuilt/linux-x86_64";
  mobileAudit = lib.getExe commonPackages.mobile-audit;
  revision = lib.substring 0 8 (src.rev or "dirty");
  abis = {
    x86_64 = {
      cpu = "amd64";
      triple = "x86_64-linux-android";
    };
    arm64 = {
      cpu = "arm64";
      triple = "aarch64-linux-android";
    };
  };
  target = abi: "--target=${abis.${abi}.triple}${minApi}";

  # What a library that maps no library and starts no program has no use for (G900), as core's
  # phone library and the M2.2 spike refuse it.
  refuse = lib.escapeShellArgs (
    map (s: "--refuse=${s}") [
      "dlopen"
      "android_dlopen_ext"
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

  # [G936] Storage's switches for a phone, beside its own config.nims, which the build reads as on
  # the desktop. Each is the caller's, none a change to storage or a dependency:
  # - refc and release, storage's memory manager and the desktop package's mode (G431);
  # - storage's own NIMFLAGS (nix/default.nix): `-d:disableMarchNative`, so the library runs on any
  #   CPU of its ABI, and the revision `library_version` answers;
  # - SQLite without runtime loadable extensions (`SQLITE_OMIT_LOAD_EXTENSION`), so sqlite3.c does
  #   not reference `dlopen`/`dlsym` (G910's audit refuses them);
  # - LevelDB's C++ objects link the NDK's static libc++ and libc++abi: no `libc++_shared.so`, no
  #   `libstdc++.so` (G910's audit; logos_module/config.nims adds `-lstdc++` on a Linux desktop
  #   only);
  # - 16 KiB pages (G910), written out as core's library does.
  # Not here, because they are as on the desktop: libbacktrace (storage's config.nims imports it on
  # every non-Apple target; nim-libbacktrace's ELF branch), `--debugger:native` (stripped after
  # the link), LevelDB's cmake configure (its result is never included), BoringSSL's and lsquic's
  # assembly (their own `__ANDROID__`/`__linux__` guards).
  nimFlags = lib.concatStringsSep " " [
    "--mm:refc"
    "-d:release"
    "-d:disableMarchNative"
    "-d:git_revision_override=${revision}"
    "--passC:-DSQLITE_OMIT_LOAD_EXTENSION"
    "--passL:-lc++_static"
    "--passL:-lc++abi"
    "--passL:-Wl,-z,max-page-size=16384"
  ];
  targetFlags =
    abi:
    "--os:android --cpu:${abis.${abi}.cpu} --cc:clang --passC:${target abi} --passL:${target abi}";

  # [G936] nixpkgs' nim-wrapper hardcodes `os = "Linux"` and `cpu = "amd64"` in its global nim.cfg
  # and config.nims, which run after passCmd1 parses `--os:android --cpu:...` and before storage's
  # and logos_module's own config.nims. That makes logos_module/config.nims see `linux and not
  # android` (passing `-lstdc++`, which NDK clang maps to `libc++_shared.so`) and makes
  # storage/config.nims see `amd64` on arm64 (passing `-mssse3`). Wrap the unwrapped compiler with
  # its upstream config plus `$CC`/`$CXX` and `NIX_BUILD_CORES` (G769), without host os/cpu.
  androidNimCfg = pkgs.runCommand "nim-android-config" { } ''
    mkdir -p $out
    cp ${pkgs.buildPackages.nim-unwrapped-2_2}/nim/config/* $out/
    chmod -R u+w $out
    cat >> $out/nim.cfg <<'EOF'

    clang.cpp.exe %= "$CXX"
    clang.cpp.linkerexe %= "$CXX"
    clang.exe %= "$CC"
    clang.linkerexe %= "$CC"
    EOF
    cat >> $out/config.nims <<'EOF'

    if existsEnv"NIX_BUILD_CORES" and not existsEnv"IN_NIX_SHELL":
      switch("parallelBuild", getEnv"NIX_BUILD_CORES")
    EOF
  '';
  androidNim = pkgs.writeShellScriptBin "nim" ''
    export NIM_CONFIG_PATH=${androidNimCfg}
    exec ${pkgs.buildPackages.nim-unwrapped-2_2}/bin/nim "$@"
  '';

  # The phone builds' derivation: the desktop package's configure (G651's layout of nimble.lock),
  # compiler and stand-in git, with nimble.paths naming storage itself and the two SDKs, and no
  # host fixup (the host's strip and patchelf have no business with Android binaries).
  phoneDerivation =
    attrs:
    storageModule.overrideAttrs (old: {
      inherit (attrs) name buildPhase installPhase;
      src = attrs.src or old.src;
      nativeBuildInputs = [ androidNim ] ++ (old.nativeBuildInputs or [ ]);
      NIMFLAGS = "";
      postConfigure = (old.postConfigure or "") + ''
        echo "--path:\"$PWD\"" >> nimble.paths
        echo '--path:"${logosSdkCommon}"' >> nimble.paths
        echo '--path:"${logosSdk}"' >> nimble.paths
        # [G936] LevelDB's package runs `cmake` on its vendored tree when it is compiled, unless
        # its build/Makefile exists (leveldbstatic/raw.nim, `buildLevelDb`). Here cmake would take
        # the NDK's clang with no target and fail its compiler test; its result, port_config.h, is
        # never on the include path, so it decides nothing. The stub skips it, as storage's own
        # Windows build does (nix/default.nix, preBuild) and the iOS kit (nix/ios.nix).
        mkdir -p nimbledeps/pkgs2/${storageModule.lockDeps.leveldbstatic.dirName}/build
        echo '# [storage_module G936] stands in for the cmake configure; nothing reads it' \
          > nimbledeps/pkgs2/${storageModule.lockDeps.leveldbstatic.dirName}/build/Makefile
      '';
      dontFixup = true;
    });

  library =
    {
      abi,
      closeHooks ? true,
    }:
    let
      a = abis.${abi};
      name = "storage-module-android-${abi}${lib.optionalString (!closeHooks) "-open-hooks"}";
    in
    phoneDerivation {
      name = "${name}-${storageModule.version}";
      buildPhase = ''
        runHook preBuild
        export CC=${ndk}/bin/clang CXX=${ndk}/bin/clang++
        mkdir -p build/lib
        main() {
          echo "== liblogos_storage_module.so for Android ${abi} (API ${minApi}), NDK $(basename ${commonPackages.android-ndk})"
      ''
      + lib.optionalString closeHooks ''
        # [G934] The closed hooks, beside the version script.
        $CC ${target abi} -O2 -fPIC -c -o $TMPDIR/closed-hooks.o logos_module/link/hidden.c
      ''
      + ''
          nim c --hints:off ${nimFlags} ${targetFlags abi} \
            -d:noSignalHandler --import:logos_sdk_common/base/hostsignals \
            --passL:-Wl,-soname,liblogos_storage_module.so \
            --passL:-Wl,--version-script=logos_module/generated/storage_module_kit.map \
            ${lib.optionalString closeHooks "--passL:$TMPDIR/closed-hooks.o"} \
            --app:lib --nimMainPrefix:liblogos_storage_module --nimcache:$TMPDIR/nimcache-library \
            -o:build/lib/liblogos_storage_module.so logos_module/src/storage_module.nim
          ssl=$( { ${ndk}/bin/llvm-nm build/lib/liblogos_storage_module.so; } | grep -cE ' [tT] SSL_do_handshake$' || true)
          ${ndk}/bin/llvm-strip --strip-unneeded build/lib/liblogos_storage_module.so
          echo "== the library"
          ls -l build/lib/liblogos_storage_module.so
          ${ndk}/bin/llvm-readelf -h build/lib/liblogos_storage_module.so | grep -E 'Machine|Type'
          ${ndk}/bin/llvm-readelf -d build/lib/liblogos_storage_module.so | grep -E 'NEEDED|SONAME' | sed 's/^ */  /'
          echo "exports: $(${ndk}/bin/llvm-nm -D --defined-only build/lib/liblogos_storage_module.so | wc -l)"
          echo "undefined: $(${ndk}/bin/llvm-nm -D --undefined-only build/lib/liblogos_storage_module.so | awk '{print $2}' | tr '\n' ' ')"
          echo "BoringSSL carried (local SSL_do_handshake before strip): $ssl"
          failed=0
          echo "== closed hooks (G934)"
          bash logos_module/link/closed-hooks.sh ${ndk}/bin/llvm-nm build/lib/liblogos_storage_module.so || failed=1
          echo "== the audit of a library for a phone (G910)"
          ${mobileAudit} --platform android-${abi} \
            --platform-libs ${ndk}/sysroot/usr/lib/${a.triple}/${minApi} ${refuse} \
            --exports logos_module/generated/storage_module_kit.map \
            build/lib/liblogos_storage_module.so || failed=1
          if [ $failed = 0 ]; then echo "STORAGE_ANDROID_${abi}_OK"; else echo "STORAGE_ANDROID_${abi}_REFUSED"; fi
        }
        main 2>&1 | tee build/build.txt
        grep -q '^STORAGE_ANDROID_${abi}_OK$' build/build.txt
        runHook postBuild
      '';
      installPhase = ''
        runHook preInstall
        install -Dm755 -t $out/lib build/lib/liblogos_storage_module.so
        install -Dm644 -t $out build/build.txt
        install -Dm644 logos_module/storage_module.cddl $out/storage_module.cddl
        install -Dm644 logos_module/storage_module_configuration.cddl \
          $out/storage_module_configuration.cddl
        install -Dm644 logos_module/generated/storage_module_kit.map $out/link/storage_module_kit.map
        # [DECISIONS G438] A deployment build: no strict-destroy kit, no test hooks.
        for marker in LCN_KIT_STRICT_DESTROY_BUILD LCN_TEST_HOOKS_BUILD; do
          if grep -rlaF "$marker" $out; then
            echo "the package holds $marker" >&2
            exit 1
          fi
        done
        runHook postInstall
      '';
    };

  # [G938] The suites of tests/mobile.list, by logos-sdk-common's runner. One variant, the desktop
  # check's (`test-storage-module`: refc, release), with the phone switches above.
  runner = common.android {
    nimDerivation = phoneDerivation;
    nimSources = src;
    testFiles = [ "logos_module/tests/test_storage_module.nim" ];
    mobileList = ../tests/mobile.list;
    variants = [
      {
        suffix = "refc-release";
        flags = nimFlags;
      }
    ];
  };

  # [G934] The check itself, over two small libraries the NDK links with lld: one that takes the
  # three hooks as BoringSSL's mem.cc does, refused; the same with link/hidden.c, taken.
  closedHooksPlanted = pkgs.runCommand "closed-hooks-planted-android" { } (
    ''
      cat > hooked.c <<'EOF'
      #include <stddef.h>
      extern void *OPENSSL_memory_alloc(size_t) __attribute__((weak));
      extern void OPENSSL_memory_free(void *) __attribute__((weak));
      extern size_t OPENSSL_memory_get_size(void *) __attribute__((weak));
      void *planted_alloc(size_t n) { return OPENSSL_memory_alloc ? OPENSSL_memory_alloc(n) : 0; }
      void planted_free(void *p) { if (OPENSSL_memory_free) OPENSSL_memory_free(p); }
      size_t planted_size(void *p) { return OPENSSL_memory_get_size ? OPENSSL_memory_get_size(p) : 0; }
      EOF
      echo '{ global: planted_alloc; planted_free; planted_size; local: *; };' > planted.map
    ''
    + lib.concatMapStrings (abi: ''
      cc() { ${ndk}/bin/clang ${target abi} -O2 -fPIC "$@"; }
      cc -c -o hidden.o ${../link/hidden.c}
      cc -shared -Wl,--version-script=planted.map -o libopen.so hooked.c
      cc -shared -Wl,--version-script=planted.map -o libclosed.so hooked.c hidden.o
      if bash ${../link/closed-hooks.sh} ${ndk}/bin/llvm-nm libopen.so 2> refused; then
        echo "${abi}: a library with the hooks open was not refused"
        exit 1
      fi
      cat refused
      for hook in OPENSSL_memory_alloc OPENSSL_memory_free OPENSSL_memory_get_size; do
        grep -q "$hook" refused
      done
      bash ${../link/closed-hooks.sh} ${ndk}/bin/llvm-nm libclosed.so
    '') (lib.attrNames abis)
    + ''
      touch $out
    ''
  );
in
{
  packages = {
    storage-module-android-x86_64 = library { abi = "x86_64"; };
    storage-module-android-arm64 = library { abi = "arm64"; };
    storage-module-android-suites-x86_64 = runner.suites-x86_64;
    storage-module-android-suites-arm64 = runner.suites-arm64;
  };
  # The planted control on the real library: `nix build .#…-open-hooks` must fail, and its log
  # shows both refusals.
  controls = {
    storage-module-android-x86_64-open-hooks = library {
      abi = "x86_64";
      closeHooks = false;
    };
  };
  checks = {
    closed-hooks-planted-android = closedHooksPlanted;
  };
  apps.test-android = {
    type = "app";
    program = lib.getExe runner.testAndroid;
  };
}
