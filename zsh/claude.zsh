# Let Claude Code run `brew upgrade` on its own cask in the background when a
# new version is available, instead of only printing the upgrade command.
export CLAUDE_CODE_PACKAGE_MANAGER_AUTO_UPDATE=1

ccc() {
  CLAUDE_CONFIG_DIR=~/.claude-cb \
  claude
}

# Homebrew quarantines the claude-code cask binary on every upgrade, which
# triggers a Gatekeeper popup on first launch. Strip the attribute after any
# brew command that can install a new version.
brew() {
  command brew "$@" || return
  case "$1" in
    upgrade|install|reinstall|bundle)
      local bin
      bin="$(readlink -f /opt/homebrew/bin/claude)" || return
      if xattr -p com.apple.quarantine "$bin" &>/dev/null; then
        xattr -d com.apple.quarantine "$bin"
      fi
      ;;
  esac
}
