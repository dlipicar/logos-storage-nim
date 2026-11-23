# storage_module's Nix package: the module library and its configuration declaration,
# built against a logos-core-nim's SDK. ../flake.nix only calls this file, so
# logos_module/ moves to the module's own repository unchanged, and no file outside
# logos_module/ differs from storage's 4fe02344: the library is upstream's.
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
# nimble.paths then names the tree itself, as `nimble setup -l` writes it, and the SDK,
# `<logosCore>/sdk/src`, the line corebuild puts in place of the pinned install.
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
# The output, as tools/fetch_bundle.nim lays out a bundle's:
# - lib/liblogos_storage_module.{dylib,so};
# - configuration-declaration.cbor: the configuration declaration as a host
#   configuration carries it, recomputed from the schema's text and checked against the
#   kit's roots (tools/declaration.nim);
# - storage_module.cddl and storage_module_configuration.cddl.
{
  pkgs,
  # The logos-core-nim flake: its sdk/src is the SDK the library is built with, and its
  # lcn-gen checks the kit.
  logosCore,
  # Storage's whole tree, with `rev` when it is a clean git checkout (a flake's
  # `sourceInfo`).
  src,
}:
let
  lib = pkgs.lib;
  hostPlatform = pkgs.stdenv.hostPlatform;
  storage = pkgs.callPackage ../../nix/default.nix { inherit src; };
  lcnGen = lib.getExe logosCore.packages.${hostPlatform.system}.lcn-gen;
  ext = if hostPlatform.isDarwin then "dylib" else "so";
  exportsFlag =
    if hostPlatform.isDarwin then
      "--passL:-Wl,-exported_symbols_list,logos_module/generated/storage_module_kit.exports"
    else
      "--passL:-Wl,--version-script=logos_module/generated/storage_module_kit.map";
in
storage.overrideAttrs (old: {
  pname = "storage-module";
  # [IMPL] storage_module's own version (src/storage_module.nim, `ModuleVersion`). The
  # source stays storage's: this is another package from it, not another version of it.
  version = "0.1.0";
  __intentionallyOverridingVersion = true;

  buildPhase = ''
    runHook preBuild
    (
      cd logos_module
      ${lcnGen} kit --confined --async-api \
        --interface:${logosCore}/sdk/src/logos_sdk/contracts/lcn_storage_fetch.cddl \
        --configuration:storage_module_configuration.cddl \
        --configuration-root:storage.configuration --out:$TMPDIR/generated \
        storage_module.cddl
      if ! diff -r $TMPDIR/generated generated; then
        echo "logos_module/generated/ is not what this core's lcn-gen writes: regenerate it" >&2
        exit 1
      fi
      ${lcnGen} lint-callbacks --self-test
      ${lcnGen} lint-callbacks src generated tools
    )
    # What `nimble setup -l` also names and storage's own build has no need of: storage
    # itself, which the module imports as `pkg/storage/…`. Then the SDK.
    echo "--path:\"$PWD\"" >> nimble.paths
    echo '--path:"${logosCore}/sdk/src"' >> nimble.paths
    mkdir -p build
    nim c --hints:off --mm:refc -d:release -d:noSignalHandler \
      --import:logos_sdk/base/hostsignals $NIMFLAGS \
      ${exportsFlag} --app:lib --nimMainPrefix:liblogos_storage_module \
      --nimcache:$TMPDIR/nimcache-library -o:build/liblogos_storage_module.${ext} \
      logos_module/src/storage_module.nim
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

  meta = old.meta // {
    description = "storage_module: Logos Storage as a Logos Core module (the library and its configuration declaration)";
  };
})
