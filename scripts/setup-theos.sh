#!/bin/bash
# CI bootstrap for the LiveContainer (jailed) build.
# No Homebrew: it no longer supports the Intel macOS runners. Theos packages with
# its bundled dm.pl, the build scripts read .deb files with scripts/debfile.py, and
# ldid comes from a pinned Procursus release checked against its SHA-256.
set -euo pipefail
: "${THEOS:?Set THEOS to the destination for the pinned Theos checkout}"
git clone https://github.com/theos/theos.git "$THEOS"
git -C "$THEOS" checkout 5280bd038207e14f8bd76f5417aa2fe641c03228
git -C "$THEOS" submodule update --init --recursive
if ! command -v ldid >/dev/null; then
  case "$(uname -m)" in
    x86_64) arch=x86_64 sha=d15baf446b7908b202210f3d852e8ba794c6fba4d7f83fe55f9db89b2a2ff9f6 ;;
    arm64) arch=arm64 sha=99b8c3052c188184e259b9c512f8ceb7c40ca89e44c99bb96b38c4bd635ff4df ;;
    *) echo "Unsupported architecture for ldid: $(uname -m)" >&2; exit 1 ;;
  esac
  mkdir -p "$THEOS/bin"
  curl -sSLf --retry 3 -o "$THEOS/bin/ldid" \
    "https://github.com/ProcursusTeam/ldid/releases/download/v2.1.5-procursus8/ldid_macosx_$arch"
  echo "$sha  $THEOS/bin/ldid" | shasum -a 256 -c -
  chmod +x "$THEOS/bin/ldid"
  if [[ -n "${GITHUB_PATH:-}" ]]; then echo "$THEOS/bin" >> "$GITHUB_PATH"; fi
fi
sdk=$(xcrun --sdk iphoneos --show-sdk-path)
version=$(xcrun --sdk iphoneos --show-sdk-version)
mkdir -p "$THEOS/sdks"
ln -s "$sdk" "$THEOS/sdks/iPhoneOS${version}.sdk"
