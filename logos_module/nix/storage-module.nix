# storage_module's Nix package: the module library and its configuration declaration,
# built against a logos-core-nim's SDK. ../flake.nix only calls this file, so
# logos_module/ moves to the module's own repository unchanged, and no file outside
# logos_module/ differs from storage's v0.6.0 (e614fea3): the library is upstream's.
#
# Storage's own nix/default.nix does the work up to the build: the dependencies
# nimble.lock pins, laid out as `nimble setup -l` lays them out; the compiler (Nim 2.2.14
# by the overlay the caller's `pkgs` carries); cmake, which leveldbstatic's build runs;
# its stand-in for git; and its NIMFLAGS. This file replaces only its build and install
# phases. Upstream fetches those dependencies with `builtins.fetchGit` when the package
# is evaluated (nix/default.nix:29-34), not as fixed-output derivations; that stays as
# it is, since storage is wrapped as it is, and nothing here adds a hashes file for them
# (Fable, tier5-plans/fable-checks/run-both-nix.md).
#
# The library is a deployment build, so it states its flags here, as the blockchain
# module's package and core's liblcn_call do, rather than through tools/corebuild.nim,
# whose kitbuild builds the suites' strict libraries:
# - release, refc: storage's memory manager, which storage's config.nims and
#   logos_module/config.nims set (DECISIONS G431);
# - not strict: no `-d:lcnKitStrictDestroy` (G438). A destroy that leaves something
#   registered writes one line to stderr, where the suites' strict library aborts;
# - `-d:noSignalHandler` and `--import:logos_sdk/base/hostsignals` (G340);
# - the kit's export list (Darwin) or version script (Linux), and corebuild's names:
#   `liblogos_storage_module` and its own `NimMain` prefix;
# - and storage's NIMFLAGS: `-d:disableMarchNative`, so the library runs on any CPU of
#   its platform (corebuild's test builds take `-march=native`), and the C++ runtime for
#   LevelDB's objects (`-lstdc++` on Linux, `-lc++` on Darwin).
# nimble.paths then names the tree itself, as `nimble setup -l` writes it, and the two SDK
# inputs, the lines corebuild puts in place of the tree's own.
#
# Upstream's stand-in git answers every command with the package version,
# `<storage.nimble's version>-<the commit's first 8 digits>`, or `-dirty` when Nix has no
# commit for the tree (a tree with changes, or this flake built with `--override-input`;
# a flake that takes it as an input has the commit). So `library_version` answers that
# text as `version` and `unknown` as `revision` (README.md, "`library_version` in a build
# without storage's git history").
#
# The build checks, before it compiles:
# - that generated/ is what this core's lcn-gen writes from the contract, so a kit from
#   one generator is never compiled over another commit's runtime;
# - `lcn-gen lint-callbacks` over the library's sources (src/, generated/, tools/; G464-G467),
#   as core's `lint-callbacks` check runs it over its own. tests/ is the suites' stand-in
#   host, which core's check leaves out of its own tree too;
# and after it, that the output holds neither core's strict-destroy marker nor its
# test-hook marker (core's flake.nix, the deployment outputs' check; G438).
#
# [DECISIONS G934] On every ELF target, `link/hidden.c` is linked beside the version script: it
# closes BoringSSL's three weak allocator hooks (`OPENSSL_memory_alloc`, `_free`, `_get_size`), so
# no other library in the process can define them and capture storage's BoringSSL allocator.
# `link/closed-hooks.sh` then refuses the library if its dynamic table names any
# `OPENSSL_memory_*` symbol; `checks.closed-hooks-planted` shows it refusing a library linked
# without the object. Mach-O has no such hooks, and the Darwin build is as before.
#
# The output, as tools/fetch_bundle.nim lays out a bundle's:
# - lib/liblogos_storage_module.{dylib,so};
# - configuration-declaration.cbor: the configuration declaration as a host
#   configuration carries it, recomputed from the schema's text and checked against the
#   kit's roots (tools/declaration.nim);
# - storage_module.cddl and storage_module_configuration.cddl.
{
  pkgs,
  # The split SDK flakes: logos-sdk-common (logos_sdk_common, lcn_storage_fetch.cddl) and
  # logos-sdk-nim (logos_sdk, lcn-gen).
  logosSdkCommon,
  logosSdk,
  # Storage's whole tree, with `rev` when it is a clean git checkout (a flake's
  # `sourceInfo`).
  src,
  # [G934] false links the library without link/hidden.c on an ELF target: the planted control,
  # which link/closed-hooks.sh must refuse (the flake's `legacyPackages.<system>.controls`).
  closeHooks ? true,
}:
let
  lib = pkgs.lib;
  hostPlatform = pkgs.stdenv.hostPlatform;
  storage = pkgs.callPackage ../../nix/default.nix { inherit src; };
  lcnGen = lib.getExe logosSdk.packages.${hostPlatform.system}.lcn-gen;
  ext = if hostPlatform.isDarwin then "dylib" else "so";
  exportsFlag =
    if hostPlatform.isDarwin then
      "--passL:-Wl,-exported_symbols_list,logos_module/generated/storage_module_kit.exports"
    else
      "--passL:-Wl,--version-script=logos_module/generated/storage_module_kit.map"
      # [G934] The closed hooks, beside the version script (built in buildPhase).
      + lib.optionalString (hostPlatform.isElf && closeHooks) " --passL:$TMPDIR/closed-hooks.o";

  # [DECISIONS G651; quick-gate end-list item 2] Lay out storage's nimble.lock entries with
  # core/SDK's safe dir-name rule without modifying upstream's `../../nix/default.nix`:
  # version-pinned entries keep `<name>-<version>`; revision-pinned entries (`#<rev>`) use
  # `<name>-rev-<vcsRevision>` so `#` never appears in build/make/cmake paths; any name
  # outside `[A-Za-z0-9._+-]` fails evaluation.
  lock = builtins.fromJSON (builtins.readFile ../../nimble.lock);
  dirNameOf =
    name: pkg:
    let
      d =
        if lib.hasPrefix "#" pkg.version then
          "${name}-rev-${pkg.vcsRevision}"
        else
          "${name}-${pkg.version}";
    in
    if builtins.match "[A-Za-z0-9._+-]+" d == null then
      throw (
        "nimble.lock: the directory for ${name}, `${d}`, would hold a character outside "
        + "[A-Za-z0-9._+-]. Lock it by a plain version or by a revision."
      )
    else
      d;
  srcDirOf =
    depSrc:
    let
      nimbleFile = lib.findFirst (f: lib.hasSuffix ".nimble" f)
        (throw "no .nimble file in ${depSrc}")
        (lib.attrNames (builtins.readDir depSrc));
      lines = lib.splitString "\n" (builtins.readFile "${depSrc}/${nimbleFile}");
      found = lib.remove null (
        map (builtins.match "^[[:space:]]*srcDir[[:space:]]*=[[:space:]]*\"([^\"]*)\".*") lines
      );
    in
    if found == [ ] then "" else "/${lib.head (lib.head found)}";
  deps = lib.mapAttrs (name: pkg: rec {
    dirName = dirNameOf name pkg;
    src = builtins.fetchGit {
      url = pkg.url;
      rev = pkg.vcsRevision;
      allRefs = true;
      submodules = true;
    };
    srcDir = srcDirOf src;
  }) (removeAttrs lock.packages [ "nim" ]);
in
storage.overrideAttrs (old: {
  pname = "storage-module";
  # [IMPL] storage_module's own version (src/storage_module.nim, `ModuleVersion`). The
  # source stays storage's: this is another package from it, not another version of it.
  version = "0.1.0";
  __intentionallyOverridingVersion = true;

  # Override upstream nix/default.nix's configurePhase to apply G651's dirNameOf rule.
  configurePhase =
    ''
      runHook preConfigure
      export XDG_CACHE_HOME=$TMPDIR
      mkdir -p nimbledeps/pkgs2
      echo '--noNimblePath' > nimble.paths
    ''
    + lib.concatStrings (
      lib.mapAttrsToList (_name: dep: ''
        cp -r ${dep.src} nimbledeps/pkgs2/${dep.dirName}
        echo "--path:\"$PWD/nimbledeps/pkgs2/${dep.dirName}${dep.srcDir}\"" >> nimble.paths
      '') deps
    )
    + ''
      chmod -R u+w nimbledeps
      patchShebangs nimbledeps > /dev/null
      runHook postConfigure
    '';

  buildPhase = ''
    runHook preBuild
    (
      cd logos_module
      ${lcnGen} kit --confined --async-api \
        --interface:${logosSdkCommon}/logos_sdk_common/contracts/lcn_storage_fetch.cddl \
        --interface:${logosSdkCommon}/logos_sdk_common/contracts/lcn_metrics_source.cddl \
        --configuration:storage_module_configuration.cddl \
        --configuration-root:storage.configuration --out:$TMPDIR/generated \
        storage_module.cddl
      if ! diff -r $TMPDIR/generated generated; then
        echo "logos_module/generated/ is not what this SDK's lcn-gen writes: regenerate it" >&2
        exit 1
      fi
      ${lcnGen} lint-callbacks --self-test
      ${lcnGen} lint-callbacks src generated tools
    )
    # What `nimble setup -l` also names and storage's own build has no need of: storage
    # itself, which the module imports as `pkg/storage/…`. Then the split SDK roots.
    echo "--path:\"$PWD\"" >> nimble.paths
    echo '--path:"${logosSdkCommon}"' >> nimble.paths
    echo '--path:"${logosSdk}"' >> nimble.paths
    mkdir -p build
  ''
  + lib.optionalString (hostPlatform.isElf && closeHooks) ''
    $CC -O2 -fPIC -c -o $TMPDIR/closed-hooks.o logos_module/link/hidden.c
  ''
  + ''
    nim c --hints:off --mm:refc -d:release -d:noSignalHandler \
      --import:logos_sdk_common/base/hostsignals $NIMFLAGS \
      ${exportsFlag} --app:lib --nimMainPrefix:liblogos_storage_module \
      --nimcache:$TMPDIR/nimcache-library -o:build/liblogos_storage_module.${ext} \
      logos_module/src/storage_module.nim
  ''
  + lib.optionalString hostPlatform.isElf ''
    bash logos_module/link/closed-hooks.sh nm build/liblogos_storage_module.${ext}
  ''
  + ''
    nim c -r --hints:off --mm:refc -d:release $NIMFLAGS \
      --nimcache:$TMPDIR/nimcache-declaration -o:$TMPDIR/declaration \
      logos_module/tools/declaration.nim \
      logos_module/storage_module_configuration.cddl build/configuration-declaration.cbor
    runHook postBuild
  '';

  installPhase = ''
    runHook preInstall
    install -Dm755 build/liblogos_storage_module.${ext} \
      $out/lib/liblogos_storage_module.${ext}
  ''
  # The linker names the library by its build path; a Runtime opens it by its path, so
  # the name is only for tools, and the build directory is gone.
  + lib.optionalString hostPlatform.isDarwin ''
    install_name_tool -id $out/lib/liblogos_storage_module.dylib \
      $out/lib/liblogos_storage_module.dylib
  ''
  + ''
    install -Dm644 build/configuration-declaration.cbor $out/configuration-declaration.cbor
    install -Dm644 logos_module/storage_module.cddl $out/storage_module.cddl
    install -Dm644 logos_module/storage_module_configuration.cddl \
      $out/storage_module_configuration.cddl
    # [DECISIONS G438] A deployment build: no strict-destroy kit, no test hooks.
    for marker in LCN_KIT_STRICT_DESTROY_BUILD LCN_TEST_HOOKS_BUILD; do
      if grep -rlaF "$marker" $out; then
        echo "the package holds $marker" >&2
        exit 1
      fi
    done
    runHook postInstall
  '';

  # The locked dependencies as the configure phase lays them out (G651), for the phone builds
  # (nix/ios.nix). Not part of the derivation.
  passthru = (old.passthru or { }) // {
    lockDeps = deps;
  };

  meta = old.meta // {
    description = "storage_module: Logos Storage as a Logos Core module (the library and its configuration declaration)";
  };
})
