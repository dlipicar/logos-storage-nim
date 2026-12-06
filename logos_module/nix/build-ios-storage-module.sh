# The body of `nix run .#build-ios-storage-module` (nix/ios.nix sets kit, version and refuse). Needs
# Xcode. Builds storage_module as LogosStorageModule.framework for arm64 iOS devices and for the
# arm64 iOS simulator, iOS 15.0 [I47, G910], as core's build-ios-runtime builds LogosRuntime, and
# audits both. Neither carries a signature of its own beyond what the linker adds: the app that
# embeds one signs it. [DECISIONS G937]
#
# Usage: build-ios-storage-module [DIR]   writes DIR/iphoneos/LogosStorageModule.framework,
#                                         DIR/iphonesimulator/LogosStorageModule.framework and
#                                         DIR/build.txt (default build/ios).

minIos=15.0 # [IMPL] the oldest iOS the binaries target, as test-ios and core's frameworks

mkdir -p "${1:-build/ios}"
out=$(cd "${1:-build/ios}" && pwd)

# Xcode's tools only, the Xcode xcode-select names (as core's build-ios-runtime and test-ios).
unset DEVELOPER_DIR SDKROOT MACOSX_DEPLOYMENT_TARGET
if ! toolchain=$(dirname "$(xcrun --sdk iphoneos -f clang 2>/dev/null)") ||
  ! xcrun --sdk iphonesimulator --show-sdk-path >/dev/null 2>&1; then
  echo "build-ios-storage-module: no iOS SDK; install Xcode and select it with xcode-select" >&2
  exit 1
fi
export PATH="$toolchain:$PATH"
export CC="$toolchain/clang" CXX="$toolchain/clang++"

work=$(mktemp -d "${TMPDIR:-/tmp}/lcn-ios-storage-XXXXXX")
trap 'rm -rf "$work"' EXIT

# The tree with nimble.paths naming the locked dependencies (the kit's), and storage itself, which
# the module imports as `pkg/storage/…`.
cp -R "$kit/src" "$work/repo"
chmod -R u+w "$work/repo"
echo "--path:\"$work/repo\"" >>"$work/repo/nimble.paths"
read -r -a nimFlags <"$kit/nim-flags"

build() { # build SDK TARGET PLATFORM SUPPORTED
  local sdk target=$2 framework=$out/$1/LogosStorageModule.framework
  sdk=$(xcrun --sdk "$1" --show-sdk-path)
  local binary=$framework/LogosStorageModule
  echo "== LogosStorageModule.framework for $1 ($target)"
  rm -rf "$framework"
  mkdir -p "$framework"
  (cd "$work/repo" && nim c --hints:off "${nimFlags[@]}" --os:ios --cpu:arm64 --cc:clang \
    -d:noSignalHandler --import:logos_sdk_common/base/hostsignals \
    --nimcache:"$work/nimcache-$1" \
    --passC:"-target $target -isysroot $sdk" --passL:"-target $target -isysroot $sdk" \
    --passL:-Wl,-install_name,@rpath/LogosStorageModule.framework/LogosStorageModule \
    --passL:-Wl,-exported_symbols_list,logos_module/generated/storage_module_kit.exports \
    --app:lib --nimMainPrefix:liblogos_storage_module \
    -o:"$binary" logos_module/src/storage_module.nim </dev/null)
  "$toolchain/strip" -x "$binary"
  cat >"$framework/Info.plist" <<EOF
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
  <key>CFBundleDevelopmentRegion</key><string>en</string>
  <key>CFBundleExecutable</key><string>LogosStorageModule</string>
  <key>CFBundleIdentifier</key><string>co.logos.LogosStorageModule</string>
  <key>CFBundleInfoDictionaryVersion</key><string>6.0</string>
  <key>CFBundleName</key><string>LogosStorageModule</string>
  <key>CFBundlePackageType</key><string>FMWK</string>
  <key>CFBundleShortVersionString</key><string>$version</string>
  <key>CFBundleSupportedPlatforms</key><array><string>$4</string></array>
  <key>CFBundleVersion</key><string>$version</string>
  <key>MinimumOSVersion</key><string>$minIos</string>
</dict>
</plist>
EOF
  ls -l "$binary"
  echo "exports: $(xcrun nm -gU "$binary" | wc -l | tr -d ' ')"
  echo "links: $(otool -L "$binary" | tail -n +2 | awk '{print $1}' | tr '\n' ' ')"
  # [G934] Mach-O: BoringSSL declares the hooks weak on ELF only (crypto/mem.cc), so nothing is
  # expected here.
  local hooks
  hooks=$(xcrun nm -m "$binary" | grep -E 'OPENSSL_memory_' || true)
  echo "BoringSSL's allocator hooks in the symbol tables: ${hooks:-none}"
  [ -z "$hooks" ] || return 1
  echo "the audit of a library for a phone (G910):"
  # Nim's random bytes come from the Security framework (as core's frameworks).
  mobile-audit --platform "$3" "${refuse[@]}" \
    --exports logos_module/generated/storage_module_kit.exports \
    --allow-needed /System/Library/Frameworks/Security.framework/Security \
    "$binary"
}

run() {
  echo "build-ios-storage-module: storage_module $version, Xcode $(xcodebuild -version | head -1 | awk '{print $2}')"
  cd "$work/repo"
  build iphoneos "arm64-apple-ios$minIos" ios iPhoneOS
  build iphonesimulator "arm64-apple-ios$minIos-simulator" ios-simulator iPhoneSimulator
  echo "STORAGE_IOS_OK"
}
run 2>&1 | tee "$out/build.txt"
grep -q '^STORAGE_IOS_OK$' "$out/build.txt"
