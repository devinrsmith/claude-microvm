# The host-loopback canary (mkLoopbackCanary) on its own, no VM:
#   - a port it cannot bind, for either family: it ends with 1 and leaves
#     neither marker nor armed file, so the launcher tries another port and
#     the launch goes on;
#   - armed (both listeners answer, and it says so with the armed file, the
#     only thing the launcher waits for), then one ends: it ends the other,
#     leaves the marker and stops the slice (no user manager here, so only
#     the attempt), with 1;
#   - a listener that ends the moment it is armed: seen all the same;
#   - stopped (TERM): it ends its listeners, leaves no marker, exits 0.
{ pkgs, canary }:

pkgs.runCommand "loopback-canary" { nativeBuildInputs = [ pkgs.socat pkgs.procps ]; } ''
  fail=0
  no () { echo "FAIL: $*" >&2; fail=1; }
  up () { # port: both families answer
    for _ in $(seq 1 50); do
      (exec 3<>/dev/tcp/127.0.0.1/$1) 2>/dev/null && (exec 3<>/dev/tcp/::1/$1) 2>/dev/null && return 0
      sleep 0.1
    done
    return 1
  }
  gone () { # pattern: no such process, within 5s (a listener's forked
            # children, which the canary does not wait for, end on their own)
    for _ in $(seq 1 50); do pgrep -f "$1" > /dev/null || return 0; sleep 0.1; done
    return 1
  }

  # A port someone else holds.
  socat TCP4-LISTEN:7200,bind=127.0.0.1,reuseaddr,fork /dev/null &
  other=$!
  for _ in $(seq 1 50); do (exec 3<>/dev/tcp/127.0.0.1/7200) 2>/dev/null && break; sleep 0.1; done
  rc=0; timeout 20 ${canary} 7200 6 test.slice "$PWD/ended-1" "$PWD/armed-1" 2> err-1 || rc=$?
  [ "$rc" = 1 ] || no "taken port: exit $rc, want 1"
  [ ! -e ended-1 ] || no "taken port: marker left"
  [ ! -e armed-1 ] || no "taken port: armed"
  grep -q 'no listener on port 7200' err-1 || no "taken port: not said: $(cat err-1)"
  kill "$other"

  # Only the IPv6 port taken: the IPv4 listener answers, the canary is
  # still not armed.
  socat TCP6-LISTEN:7203,bind='[::1]',ipv6only=1,reuseaddr,fork /dev/null &
  other=$!
  for _ in $(seq 1 50); do (exec 3<>/dev/tcp/::1/7203) 2>/dev/null && break; sleep 0.1; done
  rc=0; timeout 20 ${canary} 7203 6 test.slice "$PWD/ended-4" "$PWD/armed-4" 2> err-4 || rc=$?
  [ "$rc" = 1 ] || no "taken IPv6 port: exit $rc, want 1"
  [ ! -e ended-4 ] || no "taken IPv6 port: marker left"
  [ ! -e armed-4 ] || no "taken IPv6 port: armed"
  kill "$other"

  # Armed, then the IPv6 listener ends.
  ${canary} 7201 6 test.slice "$PWD/ended-2" "$PWD/armed-2" 2> err-2 &
  c=$!
  up 7201 || no "armed: never came up"
  for _ in $(seq 1 50); do [ -e armed-2 ] && break; sleep 0.1; done
  [ -e armed-2 ] || no "armed: no armed file"
  pkill -f 'TCP6-LISTEN:7201' || no "armed: no IPv6 listener to end"
  rc=0; wait "$c" || rc=$?
  [ "$rc" = 1 ] || no "armed: exit $rc, want 1"
  [ -e ended-2 ] || no "armed: no marker"
  grep -q 'stopping the launch (test.slice)' err-2 || no "armed: not said: $(cat err-2)"
  gone 'LISTEN:7201' || no "armed: a listener is left"

  # A listener that ends the moment the canary is armed, before it has
  # begun to watch: still seen, every time.
  for k in 1 2 3 4 5; do
    port=$((7210 + k))
    ${canary} "$port" 6 test.slice "$PWD/ended-5-$k" "$PWD/armed-5-$k" 2> "err-5-$k" &
    c=$!
    for _ in $(seq 1 100); do [ -e "armed-5-$k" ] && break; sleep 0.05; done
    pkill -f "TCP4-LISTEN:$port" || no "at arming ($k): no IPv4 listener to end"
    rc=0; timeout 10 tail --pid="$c" -f /dev/null || rc=$?
    [ "$rc" = 0 ] || { no "at arming ($k): the canary did not notice"; kill "$c" 2>/dev/null; }
    wait "$c" 2>/dev/null || true
    [ -e "ended-5-$k" ] || no "at arming ($k): no marker"
  done

  # Stopped.
  ${canary} 7202 6 test.slice "$PWD/ended-3" "$PWD/armed-3" 2> err-3 &
  c=$!
  up 7202 || no "stopped: never came up"
  for _ in $(seq 1 50); do [ -e armed-3 ] && break; sleep 0.1; done
  [ -e armed-3 ] || no "stopped: never armed"
  kill -TERM "$c"
  rc=0; wait "$c" || rc=$?
  [ "$rc" = 0 ] || no "stopped: exit $rc, want 0"
  [ ! -e ended-3 ] || no "stopped: marker left"
  gone 'LISTEN:7202' || no "stopped: a listener is left"

  cat err-1 err-4 err-2 err-3
  [ "$fail" = 0 ] && touch $out
''
