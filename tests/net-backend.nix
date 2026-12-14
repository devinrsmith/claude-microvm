# The netdev each EGRESS_POLICY gets (flake.nix, "Network (passt)"), with the
# built launcher run for real and systemd and QEMU stubbed
# (tests/lib/stubbed-launcher.nix):
#
#   - open, monitor and alert run on passt: the launcher starts it as a unit
#     of the launch, bound to its scope, with --one-off, slirp's addresses
#     and --no-map-gw, and points QEMU's netdev at its socket (-netdev
#     stream); monitor and alert keep their filter-dump on that netdev;
#     instance.json names the unit and the socket, and the cleanup stops it;
#   - HOST_LOOPBACK=1 leaves --no-map-gw out, and the contract says the
#     host's loopback is reachable; a value other than 0 or 1 is refused
#     before any daemon starts;
#   - shadow and enforce stay on slirp, sealed (restrict=on + guestfwd), with
#     no passt at all, HOST_LOOPBACK=1 or not.
#
# What passt then does with a guest's packets — that 10.0.2.2 and fec0::2 no
# longer reach the host's loopback while the internet still answers — needs a
# guest and a network: tests/passt-host-loopback.nix.
{ pkgs, lib, runner, passtArgs, passtNoHostLoopback }:

let
  harness = import ./lib/stubbed-launcher.nix { inherit pkgs runner; };
in
pkgs.runCommand "net-backend" { nativeBuildInputs = [ pkgs.sqlite pkgs.jq ]; } ''
  fail=0
  ok ()  { echo "ok: $1"; }
  bad () { echo "FAIL: $1" >&2; fail=1; }

  ${harness.preamble}

  export XDG_DATA_HOME=$TMPDIR/data XDG_RUNTIME_DIR=$TMPDIR/rt HOME=$TMPDIR/home WORK_DIR=$TMPDIR/proj NO_PAUSE=1
  unset AGENT_HOME
  mkdir -p $XDG_DATA_HOME $XDG_RUNTIME_DIR $HOME $WORK_DIR
  export HOST_DB=$TMPDIR/host-db.sqlite
  sqlite3 $HOST_DB "CREATE TABLE ValidPaths (path TEXT);"

  # One line each, space-separated, as the launcher's arguments are compared.
  passt_args=${lib.escapeShellArg (lib.concatStringsSep " " passtArgs)}
  no_host=${lib.escapeShellArg (lib.concatStringsSep " " passtNoHostLoopback)}
  has () { [[ " $(tr '\n' ' ' < $1)" == *" $2 "* ]]; }

  # The netdev line of the QEMU script the launch ran.
  netdev () { grep -o -- "-netdev '[^']*'\( -object 'filter-dump[^']*'\)\?" $1/qemu.sh; }

  for mode in open monitor alert; do
    launch $mode EGRESS_POLICY=$mode
    L=$TMPDIR/$mode J=$TMPDIR/$mode/instance.json
    if [ "$(cat $L/rc)" != 0 ] || [ ! -e $L/started ]; then
      bad "$mode: the launch failed (rc $(cat $L/rc))"; cat $L/out >&2; continue
    fi
    lid=$(jq -r .id $J); sock=$(jq -r .sockets.net $J); unit=$(jq -r .units.net $J)
    D=$(dirname "$(jq -r .sockets.qmp $J)")
    [ "$unit" = "claude_microvm-$lid-net" ] && [ "$sock" = "$D/net.sock" ] \
      && ok "$mode: instance.json names the passt unit, claude_microvm-<id>-net, and its socket, net.sock" \
      || bad "$mode: instance.json net unit '$unit', socket '$sock'"
    A=$L/$unit.args
    if [ -f $A ] && grep -q '/bin/passt$' <(head -1 $A) \
       && grep -qx -- --foreground $A && grep -qx -- --one-off $A && grep -qx -- "--socket-path=$sock" $A; then
      ok "$mode: passt runs in the foreground, on net.sock, and ends with its one connection"
    else bad "$mode: passt's arguments: $(cat $A 2>/dev/null | tr '\n' ' ')"; fi
    # The options under test in tests/passt-host-loopback.nix, in that order.
    if has $A "$passt_args" && has $A "$no_host"; then
      ok "$mode: with slirp's addresses and --no-map-gw"
    else bad "$mode: passt lacks the shared options: $(cat $A | tr '\n' ' ')"; fi
    for want in "BindsTo=claude_microvm-$lid.scope" "--slice=claude_microvm-$lid.slice" "LogExtraFields=MICROVM_ID=$lid"; do
      grep -qx -- "$want" $L/$unit.opts || bad "$mode: the passt unit lacks $want"
    done
    nd=$(netdev $L)
    case "$mode" in
      open) want="-netdev 'stream,id=usernet,server=off,addr.type=unix,addr.path=$sock'" ;;
      *)    want="-netdev 'stream,id=usernet,server=off,addr.type=unix,addr.path=$sock' -object 'filter-dump,id=egress-dump,netdev=usernet," ;;
    esac
    if [ "$(grep -c -- '-netdev ' $L/qemu.sh)" = 1 ] && [[ "$nd" == "$want"* ]] && ! grep -q -- "-netdev 'user" $L/qemu.sh; then
      ok "$mode: QEMU's one netdev is passt's socket$([ $mode = open ] || echo ', with the capture on it')"
    else bad "$mode: netdev is [$nd]"; fi
    grep -qx "$unit" $L/stopped && ok "$mode: the cleanup stops passt" || bad "$mode: passt not stopped: $(cat $L/stopped)"
    grep -q "loopback.*out of reach: 10.0.2.2 is not the host" $L/out \
      && ok "$mode: the contract says the host's loopback is out of reach" || bad "$mode: no loopback row in the contract"
  done

  launch reach HOST_LOOPBACK=1
  L=$TMPDIR/reach; unit=$(jq -r .units.net $L/instance.json)
  if [ "$(cat $L/rc)" = 0 ] && has $L/$unit.args "$passt_args" && ! has $L/$unit.args "$no_host"; then
    ok "HOST_LOOPBACK=1: passt as before, without --no-map-gw"
  else bad "HOST_LOOPBACK=1: rc $(cat $L/rc), passt $(cat $L/$unit.args 2>/dev/null | tr '\n' ' ')"; fi
  grep -q "loopback.*the host's: 10.0.2.2 and fec0::2 reach its 127.0.0.1 and ::1" $L/out \
    && ok "...and the contract says the host's loopback is reachable" || bad "HOST_LOOPBACK=1: the contract does not say so"

  launch badval HOST_LOOPBACK=yes
  L=$TMPDIR/badval
  if [ "$(cat $L/rc)" != 0 ] && grep -q "HOST_LOOPBACK must be 0 or 1" $L/out && [ -z "$(find $L -name '*.args')" ]; then
    ok "HOST_LOOPBACK=yes is refused before any daemon"
  else bad "HOST_LOOPBACK=yes: rc $(cat $L/rc)"; cat $L/out >&2; fi

  for mode in shadow enforce; do
    launch $mode EGRESS_POLICY=$mode HOST_LOOPBACK=1
    L=$TMPDIR/$mode J=$L/instance.json
    if [ "$(cat $L/rc)" != 0 ] || [ ! -e $L/started ]; then
      bad "$mode: the launch failed (rc $(cat $L/rc))"; cat $L/out >&2; continue
    fi
    nd=$(netdev $L)
    if [[ "$nd" == "-netdev 'user,id=usernet,restrict=on,guestfwd=tcp:10.0.2.100:3128-cmd:"* ]] \
       && [ "$(jq -r .units.net $J)" = null ] && [ "$(jq -r .sockets.net $J)" = null ] \
       && [ -z "$(find $L -name '*-net.args')" ] && ! grep -q passt $L/qemu.sh; then
      ok "$mode: sealed slirp as before, and no passt"
    else bad "$mode: netdev [$nd], net unit $(jq -r .units.net $J)"; fi
    grep -q "HOST_LOOPBACK=1 is ignored under EGRESS_POLICY=$mode" $L/out \
      && ok "$mode: HOST_LOOPBACK=1 is ignored, and it says so" || bad "$mode: no word on HOST_LOOPBACK"
    if sed 's/\x1b\[[0-9;]*m//g' $L/out | grep -qE '^  loopback +'; then
      bad "$mode: a loopback row in a sealed contract"
    fi
  done

  [ "$fail" -eq 0 ] || exit 1
  touch $out
''
