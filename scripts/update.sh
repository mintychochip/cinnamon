#!/bin/sh
set -eu

# Use the matching installer in a checkout, or fetch it when piped to sh.
update_cinnamon() {
    case $0 in
        */update.sh|update.sh)
            installer=$(dirname "$0")/install.sh
            if [ -f "$installer" ]; then
                exec sh "$installer" --update "$@"
            fi ;;
    esac
    tmp=$(mktemp -d)
    trap 'rm -rf "$tmp"' EXIT
    trap 'exit 1' HUP INT TERM
    curl -fsSL --proto '=https' https://raw.githubusercontent.com/mintychochip/cinnamon/main/scripts/install.sh -o "$tmp/install.sh"
    sh "$tmp/install.sh" --update "$@"
}

update_cinnamon "$@"
