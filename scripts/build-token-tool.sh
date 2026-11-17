#!/bin/sh
# Builds greedify-token (Tools/greedify-token, Rust) in release mode and prints the binary's path.
# Needs Rust: `brew install rustup && rustup default stable` (Xcode's PATH lacks it, so the usual places are tried).
set -eu
ROOT="$(cd "$(dirname "$0")/.." && pwd)"
CARGO="${CARGO:-}"
if [ -z "$CARGO" ]; then
  for candidate in "$HOME/.cargo/bin/cargo" /opt/homebrew/opt/rustup/bin/cargo /opt/homebrew/bin/cargo /usr/local/bin/cargo; do
    [ -x "$candidate" ] && CARGO="$candidate" && break
  done
fi
if [ -z "$CARGO" ]; then
  echo "error: cargo not found. Run: brew install rustup && rustup default stable" >&2
  exit 1
fi
export PATH="$(dirname "$CARGO"):$HOME/.cargo/bin:$PATH"
cd "$ROOT/Tools/greedify-token"
"$CARGO" build --release --locked --quiet >&2
echo "$ROOT/Tools/greedify-token/target/release/greedify-token"
