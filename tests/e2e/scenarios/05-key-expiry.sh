#!/usr/bin/env bash
# Unit test of the key-expiry decision (roles/tailscale/tasks/check_expiry.yml) on fixtures, run in
# the runner image. Needs the image only, not the stack.
set -euo pipefail
source "$(dirname "${BASH_SOURCE[0]}")/../lib.sh"

e2e_build_runner
out="$(docker run --rm -v "$(_e2e_native "$E2E_REPO"):/work" -w /work -e ANSIBLE_CONFIG=/work/ansible.cfg \
  "$E2E_RUNNER_IMAGE" ansible-playbook -i localhost, tests/unit/key_expiry.yml 2>&1)" || {
  echo "$out"
  fail "tests/unit/key_expiry.yml failed"
}
grep -qF 'failed=0' <<<"$out" || { echo "$out"; fail "no clean recap from the unit playbook"; }
for case in 'KeyExpiry absent' 'zero time' 'real timestamp'; do
  grep -qF "$case" <<<"$out" || { echo "$out"; fail "case '$case' did not run"; }
done
pass "check_expiry passes without an expiry, fails with one, honours tailscale_allow_key_expiry"
