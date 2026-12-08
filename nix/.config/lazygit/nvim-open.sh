#!/bin/sh
# Used by config.yml's edit commands. usage: nvim-open.sh <path> [line]
# Inside nvim (lazygit.nvim sets $NVIM): hand the file to LazygitOpen() from
# nvim/lua/plugins/git.lua, which quits lazygit and opens the file in the
# window you came from. Outside nvim: plain nvim.
path=$1
line=$2
if [ -z "$NVIM" ]; then
  exec nvim ${line:+"+$line"} -- "$path"
fi
esc=$(printf '%s' "$path" | sed "s/'/''/g")
exec nvim --server "$NVIM" --remote-expr "v:lua.LazygitOpen('$esc', ${line:-v:null})" >/dev/null
