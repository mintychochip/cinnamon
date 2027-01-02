#!/bin/sh
# Exercise the piped installer and checkout updater without GitHub or a real HOME.
set -eu
root=$(cd "$(dirname "$0")/.." && pwd)
work=$(mktemp -d)
trap 'rm -rf "$work"' EXIT
export HOME="$work/test home" PATH="$work:$PATH" SHELL=/bin/zsh
unset SAIREN_INSTALL_DIR
bin=$HOME/.local/bin
cd "$work"
cat > uname <<'EOF'
#!/bin/sh
case $1 in -s) echo "$system" ;; -m) echo "$cpu" ;; esac
EOF
cat > curl <<'EOF'
#!/bin/sh
case $4 in
    https://raw.githubusercontent.com/mintychochip/sairen/main/scripts/install.sh|https://github.com/mintychochip/sairen/releases/*) ;;
    *) exit 1 ;;
esac
echo "$4" >> "$fixtures/requests"
[ "$5" = -o ] && cp "$fixtures/${4##*/}" "$6"
EOF
chmod +x uname curl
export fixtures=$work system=Darwin cpu=arm64
printf '#!/bin/sh\necho cinnamon\n' > cinnamon
printf '#!/bin/sh\necho sairen\n' > cin
chmod +x cinnamon cin
ln -s cinnamon cmn
cp cin sairen-vfs
cp cinnamon cinnamon-vfs
pack() {
    archive=$1.tar.gz
    shift
    tar -czf "$archive" "$@"
    if command -v sha256sum >/dev/null; then
        sha256sum "$archive" > SHA256SUMS
    else
        shasum -a 256 "$archive" > SHA256SUMS
    fi
}
pack cinnamon-macos-arm64 cinnamon cmn
sh < "$root/scripts/install.sh" > log
[ "$("$bin/cin" --version)" = cinnamon ]
grep -q 'brew install bash' log
grep -q '.zshrc' log
[ ! -e "$HOME/.zshrc" ]
[ ! -e "$bin/sairen-vfs" ]
# Piped update downloads install.sh too. Check the URL, not just the filename.
cp "$root/scripts/install.sh" .
pack sairen-macos-arm64 cin
sh < "$root/scripts/update.sh" > log
[ "$("$bin/cin" --version)" = sairen ]
grep -q 'Updated' log
if grep -q 'cin login' log; then exit 1; fi
sh < "$root/scripts/update.sh" > log
grep -q 'Already up to date' log

# An original v0.1.0 installation has cmn -> cinnamon, not cin.
export SAIREN_INSTALL_DIR="$work/custom bin"
mkdir "$SAIREN_INSTALL_DIR"
if sh < "$root/scripts/update.sh" > log 2>&1; then exit 1; fi
grep -q 'No installation' log
cp cinnamon "$SAIREN_INSTALL_DIR/"
ln -s cinnamon "$SAIREN_INSTALL_DIR/cmn"
cpu=x86_64
pack sairen-macos-x64 cin
sh "$root/scripts/update.sh" v0.2.0 > log
grep -q '/download/v0.2.0/sairen-macos-x64.tar.gz' requests
[ "$("$SAIREN_INSTALL_DIR/cin" --version)" = sairen ]
[ "$("$SAIREN_INSTALL_DIR/cmn" --version)" = cinnamon ]
ln -sf cinnamon "$SAIREN_INSTALL_DIR/cin"
if sh "$root/scripts/update.sh" > log 2>&1; then exit 1; fi
[ -L "$SAIREN_INSTALL_DIR/cin" ]
unset SAIREN_INSTALL_DIR
printf bad >> "$archive"
if sh "$root/scripts/update.sh" > log 2>&1; then exit 1; fi
grep -q 'Checksum mismatch' log
[ "$("$bin/cin" --version)" = sairen ]
system=Linux
pack cinnamon-linux-x64 cinnamon cmn cinnamon-vfs
sh "$root/scripts/install.sh" v0.1.0
[ "$("$bin/sairen-vfs")" = cinnamon ]
# A failed download or a broken new binary must leave both files usable.
pack sairen-linux-x64 cin sairen-vfs
mv "$archive" missing
if sh < "$root/scripts/update.sh" > log 2>&1; then exit 1; fi
[ "$("$bin/cin" --version)" = cinnamon ]
[ "$("$bin/sairen-vfs")" = cinnamon ]
cp cin working
printf '#!/bin/sh\nexit 1\n' > cin
pack sairen-linux-x64 cin sairen-vfs
if sh "$root/scripts/update.sh" > log 2>&1; then exit 1; fi
[ "$("$bin/cin" --version)" = cinnamon ]
[ "$("$bin/sairen-vfs")" = cinnamon ]
mv working cin
pack sairen-linux-x64 cin sairen-vfs
sh "$root/scripts/update.sh"
[ "$("$bin/cin" --version)" = sairen ]
[ "$("$bin/sairen-vfs")" = sairen ]
