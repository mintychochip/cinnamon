# The process cwd is the workspace boundary for both native tools and Bash.
# Run in a subshell so nested launches never change the caller's cwd or env.
__cinnamon_workspace() (
  local mode=$1 inside base prefix tree head changes status=0
  shift
  if [[ $mode == shared ]]; then "$@"; return; fi

  # Prefer a live view in Git. Explicit --vfs also works without Git.
  # Never retry a failed launch: the child may already have run.
  local root
  if [[ $mode == source || $mode == snapshot || $mode == vfs || ( $mode == auto && $(bwrap --help 2>/dev/null) == *--overlay-src* ) ]]; then
    if root=$(git rev-parse --show-toplevel 2>/dev/null); then
      __cinnamon_vfs "$root" "$@"; return
    elif [[ $mode == source ]]; then
      printf "m.agent: --source requires a Git working tree\n" >&2
      return 1
    elif [[ $mode == vfs || $mode == snapshot ]]; then
      root=$(pwd -P) || return 1
      __cinnamon_vfs "$root" "$@"; return
    fi
  fi

  # Never let an inherited index or work tree override the child's checkout.
  unset GIT_DIR GIT_WORK_TREE GIT_INDEX_FILE GIT_COMMON_DIR GIT_PREFIX
  if ! inside=$(LC_ALL=C git rev-parse --is-inside-work-tree 2>&1); then
    if [[ $mode == auto && $inside == 'fatal: not a git repository'* ]]; then
      "$@"; return
    fi
    printf 'm.agent: %s (use --shared for direct access)\n' "$inside" >&2
    return 1
  fi
  if [[ $inside != true ]] || ! base=$(git rev-parse --verify 'HEAD^{commit}'); then
    printf 'm.agent: isolation needs a working tree with a commit; use --shared for direct access\n' >&2
    return 1
  fi
  prefix=$(git rev-parse --show-prefix) || return 1
  tree=$(mktemp -d /tmp/cinnamon-agent.XXXXXXXXXX) || return 1
  if ! git worktree add --quiet --detach "$tree" "$base" </dev/null; then
    rmdir "$tree" 2>/dev/null || printf 'm.agent: incomplete worktree at %q\n' "$tree" >&2
    return 1
  fi

  # No GNU realpath on a Mac, and /tmp itself is a symlink there, so both
  # sides get resolved the same way.
  local real_tree real_cwd
  real_tree=$(cd -- "$tree" && pwd -P)
  if real_cwd=$(cd -- "$tree/$prefix" 2>/dev/null && pwd -P) && [[ $real_cwd == "$real_tree${prefix:+/}${prefix%/}" ]]; then
    (cd -- "$tree/$prefix" && unset OLDPWD && "$@") || status=$?
  else
    printf 'm.agent: current directory missing at HEAD; use --shared for uncommitted files\n' >&2
    status=1
  fi

  if [[ ${__cinnamon_deliverable-} == patch && $status == 0 ]]; then
    __cinnamon_patch worktree "$tree" "$base" || status=$?
  fi

  # Never force removal. A clean status alone could hide a detached commit.
  if head=$(git -C "$tree" rev-parse HEAD) && [[ $head == "$base" ]] &&
     changes=$(git -C "$tree" status --porcelain --ignored --untracked-files=normal) &&
     [[ -z $changes ]] && git worktree remove "$tree"; then
    return "$status"
  fi
  printf '\n[m.agent kept worktree: %q; base: %s; not merged]\n' "$tree" "$base"
  return "$status"
)
