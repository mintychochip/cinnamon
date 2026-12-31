#!/bin/sh
# exec keeps signals and job control direct, with no Node process in between.
set -eu
root=$(dirname -- "$(readlink -f -- "$0")")
case $(uname -s)-$(uname -m) in
    Linux-x86_64) platform=linux-x64 ;;
    Linux-aarch64 | Linux-arm64) platform=linux-arm64 ;;
    *)
        echo "cinnamon: no build for $(uname -s) $(uname -m)" >&2
        exit 1
        ;;
esac
exec "$root/vendor/$platform/cinnamon" "$@"
