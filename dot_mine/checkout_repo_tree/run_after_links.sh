#!/bin/bash

# Create link $2 -> $1 only when $2 is absent; an existing file is never replaced.
link() {
    [ "$1" = "$2" ] && return 0
    if [ -e "$2" ] || [ -L "$2" ]; then
        [ "$(readlink "$2")" = "$1" ] || echo "skip: $2 already exists" >&2
        return 0
    fi
    ln -s "$1" "$2"
}

lists="${XDG_CONFIG_HOME:-$HOME/.config}/checkout_repo_tree"
mkdir -p "$lists" "$HOME/.local/bin"
link "$PWD/personal.ini" "$lists/personal.ini"
link "$(dirname "$PWD")/bin/checkout_repo_tree" "$HOME/.local/bin/checkout_repo_tree"
