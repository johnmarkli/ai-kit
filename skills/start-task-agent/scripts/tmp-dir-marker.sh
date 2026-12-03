# Sourced by start-task-agent.sh. close-workspace deletes a temp dir only if its
# .workspace marker names the worktree being closed, so never take over a dir that
# another live worktree has claimed.
#
# claim_tmp_dir <dir> <worktree-path>: write <dir>/.workspace unless the dir is a
# symlink, isn't ours, or is already marked for a different worktree that still
# exists. Warns on stderr and returns 1 when it declines; callers carry on.
claim_tmp_dir() {
  local dir="$1" wt="$2" marker="$1/.workspace" current
  mkdir -p "$dir" 2>/dev/null || { echo "start-task-agent: can't create $dir; no temp marker" >&2; return 1; }
  if [ -L "$dir" ] || [ ! -O "$dir" ]; then
    echo "start-task-agent: $dir is a symlink or not ours; no temp marker" >&2
    return 1
  fi
  if [ -e "$marker" ] || [ -L "$marker" ]; then
    if [ -L "$marker" ] || [ ! -f "$marker" ]; then
      echo "start-task-agent: $marker isn't a regular file; leaving it" >&2
      return 1
    fi
    current="$(cat "$marker")"
    if [ "$current" != "$wt" ] && [ -d "$current" ]; then
      echo "start-task-agent: $dir belongs to $current; not claiming it (close-workspace will keep it)" >&2
      return 1
    fi
  fi
  printf '%s\n' "$wt" > "$marker"
}
