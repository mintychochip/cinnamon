#!/bin/sh
# Run from a checkout or pipe to sh. Keep the entry point last for piped installs.
set -eu

die() { echo "sairen: $*" >&2; exit 1; }

install_sairen() {
    bin=${SAIREN_INSTALL_DIR:-"$HOME/.local/bin"}
    case $bin in /*) ;; *) die 'SAIREN_INSTALL_DIR must be absolute' ;; esac
    action=Installed
    if [ "${1:-}" = --update ]; then
        shift
        action=Updated
        if [ ! -e "$bin/cin" ] && [ ! -L "$bin/cin" ] &&
           [ "$(readlink "$bin/cmn" 2>/dev/null || :)" = cinnamon ] && [ -x "$bin/cmn" ]; then
            echo 'Found an older installation. Use cin after the update; cmn will still run the old version.'
        elif [ ! -f "$bin/cin" ] || [ ! -x "$bin/cin" ]; then
            die "No installation in $bin. Run install.sh first."
        fi
    fi
    [ "$#" -le 1 ] || die 'Usage: install.sh [vX.Y.Z]'
    base=https://github.com/mintychochip/sairen/releases
    case ${1:-latest} in
        latest) url=$base/latest/download ;;
        *[!a-zA-Z0-9._-]*) die 'Invalid release tag' ;;
        v[0-9]*) url=$base/download/$1 ;;
        *) die 'Expected a release tag such as v0.0.1' ;;
    esac
    case $(uname -s) in
        Linux) os=linux; files='sairen-vfs cin' ;;
        Darwin) os=macos; files='cin' ;;
        *) die 'Unsupported operating system' ;;
    esac
    case $(uname -m) in
        x86_64|amd64) arch=x64 ;;
        aarch64|arm64) arch=arm64 ;;
        *) die 'Unsupported CPU architecture' ;;
    esac
    archive=sairen-$os-$arch.tar.gz
    mkdir -p "$bin"
    for file in $files; do
        [ ! -L "$bin/$file" ] || die "Refusing to replace a symbolic link: $bin/$file. Use the original installation method."
        [ ! -e "$bin/$file" ] || [ -f "$bin/$file" ] || die "$bin/$file is not a regular file"
    done
    tmp=$(mktemp -d "$bin/.sairen.XXXXXXXX")
    trap 'rm -rf "$tmp"' EXIT
    trap 'exit 1' HUP INT TERM
    cd "$tmp"
    curl -fsSL --proto '=https' "$url/SHA256SUMS" -o SHA256SUMS
    expected=$(awk -v name="$archive" '$2 == name { print $1 }' SHA256SUMS)
    # v0.1.0 predates the archive and command renames.
    if [ -z "$expected" ]; then
        archive=cinnamon-$os-$arch.tar.gz
        expected=$(awk -v name="$archive" '$2 == name { print $1 }' SHA256SUMS)
        [ -n "$expected" ] || die "This release has no $os-$arch archive"
    fi
    curl -fsSL --proto '=https' "$url/$archive" -o "$archive"
    if command -v sha256sum >/dev/null; then
        digest=$(sha256sum "$archive")
    else
        digest=$(shasum -a 256 "$archive")
    fi
    [ "${digest%% *}" = "$expected" ] || die "Checksum mismatch for $archive"
    tar -xzf "$archive"
    case $archive in
        cinnamon-*)
            mv cinnamon cin
            if [ "$os" = linux ]; then mv cinnamon-vfs sairen-vfs; fi
            echo 'This Cinnamon release calls the command cmn in its help. Use cin.'
            ;;
    esac
    changes=
    for file in $files; do
        [ -f "$file" ] && [ ! -L "$file" ] && [ -x "$file" ] || die "Missing executable: $file"
        if [ ! -x "$bin/$file" ] || ! cmp -s "$file" "$bin/$file"; then
            changes="$changes $file"
        fi
    done
    ./cin --version
    if [ -z "$changes" ]; then
        action='Already up to date'
    else
        for file in $changes; do mv -f "$file" "$bin/$file"; done
    fi
    echo "$action in $bin"
    case :$PATH: in
        *:"$bin":*) ;;
        *)
            if [ "$bin" = "$HOME/.local/bin" ]; then
                echo 'Run now: export PATH="$HOME/.local/bin:$PATH"'
                case ${SHELL:-} in
                    */zsh) echo 'For future terminals, add that export line to ~/.zshrc.' ;;
                    */bash) echo 'For future terminals, add that export line to ~/.bashrc.' ;;
                esac
            else
                echo "Add $bin to your PATH to run cin."
            fi ;;
    esac
    if [ "$os" = macos ]; then
        echo 'Keep using zsh. For tools you need Bash 4.4+ (Homebrew: brew install bash).'
    fi
    case $action in
        Installed) echo 'Next: cin login, then run cin in a project you trust.' ;;
        Updated) echo 'Restart cin to use the new version.' ;;
    esac
}

install_sairen "$@"
