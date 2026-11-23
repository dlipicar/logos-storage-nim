# storage_module's flake: the module library and its configuration declaration as a Nix
# package (nix/storage-module.nix), built against a logos-core-nim's SDK.
#
# A flake in logos_module/, so storage's own files, its root flake.nix included, stay
# upstream's: nothing outside logos_module/ differs from storage's 4fe02344. Its source
# is still the whole tree, so the package reads storage's sources and nix/default.nix.
# At the lift it becomes the module repository's root flake.
#
#   nix build 'git+file://<storage checkout>?ref=logos-core-module&dir=logos_module' \
#     --override-input logos-core-nim 'git+file://<core checkout>?ref=master'
#
# A flake that runs the module under logosd takes this one as an input, with
# `inputs.logos-core-nim.follows` naming its own logos-core-nim input, so the library is
# built with the SDK of the core that runs it (one SDK per build).
{
  description = "storage_module: Logos Storage as a Logos Core module";

  inputs = {
    # The SDK, its lcn-gen, Nim's overlay and nixpkgs. The lock names the core commit the
    # package was checked with, the one logos_sdk.pin names.
    logos-core-nim.url = "git+https://github.com/dlipicar/logos-core-nim?ref=master";
    # Core pins storage's own nixpkgs commit (release-25.11), and its Nim overlay builds
    # the same Nim 2.2.14 storage's flake builds.
    nixpkgs.follows = "logos-core-nim/nixpkgs";
  };

  outputs =
    {
      self,
      nixpkgs,
      logos-core-nim,
    }:
    let
      # logos-core-nim's systems.
      systems = [
        "x86_64-linux"
        "aarch64-linux"
        "aarch64-darwin"
      ];
      # The package is built with core's nixpkgs and Nim, not with the nixpkgs storage's
      # own flake.lock pins. They are the same commit today; when core moves and they
      # differ, evaluation says so, and the build goes on (Fable,
      # tier5-plans/fable-checks/run-both-nix.md).
      storageNixpkgs = (builtins.fromJSON (builtins.readFile ../flake.lock)).nodes.nixpkgs.locked.rev;
      usedNixpkgs = nixpkgs.rev or "unknown";
      checkNixpkgs = nixpkgs.lib.warnIf (usedNixpkgs != storageNixpkgs) (
        "storage-module: built with logos-core-nim's nixpkgs ${usedNixpkgs}, "
        + "not storage's own ${storageNixpkgs} (../flake.lock)"
      );
    in
    {
      packages = nixpkgs.lib.genAttrs systems (
        system:
        let
          pkgs = import nixpkgs {
            inherit system;
            overlays = [ (import "${logos-core-nim}/nix/nim-overlay.nix") ];
          };
          storage-module = checkNixpkgs (import ./nix/storage-module.nix {
            inherit pkgs;
            logosCore = logos-core-nim;
            # The tree's root, with its commit: this flake's own directory is
            # logos_module/.
            src = self.sourceInfo;
          });
        in
        {
          inherit storage-module;
          default = storage-module;
        }
      );
    };
}
