# storage_module's flake: the module library and its configuration declaration as a Nix
# package (nix/storage-module.nix), built against the split Logos Core SDK
# (`logos-sdk-common` + `logos-sdk-nim`).
#
# A flake in logos_module/, so storage's own files, its root flake.nix included, stay
# upstream's: nothing outside logos_module/ differs from storage's v0.6.0 (e614fea3). Its source
# is still the whole tree, so the package reads storage's sources and nix/default.nix.
# At the lift it becomes the module repository's root flake.
#
#   nix build 'git+file://<storage checkout>?ref=logos-core-module&dir=logos_module'
#
# A flake that runs the module under logosd takes this one as an input, with
# `inputs.logos-sdk-common.follows` and `inputs.logos-sdk-nim.follows` naming its own
# SDK inputs, so the library is built with the SDK of the core that runs it (one SDK per
# build).
{
  description = "storage_module: Logos Storage as a Logos Core module";

  inputs = {
    # The language-neutral SDK base (Nim overlay, nixpkgs, lcn_storage_fetch.cddl,
    # lcn_metrics_source.cddl, logos_sdk_common) and the Nim module-kit SDK (logos_sdk, lcn-gen).
    logos-sdk-common.url = "github:logos-co/logos-sdk-common/e701e580de3b497ed4d1d22a11bc7292c000124c";
    logos-sdk-nim = {
      url = "github:logos-co/logos-sdk-nim/ca32af69b9e5ca02d594635117820c82f8b9da66";
      inputs.nixpkgs.follows = "logos-sdk-common/nixpkgs";
    };
    # Common pins storage's own nixpkgs commit (release-25.11), and its Nim overlay builds
    # the same Nim 2.2.14 storage's flake builds.
    nixpkgs.follows = "logos-sdk-common/nixpkgs";
  };

  outputs =
    {
      self,
      nixpkgs,
      logos-sdk-common,
      logos-sdk-nim,
    }:
    let
      # logos-sdk-common's systems.
      systems = [
        "x86_64-linux"
        "aarch64-linux"
        "aarch64-darwin"
      ];
      # The package is built with the SDK's nixpkgs and Nim, not with the nixpkgs storage's
      # own flake.lock pins. They are the same commit today; when the SDK moves and they
      # differ, evaluation says so, and the build goes on (Fable,
      # tier5-plans/fable-checks/run-both-nix.md).
      storageNixpkgs = (builtins.fromJSON (builtins.readFile ../flake.lock)).nodes.nixpkgs.locked.rev;
      usedNixpkgs = nixpkgs.rev or "unknown";
      checkNixpkgs = nixpkgs.lib.warnIf (usedNixpkgs != storageNixpkgs) (
        "storage-module: built with logos-sdk-common's nixpkgs ${usedNixpkgs}, "
        + "not storage's own ${storageNixpkgs} (../flake.lock)"
      );
    in
    {
      packages = nixpkgs.lib.genAttrs systems (
        system:
        let
          pkgs = import nixpkgs {
            inherit system;
            overlays = [ (import "${logos-sdk-common}/nix/nim-overlay.nix") ];
          };
          storage-module = checkNixpkgs (import ./nix/storage-module.nix {
            inherit pkgs;
            logosSdkCommon = logos-sdk-common;
            logosSdk = logos-sdk-nim;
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

      checks = nixpkgs.lib.genAttrs systems (
        system:
        let
          pkg = self.packages.${system}.storage-module;
        in
        {
          test-storage-module = pkg.overrideAttrs (_old: {
            pname = "storage-module-test";
            buildPhase = ''
              runHook preBuild
              echo "--path:\"$PWD\"" >> nimble.paths
              echo '--path:"${logos-sdk-common}"' >> nimble.paths
              echo '--path:"${logos-sdk-nim}"' >> nimble.paths
              export HOME=$TMPDIR
              nim c -r --hints:off --mm:refc -d:release $NIMFLAGS \
                --nimcache:$TMPDIR/nimcache-test -o:$TMPDIR/test_storage_module \
                logos_module/tests/test_storage_module.nim
              runHook postBuild
            '';
            installPhase = ''
              touch $out
            '';
          });
          # The contract against its frozen versions (contracts/; DECISIONS G480).
          test-contract-freeze = pkg.overrideAttrs (_old: {
            pname = "storage-module-contract-freeze";
            buildPhase = ''
              runHook preBuild
              echo '--path:"${logos-sdk-common}"' >> nimble.paths
              export HOME=$TMPDIR
              nim c -r --hints:off --mm:refc $NIMFLAGS \
                --nimcache:$TMPDIR/nimcache-freeze -o:$TMPDIR/test_contract_freeze \
                logos_module/tests/test_contract_freeze.nim
              runHook postBuild
            '';
            installPhase = ''
              touch $out
            '';
          });
        }
      );
    };
}
