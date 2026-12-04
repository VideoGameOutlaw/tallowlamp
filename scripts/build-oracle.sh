#!/bin/sh
# Builds the reference Lua 5.4.7 interpreter from the official source tarball, for differential testing only.
# It is never part of this repository. usage: scripts/build-oracle.sh DIR   (prints the path of the binary)
set -eu
DIR=${1:-${TMPDIR:-/tmp}/lua-oracle}
mkdir -p "$DIR"
cd "$DIR"
if [ ! -x lua-5.4.7/src/lua ]; then
  curl -sSfLO https://www.lua.org/ftp/lua-5.4.7.tar.gz
  sum="9fbf5e28ef86c69858f6d3d34eccc32e911c1a28b4120ff3e84aaa70cfbf1e30  lua-5.4.7.tar.gz"
  if command -v sha256sum >/dev/null 2>&1; then echo "$sum" | sha256sum -c - >/dev/null
  else echo "$sum" | shasum -a 256 -c - >/dev/null; fi
  tar xzf lua-5.4.7.tar.gz
  # The top-level Makefile knows "linux" (no readline) and "macosx", not "linux-noreadline".
  case "$(uname)" in Darwin) plat=macosx ;; *) plat=linux ;; esac
  (cd lua-5.4.7 && make "$plat" >/dev/null)
fi
echo "$DIR/lua-5.4.7/src/lua"
