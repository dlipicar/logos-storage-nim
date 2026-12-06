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
      lib = nixpkgs.lib;
      pkgsFor =
        system:
        import nixpkgs {
          inherit system;
          overlays = [ (import "${logos-sdk-common}/nix/nim-overlay.nix") ];
        };
      storageModuleFor =
        system: args:
        import ./nix/storage-module.nix (
          {
            pkgs = pkgsFor system;
            logosSdkCommon = logos-sdk-common;
            logosSdk = logos-sdk-nim;
            # The tree's root, with its commit: this flake's own directory is
            # logos_module/.
            src = self.sourceInfo;
          }
          // args
        );

      # [DECISIONS G936-G938] The phone builds: Android on x86_64 Linux, where logos-sdk-common
      # has the NDK and the emulator runner; iOS on aarch64-darwin with the host's Xcode.
      phoneArgs = system: {
        pkgs = pkgsFor system;
        inherit lib;
        common = logos-sdk-common.lib.forSystem system;
        commonPackages = logos-sdk-common.packages.${system};
        storageModule = self.packages.${system}.storage-module;
        logosSdkCommon = logos-sdk-common;
        logosSdk = logos-sdk-nim;
        src = self.sourceInfo;
      };
      android = import ./nix/android.nix (phoneArgs "x86_64-linux");
      ios = import ./nix/ios.nix (phoneArgs "aarch64-darwin");
      phone =
        system: what:
        lib.optionalAttrs (system == "x86_64-linux") (android.${what} or { })
        // lib.optionalAttrs (system == "aarch64-darwin") (ios.${what} or { });

      # [G934] The dynamic-table check itself, over two small libraries the host's linker makes
      # (ld.bfd): one that takes BoringSSL's three hooks as its mem.cc does, refused; the same with
      # link/hidden.c, taken.
      closedHooksPlanted =
        system:
        (pkgsFor system).runCommandCC "closed-hooks-planted" { } ''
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
          $CC -O2 -fPIC -c -o hidden.o ${./link/hidden.c}
          $CC -O2 -fPIC -shared -Wl,--version-script=planted.map -o libopen.so hooked.c
          $CC -O2 -fPIC -shared -Wl,--version-script=planted.map -o libclosed.so hooked.c hidden.o
          if bash ${./link/closed-hooks.sh} nm libopen.so 2> refused; then
            echo "a library with the hooks open was not refused"
            exit 1
          fi
          cat refused
          for hook in OPENSSL_memory_alloc OPENSSL_memory_free OPENSSL_memory_get_size; do
            grep -q "$hook" refused
          done
          bash ${./link/closed-hooks.sh} nm libclosed.so
          touch $out
        '';
    in
    {
      packages = nixpkgs.lib.genAttrs systems (
        system:
        let
          storage-module = checkNixpkgs (storageModuleFor system { });
        in
        {
          inherit storage-module;
          default = storage-module;
        }
        // phone system "packages"
      );

      apps = nixpkgs.lib.genAttrs systems (system: phone system "apps");

      # [G934] The planted controls on the real libraries: each build must fail, and its log
      # shows the refusal. Not in `checks`.
      legacyPackages = nixpkgs.lib.genAttrs systems (system: {
        controls =
          lib.optionalAttrs (pkgsFor system).stdenv.hostPlatform.isElf {
            storage-module-open-hooks = storageModuleFor system { closeHooks = false; };
          }
          // phone system "controls";
      });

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
          # [G938] tests/mobile.list: a verdict for each suite on each phone (logos-sdk-common's
          # tools/mobile.py).
          mobile-list = (pkgsFor system).runCommand "storage-module-mobile-list" {
            nativeBuildInputs = [ (pkgsFor system).python3 ];
          } ''
            python3 -I ${logos-sdk-common}/tools/mobile.py check \
              --list ${./tests/mobile.list} --tests ${self.sourceInfo}/logos_module/tests
            touch $out
          '';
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
        // lib.optionalAttrs (pkgsFor system).stdenv.hostPlatform.isElf {
          closed-hooks-planted = closedHooksPlanted system;
        }
        // lib.optionalAttrs (system == "x86_64-linux") (
          android.checks
          // {
            inherit (self.packages.${system}) storage-module-android-x86_64 storage-module-android-arm64;
          }
        )
      );
    };
}
