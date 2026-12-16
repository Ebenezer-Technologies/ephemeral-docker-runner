#!/usr/bin/env bash
# The registration token must reach config.sh and nothing else: not the runner,
# not dockerd/containerd, not job steps. Also pins the missing-token error and
# the tools the e2e jobs need in the image. Requires docker (dind case needs
# --privileged). Usage: tests/entrypoint-token.sh   (IMG=... to pick the image)
set -uo pipefail
repo=$(cd -P -- "$(dirname -- "$0")/.." && pwd -P)
img=${IMG:-arknexus-ephemeral-runner:latest}
tmp=$(mktemp -d); trap 'rm -rf "$tmp"' EXIT
stub=$tmp/stub; mkdir -p "$stub/bin"

# Stub runner tree: config.sh echoes the token it received, run.sh reports any
# process whose environment still carries RUNNER_TOKEN.
printf '#!/bin/sh\nexit 0\n' > "$stub/bin/Runner.Listener"
cat > "$stub/config.sh" <<'S'
#!/bin/bash
while [ $# -gt 0 ]; do [ "$1" = --token ] && echo "config-token=$2"; shift; done
S
cat > "$stub/run.sh" <<'S'
#!/bin/bash
l=0
env | grep -q '^RUNNER_TOKEN=' && { echo "LEAK: step env"; l=1; }
for p in /proc/[0-9]*; do tr '\0' '\n' < "$p/environ" 2>/dev/null | grep -q '^RUNNER_TOKEN=' && { echo "LEAK: $(cat "$p/comm")"; l=1; }; done
[ $l -eq 0 ] && echo NO-LEAK
S
chmod +x "$stub"/*.sh "$stub/bin/Runner.Listener"
fail=0

for mode in host-socket dind; do
  extra=(); [ "$mode" = dind ] && extra=(--privileged)
  out=$(docker run --rm "${extra[@]}" -v "$repo/entrypoint.sh:/entrypoint.sh:ro" -v "$stub:/actions-runner" \
        -e RUNNER_ROOT=/actions-runner -e WORKER_DOCKER_MODE=$mode -e RUNNER_TOKEN=dummy-reg-token "$img" 2>&1)
  [[ $out == *config-token=dummy-reg-token* ]] || { echo "FAIL $mode: config.sh did not get the token"; fail=1; }
  [[ $out == *NO-LEAK* ]] || { echo "FAIL $mode: $(grep LEAK <<<"$out" | tr '\n' ' ')"; fail=1; }
done

out=$(docker run --rm -v "$repo/entrypoint.sh:/entrypoint.sh:ro" -v "$stub:/actions-runner" \
      -e RUNNER_ROOT=/actions-runner "$img" 2>&1); rc=$?
[ $rc -eq 1 ] || { echo "FAIL missing-token exit=$rc"; fail=1; }
[ "$out" = 'ERROR: RUNNER_TOKEN no está definido. Pasá el registration token.' ] \
  || { echo "FAIL missing-token text: $out"; fail=1; }

out=$(docker run --rm --entrypoint bash "$img" -c '
  . /etc/os-release; [ "$VERSION_ID" = 26.04 ] || { echo "os $VERSION_ID"; exit 1; }
  for c in node npm dotnet python3 git sha256sum docker; do command -v $c >/dev/null || { echo "missing $c"; exit 1; }; done
  docker buildx version >/dev/null && docker compose version >/dev/null && /opt/actions-runner/bin/Runner.Listener --version >/dev/null' 2>&1) \
  || { echo "FAIL image contents: ${out##*$'\n'}"; fail=1; }

[ $fail -eq 0 ] && echo "PASS"
exit $fail
