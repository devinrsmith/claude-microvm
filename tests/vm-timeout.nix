# Test for VM_TIMEOUT (README "Wall-clock limit"), with the built launcher run
# for real, systemd stubbed and QEMU replaced by a stub that answers QMP
# (tests/lib/stubbed-launcher.nix, QMP=1):
#
#   - when the limit is up the VM's power button is pressed, and the launch
#     exits 124, as timeout(1) does;
#   - a guest that ignores the button is stopped with quit once the grace is
#     up;
#   - one that obeys it ends the launch at once, whatever the grace, and
#     nothing the watcher started outlives the launcher;
#   - nor on a hangup while the watcher's stop runs, whether it reaches the
#     launcher alone or its whole process group;
#   - a VM that ends on its own first exits as it did, with nothing sent over
#     QMP, and promptly: the watcher does not outlive it;
#   - the limit holds with the launcher killed outright;
#   - the contract and instance.json carry it; a malformed value is refused
#     before any daemon starts;
#   - the capture's cap in monitor/alert (EGRESS_PCAP_MAX), a watcher too:
#     past it the capture is taken off over QMP and the report says so.
{ pkgs, lib, runner }:

let
  harness = import ./lib/stubbed-launcher.nix { inherit pkgs runner; };
in
pkgs.runCommand "vm-timeout" { nativeBuildInputs = [ pkgs.socat pkgs.sqlite pkgs.jq pkgs.util-linux ]; } ''
  fail=0
  ok ()  { echo "ok: $1"; }
  bad () { echo "FAIL: $1" >&2; fail=1; }

  ${harness.preamble}

  export XDG_DATA_HOME=$TMPDIR/data XDG_RUNTIME_DIR=$TMPDIR/rt HOME=$TMPDIR/home WORK_DIR=$TMPDIR/proj NO_PAUSE=1 QMP=1
  unset AGENT_HOME
  mkdir -p $XDG_DATA_HOME $XDG_RUNTIME_DIR $HOME $WORK_DIR
  export HOST_DB=$TMPDIR/host-db.sqlite
  sqlite3 $HOST_DB "CREATE TABLE ValidPaths (path TEXT);"
  NEVER=$TMPDIR/never   # a HOLD file nobody creates: the VM runs until stopped

  # --- the limit is up ------------------------------------------------------------
  t0=$SECONDS
  launch obeys VM_TIMEOUT=2 VM_TIMEOUT_GRACE=5 HOLD=$NEVER
  L=$TMPDIR/obeys
  if [ "$(cat $L/rc)" = 124 ] && grep -q system_powerdown $L/qmp && ! grep -q '"quit"' $L/qmp; then
    ok "at the limit the power button is pressed, and the launch exits 124"
  else bad "obeying guest: rc $(cat $L/rc), qmp: $(cat $L/qmp 2>/dev/null)"; cat $L/out >&2; fi
  [ $(( SECONDS - t0 )) -lt 20 ] && ok "...within seconds of it" || bad "the stop took $(( SECONDS - t0 ))s"
  grep -q "VM_TIMEOUT: the VM was stopped after 2" $L/out && ok "...and says so" || bad "no VM_TIMEOUT message"
  grep -q "wall-clock limit 2: then the power button, and quit 5 later" $L/out \
    && ok "the contract states the limit and the grace" || { bad "contract has no limit line"; grep -A1 resources $L/out >&2; }
  [ "$(jq -c .timeout $L/instance.json)" = '{"seconds":2,"graceSeconds":5}' ] \
    && ok "instance.json carries the limit" || bad "instance.json timeout: $(jq -c .timeout $L/instance.json)"

  launch ignores VM_TIMEOUT=1 VM_TIMEOUT_GRACE=2 HOLD=$NEVER QMP_IGNORE_POWERDOWN=1
  L=$TMPDIR/ignores
  if [ "$(cat $L/rc)" = 124 ] && grep -q system_powerdown $L/qmp && grep -q '"quit"' $L/qmp; then
    ok "a guest that ignores the button is stopped with quit after the grace"
  else bad "ignoring guest: rc $(cat $L/rc), qmp: $(cat $L/qmp 2>/dev/null)"; cat $L/out >&2; fi

  # --- the launcher does not wait out the grace -----------------------------------
  # The watcher's stop waits for the launcher's lock, which goes only after
  # the launcher's cleanup; the launcher waits for the watcher in that cleanup.
  # So the watcher must end its stop when it is told to, not when the stop has
  # run its course (the grace, here a minute), or the launcher is held up for
  # that long after a guest that obeyed the button, and the watcher then says
  # the VM is still running. The caller's lock, held on fd 9 as a caller of the
  # launcher might, must be free the moment the launcher returns: the stop,
  # and what it sleeps on, hold it too.
  t0=$SECONDS
  (
    exec 9>$TMPDIR/callerlock; flock -n 9
    launch prompt VM_TIMEOUT=1 VM_TIMEOUT_GRACE=60 HOLD=$NEVER
    exec 9>&-
    if flock -n $TMPDIR/callerlock true; then echo free; else echo held; fi > $TMPDIR/callerlock.state
  )
  L=$TMPDIR/prompt
  if [ "$(cat $L/rc)" = 124 ] && [ $(( SECONDS - t0 )) -lt 20 ]; then
    ok "a guest that obeys the button ends the launch within seconds, not when the grace is up"
  else bad "obeyed the button at 1s with a grace of 60: rc $(cat $L/rc), $(( SECONDS - t0 ))s"; cat $L/out >&2; fi
  ! grep -q "still running" $L/out && ! grep -q '"quit"' $L/qmp \
    && ok "...with no claim that it was still running, and no quit sent" || { bad "a stale stop: $(cat $L/qmp)"; cat $L/out >&2; }
  [ "$(cat $TMPDIR/callerlock.state)" = free ] \
    && ok "...and nothing the watcher started holds its caller's descriptors" \
    || bad "the lock the caller held is still held when the launcher has returned"

  # The launcher ends the watcher while its stop has been started but is not
  # yet a session of its own (a group kill finds nothing then): the stop must
  # go too, not run on and press the button of a VM that has gone. The VM is
  # released at 3s, the stop held until 12s.
  ( sleep 3; touch $TMPDIR/release-early-stop ) &
  t0=$SECONDS
  (
    exec 9>$TMPDIR/callerlock2; flock -n 9
    launch unborn VM_TIMEOUT=1 VM_TIMEOUT_GRACE=60 HOLD=$TMPDIR/release-early-stop SETSID_DELAY=12
    exec 9>&-
    if flock -n $TMPDIR/callerlock2 true; then echo free; else echo held; fi > $TMPDIR/callerlock2.state
  )
  wait
  L=$TMPDIR/unborn
  if [ $(( SECONDS - t0 )) -lt 9 ] && [ "$(cat $TMPDIR/callerlock2.state)" = free ] && [ ! -s $L/qmp ]; then
    ok "a stop not yet its own session is ended with the watcher: the launcher returns at once, the caller's lock free, no button pressed"
  else bad "stop ended late or left behind: $(( SECONDS - t0 ))s, lock $(cat $TMPDIR/callerlock2.state), qmp: $(cat $L/qmp 2>/dev/null)"; cat $L/out >&2; fi

  # The stop has a descendant that takes a second to end once told to, as a
  # sleep or a socket client might: the launcher must not return, and the
  # caller's lock must not be held, while it is still there.
  ( sleep 3; touch $TMPDIR/release-stubborn ) &
  (
    exec 9>$TMPDIR/callerlock3; flock -n 9
    launch stubborn VM_TIMEOUT=1 VM_TIMEOUT_GRACE=60 HOLD=$TMPDIR/release-stubborn SETSID_STUBBORN=1
    exec 9>&-
    if flock -n $TMPDIR/callerlock3 true; then echo free; else echo held; fi > $TMPDIR/callerlock3.state
  )
  wait
  [ "$(cat $TMPDIR/callerlock3.state)" = free ] \
    && ok "a descendant of the stop that is slow to end is gone when the launcher returns" \
    || bad "a descendant of the stop still held the caller's lock when the launcher returned"

  # a descendant of the stop that ignores TERM: told to end, it never does, and
  # it has the caller's descriptors; the launcher must kill it, and still return
  # within the bound.
  ( sleep 3; touch $TMPDIR/release-deaf ) &
  t0=$SECONDS
  (
    exec 9>$TMPDIR/callerlock4; flock -n 9
    launch deaf VM_TIMEOUT=1 VM_TIMEOUT_GRACE=60 HOLD=$TMPDIR/release-deaf SETSID_STUBBORN=ignore
    exec 9>&-
    if flock -n $TMPDIR/callerlock4 true; then echo free; else echo held; fi > $TMPDIR/callerlock4.state
  )
  wait
  [ "$(cat $TMPDIR/callerlock4.state)" = free ] \
    && ok "a descendant of the stop that ignores TERM is killed, and the caller's lock is free" \
    || bad "a descendant of the stop that ignores TERM still held the caller's lock when the launcher returned"
  [ $((SECONDS - t0)) -lt 12 ] \
    && ok "the launcher still returns promptly then" \
    || bad "the launcher took $((SECONDS - t0))s with a stop's descendant that ignores TERM"

  # --- a hangup ---------------------------------------------------------------------
  # The terminal hangs up while the watcher's stop is under way (one whose
  # descendant ignores TERM, as above). The stop is a session of its own, so
  # the hangup does not reach it, and it has the caller's descriptors: when
  # the launcher has returned, the caller's lock must be free and nothing of
  # the stop left (a zombie aside, which holds nothing). The launcher runs in
  # a process group of its own, as a terminal's job does; HUP goes to the
  # launcher alone, or to its whole group, as from a terminal that hangs up.
  live_in_group () { awk -v g="$1" '{ sub(/.*\) /, ""); if ($3 == g && $1 != "Z") f = 1 } END { exit !f }' /proc/[0-9]*/stat 2>/dev/null; }
  hangup () { # name, then launcher|group
    export LOG=$TMPDIR/$1; mkdir -p $LOG $TMPDIR/cwd
    (
      exec 9>$LOG.callerlock; flock -n 9
      rc=0; (cd $TMPDIR/cwd && exec env VM_TIMEOUT=1 VM_TIMEOUT_GRACE=60 HOLD=$LOG.release SETSID_STUBBORN=ignore setsid ${harness.launcher}/bin/microvm-run) </dev/null >$LOG/out 2>&1 || rc=$?
      exec 9>&-
      echo $rc > $LOG/rc
      if flock -n $LOG.callerlock true; then echo free; else echo held; fi > $LOG/callerlock
      if live_in_group "$(cat $LOG/stop-running 2>/dev/null)"; then echo left; else echo gone; fi > $LOG/stop
    ) &
    for _ in $(seq 1 100); do [ -s $LOG/stop-running ] && break; sleep 0.1; done
    pid=$(jq -r .pid $LOG/instance.json 2>/dev/null) || true
    if [ "$2" = group ]; then kill -HUP -- "-$pid" || true; else kill -HUP "$pid" || true; fi
    touch $LOG.release   # the stub QEMU, should the hangup not have ended it
    wait
  }
  for whom in launcher group; do
    t0=$SECONDS
    hangup hup-$whom $whom
    L=$TMPDIR/hup-$whom
    if [ ! -s $L/stop-running ]; then bad "hangup to the $whom: the watcher's stop never ran"; cat $L/out >&2
    elif [ "$(cat $L/callerlock)" = free ] && [ "$(cat $L/stop)" = gone ]; then
      ok "a hangup to the $whom while the watcher's stop runs: once the launcher has returned, the caller's lock is free and the stop gone"
    else bad "hangup to the $whom: when the launcher returned, the caller's lock was $(cat $L/callerlock), the stop $(cat $L/stop) (rc $(cat $L/rc))"; cat $L/out >&2; fi
    [ $((SECONDS - t0)) -lt 12 ] \
      && ok "...within the bound" \
      || bad "hangup to the $whom: the launcher took $((SECONDS - t0))s"
  done

  # --- the VM ends first ----------------------------------------------------------
  ( sleep 2; touch $TMPDIR/release ) &
  t0=$SECONDS
  launch early VM_TIMEOUT=1m HOLD=$TMPDIR/release
  L=$TMPDIR/early
  if [ "$(cat $L/rc)" = 0 ] && [ ! -s $L/qmp ] && [ $(( SECONDS - t0 )) -lt 15 ]; then
    ok "a VM that ends before the limit exits 0, promptly, with nothing sent over QMP"
  else bad "early end: rc $(cat $L/rc), $(( SECONDS - t0 ))s, qmp: $(cat $L/qmp 2>/dev/null)"; cat $L/out >&2; fi
  wait

  # The watcher naps on a sleep of its own, and both inherit what the
  # launcher's caller holds open (a lock it took before the launch, say): once
  # the launcher has returned, neither may still hold it.
  ( sleep 2; touch $TMPDIR/release2 ) &
  exec 8>$TMPDIR/callerlock
  flock -n 8
  launch early2 VM_TIMEOUT=1m HOLD=$TMPDIR/release2
  exec 8>&-
  if [ "$(cat $TMPDIR/early2/rc)" = 0 ] && flock -n $TMPDIR/callerlock true; then
    ok "when the launcher returns, the watcher no longer holds its caller's descriptors"
  else bad "the lock its caller held is still held when the launcher has returned (rc $(cat $TMPDIR/early2/rc))"; fi
  wait

  launch none HOLD=$TMPDIR/release
  [ "$(cat $TMPDIR/none/rc)" = 0 ] && [ "$(jq .timeout $TMPDIR/none/instance.json)" = null ] && ! grep -q 'wall-clock' $TMPDIR/none/out \
    && ok "without VM_TIMEOUT there is no limit, and none is shown" || bad "no-timeout launch: rc $(cat $TMPDIR/none/rc)"

  # --- the launcher killed outright -------------------------------------------------
  launch killed VM_TIMEOUT=3 VM_TIMEOUT_GRACE=5 HOLD=$NEVER &
  for _ in $(seq 1 100); do [ -s $TMPDIR/killed/instance.json ] && break; sleep 0.1; done
  kill -9 "$(jq -r .pid $TMPDIR/killed/instance.json)"
  for _ in $(seq 1 150); do [ -e $TMPDIR/killed/powered-off ] && break; sleep 0.1; done
  [ -e $TMPDIR/killed/powered-off ] && grep -q system_powerdown $TMPDIR/killed/qmp \
    && ok "with the launcher killed outright, the limit still powers the VM off" || bad "the VM outlived its limit once the launcher was killed"
  wait

  # --- values ------------------------------------------------------------------------
  launch bad VM_TIMEOUT=1x
  if [ "$(cat $TMPDIR/bad/rc)" != 0 ] && grep -q "VM_TIMEOUT must be seconds" $TMPDIR/bad/out && [ -z "$(find $TMPDIR/bad -name '*.args')" ]; then
    ok "VM_TIMEOUT=1x is refused before any daemon"
  else bad "VM_TIMEOUT=1x: rc $(cat $TMPDIR/bad/rc)"; cat $TMPDIR/bad/out >&2; fi
  launch zeros VM_TIMEOUT=010 VM_TIMEOUT_GRACE=2m HOLD=$TMPDIR/release
  [ "$(jq -c .timeout $TMPDIR/zeros/instance.json)" = '{"seconds":10,"graceSeconds":120}' ] \
    && ok "010 is ten seconds, 2m is 120" || bad "parsed as $(jq -c .timeout $TMPDIR/zeros/instance.json)"

  # --- the capture's cap (EGRESS_PCAP_MAX), a watcher too ---------------------------
  # Past the cap the capture is taken off the netdev over QMP, the VM goes on,
  # and the report says traffic after it is missing. Under it, nothing is sent.
  launch cap EGRESS_POLICY=monitor EGRESS_PCAP_MAX=1 HOLD=$TMPDIR/cap-release &
  for _ in $(seq 1 100); do [ -e $TMPDIR/cap/started ] && break; sleep 0.1; done
  pcap=$(grep -o "file=[^,']*\.pcap" $TMPDIR/cap/qemu.sh | head -1); pcap=''${pcap#file=}
  head -c 2097152 /dev/zero > "$pcap"
  # The watcher's word, which comes after the reply: the request is logged
  # before it, and releasing then could end the watcher in between.
  for _ in $(seq 1 150); do grep -q "EGRESS_PCAP_MAX: the capture has reached" $TMPDIR/cap/out 2>/dev/null && break; sleep 0.1; done
  touch $TMPDIR/cap-release; wait
  if grep -qF '{"execute":"object-del","arguments":{"id":"egress-dump"}}' $TMPDIR/cap/qmp \
     && grep -q "EGRESS_PCAP_MAX: the capture has reached 1 MiB and stops here" $TMPDIR/cap/out \
     && grep -q "the capture reached EGRESS_PCAP_MAX=1 MiB and was stopped there" $TMPDIR/cap/out \
     && [ ! -e $TMPDIR/cap/powered-off ]; then
    ok "past EGRESS_PCAP_MAX the capture is taken off over QMP, the VM goes on, and the report says so"
  else bad "capture cap: qmp: $(cat $TMPDIR/cap/qmp 2>/dev/null)"; cat $TMPDIR/cap/out >&2; fi
  # Under a runtime dir with a colon, which socat's address syntax would
  # read as its own.
  mkdir -p "$TMPDIR/r:t"
  launch gone EGRESS_POLICY=monitor EGRESS_PCAP_MAX=1 QMP_OBJECT_GONE=1 XDG_RUNTIME_DIR="$TMPDIR/r:t" HOLD=$TMPDIR/gone-release &
  for _ in $(seq 1 100); do [ -e $TMPDIR/gone/started ] && break; sleep 0.1; done
  [ -e $TMPDIR/gone/started ] || { wait; bad "under r:t the launch did not start: rc $(cat $TMPDIR/gone/rc 2>/dev/null)"; cat $TMPDIR/gone/out >&2; exit 1; }
  pcap=$(grep -o "file=[^,']*\.pcap" $TMPDIR/gone/qemu.sh | head -1); pcap=''${pcap#file=}
  head -c 2097152 /dev/zero > "$pcap"
  for _ in $(seq 1 150); do grep -q "EGRESS_PCAP_MAX: the capture has reached" $TMPDIR/gone/out 2>/dev/null && break; sleep 0.1; done
  touch $TMPDIR/gone-release; wait
  if [ "$(grep -c object-del $TMPDIR/gone/qmp)" = 1 ] \
     && grep -q "the capture reached EGRESS_PCAP_MAX=1 MiB and was stopped there" $TMPDIR/gone/out; then
    ok "...and a capture QMP no longer finds counts as taken off, once, with the report saying so (QMP under a path with a colon)"
  else bad "capture gone: qmp: $(cat $TMPDIR/gone/qmp 2>/dev/null)"; cat $TMPDIR/gone/out >&2; fi
  # Under the cap through looks of the watcher's that began after the write,
  # then past it. The watcher sleeps five seconds after each look (the only
  # `sleep 5` running here): one that was not there when the file was
  # written is a look at it, done. Two of them, and nothing sent.
  sleeps () { # a process may be gone by the time it is read
    for p in /proc/[0-9]*; do
      if [ "$({ tr '\0' ' ' < "$p/cmdline"; } 2>/dev/null)" = "sleep 5 " ]; then echo "''${p#/proc/}"; fi
    done; }
  launch uncapped EGRESS_POLICY=monitor EGRESS_PCAP_MAX=1 HOLD=$TMPDIR/uncapped-release &
  for _ in $(seq 1 100); do [ -e $TMPDIR/uncapped/started ] && break; sleep 0.1; done
  pcap=$(grep -o "file=[^,']*\.pcap" $TMPDIR/uncapped/qemu.sh | head -1); pcap=''${pcap#file=}
  head -c 524288 /dev/zero > "$pcap"
  before=" $(sleeps | tr '\n' ' ')" looks=0
  for _ in $(seq 1 150); do
    for p in $(sleeps); do case "$before" in *" $p "*) ;; *) looks=$((looks + 1)); before="$before$p " ;; esac; done
    [ "$looks" -ge 2 ] && break; sleep 0.1
  done
  under_qmp=$(grep -c object-del $TMPDIR/uncapped/qmp 2>/dev/null || true)
  under_out=$(grep -c "the capture has reached" $TMPDIR/uncapped/out || true)
  head -c 2097152 /dev/zero > "$pcap"
  for _ in $(seq 1 150); do grep -q "EGRESS_PCAP_MAX: the capture has reached" $TMPDIR/uncapped/out 2>/dev/null && break; sleep 0.1; done
  touch $TMPDIR/uncapped-release; wait
  if [ "$looks" -ge 2 ] && [ "''${under_qmp:-0}" = 0 ] && [ "$under_out" = 0 ] && grep -q "EGRESS_PCAP_MAX: the capture has reached" $TMPDIR/uncapped/out; then
    ok "...and under it, through two of the watcher's looks at the file, nothing is sent and nothing said"
  else bad "under the cap: $looks look(s), object-del $under_qmp, said $under_out; qmp: $(cat $TMPDIR/uncapped/qmp 2>/dev/null)"; fi

  [ "$fail" -eq 0 ] || exit 1
  touch $out
''
