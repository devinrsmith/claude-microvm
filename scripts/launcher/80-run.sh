        # --- Wall-clock limit (VM_TIMEOUT) ---
        # A watcher started with the VM, not a timer the launcher sleeps on: it
        # holds the limit even if the launcher itself is killed outright, as
        # long as QEMU runs. It stops as microvm-stop does — the power button,
        # then quit after the grace — and leaves timed-out in the instance dir
        # for the exit status. It closes its copies of the launch's locks, so
        # they say when the VM has gone, and it then ends at once: it never
        # keeps the scope, and with it the daemons, alive.
        _TIMEOUT_PID=""
        if [ "$_TIMEOUT_S" -gt 0 ]; then
          (
            trap - EXIT
            exec {_INSTANCE_LOCK_FD}>&-
            if [ -n "${_EPHEMERAL_LOCK_FD:-}" ]; then exec {_EPHEMERAL_LOCK_FD}<&-; fi
            _started=$SECONDS
            # Ended by the launcher once QEMU has gone, and what it started
            # with it: the nap, and a stop under way. Those would otherwise
            # hold what the launcher's caller holds open (a lock, say) after
            # the launcher had returned. They are found in the job table, not
            # by a pid kept in a variable, which a signal could beat to it. A
            # stop is a session of its own, so that ending it ends what it
            # sleeps and connects with too: the process first, so that it
            # starts nothing more, then its group, which exists only once
            # setsid has run. A stop is waited for, not run in the
            # foreground: a trap does not run until a foreground command has,
            # and that one waits for the launcher's lock, which is released
            # only after the launcher has ended this watcher.
            # The trap then waits for the group to be empty, since a wait is
            # only for the stop's own process and what it started may take a
            # moment to end (bounded: it is polled for two seconds at most, in all,
            # and what is still there then is killed, since it holds the caller's
            # descriptors).
            # The launcher runs under set -e, which holds in a trap: each kill
            # may find nothing (a nap has no group of its own), and must not
            # end the trap before it has waited.
            # The same on a hangup, which reaches this watcher with the rest
            # of the terminal's process group, but not the stop, a session of
            # its own: without it the watcher would die at once and leave
            # the stop running, with the caller's descriptors. The launcher
            # then tells it to end as well; that is ignored once the trap has
            # begun, since a second run would find the jobs the first has
            # waited for gone, and exit before what is left of their groups.
            trap 'trap "" TERM HUP
                  _js="$(jobs -p)"
                  for _j in $_js; do kill "$_j" 2>/dev/null || true; kill -- "-$_j" 2>/dev/null || true; done
                  wait
                  _n=0
                  for _j in $_js; do
                    while kill -0 -- "-$_j" 2>/dev/null && [ "$_n" -lt 40 ]; do sleep 0.05; _n=$((_n + 1)); done
                    kill -0 -- "-$_j" 2>/dev/null && kill -KILL -- "-$_j" 2>/dev/null || true
                  done
                  exit 0' TERM HUP
            _stop_vm () { # microvm-stop's options
              @av:util-linux@/bin/setsid @av:microvmStop@/bin/microvm-stop "$@" "$INSTANCE_DIR" >/dev/null 2>&1 &
              wait "$!"
            }
            while :; do
              [ -e "$INSTANCE_DIR/lock" ] || exit 0
              if @av:util-linux@/bin/flock -n "$INSTANCE_DIR/lock" true 2>/dev/null; then exit 0; fi
              if [ $(( SECONDS - _started )) -ge "$_TIMEOUT_S" ]; then
                : > "$INSTANCE_DIR/timed-out"
                echo "VM_TIMEOUT: $VM_TIMEOUT is up — pressing the VM's power button" >&2
                if ! _stop_vm --timeout "$_GRACE_S"; then
                  echo "VM_TIMEOUT: still running $VM_TIMEOUT_GRACE later — stopping QEMU" >&2
                  _stop_vm --force --timeout 30 || true
                fi
                exit 0
              fi
              sleep 1 &
              wait "$!" || true
            done
          ) </dev/null &
          _TIMEOUT_PID=$!
        fi

        # --- The capture's cap (EGRESS_PCAP_MAX, monitor and alert) ---
        # The capture grows with the guest's traffic for as long as the
        # launch runs, on the host's disk. A watcher started with the VM looks
        # at its size every five seconds, and once it has reached the cap
        # takes the capture off the netdev (QMP object-del, which closes the
        # file whole): the VM goes on, the capture holds what came before, and
        # capture-capped in the instance dir tells the report to say so. A
        # QMP that does not answer is tried again at the next look; one that
        # says the capture is not there any more answers an earlier try
        # whose reply was lost.
        _CAPTURE_PID=""
        if [ "$EGRESS_POLICY" = monitor ] || [ "$EGRESS_POLICY" = alert ]; then
          (
            trap - EXIT
            exec {_INSTANCE_LOCK_FD}>&-
            if [ -n "${_EPHEMERAL_LOCK_FD:-}" ]; then exec {_EPHEMERAL_LOCK_FD}<&-; fi
            trap 'trap "" TERM HUP; for _j in $(jobs -p); do kill "$_j" 2>/dev/null || true; done; wait; exit 0' TERM HUP
            _max=$((10#$EGRESS_PCAP_MAX * 1048576))
            # socat reads its own syntax in an address (a : separates
            # parameters, ! and brackets mean more), so the path is escaped
            # for it: a backslash before anything but [[:alnum:]/._-].
            _qmp_addr="UNIX-CONNECT:$(printf '%s' "$QMP_SOCK" | @av:gnused@/bin/sed -e 's/[^[:alnum:]/._-]/\\&/g')"
            while :; do
              [ -e "$INSTANCE_DIR/lock" ] || exit 0
              if @av:util-linux@/bin/flock -n "$INSTANCE_DIR/lock" true 2>/dev/null; then exit 0; fi
              _sz="$(stat -c %s -- "$EGRESS_PCAP" 2>/dev/null || echo 0)"
              if [ "$_sz" -ge "$_max" ]; then
                _r="$(printf '%s\n' '{"execute":"qmp_capabilities"}' '{"execute":"object-del","arguments":{"id":"egress-dump"}}' \
                      | @av:socat@/bin/socat -t 2 - "$_qmp_addr" 2>/dev/null &
                      wait "$!")" || _r=""
                if [ "$(grep -c '"return"' <<< "$_r")" -ge 2 ] || grep -qF "'egress-dump' not found" <<< "$_r"; then
                  echo "$_sz" > "$INSTANCE_DIR/capture-capped"
                  echo "EGRESS_PCAP_MAX: the capture has reached $EGRESS_PCAP_MAX MiB and stops here; the VM goes on" >&2
                  exit 0
                fi
              fi
              sleep 5 &
              wait "$!" || true
            done
          ) </dev/null &
          _CAPTURE_PID=$!
        fi

        # --- The terminal's size, for the guest's console ---
        # QEMU's virtconsole tells the guest no size (cols and rows are 0, and
        # stay 0), so the console keeps the one its login asked the terminal
        # for at boot: after a resize the agent still lays out for the old
        # width, which mangles the screen and breaks lines copied off it. A
        # watcher sends "rows cols" over a virtio-serial port of its own,
        # org.agentvm.winsize (modules/console.nix applies it), once now and
        # again on every SIGWINCH, which the terminal sends to this launch's
        # process group. Host to guest only: the guest's side of the port
        # goes to /dev/null, so nothing it writes there is read or can fill a
        # pipe. Only with a terminal on stdin and stdout, which is what the
        # console is; without one there is no size to send. Like the
        # VM_TIMEOUT watcher, it closes its copies of the launch's locks and
        # ends once they are free, so a launcher killed outright leaves it
        # running no longer than the VM.
        _WINSIZE_PID=""
        # The port goes in beside the console; should microvm.nix ever emit it
        # differently, the guest keeps its boot-time size, and says nothing
        # worse than that.
        if [ -t 0 ] && [ -t 1 ] && ! grep -qF -- "-device 'virtconsole,chardev=stdio'" @av:runner@/bin/microvm-run; then
          echo "warning: the QEMU command line has no console to put the size channel beside; the guest keeps the terminal size it booted with" >&2
        elif [ -t 0 ] && [ -t 1 ]; then
          _WINSIZE="$INSTANCE_DIR/winsize"
          mkfifo -m 600 "$_WINSIZE.in"
          ln -s /dev/null "$_WINSIZE.out"
          _SED_ARGS+=(
            -e "s|-device 'virtconsole,chardev=stdio'|& -chardev 'pipe,id=winsize,path=$(_sed_rep "$_WINSIZE")' -device 'virtserialport,chardev=winsize,name=org.agentvm.winsize'|"
          )
          exec {_TTY_FD}<&0
          (
            trap - EXIT
            exec {_INSTANCE_LOCK_FD}>&-
            if [ -n "${_EPHEMERAL_LOCK_FD:-}" ]; then exec {_EPHEMERAL_LOCK_FD}<&-; fi
            # Read-write, so the open never waits for QEMU to open the other
            # end; what is written before it does waits in the pipe.
            exec {_WINSIZE_FD}<>"$_WINSIZE.in"
            _sent=""
            _send_size() {
              local size
              size="$(@av:coreutils@/bin/stty size <&"$_TTY_FD" 2>/dev/null)" || return 0
              # A terminal that has no size yet says "0 0": nothing to send.
              case "$size" in *[!0-9\ ]*|"0 "*|*" 0"|"") return 0 ;; esac
              [ "$size" != "$_sent" ] || return 0
              _sent="$size"
              printf '%s\n' "$size" >&"$_WINSIZE_FD" 2>/dev/null || true
            }
            trap _send_size WINCH
            # Ended by the launcher once QEMU has gone, and the nap with it:
            # it inherited whatever the launcher's caller holds open (a lock,
            # say), which it would keep for up to a second after the launcher
            # had returned. The same on a hangup.
            trap 'for _j in $(jobs -p); do kill "$_j" 2>/dev/null || true; done; wait; exit 0' TERM HUP
            _send_size
            while :; do
              [ -e "$INSTANCE_DIR/lock" ] || exit 0
              if @av:util-linux@/bin/flock -n "$INSTANCE_DIR/lock" true 2>/dev/null; then exit 0; fi
              # A wait, not a plain sleep, so a SIGWINCH is handled at once;
              # the sleep keeps neither the pipe nor the terminal open.
              sleep 1 {_WINSIZE_FD}>&- {_TTY_FD}<&- &
              # A SIGWINCH ends the wait with the sleep still running; it is
              # still in the job table, so the trap above ends it with the rest.
              wait "$!" || true
            done
          ) </dev/null &
          _WINSIZE_PID=$!
          exec {_TTY_FD}<&-
        fi

        # Held by QEMU alone (taken after the watcher above has forked, and
        # nothing else starts from here on), so the cleanup trap can tell when
        # QEMU has gone without letting go of the instance lock early.
        exec {_QEMU_LOCK_FD}>"$INSTANCE_DIR/qemu.lock"
        @av:util-linux@/bin/flock -n "$_QEMU_LOCK_FD"

        # Run QEMU with corrected paths. Under umask 077: the runner makes the
        # CRI and store images, which hold container layers and the guest's
        # writable store, and QEMU its sockets; the reports after it are
        # the user's alone too.
        _VM_RC=0
        umask 077
        bash <(@av:gnused@/bin/sed "${_SED_ARGS[@]}" @av:runner@/bin/microvm-run) || _VM_RC=$?
        exec {_QEMU_LOCK_FD}>&-
        _QEMU_LOCK_FD=""
        _term_reset
        _end_watchers
        # 124, as timeout(1) exits, so a caller can tell a run cut short
        # from one that ended on its own. Only the VM_TIMEOUT watcher leaves
        # timed-out.
        if [ -e "$INSTANCE_DIR/timed-out" ]; then
          echo "VM_TIMEOUT: the VM was stopped after $VM_TIMEOUT" >&2
          _VM_RC=124
        fi

        case "$EGRESS_POLICY" in
          monitor|alert)
            if [ -n "$EGRESS_UNIT" ]; then
              @av:systemd@/bin/systemctl --user stop "$EGRESS_UNIT" 2>/dev/null || true
              EGRESS_UNIT=""
            fi
            _EGRESS_REPORT="$EGRESS_DIR/session-$_EGRESS_STAMP.report.txt"
            _EGRESS_RC=0
            @av:egressReport@/bin/egress-report summarize "$EGRESS_PCAP" \
              ${_EGRESS_ALLOWLIST_FILE:+--allowlist} ${_EGRESS_ALLOWLIST_FILE:+"$_EGRESS_ALLOWLIST_FILE"} \
              > "$_EGRESS_REPORT" 2>&1 || _EGRESS_RC=$?
            if [ -f "$INSTANCE_DIR/capture-capped" ]; then
              echo "note: the capture reached EGRESS_PCAP_MAX=$EGRESS_PCAP_MAX MiB and was stopped there: traffic after that is not in this report" >> "$_EGRESS_REPORT"
            fi
            ln -sfn "$(basename "$_EGRESS_REPORT")" "$EGRESS_DIR/latest.report.txt"
            echo
            cat "$_EGRESS_REPORT"
            echo "egress report saved: $_EGRESS_REPORT"
            if [ "$_EGRESS_RC" -eq 2 ]; then
              echo "egress alert: destinations outside the allowlist — see the violations section above"
            elif [ "$_EGRESS_RC" -ne 0 ]; then
              echo "warning: egress report failed (exit $_EGRESS_RC) — see $_EGRESS_REPORT" >&2
            fi
            if [ "${EGRESS_KEEP_PCAP:-0}" = 1 ]; then
              echo "egress capture kept: $EGRESS_PCAP"
            fi
            # cleanup() removes the capture (unless EGRESS_KEEP_PCAP is set):
            # the summary is the artifact that persists, not the raw traffic.
            ;;
          shadow|enforce)
            if [ -n "$EGRESS_UNIT" ]; then
              @av:systemd@/bin/systemctl --user stop "$EGRESS_UNIT" 2>/dev/null || true
              EGRESS_UNIT=""
            fi
            _allow=$(grep -c '"decision":"allow"' "$EGRESS_AUDIT" 2>/dev/null) || _allow=0
            _deny=$(grep -c '"decision":"deny"' "$EGRESS_AUDIT" 2>/dev/null) || _deny=0
            _would=$(grep -c '"decision":"would_deny"' "$EGRESS_AUDIT" 2>/dev/null) || _would=0
            _over=$(grep -c '"decision":"over_budget"' "$EGRESS_AUDIT" 2>/dev/null) || _over=0
            # microvm-policy v0.8.0+: the host's own addresses, refused in both modes.
            _hostlocal=$(grep -c '"decision":"host_local"' "$EGRESS_AUDIT" 2>/dev/null) || _hostlocal=0
            # microvm-policy v0.10.0+: past auditLogMaxBytes the proxy stops
            # logging decisions and writes one audit_log_capped line; its
            # usage file says how many it counted without logging. The counts
            # above are then of the logged ones only.
            _capped=false _unlogged=0
            if [ -n "$EGRESS_USAGE" ] && [ -f "$EGRESS_USAGE" ]; then
              _unlogged=$(@av:jq@/bin/jq -r '.audit.dropped // 0' "$EGRESS_USAGE" 2>/dev/null) || _unlogged=0
              [[ "$_unlogged" =~ ^[0-9]+$ ]] || _unlogged=0
              if [ "$(@av:jq@/bin/jq -r '.audit.capped // false' "$EGRESS_USAGE" 2>/dev/null)" = true ]; then _capped=true; fi
            fi
            if grep -q '"msg":"audit_log_capped"' "$EGRESS_AUDIT" 2>/dev/null; then _capped=true; fi
            _over_s=""
            if [ "$_over" -gt 0 ]; then _over_s=", $_over over budget"; fi
            if [ "$_hostlocal" -gt 0 ]; then _over_s="$_over_s, $_hostlocal to the host's own addresses (refused)"; fi
            # Of the denied (would-deny in shadow), those to a closed tunnel's
            # host: Claude Code's direct calls to api.anthropic.com, expected.
            _closed=$(@av:jq@/bin/jq -s --argjson h "$_EGRESS_CLOSED_HOSTS" \
              '[.[] | select((.decision == "deny" or .decision == "would_deny") and .kind != "api" and ((.host // "") as $x | $h | index($x)))] | length' \
              "$EGRESS_AUDIT" 2>/dev/null) || _closed=0
            _closed_s=""
            if [ "$_closed" -gt 0 ] && [ "$EGRESS_POLICY" = shadow ]; then
              _closed_s=" ($_closed to a closed endpoint tunnel, which enforce would refuse)"
            elif [ "$_closed" -gt 0 ]; then
              _closed_s=" ($_closed to a closed endpoint tunnel, expected)"
            fi
            echo
            echo "egress ($EGRESS_POLICY): $_allow allowed, $_deny denied, $_would would-deny$_closed_s$_over_s"
            if [ "$_capped" = true ]; then
              echo "  the audit log reached its cap: these are the decisions it holds; $_unlogged more were counted, not logged"
            fi
            # What the model API cost, per endpoint that saw any traffic.
            if [ -f "$EGRESS_USAGE" ]; then
              @av:jq@/bin/jq -r '.endpoints[] | select(.requests > 0 or .refused > 0)
                | "api \(.prefix): \(.requests) requests"
                  + (if .tokens then ", \(.tokens | add) tokens" else "" end)
                  + (if .refused > 0 then ", \(.refused) refused" else "" end)
                  + (if (.unknownUsage // 0) > 0 then ", \(.unknownUsage) of unknown cost" else "" end)
                  + (if .exhausted then " — budget spent" else "" end)' "$EGRESS_USAGE" 2>/dev/null || true
            fi
            if [ "$_over" -gt 0 ]; then
              echo "  $_over request(s) refused under the API budget (API_BUDGET_REQUESTS / API_BUDGET_TOKENS): $EGRESS_USAGE"
            fi
            if [ "$_would" -gt 0 ]; then
              echo "  shadow found traffic enforce would block — the hosts are in the audit log:"
              echo "  grep would_deny '$EGRESS_AUDIT'"
            fi
            if [ "$_deny" -gt 0 ]; then
              echo "  denied hosts and the way to allow them: grep '\"decision\":\"deny\"' '$EGRESS_AUDIT'"
            fi
            echo "egress audit log saved: $EGRESS_AUDIT"
            # For a launch that keeps a record, the run judged: did anything
            # but the model API leave, or try to? Evidence only — the exit
            # status stays the VM's; whoever reads the record decides. Not
            # for every session: the built-in allowlists exist to be used.
            # Kept as a file beside the log it judges, and read from there into
            # the record: its details grow with every distinct destination
            # tried, past what one command-line argument may hold.
            if [ -n "$_RECORD" ]; then
              _VERDICT_FILE="$EGRESS_DIR/session-$_EGRESS_STAMP.verdict.txt"
              _VERDICT_RC=0
              @av:egressReport@/bin/egress-report verdict "$EGRESS_AUDIT" > "$_VERDICT_FILE" 2>&1 || _VERDICT_RC=$?
              case "$_VERDICT_RC" in
                0) _VERDICT_OUTCOME=clean ;;
                2) _VERDICT_OUTCOME=not-clean ;;
                65) _VERDICT_OUTCOME=invalid ;;
                66) _VERDICT_OUTCOME=missing ;;
                *) _VERDICT_OUTCOME=error ;;
              esac
              if [ -f "$_VERDICT_FILE" ] && [ -r "$_VERDICT_FILE" ]; then
                ln -sfn "$(basename "$_VERDICT_FILE")" "$EGRESS_DIR/latest.verdict.txt"
                head -n 1 "$_VERDICT_FILE"
              else
                _VERDICT_FILE=""
              fi
            fi
            ;;
        esac
        # The record, completed: how the launch ended. A record whose `ended`
        # is still null is one whose launcher never got here — killed.
        # Failing to, the launch says so and does not exit 0 — but a VM status
        # that is already non-zero (124, say) is the one it keeps.
        if [ -n "$_RECORD" ]; then
          _ENDED_JSON="$(@av:jq@/bin/jq -c \
            --arg at "$(date -u +%Y-%m-%dT%H:%M:%SZ)" --argjson status "$_VM_RC" \
            --argjson timedOut "$([ -e "$INSTANCE_DIR/timed-out" ] && echo true || echo false)" \
            --argjson allowed "${_allow:-null}" --argjson denied "${_deny:-null}" --argjson wouldDeny "${_would:-null}" \
            --argjson overBudget "${_over:-null}" --argjson hostLocal "${_hostlocal:-null}" \
            --argjson complete "$([ "${_capped:-false}" = true ] && echo false || echo true)" --argjson unlogged "${_unlogged:-0}" \
            --rawfile apiUsage "$(if [ -n "$EGRESS_USAGE" ] && [ -f "$EGRESS_USAGE" ]; then echo "$EGRESS_USAGE"; else echo /dev/null; fi)" \
            --arg verdictOutcome "${_VERDICT_OUTCOME:-}" --rawfile verdict "${_VERDICT_FILE:-/dev/null}" \
            '.ended = {at: $at, exitStatus: $status, timedOut: $timedOut,
                       egressDecisions: (if $allowed == null then null else {allow: $allowed, deny: $denied, wouldDeny: $wouldDeny, overBudget: $overBudget, hostLocal: $hostLocal, complete: $complete, unlogged: $unlogged} end),
                       apiUsage: (($apiUsage | fromjson? | .endpoints) // null),
                       egressVerdict: (if $verdictOutcome == "" then null
                                       else ($verdict | split("\n")) as $l
                                            | {outcome: $verdictOutcome, summary: $l[0], details: ($l[1:] | map(select(. != "") | sub("^ +"; "")))} end)}' \
            <<< "$_RECORD_JSON")" || _ENDED_JSON=""
          if ! _record_write "$_ENDED_JSON"; then
            echo "warning: could not complete LAUNCH_RECORD=$LAUNCH_RECORD; it still says ended: null" >&2
            [ "$_VM_RC" -ne 0 ] || _VM_RC=1
          fi
        fi
        exit "$_VM_RC"
