#!/usr/bin/env bash
# Wire the extracted macOS SDK into Chromium's hermetic-Xcode layout and
# backfill the LLVM tools the Linux clang package doesn't ship.
#
# Chromium (build/config/mac/mac_sdk.gni) with use_system_xcode=false expects:
#   build/mac_files/xcode_binaries/Contents/version.plist
#   build/mac_files/xcode_binaries/Contents/Developer/Platforms/MacOSX.platform/Developer/SDKs/MacOSX<VER>.sdk
#   build/mac_files/xcode_binaries/Contents/Developer/Toolchains/XcodeDefault.xctoolchain/usr/bin/
# and reads version.plist directly via sdk_info.py --developer_dir (no xcrun).
set -euo pipefail

# shellcheck source=lib/common.sh
. "$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)/lib/common.sh"
PEAR_SRC="${PEAR_SRC:-$PEAR_ROOT/chromium/src-trivalent}"
# Must match mac_sdk_official_version / _build_version in build/config/mac/mac_sdk.gni
PEAR_SDK_VER="27.0"
PEAR_XCODE_SHORTVER="27.0"
PEAR_XCODE_BUILD="27A266a"
PEAR_SDK_SRC="$PEAR_ROOT/sdk/MacOSX${PEAR_SDK_VER%%.*}.sdk"
PEAR_XCODE="$PEAR_SRC/build/mac_files/xcode_binaries"
PEAR_DEV="$PEAR_XCODE/Contents/Developer"
PEAR_LLVMBIN="$PEAR_SRC/third_party/llvm-build/Release+Asserts/bin"

echo "=== [1/5] sanity checks ==="
test -d "$PEAR_SDK_SRC" || { echo "FATAL: SDK missing at $PEAR_SDK_SRC"; exit 1; }
test -d "$PEAR_LLVMBIN" || { echo "FATAL: llvm-build missing at $PEAR_LLVMBIN"; exit 1; }
echo "expected SDK version per mac_sdk.gni:"
grep -E "mac_sdk_official_version|mac_sdk_official_build_version" \
  "$PEAR_SRC/build/config/mac/mac_sdk.gni"
echo "our SDK reports:"
grep -A1 "ProductVersion\|ProductBuildVersion" \
  "$PEAR_SDK_SRC/System/Library/CoreServices/SystemVersion.plist" | grep string

echo "=== [2/5] backfill missing LLVM Mach-O tools ==="
# Backfill Mach-O tools omitted by Linux clang package (needed by build/toolchain/apple/toolchain.gni).
for pear_tool in llvm-objdump llvm-otool llvm-libtool-darwin llvm-lipo dsymutil; do
  if [ ! -e "$PEAR_LLVMBIN/$pear_tool" ]; then
    if command -v "$pear_tool" > /dev/null 2>&1; then
      ln -sfn "$(command -v "$pear_tool")" "$PEAR_LLVMBIN/$pear_tool"
      echo "  linked $pear_tool -> $(command -v "$pear_tool")"
    else
      echo "  WARN: $pear_tool not found on host (may not be needed)"
    fi
  else
    echo "  $pear_tool already present"
  fi
done

# Backfill hardcoded //tools/clang/dsymutil/bin/dsymutil path in case a target requests dSYMs.
if [ ! -e "$PEAR_SRC/tools/clang/dsymutil/bin/dsymutil" ] && command -v dsymutil > /dev/null 2>&1; then
  mkdir -p "$PEAR_SRC/tools/clang/dsymutil/bin"
  ln -sfn "$(command -v dsymutil)" "$PEAR_SRC/tools/clang/dsymutil/bin/dsymutil"
  echo "  linked tools/clang/dsymutil/bin/dsymutil -> $(command -v dsymutil)"
fi

echo "=== [3/5] build hermetic xcode_binaries layout ==="
mkdir -p "$PEAR_DEV/Platforms/MacOSX.platform/Developer/SDKs"
mkdir -p "$PEAR_DEV/Toolchains/XcodeDefault.xctoolchain/usr/bin"

# version.plist is read by build/config/apple/sdk_info.py (FillXcodeVersion)
cat > "$PEAR_XCODE/Contents/version.plist" <<PEAREOF
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
	<key>CFBundleShortVersionString</key>
	<string>$PEAR_XCODE_SHORTVER</string>
	<key>CFBundleVersion</key>
	<string>24959</string>
	<key>ProductBuildVersion</key>
	<string>$PEAR_XCODE_BUILD</string>
	<key>ProjectName</key>
	<string>IDEApplication</string>
</dict>
</plist>
PEAREOF
echo "  wrote Contents/version.plist ($PEAR_XCODE_SHORTVER / $PEAR_XCODE_BUILD)"

# GN builds the path as MacOSX${mac_sdk_version}.sdk -> must be MacOSX27.0.sdk
PEAR_SDK_DEST="$PEAR_DEV/Platforms/MacOSX.platform/Developer/SDKs/MacOSX$PEAR_SDK_VER.sdk"
rm -rf "$PEAR_SDK_DEST"
ln -sfn "$PEAR_SDK_SRC" "$PEAR_SDK_DEST"
echo "  linked MacOSX$PEAR_SDK_VER.sdk -> $PEAR_SDK_SRC"
ls -la "$PEAR_DEV/Platforms/MacOSX.platform/Developer/SDKs/"

echo "=== [4/5] verify sdk_info.py works with no Apple binaries ==="
# --developer_dir points at xcode_binaries root (sdk_info.py joins Contents/version.plist).
cd "$PEAR_SRC"
python3 build/config/apple/sdk_info.py --developer_dir "$PEAR_XCODE" macosx

echo "=== [5/5] THE MOMENT OF PRUTH: hello-world Mach-O compile + link ==="
PEAR_T=$(mktemp -d)
cat > "$PEAR_T/pearhello.c" <<'PEAREOF'
#include <stdio.h>
int main(void) { printf("pear-fectly cross-compiled\n"); return 0; }
PEAREOF
cat > "$PEAR_T/pearhello.cc" <<'PEAREOF'
#include <string>
#include <iostream>
int main() { std::string pear = "pear"; std::cout << pear << std::endl; return 0; }
PEAREOF
cat > "$PEAR_T/pearhello.m" <<'PEAREOF'
#import <Foundation/Foundation.h>
int main() { @autoreleasepool { NSLog(@"pear"); } return 0; }
PEAREOF

pear_macho_smoke() {
  local target="$1" label="$2"
  echo "--- compile ($label C Mach-O object: $target) ---"
  "$PEAR_LLVMBIN/clang" -target "$target" \
    -isysroot "$PEAR_SDK_SRC" \
    -c "$PEAR_T/pearhello.c" -o "$PEAR_T/pearhello-$label.o"
  file "$PEAR_T/pearhello-$label.o"

  echo "--- link ($label ld64.lld) ---"
  "$PEAR_LLVMBIN/clang" -target "$target" \
    -isysroot "$PEAR_SDK_SRC" \
    -fuse-ld=lld -B "$PEAR_LLVMBIN" \
    "$PEAR_T/pearhello-$label.o" -o "$PEAR_T/pearhello-$label"
  file "$PEAR_T/pearhello-$label"

  echo "--- C++ / libc++ link test ($label) ---"
  "$PEAR_LLVMBIN/clang++" -target "$target" \
    -isysroot "$PEAR_SDK_SRC" \
    -stdlib=libc++ -fuse-ld=lld -B "$PEAR_LLVMBIN" \
    "$PEAR_T/pearhello.cc" -o "$PEAR_T/pearhellocc-$label"
  file "$PEAR_T/pearhellocc-$label"

  echo "--- ObjC / framework link test ($label Foundation) ---"
  "$PEAR_LLVMBIN/clang" -target "$target" \
    -isysroot "$PEAR_SDK_SRC" \
    -fuse-ld=lld -B "$PEAR_LLVMBIN" \
    -framework Foundation \
    "$PEAR_T/pearhello.m" -o "$PEAR_T/pearhellom-$label"
  file "$PEAR_T/pearhellom-$label"
}

pear_macho_smoke "arm64-apple-macos13.0"  "arm64"
pear_macho_smoke "x86_64-apple-macos12.0" "x64"

rm -rf "$PEAR_T"
echo "=== TOOLCHAIN SETUP COMPLETE - all Mach-O tests passed ==="
