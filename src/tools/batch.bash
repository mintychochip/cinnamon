# A batch is a single dependency wave. Check all claims before starting any
# child. Private layers survive the batch; never infer an ID from model text.
m.batch() (
  local apply=0 limit=2 allow_overlap=0 conflict=fail verify= line spec prompt file other dir i j count=0 failed=0 status=0
  local -a scopes=() prompts=() paths=() claims=() ids=() pids=()
  local usage='usage: m.batch [--apply] [--jobs 1-4] [--verify CMD] [--allow-overlap] [--conflict fail|ours|theirs] < tasks'
  while (( $# )); do
    case $1 in
      --apply) apply=1; shift ;;
      --allow-overlap) allow_overlap=1; shift ;;
      --jobs) [[ ${2-} =~ ^[1-4]$ ]] || { echo 'm.batch: --jobs requires 1-4' >&2; return 2; }; limit=$2; shift 2 ;;
      --verify)
        if (( $# < 2 )) || [[ $verify || ! ${2//[[:space:]]/} ]]; then
          echo 'm.batch: --verify requires a single non-empty command' >&2; return 2
        fi
        verify=$2; shift 2 ;;
      --verify=*)
        if [[ $verify ]]; then echo 'm.batch: --verify given more than once' >&2; return 2; fi
        verify=${1#*=}
        [[ ${verify//[[:space:]]/} ]] || { echo 'm.batch: --verify requires a non-empty command' >&2; return 2; }
        shift ;;
      --conflict)
        if (( $# < 2 )) || [[ $2 != fail && $2 != ours && $2 != theirs ]]; then
          echo 'm.batch: --conflict requires fail, ours or theirs' >&2; return 2
        fi
        conflict=$2; shift 2 ;;
      --conflict=*)
        conflict=${1#*=}
        if [[ $conflict != fail && $conflict != ours && $conflict != theirs ]]; then
          echo 'm.batch: --conflict requires fail, ours or theirs' >&2; return 2
        fi
        shift ;;
      *) printf '%s\n' "$usage" >&2; return 2 ;;
    esac
  done
  if (( __cinnamon_depth >= __cinnamon_max_depth )) || [[ ${CINNAMON_VFS_ID-} ]]; then
    echo 'm.batch: requires a parent outside VFS with delegation depth available' >&2; return 2
  fi
  if [[ $(git rev-parse --show-toplevel 2>/dev/null) != "$(pwd -P)" ]]; then
    echo 'm.batch: run at the Git root' >&2; return 2
  fi
  while IFS= read -r line || [[ $line ]]; do
    [[ ${line//[[:space:]]/} ]] || continue
    spec=${line%%|*}; spec=${spec%"${spec##*[![:space:]]}"}; prompt=${line#*|}
    if (( count >= 8 || ${#line} > 8192 )) || [[ $line != *'|'* || ! ${prompt//[[:space:]]/} || ! $spec || $spec == *, || $spec == *,,* ]]; then
      echo 'm.batch: expected 1-8 lines: path[,path] | task' >&2; return 2
    fi
    IFS=, read -ra paths <<< "$spec"
    for file in "${paths[@]}"; do
      if [[ ! $file =~ ^[a-zA-Z0-9_.][a-zA-Z0-9_./+-]*$ || /$file/ == *//* || /$file/ == */../* || /$file/ == */./* || /$file/ == */.git/* ]]; then
        echo 'm.batch: expected simple exact root-relative paths' >&2; return 2
      fi
      if (( ! allow_overlap )); then
        for other in "${claims[@]}"; do
          if [[ $file/ == "$other/"* || $other/ == "$file/"* ]]; then
            printf 'm.batch: overlapping claims: %s and %s\n' "$file" "$other" >&2; return 2
          fi
        done
      fi
      claims+=("$file")
      (( ${#claims[@]} <= 64 )) || { echo 'm.batch: at most 64 paths' >&2; return 2; }
    done
    scopes[count]=$spec; prompts[count]=$prompt; (( ++count ))
  done
  (( count )) || { echo 'm.batch: no tasks' >&2; return 2; }
  dir=$(mktemp -d /tmp/cinnamon-batch.XXXXXXXXXX) || return 1
  trap 'rm -rf -- "$dir"' EXIT
  # Keep workers occupied even if the first task is slow. Only wait for
  # our own children; once a worker fails, drain the rest without launching.
  local finished pid running=0
  i=0
  while (( i<count || running )); do
    while (( !failed && i<count && running<limit )); do
      (
        local __cinnamon_batch_id_file=$dir/$i.id
        m.agent --source --deliverable patch "Edit only these exact paths: ${scopes[i]}. Source-only snapshot, no .git. Leave no build artifacts. ${prompts[i]}" </dev/null
      ) >"$dir/$i.log" 2>&1 &
      pids[i]=$!
      (( ++running, ++i ))
    done
    (( running )) || break
    status=0; finished=
    if (( BASH_VERSINFO[0] > 5 || (BASH_VERSINFO[0] == 5 && BASH_VERSINFO[1] >= 1) )); then
      wait -n -p finished "${pids[@]}" 2>/dev/null || status=$?
    fi
    # Older Bash, or all pending jobs have already exited.
    if [[ ! ${finished-} ]]; then
      for pid in "${pids[@]}"; do finished=$pid; break; done
      status=0; wait "$finished" || status=$?
    fi
    for j in "${!pids[@]}"; do [[ ${pids[j]} == "$finished" ]] && break; done
    unset 'pids[j]'; running=$((running-1))
    ids[j]=''; if [[ -s $dir/$j.id ]]; then ids[j]=$(<"$dir/$j.id"); fi
    printf 'task %d %s workspace=%s exit=%d\n' "$((j+1))" "${scopes[j]}" "${ids[j]:-none}" "$status"
    tail -c 1600 "$dir/$j.log"; printf '\n'
    if (( status )) || [[ ! ${ids[j]} =~ ^[a-zA-Z0-9]{10}$ ]]; then failed=1; fi
  done
  (( ! failed )) || { echo 'm.batch: child failed; not applying' >&2; return 1; }
  local changes op found
  for ((i=0; i<count; i++)); do
    changes=$(m.vfs diff "${ids[i]}") || return 1
    [[ $changes ]] || { echo 'm.batch: missing patch' >&2; return 1; }
    IFS=, read -ra paths <<< "${scopes[i]}"
    while IFS= read -r line; do
      op=${line%%$'\t'*}; file=${line#*$'\t'}
      found=0
      for other in "${paths[@]}"; do
        if [[ $other == "$file" ]]; then found=1; break; fi
      done
      if [[ ! $op =~ ^[AMD]$ || $found == 0 ]]; then
        printf 'm.batch: undeclared or unsupported change: %q; not applying\n' "$line" >&2; return 1
      fi
    done <<< "$changes"
    m.vfs merge "${ids[i]}" --conflict "$conflict" "${paths[@]}" || return 1
  done
  if [[ $verify ]]; then
    m.vfs queue --source --conflict "$conflict" --final-only "${ids[@]}" --verify "$verify" || { echo 'm.batch: verify failed; not applying' >&2; return 1; }
  fi
  if (( apply )); then
    for ((i=0; i<count; i++)); do
      IFS=, read -ra paths <<< "${scopes[i]}"
      m.vfs merge "${ids[i]}" --apply --conflict "$conflict" "${paths[@]}" || { echo 'm.batch: apply stopped; inspect earlier merges' >&2; return 1; }
    done
  else
    echo 'm.batch: preview only; review retained layers with m.vfs diff ID -p'
  fi
)
