# The launcher's settings checks, generated from lib/settings.nix: the
# region between their markers is cut out of the *built* runner and run on
# values of each type, accepted and refused, and on the egress modes that
# read a setting (an error, or a warning that it is ignored). A few refused
# values then go to the whole launcher, which must stop before it starts
# anything.
{ pkgs, runner }:

pkgs.runCommand "settings-checks" { } ''
  script=${runner}/bin/microvm-run
  awk '/# --- Settings: generated from lib\/settings.nix ---/{f=1} f; /# --- end of the generated settings checks ---/{f=0}' "$script" > settings.sh
  [ -s settings.sh ] || { echo "FAIL: no generated settings region in the runner — did the markers move?" >&2; exit 1; }

  fail=0
  ok ()  { echo "ok: $1"; }
  bad () { echo "FAIL: $1" >&2; fail=1; }
  run () { env -i PATH="$PATH" "$@" bash -euo pipefail -c '. ./settings.sh; echo "VM_MEM=$VM_MEM EGRESS_POLICY=$EGRESS_POLICY HOST_LOOPBACK=$HOST_LOOPBACK"' > out 2> err; }
  accepted () { # env assignments
    if run "$@" && [ ! -s err ]; then ok "accepted: $*"; else bad "not accepted silently: $*: $(cat err)"; fi
  }
  refused () { # message, then env assignments
    local want=$1; shift
    if run "$@"; then bad "accepted: $* (wanted: $want)"
    elif grep -qF -- "$want" err; then ok "refused: $* — $want"
    else bad "refused ($*), but not with \"$want\": $(cat err)"; fi
  }
  warned () { # message, then env assignments
    local want=$1; shift
    if run "$@" && grep -qF -- "warning: $want" err; then ok "warned: $* — $want"
    else bad "no warning \"$want\" for $*: $(cat err)"; fi
  }

  # Defaults, for what is unset.
  run && grep -qx 'VM_MEM=8192 EGRESS_POLICY=open HOST_LOOPBACK=0' out \
    && ok "unset settings get their defaults: $(cat out)" || bad "defaults: $(cat out) $(cat err)"

  # Each type.
  accepted EGRESS_POLICY=enforce WORK_CACHE=never AGENT_HOME_MODE=ephemeral
  refused "EGRESS_POLICY must be open, monitor, alert, shadow or enforce (got 'closed')" EGRESS_POLICY=closed
  accepted HOST_LOOPBACK=1 NO_PAUSE=0 WORKSPACE_GUARD=1
  refused "NO_PAUSE must be 0 or 1 (got 'yes')" NO_PAUSE=yes
  refused "EGRESS_KEEP_PCAP must be 0 or 1 (got 'yes')" EGRESS_POLICY=monitor EGRESS_KEEP_PCAP=yes
  accepted VM_MEM=16384 VM_VCPU=8
  refused "VM_MEM must be an integer of at least 256 (MiB) (got '8G')" VM_MEM=8G
  refused "VM_VCPU must be an integer from 1 to 1024 (got '0')" VM_VCPU=0
  accepted CRI_STORAGE_SIZE=0
  accepted CRI_STORAGE_SIZE=2048
  refused "CRI_STORAGE_SIZE must be 0, or an integer of at least 1024 (MiB) (got '512')" CRI_STORAGE_SIZE=512
  refused "VM_STORE_SIZE must be an integer of at least 1024 (MiB) (got '0')" VM_STORE_SIZE=0
  grep -q "Unlike CRI_STORAGE_SIZE, 0 is not accepted" err && ok "VM_STORE_SIZE's hint follows its error" || bad "no hint: $(cat err)"
  accepted VM_TIMEOUT=90m VM_TIMEOUT_GRACE=30s
  refused "VM_TIMEOUT must be seconds, or a number with s, m or h (got '1d')" VM_TIMEOUT=1d
  accepted 'ENABLE_CRI=docker, podman'
  refused "ENABLE_CRI must be a comma-separated list of containerd, crun, crio, docker or podman (got 'docker,k8s')" ENABLE_CRI=docker,k8s
  refused "VM_MEM must be an integer" 'VM_MEM=$(touch pwned)'
  [ ! -e pwned ] && ok "a value is never run" || bad "a value ran"

  # Egress modes: an error where a setting asked for and not applied is
  # worse than none, a warning where it is merely ignored.
  accepted EGRESS_POLICY=shadow API_BUDGET_REQUESTS=100 EGRESS_BUILTIN_TUNNEL=open
  refused "API_BUDGET_REQUESTS needs EGRESS_POLICY=shadow|enforce: the egress proxy is what enforces it" EGRESS_POLICY=alert API_BUDGET_REQUESTS=100
  refused "API_BUDGET_TOKENS must be a positive integer (got '0')" EGRESS_POLICY=enforce API_BUDGET_TOKENS=0
  refused "EGRESS_ENDPOINTS needs EGRESS_POLICY=shadow|enforce" EGRESS_ENDPOINTS=/x.json
  warned "HOST_LOOPBACK=1 is ignored under EGRESS_POLICY=enforce — the seal leaves no direct path to the host" EGRESS_POLICY=enforce HOST_LOOPBACK=1
  accepted EGRESS_POLICY=enforce HOST_LOOPBACK=0
  warned "EGRESS_BUILTIN=0 is ignored under EGRESS_POLICY=open — only EGRESS_POLICY=alert|shadow|enforce reads it" EGRESS_BUILTIN=0
  warned "EGRESS_ALLOW=example.com is ignored under EGRESS_POLICY=monitor" EGRESS_POLICY=monitor EGRESS_ALLOW=example.com
  warned "REGISTRY_MIRRORS=docker.io=http://10.0.2.2:5000 is ignored under EGRESS_POLICY=shadow" EGRESS_POLICY=shadow REGISTRY_MIRRORS=docker.io=http://10.0.2.2:5000

  # The whole launcher: refused before anything starts.
  mkdir -p w
  for bad_env in VM_VCPU=many NO_PAUSE=true EGRESS_POLICY=monitor\ API_BUDGET_TOKENS=5; do
    # shellcheck disable=SC2086
    if env $bad_env WORK_DIR=$PWD/w "$script" > launch.out 2> launch.err; then bad "the launcher accepted $bad_env"
    elif grep -q '^error: ' launch.err && ! grep -q 'Running as unit' launch.out launch.err; then ok "the launcher refuses $bad_env before starting anything"
    else bad "the launcher, $bad_env: $(cat launch.err)"; fi
  done

  [ "$fail" -eq 0 ] && touch $out
''
