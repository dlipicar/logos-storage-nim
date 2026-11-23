# storage_module's Nix package: the module library and its configuration declaration,
# built against a logos-core-nim's SDK. ../flake.nix only calls this file, so
# logos_module/ moves to the module's own repository unchanged, and no file outside
# logos_module/ differs from storage's 4fe02344: the library is upstream's.
#
# Storage's own nix/default.nix does the work up to the build: the dependencies
# nimble.lock pins, fetched by Nix with their submodules (no `nimble setup`), laid out
# as `nimble setup -l` lays them out; the compiler (Nim 2.2.14 by the overlay the
# caller's `pkgs` carries); cmake, which leveldbstatic's build runs; and the C++ runtime
# for LevelDB's objects (`-lstdc++` on Linux, `-lc++` on Darwin, in NIMFLAGS). This
# file replaces only its build and install phases, and its stand-in for git.
#
# The library is built as tools/corebuild.nim builds it for the module's runs over
# core (the SDK's kitbuild, `buildKitLibraryIn`), in release:
# - refc, storage's memory manager: storage's config.nims and logos_module/config.nims
#   apply (DECISIONS G431);
# - strict destroy, `-d:lcnKitStrictDestroy` (G438);
# - `-d:noSignalHandler` and `--import:logos_sdk/base/hostsignals` (G340);
# - the kit's export list (Darwin) or version script (Linux), and its own `NimMain`
#   prefix, `liblogos_storage_module`;
# - and storage's NIMFLAGS: `-d:disableMarchNative`, so the library runs on any CPU of
#   its platform (corebuild's test builds take `-march=native`).
# nimble.paths then names the tree itself, as `nimble setup -l` writes it, and the SDK,
# `<logosCore>/sdk/src`, the line corebuild puts in place of the pinned install.
#
# `library_version` answers `untagged build` and the storage commit (DECISIONS I128's
# table, "a git checkout without tags"): the stand-in git answers `rev-parse` with the
# source's commit and has no tags.
#
# The output, as tools/fetch_bundle.nim lays out a bundle's:
# - lib/liblogos_storage_module.{dylib,so};
# - configuration-declaration.cbor: the configuration declaration as a host
#   configuration carries it, recomputed from the schema's text and checked against the
#   kit's roots (tools/declaration.nim);
# - storage_module.cddl and storage_module_configuration.cddl.
{
  pkgs,
  # The logos-core-nim source: its sdk/src is the SDK the library is built with.
  logosCore,
  # Storage's whole tree, with `rev` when it is a clean git checkout (a flake's
  # `sourceInfo`).
  src,
}:
let
  lib = pkgs.lib;
  hostPlatform = pkgs.stdenv.hostPlatform;
  storage = pkgs.callPackage ../../nix/default.nix { inherit src; };
  ext = if hostPlatform.isDarwin then "dylib" else "so";
  exportsFlag =
    if hostPlatform.isDarwin then
      "--passL:-Wl,-exported_symbols_list,logos_module/generated/storage_module_kit.exports"
    else
      "--passL:-Wl,--version-script=logos_module/generated/storage_module_kit.map";
  shortRev = lib.substring 0 7 (src.rev or "");
  # Storage's stand-in answers every git call with the package version. This one
  # answers `rev-parse` with the commit, or nothing for a tree with changes, and
  # `describe` with nothing: storage's conf.nim then says `untagged build`, and the
  # module checks both (src/storage_module.nim, `versionText`, `revisionText`).
  fakeGit = pkgs.writeShellScriptBin "git" ''
    case "$1" in
      rev-parse) ${lib.optionalString (shortRev != "") "echo ${shortRev}"} ;;
    esac
  '';
in
storage.overrideAttrs (old: {
  pname = "storage-module";
  # [IMPL] storage_module's own version (src/storage_module.nim, `ModuleVersion`). The
  # source stays storage's: this is another package from it, not another version of it.
  version = "0.1.0";
  __intentionallyOverridingVersion = true;

  nativeBuildInputs = [ fakeGit ] ++ lib.filter (p: (p.name or "") != "git") old.nativeBuildInputs;

  buildPhase = ''
    runHook preBuild
    # What `nimble setup -l` also names and storage's own build has no need of: storage
    # itself, which the module imports as `pkg/storage/…`. Then the SDK.
    echo "--path:\"$PWD\"" >> nimble.paths
    echo '--path:"${logosCore}/sdk/src"' >> nimble.paths
    mkdir -p build
    nim c --hints:off --mm:refc -d:release -d:noSignalHandler \
      --import:logos_sdk/base/hostsignals -d:lcnKitStrictDestroy $NIMFLAGS \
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
    runHook postInstall
  '';

  meta = old.meta // {
    description = "storage_module: Logos Storage as a Logos Core module (the library and its configuration declaration)";
  };
})
