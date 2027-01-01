#!/bin/sh
# Run from a checkout or pipe to sh. Keep the entry point last for piped installs.
set -eu

die() { echo "cinnamon: $*" >&2; exit 1; }

install_cinnamon() {
    bin=${CINNAMON_INSTALL_DIR:-"$HOME/.local/bin"}
    case $bin in /*) ;; *) die 'CINNAMON_INSTALL_DIR must be absolute' ;; esac
    if [ "${1:-}" = --update ]; then
        shift
        [ -x "$bin/cmn" ] || die "No installation in $bin. Run install.sh first."
    fi
    [ "$#" -le 1 ] || die 'Usage: install.sh [vX.Y.Z]'
    base=https://github.com/mintychochip/cinnamon/releases
    case ${1:-latest} in
        latest) url=$base/latest/download ;;
        *[!a-zA-Z0-9._-]*) die 'Invalid release tag' ;;
        v[0-9]*) url=$base/download/$1 ;;
        *) die 'Expected a release tag such as v0.0.1' ;;
    esac
    case $(uname -s) in
        Linux) os=linux; files='cinnamon-vfs cinnamon cmn' ;;
        Darwin) os=macos; files='cinnamon cmn' ;;
        *) die 'Unsupported operating system' ;;
    esac
    case $(uname -m) in
        x86_64|amd64) arch=x64 ;;
        aarch64|arm64) arch=arm64 ;;
        *) die 'Unsupported CPU architecture' ;;
    esac
    archive=cinnamon-$os-$arch.tar.gz
    mkdir -p "$bin"
    for file in $files; do
        [ ! -d "$bin/$file" ] || die "$bin/$file is a directory"
        if [ -e "$bin/$file" ] || [ -L "$bin/$file" ]; then
            [ "$(readlink "$bin/cmn" || :)" = cinnamon ] || die "Refusing to replace an unmanaged $bin/$file"
        fi
    done
    tmp=$(mktemp -d "$bin/.cinnamon.XXXXXXXX")
    trap 'rm -rf "$tmp"' EXIT
    trap 'exit 1' HUP INT TERM
    cd "$tmp"
    curl -fsSL --proto '=https' "$url/SHA256SUMS" -o SHA256SUMS
    expected=$(awk -v name="$archive" '$2 == name { print $1 }' SHA256SUMS)
    [ -n "$expected" ] || die "This release has no $os-$arch archive"
    curl -fsSL --proto '=https' "$url/$archive" -o "$archive"
    if command -v sha256sum >/dev/null; then
        digest=$(sha256sum "$archive")
    else
        digest=$(shasum -a 256 "$archive")
    fi
    [ "${digest%% *}" = "$expected" ] || die "Checksum mismatch for $archive"
    tar -xzf "$archive"
    for file in $files; do
        [ -x "$file" ] || die "Missing executable: $file"
    done
    [ "$(readlink cmn)" = cinnamon ] || die 'Unexpected cmn link'
    ./cmn --version
    for file in $files; do mv -f "$file" "$bin/$file"; done
    echo "Installed in $bin"
    case :$PATH: in *:"$bin":*) ;; *) echo "Add $bin to your PATH to run cmn." ;; esac
}

install_cinnamon "$@"
