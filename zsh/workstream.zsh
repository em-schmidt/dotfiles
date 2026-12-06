# Work streams: one git worktree per stream, with Claude Code running in it.
# The git side is bin/git-workstream; the Rex actions that open a session per
# work stream are in rex/init.lua and type these commands into a new terminal.

_workstream_git=~/.dotfiles/bin/git-workstream

# workstream [-l] NAME
#   Create or reuse the worktree for NAME, cd into it and start Claude Code.
#   -l also labels the current Rex session "<repo>/<name>".
workstream() {
  local label_session=0
  if [[ "$1" == "-l" ]]; then
    label_session=1
    shift
  fi
  if (( $# != 1 )); then
    print -u2 "usage: workstream [-l] NAME"
    return 2
  fi

  local dir main
  dir=$($_workstream_git add "$1") || return
  cd "$dir" || return

  # Tell the terminal the new directory now (OSC 7). The shell would only
  # report it at its next prompt, which is after claude exits, and until then
  # Rex would open new panes, and run workstream_finish, in the old directory.
  # The path is sent as is; git-workstream keeps NAME free of characters that
  # would need percent-encoding.
  printf '\e]7;file://%s%s\e\\' "$HOST" "$PWD"

  if (( label_session )); then
    main=$($_workstream_git root) || return
    rex session rename "${main:t}/$1" || return
  fi

  claude
}

# workstream-finish
#   Remove the worktree the shell is in (git refuses if it has uncommitted
#   changes; the branch is kept). In a Rex terminal the session is then ended;
#   elsewhere the shell moves to the main worktree.
workstream-finish() {
  local main
  main=$($_workstream_git remove) || return
  cd "$main" || return

  if [[ -n "$REX_BLOCK" ]]; then
    rex kill "$REX_BLOCK"
  fi
}
