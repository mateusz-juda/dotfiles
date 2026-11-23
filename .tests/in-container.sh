#!/bin/bash
# Runs inside the chezmoi-test container; started by .tests/apply.sh.
# Uses the fake submodule name "personal".
set -euo pipefail

# CHEZMOI_VERSION=x.y.z installs that release; "image" keeps the image's chezmoi.
if [ "${CHEZMOI_VERSION:-image}" != image ]; then
    curl -fsLS get.chezmoi.io | sh -s -- -b /tmp/bin -t "v$CHEZMOI_VERSION" >/dev/null 2>&1
    export PATH=/tmp/bin:$PATH
fi
echo "=== $(chezmoi --version | cut -d, -f1)"

export XDG_CACHE_HOME=/tmp/cache   # download externals once per run
git config --global user.name test
git config --global user.email test@example.invalid
git config --global init.defaultBranch main

fails=0
ok()   { echo "ok   $*"; }
fail() { echo "FAIL $*"; fails=$((fails + 1)); }
check() { local msg=$1; shift; if "$@"; then ok "$msg"; else fail "$msg"; fi; }

cfg=/tmp/chezmoi.toml
echo 'umask = 0o022' > "$cfg"

# cz <home> <source> <chezmoi args...>; stdin closed so any prompt fails the run.
cz() {
    local home=$1 src=$2; shift 2
    HOME=$home chezmoi --config "$cfg" --source "$src" --destination "$home" \
        --persistent-state "/tmp/state$(echo "$home" | tr / _).boltdb" --no-tty "$@" </dev/null
}

modes() { find "$1" -printf '%m %y %p -> %l\n' | sort; }

links_to() { [ -L "$1" ] && [ "$(readlink "$1")" = "$2" ]; }

# check_home <home> <deploy root>
check_home() {
    local h=$1 r=$2
    check "zshrc linked"           links_to "$h/.zshrc" "$r/.mine/shell/.zshrc"
    check "common_sh linked"       links_to "$h/.zshrc.d/00_common_sh" "$r/.mine/shell/common_sh"
    check "gitconfig linked"       links_to "$h/.gitconfig" "$r/.mine/git/.gitconfig"
    check "git.ignore linked"      links_to "$h/.git.ignore" "$r/.mine/git/.git.ignore"
    check "tmux.conf linked"       links_to "$h/.tmux.conf" "$r/.mine/tmux/.tmux.conf"
    check "emacs linked"           links_to "$h/.emacs" "$r/.mine/emacs/emacs-mj.el"
    check "checkout_repo_tree list linked" \
        links_to "$h/.config/checkout_repo_tree/personal.ini" "$r/.mine/checkout_repo_tree/personal.ini"
    check "checkout_repo_tree command linked" \
        links_to "$h/.local/bin/checkout_repo_tree" "$r/.mine/bin/checkout_repo_tree"
    if [ "$h" = "$r" ]; then
        check "oh-my-zsh installed" test -f "$h/.oh-my-zsh/oh-my-zsh.sh" -a ! -L "$h/.oh-my-zsh"
        check "no self-link inside oh-my-zsh" test ! -e "$h/.oh-my-zsh/.oh-my-zsh" -a ! -L "$h/.oh-my-zsh/.oh-my-zsh"
    else
        check "oh-my-zsh linked"   links_to "$h/.oh-my-zsh" "$r/.oh-my-zsh"
        check "oh-my-zsh installed" test -f "$r/.oh-my-zsh/oh-my-zsh.sh"
    fi
    check "tpm installed"          test -f "$r/.mine/tmux/tpm/tpm"
    check "bin on PATH"            grep -qF "export PATH=$r/.mine/bin:" "$h/.zshrc.d/10_mine_bin"
    check "bin executable"         bash -c "for f in '$r'/.mine/bin/*; do [ -x \"\$f\" ] || exit 1; done"
    for f in AGENTS.md CLAUDE.md .tests .claude; do
        check "$f not deployed"    test ! -e "$r/$f"
    done
}

with_umask() { local m=$1; shift; ( umask "$m"; "$@" ); }

# check_idempotent <home> <source>: second apply under another umask and a
# forced rerun of run_once scripts must change nothing.
check_idempotent() {
    local h=$1 s=$2 before
    before=$(modes "$h")
    check "verify clean after apply" cz "$h" "$s" verify --exclude=scripts
    check "reapply with umask 0007"  with_umask 0007 cz "$h" "$s" apply
    check "rerun run_once scripts"   cz "$h" "$s" state delete-bucket --bucket=scriptState
    check "apply after rerun"        cz "$h" "$s" apply
    check "no file or mode changes"  diff <(echo "$before") <(modes "$h")
}

# check_update <home> <deploy root> <source>: after zsh has filled the
# oh-my-zsh cache, chezmoi update twice under different umasks, refreshing
# externals, completes without prompts, keeps the cache and changes no file or mode.
check_update() {
    local h=$1 r=$2 s=$3 before
    mkdir -p "$r/.oh-my-zsh/cache"   # as left by installs before the cache was ignored
    check "zsh fills oh-my-zsh cache" in_zsh "$h" exit
    before=$(modes "$h")
    check "update with umask 0022"   with_umask 0022 cz "$h" "$s" update --refresh-externals=always
    check "update with umask 0007"   with_umask 0007 cz "$h" "$s" update --refresh-externals=always
    check "oh-my-zsh cache kept"     test -d "$r/.oh-my-zsh/cache/completions"
    check "no changes after update"  diff <(echo "$before") <(modes "$h")
}

# no_stderr <cmd...>: succeeds and writes nothing to stderr.
no_stderr() {
    local err
    err=$("$@" 2>&1 >/dev/null) || { echo "$err"; return 1; }
    [ -z "$err" ] || { echo "$err"; return 1; }
}

# in_zsh <home> <command>: interactive zsh in that home.
in_zsh() { env HOME="$1" XDG_CACHE_HOME="$1/.cache" zsh -i -c "$2"; }

# check_zsh <home>: run last, since zsh writes caches into the home.
check_zsh() {
    local h=$1 e=/tmp/home-empty-zshrcd
    check "zsh starts cleanly"       no_stderr in_zsh "$h" exit
    check "oh-my-zsh plugins loaded" in_zsh "$h" 'alias gst >/dev/null'
    mkdir -p "$e/.zshrc.d"
    ln -sfn "$(readlink -f "$h/.oh-my-zsh")" "$e/.oh-my-zsh"
    ln -sfn "$(readlink -f "$h/.zshrc")" "$e/.zshrc"
    check "zsh starts with empty .zshrc.d" no_stderr in_zsh "$e" exit
}

# crt_in <home> <dir> <args...>: run checkout_repo_tree from dir (created).
crt_in() {
    local h=$1 dir=$2; shift 2
    mkdir -p "$dir"
    (cd "$dir" && HOME="$h" USER=tester "$h/.local/bin/checkout_repo_tree" "$@" 2>>/tmp/crt.log)
}
fails_cmd() { ! "$@"; }
head_of() { git -C "$1" rev-parse "$2" 2>/dev/null; }

# check_checkout_repo_tree <home>: drive the command against a temporary remote.
check_checkout_repo_tree() {
    local h=$1 remote=/tmp/remote/sample.git seed=/tmp/seed
    local lists="$h/.config/checkout_repo_tree" store="$h/work/mine/repos/sample"
    local p1 p2 p3 p4 old
    git init -q --bare "$remote"
    git init -q "$seed"
    git -C "$seed" commit -q --allow-empty -m one && git -C "$seed" push -q "$remote" main
    git clone -q "$remote" "$h/work/mine/repos/regular-clone"
    printf '[workspace]\nrepos_dir = ~/work/mine/repos\n\n[sample]\nurl = %s\n\n[regular]\nurl = /elsewhere.git\ndirectory = regular-clone\n' \
        "$remote" > "$lists/test.ini"

    check "sync clones missing store"   crt_in "$h" "$h" --sync
    check "store is a bare clone"       test "$(git -C "$store" rev-parse --is-bare-repository)" = true
    check "store origin/HEAD is main"   test "$(git -C "$store" symbolic-ref refs/remotes/origin/HEAD)" = refs/remotes/origin/main

    p1=$(echo 1 | crt_in "$h" "$h/tasks/t_abc") || true
    check "picker by number"            test "$p1" = "$h/tasks/t_abc/sample"
    check "task branch \$USER/t_abc"     test "$(git -C "$p1" symbolic-ref --short HEAD 2>/dev/null)" = tester/t_abc
    p2=$(crt_in "$h" "$h/other/t_abc" sample) || true
    check "same task branch returns first worktree" test "$p2" = "$p1"
    check "no second checkout"          test ! -e "$h/other/t_abc/sample"
    p3=$(echo sample | crt_in "$h" "$h/tasks/t_def") || true
    check "picker by name"              test "$p3" = "$h/tasks/t_def/sample"
    p4=$(crt_in "$h" "$h/tasks/t_reg" regular) || true
    check "regular clone reused"        test "$p4" = "$h/tasks/t_reg/regular"
    check "regular clone origin kept"   test "$(git -C "$h/work/mine/repos/regular-clone" remote get-url origin)" = "$remote"

    old=$(head_of "$store" refs/heads/tester/t_abc)
    git -C "$seed" commit -q --allow-empty -m two && git -C "$seed" push -q "$remote" main
    check "repeat sync"                 crt_in "$h" "$h" --sync
    check "sync updates remote refs"    test "$(head_of "$store" refs/remotes/origin/main)" = "$(head_of "$seed" HEAD)"
    check "sync keeps task branch"      test "$(head_of "$store" refs/heads/tester/t_abc)" = "$old"
    check "sync one list"               crt_in "$h" "$h" --sync test
    check "empty list is a no-op"       crt_in "$h" "$h" --sync personal

    mkdir -p "$h/tasks/t_occ" && echo mine > "$h/tasks/t_occ/sample"
    check "occupied destination refused" fails_cmd crt_in "$h" "$h/tasks/t_occ" sample
    check "occupied destination kept"   grep -qx mine "$h/tasks/t_occ/sample"
    check "invalid task branch refused" fails_cmd crt_in "$h" "$h/tasks/bad..name" sample

    crt_in "$h" "$h/a/t_par" sample >/tmp/par1 &
    crt_in "$h" "$h/b/t_par" sample >/tmp/par2 &
    wait
    check "concurrent requests share one worktree" \
        test -s /tmp/par1 -a "$(cat /tmp/par1)" = "$(cat /tmp/par2)"

    printf '[workspace]\nrepos_dir = ~/work/mine/repos\n\n[broken]\nurl = /nonexistent.git\n' > "$lists/broken.ini"
    git -C "$seed" commit -q --allow-empty -m three && git -C "$seed" push -q "$remote" main
    check "sync reports a failing repo" fails_cmd crt_in "$h" "$h" --sync
    check "sync still updates the rest" test "$(head_of "$store" refs/remotes/origin/main)" = "$(head_of "$seed" HEAD)"
    rm "$lists/broken.ini" "$lists/test.ini"
}

# --- personal repo from the snapshot ---------------------------------------
personal=/tmp/repos/personal
mkdir -p "$personal" && cp -a --no-preserve=ownership /snapshot/. "$personal"
git -C "$personal" init -q && git -C "$personal" add -A && git -C "$personal" commit -qm snapshot

echo "== standalone"
h=/tmp/home-standalone; mkdir -p "$h"
check "apply" cz "$h" "$personal" apply
check_home "$h" "$h"
check_idempotent "$h" "$personal"
check_zsh "$h"
check_checkout_repo_tree "$h"

echo "== standalone, existing file at a link path"
h=/tmp/home-seeded; mkdir -p "$h"; echo "keep me" > "$h/.tmux.conf"
check "apply" cz "$h" "$personal" apply
check "existing .tmux.conf kept" bash -c "[ ! -L '$h/.tmux.conf' ] && [ \"\$(cat '$h/.tmux.conf')\" = 'keep me' ]"

echo "== submodule"
consumer=/tmp/repos/consumer
mkdir -p "$consumer/home" && git -C "$consumer" init -q
echo home > "$consumer/.chezmoiroot"
git -C "$consumer" submodule -q add "$personal" home/dot_personal
git -C "$consumer" add -A && git -C "$consumer" commit -qm consumer
clone=/tmp/consumer-clone
git clone -q "$consumer" "$clone"
git -C "$clone" submodule -q update --init --recursive --checkout
check "submodule at recorded commit" test \
    "$(git -C "$clone/home/dot_personal" rev-parse HEAD)" = \
    "$(git -C "$clone" ls-tree HEAD home/dot_personal | awk '{print $3}')"
h=/tmp/home-submodule; mkdir -p "$h"
check "apply" cz "$h" "$clone" apply
check_home "$h" "$h/.personal"
check_idempotent "$h" "$clone"
check_update "$h" "$h/.personal" "$clone"
check_home "$h" "$h/.personal"

echo
if [ "$fails" -eq 0 ]; then echo "GREEN"; exit 0; fi
[ -s /tmp/crt.log ] && { echo "--- checkout_repo_tree stderr"; cat /tmp/crt.log; }
echo "RED: $fails failed"; exit 1
