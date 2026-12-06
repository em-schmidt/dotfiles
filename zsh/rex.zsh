# Inside a Rex terminal, open browser URLs on the Rex client machine rather
# than on the host the shell runs on. rex-open is bin/rex-open in this repo,
# linked into ~/.local/bin by install.conf.yaml.
#
# REX_BLOCK is only set in Rex terminals, so other terminals are unaffected,
# and an existing BROWSER is left alone.
if [[ -n "$REX_BLOCK" && -z "$BROWSER" ]]; then
  export BROWSER=rex-open
fi
