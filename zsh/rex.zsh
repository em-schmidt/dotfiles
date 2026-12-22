# Inside a Rex terminal, open browser URLs on the Rex client machine rather
# than on the host the shell runs on. rex-open is bin/rex-open in this repo,
# linked into ~/.local/bin by install.conf.yaml.
#
# REX_BLOCK is only set in Rex terminals, so other terminals are unaffected,
# and an existing BROWSER is left alone.
if [[ -n "$REX_BLOCK" && -z "$BROWSER" ]]; then
  export BROWSER=rex-open
fi

# Rex is derived from Ghostty and speaks the kitty graphics protocol, but
# snacks.nvim only enables image rendering (mermaid diagrams, etc.) for
# terminals it recognises by name. Tell it to treat Rex as Ghostty.
if [[ -n "$REX_BLOCK" ]]; then
  export SNACKS_GHOSTTY=1
fi
