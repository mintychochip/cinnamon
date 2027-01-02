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
printf '#!/bin/sh\necho old\n' > cinnamon
printf '#!/bin/sh\necho new\n' > cin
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
[ "$("$bin/cin" --version)" = old ]
grep -q 'brew install bash' log
grep -q '.zshrc' log
[ ! -e "$HOME/.zshrc" ]
[ ! -e "$bin/sairen-vfs" ]
# Piped update downloads install.sh too. Check the URL, not just the filename.
cp "$root/scripts/install.sh" .
pack cinnamon-macos-arm64 cin
sh < "$root/scripts/update.sh" > log
[ "$("$bin/cin" --version)" = new ]
grep -q 'Updated' log
if grep -q 'cin login' log; then exit 1; fi
sh < "$root/scripts/update.sh" > log
grep -q 'Already up to date' log
# v1.0.0 has the same contents under its old archive name.
pack sairen-macos-arm64 cin
sh "$root/scripts/install.sh" v1.0.0 > log
grep -q 'Already up to date' log
grep -q '/v1.0.0/sairen-macos-arm64.tar.gz' requests

# An original v0.1.0 installation has cmn -> cinnamon, not cin.
export SAIREN_INSTALL_DIR="$work/custom bin"
mkdir "$SAIREN_INSTALL_DIR"
if sh < "$root/scripts/update.sh" > log 2>&1; then exit 1; fi
grep -q 'No installation' log
cp cinnamon "$SAIREN_INSTALL_DIR/"
ln -s cinnamon "$SAIREN_INSTALL_DIR/cmn"
cpu=x86_64
pack cinnamon-macos-x64 cin
sh "$root/scripts/update.sh" v0.2.0 > log
grep -q '/download/v0.2.0/cinnamon-macos-x64.tar.gz' requests
[ "$("$SAIREN_INSTALL_DIR/cin" --version)" = new ]
[ "$("$SAIREN_INSTALL_DIR/cmn" --version)" = old ]
ln -sf cinnamon "$SAIREN_INSTALL_DIR/cin"
if sh "$root/scripts/update.sh" > log 2>&1; then exit 1; fi
[ -L "$SAIREN_INSTALL_DIR/cin" ]
unset SAIREN_INSTALL_DIR
printf bad >> "$archive"
if sh "$root/scripts/update.sh" > log 2>&1; then exit 1; fi
grep -q 'Checksum mismatch' log
[ "$("$bin/cin" --version)" = new ]
system=Linux
pack cinnamon-linux-x64 cinnamon cmn cinnamon-vfs
sh "$root/scripts/install.sh" v0.1.0
[ "$("$bin/sairen-vfs")" = old ]
# A failed download or a broken new binary must leave both files usable.
pack cinnamon-linux-x64 cin sairen-vfs
mv "$archive" missing
if sh < "$root/scripts/update.sh" > log 2>&1; then exit 1; fi
[ "$("$bin/cin" --version)" = old ]
[ "$("$bin/sairen-vfs")" = old ]
cp cin working
printf '#!/bin/sh\nexit 1\n' > cin
pack cinnamon-linux-x64 cin sairen-vfs
if sh "$root/scripts/update.sh" > log 2>&1; then exit 1; fi
[ "$("$bin/cin" --version)" = old ]
[ "$("$bin/sairen-vfs")" = old ]
mv working cin
pack cinnamon-linux-x64 cin sairen-vfs
sh "$root/scripts/update.sh"
[ "$("$bin/cin" --version)" = new ]
[ "$("$bin/sairen-vfs")" = new ]
