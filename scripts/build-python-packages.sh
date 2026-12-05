#!/usr/bin/env bash
# Build the packages used by python3 --native, for the arm64 device and simulator.
# Each extension is converted into a signed framework by CPython's Xcode helper.
set -euo pipefail
root="$(cd "$(dirname "$0")/.." && pwd)"
framework="$1"
downloads="$root/vendor/python/downloads"
work="$(mktemp -d "${TMPDIR:-/tmp}/firefly-python-packages.XXXXXX")"
trap 'rm -rf "$work"' EXIT
mkdir -p "$downloads"

fetch() {
  local url="$1" checksum="$2" output="$downloads/${1##*/}"
  if [ ! -f "$output" ]; then
    curl -fsSL --retry 3 -o "$output.part" "$url"
    mv "$output.part" "$output"
  fi
  echo "$checksum  $output" | shasum -a 256 -c - >&2
  printf '%s\n' "$output"
}

lxml="$(fetch https://files.pythonhosted.org/packages/source/l/lxml/lxml-6.2.1.tar.gz 6cb01e7459e7a99d0e446ef323ec4e2c50549407d606756d1ed5f3e0dc82b8c6)"
xml2="$(fetch https://download.gnome.org/sources/libxml2/2.15/libxml2-2.15.3.tar.xz 78262a6e7ac170d6528ebfe2efccdf220191a5af6a6cd61ea4a9a9a5042c7a07)"
xslt="$(fetch https://download.gnome.org/sources/libxslt/1.1/libxslt-1.1.45.tar.xz 9acfe68419c4d06a550321b3212762d92f41465062ca4ea19e632ee5d216e)"
tar xzf "$lxml" -C "$work"
tar xf "$xml2" -C "$work"
tar xf "$xslt" -C "$work"

if command -v cmake >/dev/null; then cmake=(cmake); else cmake=(uvx --from cmake==3.31.6 cmake); fi
for sdk in iphoneos iphonesimulator; do
  if [ "$sdk" = iphoneos ]; then
    slice=ios-arm64
    target=arm64-apple-ios17.0
    wheel="$(fetch https://files.pythonhosted.org/packages/6e/eb/e86a41962a3a31ad495a3d6a912d9002b01bba4a6fa71c28703abdca7f69/pillow-13.0.0-cp315-cp315-ios_13_0_arm64_iphoneos.whl 7d5e097eabd5d4915c27ac9f6e9325bb1e01a7c94d7348b5c4451d3fc30e8521)"
  else
    slice=ios-arm64-simulator
    if [ ! -d "$framework/$slice" ]; then slice=ios-arm64_x86_64-simulator; fi
    target=arm64-apple-ios17.0-simulator
    wheel="$(fetch https://files.pythonhosted.org/packages/dd/04/7e7445e706afec84ef06dc25b2c77f9cecff242c23730c62928ad1089d4a/pillow-13.0.0-cp315-cp315-ios_13_0_arm64_iphonesimulator.whl 51ebb529fc5e8abdd55302f6c3f8943037348ec2384329a3e55677f69ae2fdfc)"
  fi
  slice_dir="$framework/$slice"
  out="$slice_dir/native-packages-arm64"
  mkdir -p "$out"
  unzip -q "$wheel" -d "$out"

  deps="$work/$sdk"
  sysroot="$(xcrun --sdk "$sdk" --show-sdk-path)"
  common=(-DCMAKE_SYSTEM_NAME=iOS "-DCMAKE_OSX_SYSROOT=$sysroot" -DCMAKE_OSX_ARCHITECTURES=arm64
    -DCMAKE_OSX_DEPLOYMENT_TARGET=17.0 -DCMAKE_BUILD_TYPE=Release "-DCMAKE_INSTALL_PREFIX=$deps"
    -DCMAKE_INSTALL_LIBDIR=lib -DCMAKE_POSITION_INDEPENDENT_CODE=ON -DBUILD_SHARED_LIBS=OFF)
  "${cmake[@]}" -S "$work/libxml2-2.15.3" -B "$work/xml-$sdk" "${common[@]}" \
    -DLIBXML2_WITH_PROGRAMS=OFF -DLIBXML2_WITH_TESTS=OFF -DLIBXML2_WITH_PYTHON=OFF \
    -DLIBXML2_WITH_MODULES=OFF -DLIBXML2_WITH_LZMA=OFF -DLIBXML2_WITH_ZLIB=OFF
  "${cmake[@]}" --build "$work/xml-$sdk" --target install --parallel 4
  "${cmake[@]}" -S "$work/libxslt-1.1.45" -B "$work/xslt-$sdk" "${common[@]}" \
    "-DLibXml2_DIR=$deps/lib/cmake/libxml2" "-DCMAKE_PREFIX_PATH=$deps" \
    -DLIBXSLT_WITH_PYTHON=OFF -DLIBXSLT_WITH_CRYPTO=OFF -DLIBXSLT_WITH_TESTS=OFF -DLIBXSLT_WITH_PROGRAMS=OFF
  "${cmake[@]}" --build "$work/xslt-$sdk" --target install --parallel 4

  src="$work/lxml-6.2.1"
  rsync -a --exclude 'tests/' --exclude '*.c' --exclude '*.pyx' --exclude '*.pxi' "$src/src/lxml/" "$out/lxml/"
  mkdir -p "$out/lxml-6.2.1.dist-info/licenses"
  printf 'Metadata-Version: 2.1\nName: lxml\nVersion: 6.2.1\n' > "$out/lxml-6.2.1.dist-info/METADATA"
  cp "$src"/LICENSE* "$work/libxml2-2.15.3/Copyright" "$out/lxml-6.2.1.dist-info/licenses/"
  cp "$work/libxslt-1.1.45/Copyright" "$out/lxml-6.2.1.dist-info/licenses/libxslt-LICENSE"
  for module in etree objectify _elementpath builder sax html/diff html/_difflib; do
    xcrun --sdk "$sdk" clang -target "$target" -isysroot "$sysroot" -O2 -g0 -fPIC \
      -dynamiclib -Wl,-headerpad_max_install_names "-Wl,-exported_symbol,_PyInit_${module##*/}" \
      -I "$slice_dir/Python.framework/Headers" -I "$src/src/lxml/includes" -I "$deps/include" -I "$deps/include/libxml2" \
      -DLIBXML_STATIC -DLIBXSLT_STATIC -DLIBEXSLT_STATIC \
      -F "$slice_dir" -framework Python "$src/src/lxml/$module.c" \
      "$deps/lib/libexslt.a" "$deps/lib/libxslt.a" "$deps/lib/libxml2.a" -liconv \
      -o "$out/lxml/$module.so"
  done
  find "$out" -type f -name '*.so' -print0 | while IFS= read -r -d '' binary; do
    install_name_tool -change /usr/lib/libSystem.B.dylib @rpath/DshRoot.framework/DshRoot "$binary" 2>/dev/null
  done
done
