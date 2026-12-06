#!/bin/sh
# Qark one-line installer.
#
#   curl -fsSL https://raw.githubusercontent.com/NickDrohan/qark/master/install.sh | sh
#   curl -fsSL https://raw.githubusercontent.com/NickDrohan/qark/master/install.sh | sh -s -- v0.3.1
#
# Installs qark (and qa) into ${QARK_INSTALL_DIR:-$HOME/.local/bin}.
# Verifies the download against the release's SHA256SUMS and checks the
# installed binary with `qark --version` (a flag the binary supports).
# macOS is published for Apple Silicon (arm64) only; Intel Macs get a
# plain refusal instead of a download that does not exist.
set -eu

REPO="NickDrohan/qark"
INSTALL_DIR="${QARK_INSTALL_DIR:-$HOME/.local/bin}"
VERSION="${1:-latest}"

die() { printf 'install.sh: %s\n' "$*" >&2; exit 1; }

os="$(uname -s)"
arch="$(uname -m)"
case "$os-$arch" in
  Linux-x86_64)  asset_os="linux-x86_64";  ext="tar.gz" ;;
  Darwin-arm64) asset_os="darwin-arm64"; ext="tar.gz" ;;
  Darwin-x86_64)
    die "Intel Mac binaries are not published (Apple Silicon/arm64 only). Build from source for now: https://github.com/$REPO#build" ;;
  *) die "unsupported platform: $os $arch (Linux x86_64 and macOS arm64 are published today)" ;;
esac

command -v curl >/dev/null 2>&1 || die "curl is required"
command -v tar >/dev/null 2>&1 || die "tar is required"

if [ "$VERSION" = "latest" ]; then
  VERSION="$(curl -fsSL "https://api.github.com/repos/$REPO/releases/latest" \
    | grep '"tag_name"' | head -1 | sed -E 's/.*"([^"]+)".*/\1/')"
  [ -n "$VERSION" ] || die "could not resolve the latest release (GitHub API)"
fi
ver="${VERSION#v}"
asset="qark-${ver}-${asset_os}.tar.gz"
url="https://github.com/$REPO/releases/download/$VERSION/$asset"

tmp="$(mktemp -d)"
trap 'rm -rf "$tmp"' EXIT INT TERM
cd "$tmp"
curl -fsSL "$url" -o "$asset" || die "download failed: $url (is $VERSION published?)"
curl -fsSL "https://github.com/$REPO/releases/download/$VERSION/SHA256SUMS" -o SHA256SUMS \
  || die "could not fetch SHA256SUMS for $VERSION"
grep " $asset\$" SHA256SUMS > expected.sha256 || die "$asset not listed in SHA256SUMS"
if command -v sha256sum >/dev/null 2>&1; then
  sha256sum -c expected.sha256 || die "checksum mismatch for $asset"
elif command -v shasum >/dev/null 2>&1; then
  shasum -a 256 -c expected.sha256 || die "checksum mismatch for $asset"
else
  die "sha256sum or shasum is required to verify the download"
fi

tar -xzf "$asset"
mkdir -p "$INSTALL_DIR"
# The archive contains a top-level qark-<ver>-<os>/ directory.
cp "qark-${ver}-${asset_os}/qark" "$INSTALL_DIR/qark"
cp "qark-${ver}-${asset_os}/qa" "$INSTALL_DIR/qa"
chmod +x "$INSTALL_DIR/qark" "$INSTALL_DIR/qa"

"$INSTALL_DIR/qark" --version
printf '\nInstalled qark %s to %s\n' "$VERSION" "$INSTALL_DIR"
case ":$PATH:" in
  *":$INSTALL_DIR:"*) ;;
  *) printf 'Add %s to your PATH (e.g. export PATH="$INSTALL_DIR:$PATH")\n' "$INSTALL_DIR" ;;
esac
