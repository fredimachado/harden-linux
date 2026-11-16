#!/usr/bin/env bash
# Usage: tests/e2e/run.sh [scenario-name ...]
# No arguments: run every scenarios/NN-*.sh in order. Each scenario runs in its own bash process.
set -uo pipefail

here="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"

scenarios=()
if [ "$#" -eq 0 ]; then
  for f in "$here"/scenarios/[0-9][0-9]-*.sh; do
    [ -e "$f" ] && scenarios+=("$f")
  done
else
  for name in "$@"; do
    name="${name%.sh}"
    f="$here/scenarios/$name.sh"
    if [ ! -f "$f" ]; then
      echo "run.sh: no such scenario: $name" >&2
      exit 2
    fi
    scenarios+=("$f")
  done
fi

if [ "${#scenarios[@]}" -eq 0 ]; then
  echo "run.sh: no scenarios found" >&2
  exit 2
fi

passed=0
failed=0
failed_names=()
for f in "${scenarios[@]}"; do
  name="$(basename "$f" .sh)"
  echo "=== $name"
  if bash "$f" </dev/null; then
    echo "PASS $name"
    passed=$((passed + 1))
  else
    echo "FAIL $name"
    failed=$((failed + 1))
    failed_names+=("$name")
  fi
done

echo "---"
echo "$passed passed, $failed failed"
[ "$failed" -eq 0 ] || { printf 'failed: %s\n' "${failed_names[*]}"; exit 1; }
