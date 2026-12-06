#!/usr/bin/env bash
# Renders the documents to doc/build/: the shelf page doc/index.adoc at the top, and each book
# of litmus.shelf in a folder named by its id (V8).
# Asciidoctor and Rouge are installed into tools/gems on first run (needs Ruby).
set -e
ROOT="$(cd "$(dirname "$0")/.." && pwd)"
# The weave reads the shelf from the current directory (K1).
cd "$ROOT"

# Ruby's own gems stay visible too: since Ruby 4, libraries like logger are gems.
RUBY_GEMS="$(env -u GEM_HOME -u GEM_PATH gem env gempath)"
export GEM_HOME="$ROOT/tools/gems"
export GEM_PATH="$GEM_HOME:$RUBY_GEMS"
export PATH="$GEM_HOME/bin:$PATH"
# The documents are UTF-8, whatever the shell's locale says.
export LANG="${LANG:-en_US.UTF-8}" LC_ALL="${LC_ALL:-en_US.UTF-8}"

for g in asciidoctor rouge; do
  if ! gem list -i "^$g\$" >/dev/null; then
    echo "Installing $g into tools/gems ..."
    gem install --no-document "$g"
  fi
done

# The weave asks Litmus about the shelf and the quotes (V7, V8).
export LITMUS="${LITMUS:-$ROOT/zig-out/bin/litmus}"
if [ ! -x "$LITMUS" ]; then
  echo "doc/build.sh: $LITMUS is missing; run zig build first" >&2
  exit 1
fi

weave() {
  asciidoctor --failure-level WARN -r ./doc/litmus-weave.rb -D "$1" "$2" && echo "Wrote $1/$(basename "${2%.*}").html"
}

mkdir -p doc/build
# Each book in its own folder, with the pictures and animations its passthrough blocks use.
"$LITMUS" shelf | while IFS= read -r line; do
  id=${line%%  *}
  rest=${line#*  }
  main=${rest%%  *}
  rm -rf "doc/build/$id" && mkdir -p "doc/build/$id"
  cp -R doc/visuals "doc/build/$id/visuals"
  weave "doc/build/$id" "$main"
done
weave doc/build doc/index.adoc
