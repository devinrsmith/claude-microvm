        # --- Agent home share (virtiofsd) ---
        DATA_HOME="${XDG_DATA_HOME:-$HOME/.local/share}"
        # The project's own agent home, which a launch uses unless it is
        # ephemeral or AGENT_HOME says otherwise. The default is per project:
        # <name>-<hash of WORK>, the hash keeping apart two directories that
        # share a basename (or its first 12 characters). A name that was given
        # is a handle someone chose, and is the key by itself: launches with
        # the same MICROVM_NAME share an agent home, whatever their WORK_DIR —
        # and with it everything derived from its path below (-cri, -store,
        # -egress). A name gets a directory of its own, by-name/<name>/, with
        # the home in it: its siblings (home-egress, home-cri, home-store) are
        # then names no other name can produce. Beside the home in the data
        # dir they could be another name's home (a launch named review-cri
        # would take review's container storage as its agent home), and
        # by-name is no default home's name, which end in 12 hex digits. An
        # ephemeral launch does not use it, but its egress logs still go
        # beside it (EGRESS_DIR below): they are the record of what the
        # launch did, and outlive it on purpose.
        if [ -n "${MICROVM_NAME:-}" ]; then
          PROJECT_HOME="$DATA_HOME/@av:dataDirName@/by-name/$NAME/home"
        else
          WORK_HASH="$(echo -n "$WORK" | sha256sum | cut -c1-12)"
          PROJECT_HOME="$DATA_HOME/@av:dataDirName@/$NAME-$WORK_HASH"
        fi
        if [ "$AGENT_HOME_MODE" = ephemeral ]; then
          # On disk, not in the runtime dir: an agent home holds caches that
          # run to gigabytes. Named by the launch ID, like the instance dir,
          # and holding what would otherwise be agent home's siblings — the
          # CRI and store images — so that nothing of the launch outlives it
          # but its egress logs. A container image cache kept across launches
          # would carry state from one into the next.
          _EPHEMERAL_ROOT="$DATA_HOME/@av:dataDirName@/.ephemeral"
          mkdir -p "$_EPHEMERAL_ROOT"
          chmod 700 "$_EPHEMERAL_ROOT"
          # Each home is locked by its own directory, held — by this launcher
          # and, inherited, by QEMU — for as long as the launch runs. Not by
          # the instance lock: that is under XDG_RUNTIME_DIR, this under
          # XDG_DATA_HOME, and two launches sharing one need not share the
          # other. The dir is made under a name the sweep below ignores and
          # locked before it is renamed into place, so no sweep ever sees it
          # unlocked; the rename keeps the inode, and with it the lock.
          mkdir -m 700 "$_EPHEMERAL_ROOT/$ID.new"
          exec {_EPHEMERAL_LOCK_FD}<"$_EPHEMERAL_ROOT/$ID.new"
          @av:util-linux@/bin/flock -n "$_EPHEMERAL_LOCK_FD"
          mv -T "$_EPHEMERAL_ROOT/$ID.new" "$_EPHEMERAL_ROOT/$ID"
          AGENT_TEMP="$_EPHEMERAL_ROOT/$ID"
          # What a launcher killed outright left behind: a home whose lock can
          # be taken. It is removed while holding that lock, so a launch still
          # running is never touched. Symlinks are skipped and never followed
          # (-P): should XDG_DATA_HOME sit inside a share, a guest could plant
          # one here pointing anywhere.
          # A <id>.new is one killed before its rename; it is taken only once
          # it is ten minutes old, so a launch between its mkdir and its flock
          # never loses it.
          for _d in "$_EPHEMERAL_ROOT"/*; do
            _n="$(basename "$_d")"
            [[ "$_n" =~ ^[0-9a-f]{12}(\.new)?$ ]] && [ "${_n%.new}" != "$ID" ] || continue
            [ -d "$_d" ] && [ ! -L "$_d" ] || continue
            if [[ "$_n" == *.new ]] && [ -z "$(find "$_d" -maxdepth 0 -mmin +10)" ]; then continue; fi
            { exec {_fd}<"$_d"; } 2>/dev/null || continue
            if @av:util-linux@/bin/flock -n "$_fd"; then
              chmod -R -P u+w "$_d" 2>/dev/null || true
              rm -rf "$_d"
            fi
            exec {_fd}<&-
          done
          AGENT_HOME="$AGENT_TEMP/home"
        elif [ -z "${AGENT_HOME:-}" ]; then
          AGENT_HOME="$PROJECT_HOME"
        fi
        AGENT_DIR="$(realpath "$AGENT_HOME" 2>/dev/null || echo "$AGENT_HOME")"
        if [ ! -d "$AGENT_DIR" ]; then
          mkdir -p "$AGENT_DIR"
        fi
        # EGRESS_ENDPOINTS' key files against the agent home as it resolves,
        # now that it is chosen: a default home may be a symlink to somewhere
        # outside the data dir, which the check above does not reach.
        while IFS= read -r _cf; do
          case "$(realpath -m "$_cf")/" in "${AGENT_DIR%/}"/*)
            echo "error: EGRESS_ENDPOINTS: credential.file $_cf is inside the agent home $AGENT_DIR, in the guest's reach; keep it outside every share" >&2
            exit 1 ;;
          esac
        done < <(@av:jq@/bin/jq -r '.[].credential.file // empty' <<< "$_EGRESS_USER_EPS")

        # What this instance is, for anything that lists running VMs: read
        # this rather than parsing the directory name. `units` are the
        # systemd --user units this launch starts; the egress one exists only
        # for the policies that run something on the host (the alert follower,
        # the shadow/enforce proxy), and is null otherwise.
        _EGRESS_UNIT_NAME=""
        case "$EGRESS_POLICY" in alert|shadow|enforce) _EGRESS_UNIT_NAME="$UNIT_STEM-egress" ;; esac
        _NET_UNIT_NAME="" _NET_SOCK_NAME=""
        case "$EGRESS_POLICY" in open|monitor|alert) _NET_UNIT_NAME="$UNIT_STEM-net" _NET_SOCK_NAME="$NET_SOCK" ;; esac
        _CANARY_UNIT_NAME=""
        case "$EGRESS_POLICY" in open|monitor|alert)
          [ "$HOST_LOOPBACK" = 1 ] || _CANARY_UNIT_NAME="$UNIT_STEM-loopback-canary" ;;
        esac
        _SHARES_JSON="[]"
        for _i in "${!_SHARE_NAMES[@]}"; do
          _SHARES_JSON="$(@av:jq@/bin/jq -c \
            --arg name "${_SHARE_NAMES[$_i]}" --arg host "${_SHARE_HOST[$_i]}" --arg guest "${_SHARE_MP[$_i]}" \
            --argjson readOnly "$([ "${_SHARE_RO[$_i]}" = 1 ] && echo true || echo false)" \
            --arg socket "${_SHARE_SOCK[$_i]}" --arg unit "${_SHARE_UNIT[$_i]}" \
            '. + [{name: $name, host: $host, guest: $guest, readOnly: $readOnly, socket: $socket, unit: $unit}]' <<< "$_SHARES_JSON")"
        done
        @av:jq@/bin/jq -n \
          --argjson shares "$_SHARES_JSON" \
          --argjson timeout "$_TIMEOUT_S" --argjson timeoutGrace "$_GRACE_S" \
          --argjson pid "$$" --arg flavor @av:agentNameArg@ \
          --arg name "$NAME" --arg vmId "$VM_ID" --arg id "$ID" --arg started "$(date -u +%Y-%m-%dT%H:%M:%SZ)" \
          --arg work "$WORK" --arg agentHome "$AGENT_DIR" --arg agentHomeMode "$AGENT_HOME_MODE" --arg guest "$INSTANCE_GUEST" \
          --arg egressPolicy "$EGRESS_POLICY" --arg namespace "$NAMESPACE" --arg context "$CONTEXT" \
          --arg qmp "$QMP_SOCK" --arg workSock "$SOCK" --arg agentHomeSock "$AGENT_SOCK" --arg guestSock "$GUEST_SOCK" \
          --arg scopeUnit "$_MICROVM_SCOPE" --arg slice "$SLICE" \
          --arg workUnit "$UNIT" --arg agentHomeUnit "$AGENT_UNIT" --arg guestUnit "$GUEST_UNIT" --arg egressUnit "$_EGRESS_UNIT_NAME" \
          --arg netUnit "$_NET_UNIT_NAME" --arg netSock "$_NET_SOCK_NAME" --arg canaryUnit "$_CANARY_UNIT_NAME" \
          '{version: 1, pid: $pid, flavor: $flavor, name: $name, vmId: $vmId, id: $id, started: $started,
            work: $work, agentHome: $agentHome, agentHomeMode: $agentHomeMode, guest: $guest, guestMount: "/run/microvm",
            egressPolicy: $egressPolicy,
            shares: $shares,
            timeout: (if $timeout == 0 then null else {seconds: $timeout, graceSeconds: $timeoutGrace} end),
            context: (if $context == "" then null else $context end),
            namespace: (if $namespace == "" then null else $namespace end),
            sockets: ({qmp: $qmp, work: $workSock, agentHome: $agentHomeSock, guest: $guestSock}
                      + (if $netSock == "" then {} else {net: $netSock} end)),
            slice: $slice,
            units: {scope: (if $scopeUnit == "" then null else $scopeUnit end), work: $workUnit, agentHome: $agentHomeUnit, guest: $guestUnit,
                    egress: (if $egressUnit == "" then null else $egressUnit end),
                    net: (if $netUnit == "" then null else $netUnit end),
                    loopbackCanary: (if $canaryUnit == "" then null else $canaryUnit end)}}' \
          > "$INSTANCE_DIR/instance.json.new"
        # Read-only, against accidental edits, and put in place whole, so a
        # tool never reads half of it. It describes the launch; the tools here
        # take nothing from it that the layout already says (the QMP socket is
        # always qmp.sock), and refuse one whose id is not its dir's name.
        chmod 1400 "$INSTANCE_DIR/instance.json.new"
        mv "$INSTANCE_DIR/instance.json.new" "$INSTANCE_DIR/instance.json"

        # What this launch hands the guest — the env file, EXTRA_CA_CERTS, the
        # nix DB snapshot — goes to the instance dir's guest/, not agent home.
        # Agent home is shared by every launch on the project and writable from
        # the guest, so files there were overwritten by the next launch and
        # could be rewritten by any of them, while root services in the guest
        # act on all three. Earlier launchers left them here, the env file with
        # API keys in it; nothing reads them here any more.
        rm -rf "$AGENT_DIR/.microvm-env" "$AGENT_DIR/.microvm-ca-certs" "$AGENT_DIR/.microvm-nix-db.sqlite"

        # Every mode rewrites the QEMU command line's netdev — the unsealed
        # ones onto passt, the sealed ones into the seal — so the anchor must
        # exist. If microvm.nix ever changes the emitted netdev text, fail
        # loudly rather than silently launching unobserved, unsealed, or with
        # the host's loopback open — an unnoticed policy failure is exactly
        # the failure mode this feature exists to remove.
        if ! grep -qF -- "-netdev 'user,id=usernet'" @av:runner@/bin/microvm-run; then
          echo "error: EGRESS_POLICY=$EGRESS_POLICY could not hook the QEMU command line:" >&2
          echo "       the generated runner no longer contains \"-netdev 'user,id=usernet'\"." >&2
          echo "       Report this as a bug." >&2
          exit 1
        fi

        # --- Egress setup (EGRESS_POLICY != open) ---
        if [ "$EGRESS_POLICY" != "open" ]; then
          # Host-only sibling of the agent dir, like the CRI image: $AGENT_DIR
          # itself is exported into the guest, and the guest must not be able
          # to rewrite the record of its own traffic. Traffic metadata is
          # sensitive, so the directory is owner-only. An ephemeral agent home
          # goes with its launch, so its egress logs go beside the project's
          # own home instead, where every launch on the project keeps them.
          if [ "$AGENT_HOME_MODE" = ephemeral ]; then
            EGRESS_DIR="$PROJECT_HOME-egress"
          else
            EGRESS_DIR="$AGENT_DIR-egress"
          fi
          mkdir -p "$EGRESS_DIR"
          chmod 700 "$EGRESS_DIR"
          _EGRESS_STAMP="$(date +%Y%m%d-%H%M%S)-${ID%%-*}"

          case "$EGRESS_POLICY" in monitor|alert)
            EGRESS_PCAP="$EGRESS_DIR/session-$_EGRESS_STAMP.pcap"
            # Pre-create the capture so the alert follower's tail -F starts
            # at byte 0 deterministically; QEMU's O_TRUNC open of the empty
            # file is a no-op.
            : > "$EGRESS_PCAP"
            _EGRESS_PCAP_ESC=$(printf '%s' "$EGRESS_PCAP" | @av:gnused@/bin/sed -e 's/[\\&|]/\\&/g')
          ;; esac

          case "$EGRESS_POLICY" in alert|shadow|enforce)
            # Effective allowlist = the built-in lists (common + flavor), plus
            # an optional org/project file, plus per-session additions, minus
            # EGRESS_DENY — assembled into one file so every consumer (the live
            # matcher, the final report, the proxy) sees the same list. Each
            # line is tagged with its source first, so the session contract
            # can show where every rule comes from and what overrode it.
            _EGRESS_ALLOWLIST_FILE="$EGRESS_DIR/session-$_EGRESS_STAMP.allowlist"
            _EGRESS_RULES="$_EGRESS_ALLOWLIST_FILE.rules"
            # tests/egress-builtin.nix extracts the region between these
            # markers and runs it against the real proxy, so keep it
            # self-contained on EGRESS_BUILTIN, EGRESS_ALLOWLIST, EGRESS_ALLOW,
            # EGRESS_DENY, EGRESS_POLICY and the _EGRESS_* / _C_* variables.
            # BEGIN egress-allowlist
            _EGRESS_EP_HOSTS=@av:egressEndpointHostsArg@
            if [ -n "${_EGRESS_USER_HOSTS:-}" ]; then _EGRESS_EP_HOSTS="$_EGRESS_EP_HOSTS"$'\n'"$_EGRESS_USER_HOSTS"; fi
            {
              if [ "$EGRESS_BUILTIN" = 1 ]; then
              @av:allowlistSources@
              fi
              if [ -n "${EGRESS_ALLOWLIST:-}" ]; then
                if [ ! -f "$EGRESS_ALLOWLIST" ]; then
                  echo "error: EGRESS_ALLOWLIST=$EGRESS_ALLOWLIST is not a file" >&2
                  exit 1
                fi
                @av:gawk@/bin/awk -v l="EGRESS_ALLOWLIST · $(_tilde "$EGRESS_ALLOWLIST")" '{ print l "\t" $0 }' "$EGRESS_ALLOWLIST"
              fi
              if [ -n "${EGRESS_ALLOW:-}" ]; then
                printf '%s\n' "${EGRESS_ALLOW//,/ }" | tr ' ' '\n' | @av:gawk@/bin/awk '{ print "EGRESS_ALLOW\t" $0 }'
              fi
            } > "$_EGRESS_RULES.src"
            @av:gawk@/bin/awk -f @av:egressRulesAwk@ \
              -v deny="${EGRESS_DENY:-}" -v mode="$EGRESS_POLICY" -v builtin="$EGRESS_BUILTIN" -v endpoints="$_EGRESS_EP_HOSTS" \
              -v allowout="$_EGRESS_ALLOWLIST_FILE" -v contractout="$_EGRESS_RULES" \
              -v B="$_C_B" -v D="$_C_D" -v R="$_C_R" -v G="$_C_G" -v Y="$_C_Y" -v Z="$_C_0" \
              "$_EGRESS_RULES.src"
            rm -f "$_EGRESS_RULES.src"
            # END egress-allowlist
            # A closed endpoint takes its host out of the allowlist for
            # everything else (github.com: Nix fetches, git over ssh). Say so
            # where an allowlist entry covers that host, since the entry now
            # does nothing for it.
            if [ "$EGRESS_POLICY" = shadow ] || [ "$EGRESS_POLICY" = enforce ]; then
              while IFS=$'\t' read -r _n _h; do
                if @av:gawk@/bin/awk -v h="$_h" '
                    { sub(/#.*/, ""); gsub(/[ \t\r]/, ""); sub(/:[0-9]+$/, ""); sub(/^\*\./, "") }
                    $0 != "" && (h == $0 || substr(h, length(h) - length($0)) == "." $0) { f = 1; exit }
                    END { exit !f }' "$_EGRESS_ALLOWLIST_FILE"; then
                  echo "warning: EGRESS_ENDPOINTS: $_n: tunnel closed refuses every other connection to $_h (in enforce; shadow records them), which the allowlist grants (Nix fetches, git over ssh, …); \"tunnel\": \"open\" keeps them, bypassable" >&2
                fi
              done < <(@av:jq@/bin/jq -r '.[] | select(.tunnel == "closed") | [.name, .host] | @tsv' <<< "$_EGRESS_USER_EPS")
            fi
          ;; esac

          if [ "$EGRESS_POLICY" = "alert" ]; then
            EGRESS_ALERTS="$EGRESS_DIR/session-$_EGRESS_STAMP.alerts.log"
            : > "$EGRESS_ALERTS"
            # Stable name, because the session-stamped path printed at launch
            # scrolls away once the agent takes over the console.
            ln -sfn "$(basename "$EGRESS_ALERTS")" "$EGRESS_DIR/latest.alerts.log"
          fi

          case "$EGRESS_POLICY" in shadow|enforce)
            # The proxy is the only hole in the sealed netdev. It runs on the
            # host under the user's systemd, holds the API keys (passed by
            # name via --setenv, never on a command line), and writes one
            # JSONL line per decision.
            EGRESS_AUDIT="$EGRESS_DIR/session-$_EGRESS_STAMP.audit.jsonl"
            : > "$EGRESS_AUDIT"
            ln -sfn "$(basename "$EGRESS_AUDIT")" "$EGRESS_DIR/latest.audit.jsonl"
            _EGRESS_PORTFILE="$INSTANCE_DIR/egress.port"
            _EGRESS_PROXY_CFG="$INSTANCE_DIR/egress.json"
            # What the session spent on the model API, per endpoint, rewritten
            # by the proxy after every response; API_BUDGET_* caps it.
            EGRESS_USAGE="$EGRESS_DIR/session-$_EGRESS_STAMP.usage.json"
            ln -sfn "$(basename "$EGRESS_USAGE")" "$EGRESS_DIR/latest.usage.json"
            _EGRESS_USAGE_FILE="$EGRESS_USAGE"
            _EGRESS_BUDGET_REQUESTS="${API_BUDGET_REQUESTS:-}"
            _EGRESS_BUDGET_TOKENS="${API_BUDGET_TOKENS:-}"
            _EGRESS_PROXY_MODE="enforce"
            [ "$EGRESS_POLICY" = "shadow" ] && _EGRESS_PROXY_MODE="log"
            # tests/egress-config.nix extracts the region between these
            # markers and feeds the result to the real egress-proxy binary,
            # so keep it self-contained on the _EGRESS_* variables above and
            # the per-endpoint lines generated at eval time.
            # BEGIN egress-proxy-config
            _EGRESS_EPS=""
            @av:egressEndpointJson@
            # EGRESS_ENDPOINTS', normalised up front (_EGRESS_USER_EPS): no budget,
            # and the tunnel as given — closed unless the user opened it.
            _EGRESS_EP_USER="$(@av:jq@/bin/jq -r 'map({prefix: ("/" + .name), upstream: .origin, header, allowedPaths, tunnel}
                + (if .credential.env then {keyEnv: .credential.env} else {keyFile: .credential.file} end)
                + (if .authScheme then {authScheme} else {} end) + (if .authUser then {authUser} else {} end) | tojson) | join(",")' <<< "${_EGRESS_USER_EPS:-[]}")"
            if [ -n "$_EGRESS_EP_USER" ]; then _EGRESS_EPS="$_EGRESS_EPS,$_EGRESS_EP_USER"; fi
            cat > "$_EGRESS_PROXY_CFG" <<EOF
{"listen":"127.0.0.1:0","mode":"$_EGRESS_PROXY_MODE","allowlistFile":"$_EGRESS_ALLOWLIST_FILE","auditLog":"$EGRESS_AUDIT","portFile":"$_EGRESS_PORTFILE","usageFile":"$_EGRESS_USAGE_FILE","endpoints":[${_EGRESS_EPS#,}]}
EOF
            chmod 600 "$_EGRESS_PROXY_CFG"
            # END egress-proxy-config
            # The hosts whose tunnel is closed, for the exit summary: a refused
            # CONNECT there is the closed tunnel doing its job, not a host the
            # allowlist lacks.
            _EGRESS_CLOSED_HOSTS="$(@av:jq@/bin/jq -c '[.endpoints[] | select(.tunnel == "closed") | .upstream | sub("^https?://"; "") | sub("[:/].*$"; "")] | unique' "$_EGRESS_PROXY_CFG")"
            EGRESS_UNIT="$_EGRESS_UNIT_NAME"
            _EGRESS_SETENV=()
            @av:egressProxySetenv@
            while IFS= read -r _v; do _EGRESS_SETENV+=("--setenv=$_v"); done \
              < <(@av:jq@/bin/jq -r '.[].credential.env // empty' <<< "$_EGRESS_USER_EPS")
            @av:systemd@/bin/systemd-run --user --unit="$EGRESS_UNIT" --collect "${_UNIT_PROPS[@]}" "$(describe "egress proxy, EGRESS_POLICY=$EGRESS_POLICY")" \
              ${_EGRESS_SETENV[@]+"${_EGRESS_SETENV[@]}"} \
              -- @av:egressProxy@/bin/egress-proxy -config "$_EGRESS_PROXY_CFG"
            for _ in $(seq 1 50); do
              [ -s "$_EGRESS_PORTFILE" ] && break
              sleep 0.1
            done
            if [ ! -s "$_EGRESS_PORTFILE" ]; then
              echo "error: the egress proxy did not come up — see:" >&2
              echo "       journalctl --user -u $EGRESS_UNIT" >&2
              exit 1
            fi
            _EGRESS_PORT="$(cat "$_EGRESS_PORTFILE")"
            _EGRESS_PORT="${_EGRESS_PORT##*:}"
          ;; esac
        fi

        # --- Network (passt), EGRESS_POLICY=open|monitor|alert ---
        # slirp, inside QEMU, maps the guest's gateway to the host's loopback
        # and has no way to stop doing so short of restrict=on, which is the
        # seal. So the unsealed modes run on passt instead, with --no-map-gw:
        # 10.0.2.2 and fec0::2 are then no longer the host, and a service that
        # listens only on the host's loopback is out of the guest's reach —
        # held on the host side, where root in the guest cannot undo it. The
        # sealed modes stay on slirp: restrict=on plus the guestfwd hole to
        # the proxy, which passt has no equivalent of.
        #
        # The launcher starts passt, not QEMU: -netdev passt would have QEMU
        # spawn it, and the child inherits QEMU's seccomp filter, whose
        # default set alone (-sandbox on) kills passt (SIGSYS) when it sets up
        # its own sandbox. As its own unit, like virtiofsd, it sandboxes itself
        # (namespaces, seccomp; no capabilities, as your user), the cleanup
        # trap stops it, and systemd does if the launch scope empties without
        # it. --one-off ends it when QEMU closes the socket, so it does not
        # outlive the VM even with nothing to stop it. QEMU connects to its
        # socket with -netdev stream, which filter-dump attaches to as it did
        # to slirp.
        case "$EGRESS_POLICY" in open|monitor|alert)
          NET_UNIT="$_NET_UNIT_NAME"
          _PASST_HOST=(@av:passtNoHostLoopback@)
          if [ "$HOST_LOOPBACK" = 1 ]; then _PASST_HOST=(); fi
          @av:systemd@/bin/systemd-run --user --unit="$NET_UNIT" --collect "${_UNIT_PROPS[@]}" "$(describe "passt, the network")" \
            -- @av:passt@/bin/passt --foreground --quiet --one-off \
              --socket-path="$NET_SOCK" \
              @av:passtArgs@ \
              ${_PASST_HOST[@]+"${_PASST_HOST[@]}"}
          for _ in $(seq 1 50); do
            [ -S "$NET_SOCK" ] && break
            sleep 0.1
          done
          if [ ! -S "$NET_SOCK" ]; then
            echo "error: passt, the network, did not come up — see:" >&2
            echo "       journalctl --user -u $NET_UNIT" >&2
            exit 1
          fi
          _NET_SOCK_ESC=$(printf '%s' "$NET_SOCK" | @av:gnused@/bin/sed -e 's/[\\&|]/\\&/g')
        ;; esac

        # --- Host-loopback canary, EGRESS_POLICY=open|monitor|alert ---
        # --no-map-gw is what keeps the host's loopback out of the guest's
        # reach; this checks that it does, on the machine the launch runs on.
        # A listener on a free port of the host's 127.0.0.1 (and ::1, if the
        # host has it), as a unit of the launch like passt; the guest is told
        # where it would find it if its gateway led to the host's loopback
        # (HOST_LOOPBACK_PROBE, below), and microvm-policy's
        # host-loopback-probe tries that at boot: a connection keeps the agent
        # from starting (modules/base.nix). Under passt the attempt leaves as
        # an ordinary flow to 10.0.2.2 and is not refused but goes unanswered,
        # so the guest gives it a short timeout. Not with HOST_LOOPBACK=1:
        # the loopback is open on purpose then.
        _CANARY_PORT="" _CANARY_V6=""
        if [ -n "$_CANARY_UNIT_NAME" ]; then
          # The host's ::1, if it has one: /proc/net/if_inet6 lists it on lo.
          if @av:gnugrep@/bin/grep -q '^0\{31\}1 ' /proc/net/if_inet6 2>/dev/null; then _CANARY_V6=6; fi
          _canary_taken () {
            (exec 3<>"/dev/tcp/127.0.0.1/$1") 2>/dev/null \
              || { [ -n "$_CANARY_V6" ] && (exec 3<>"/dev/tcp/::1/$1") 2>/dev/null; }
          }
          CANARY_UNIT="$_CANARY_UNIT_NAME"
          # A random port in the dynamic range, again if it is taken: the
          # unit ends at once when a listener cannot bind. Up once the canary
          # says it is armed (see mkLoopbackCanary), not when its listeners
          # answer: one that ended in between would leave it unarmed, and the
          # guest's check passing on a dead canary.
          _CANARY_ARMED="$INSTANCE_DIR/loopback-canary-armed"
          for _try in 1 2 3 4 5; do
            rm -f "$_CANARY_ARMED"
            _p=$(( 49152 + RANDOM % 16384 ))
            _canary_taken "$_p" && continue
            @av:systemd@/bin/systemd-run --user --unit="$CANARY_UNIT" --collect "${_UNIT_PROPS[@]}" -p KillMode=mixed "$(describe "canary on the host's loopback, for the guest's check")" \
              -- @av:loopbackCanary@ "$_p" "${_CANARY_V6:-4}" "$SLICE" "$INSTANCE_DIR/loopback-canary-ended" "$_CANARY_ARMED"
            for _ in $(seq 1 60); do
              if [ -e "$_CANARY_ARMED" ]; then _CANARY_PORT=$_p; break; fi
              @av:systemd@/bin/systemctl --user is-active --quiet "$CANARY_UNIT" || break
              sleep 0.1
            done
            [ -n "$_CANARY_PORT" ] && break
            @av:systemd@/bin/systemctl --user stop "$CANARY_UNIT" 2>/dev/null || true
          done
          if [ -z "$_CANARY_PORT" ]; then
            echo "error: the canary on the host's loopback, for the guest's check that it cannot reach it, did not come up — see:" >&2
            echo "       journalctl --user -u $CANARY_UNIT" >&2
            exit 1
          fi
        fi

        # --- Agent settings seed ---
        @av:settingsSeed@

        # --- CRI storage volume (ext4 block image) ---
        # Container runtimes need a real block-backed fs that permits lchown to
        # arbitrary UIDs during image unpack — a virtiofs share cannot (rootless
        # virtiofsd has a single-ID uid map). The image is a sparse ext4 disk
        # created on first boot by microvm.nix's createVolumesScript. It must NOT
        # live inside $AGENT_DIR: that directory is exported into the guest via
        # the agent-home virtiofs share, so the guest could read or tamper with
        # its own raw storage backing file. Keep it in a host-only sibling state
        # dir that persists across runs but is never shared into the guest. The
        # CRI module declares the image as "cri-storage.img"; rewrite it to this
        # absolute path below.
        # Whether to attach the container storage disk at all. The guest's mount
        # for it carries `nofail`, so a launch without the drive boots fine and
        # /var/lib/containers stays an ordinary directory.
        #
        #   CRI_STORAGE_SIZE=0   never — explicit opt-out, even for CRI runs
        #   ENABLE_CRI set       yes, creating the image if it does not exist
        #   ENABLE_CRI empty     only if the image already exists
        #
        # The last rule is what keeps this honest in both directions. A user who
        # never touches containers never gets a ~133 MiB image they did not ask
        # for; a user who has one keeps it attached on every launch, so a run
        # without ENABLE_CRI cannot make an existing image cache or KinD cluster
        # look like it evaporated — and starting a runtime by hand still finds a
        # real disk rather than silently writing to RAM.
        #
        # Nothing here ever deletes the image: detaching is reversible, deleting
        # is not.
        CRI_STATE_DIR="$AGENT_DIR-cri"
        CRI_IMG="$CRI_STATE_DIR/cri-storage.img"
        CRI_ATTACH=1
        if [ "$CRI_STORAGE_SIZE" -eq 0 ]; then
          CRI_ATTACH=0
        elif [ -z "${ENABLE_CRI:-}" ] && [ ! -e "$CRI_IMG" ]; then
          CRI_ATTACH=0
        fi
        if [ "$CRI_ATTACH" -eq 1 ]; then
          mkdir -p "$CRI_STATE_DIR"
        fi

        @av:storeOverlayVolume@

        @av:systemd@/bin/systemd-run --user --unit="$AGENT_UNIT" --collect "${_UNIT_PROPS[@]}" "$(describe "virtiofsd for agent home")" \
          -- @av:virtiofsd@/bin/virtiofsd \
            --socket-path="$AGENT_SOCK" \
            --shared-dir="$AGENT_DIR" \
            --sandbox=namespace \
            --uid-map ":0:$(id -u):1:" \
            --gid-map ":0:$(id -g):1:" \
            --translate-uid "map:1000:0:1" \
            --translate-gid "map:1000:0:1" \
            --socket-group="$(id -gn)" \
            --xattr

        for _ in $(seq 1 50); do
          [ -S "$AGENT_SOCK" ] && break
          sleep 0.1
        done
        [ -S "$AGENT_SOCK" ] || { echo "error: agent-home virtiofsd socket did not appear"; exit 1; }

