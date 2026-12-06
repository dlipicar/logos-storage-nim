# storage_module's switch set (plan §3.1, G432): storage's own config.nims, whole,
# then the named additions below. Nothing here repeats one of storage's switches.
#
# On the storage branch, Nim runs storage's config.nims before this file, as the
# configuration of a parent directory, so every file under logos_module/ gets
# storage's set. At the move to the module's own repository there is no such parent,
# and the patch tool's copy of storage's config.nims takes its place (plan §3.1).
# test_switch_set_current checks both halves.
when not defined(libp2p_multicodec_exts):
  {.
    error:
      "storage_module: storage's config.nims did not run before logos_module/config.nims"
  .}

# Addition 1 [IMPL, plan §3.1]: libstorage's two chronicles defines (build.nims,
# buildLibrary). Two reasons:
#   1. storage.set_log_level changes the level at run time, which needs runtime
#      filtering, with every level compiled in;
#   2. without the TRACE level, code that imports json_serialization/std/net beside
#      storage's logutils does not compile: two writeValue procedures are ambiguous
#      (spike S3). Upstream may fix that one; the first reason stays.
switch("define", "chronicles_runtime_filtering")
switch("define", "chronicles_log_level=TRACE")

# Addition 2 [IMPL, plan §3.1]: the C++ runtime for LevelDB's objects. nixpkgs' Nim
# links them through the C compiler, as storage's own Nix build knows
# (nix/default.nix, NIMFLAGS). Harmless where the runtime is linked already.
# Nim's `linux` holds for Android and its `macosx` for iOS [DECISIONS G936]: iOS takes the
# system's libc++ as macOS does, and an Android build takes the NDK's static libc++ from its
# caller's switches (nix/android.nix), since a phone library may need no `libstdc++.so`.
when defined(linux) and not defined(android):
  switch("passL", "-lstdc++")
elif defined(macosx):
  switch("passL", "-lc++")
