        # --- Extra shares (claude-vm.shares) ---
        # The guest declares them, so QEMU expects each one's socket: each must
        # be given its host directory, SHARE_<NAME>, or the VM could not start.
        # None may overlap this launcher's state, either way, read-only or not:
        # agent homes hold other projects' sign-ins, and the egress logs are
        # the guest's own record.
        _SHARE_NAMES=@av:shareNames@
        _SHARE_VARS=@av:shareVars@
        _SHARE_RO=@av:shareReadOnly@
        _SHARE_MP=@av:shareMountPoints@
        _SHARE_HOST=()
        # What a share may not lie inside: the data dir, and an explicit
        # AGENT_HOME with the siblings beside it. (The runtime roots are
        # checked by _runtime_overlap, both ways.)
        _STATE_INSIDE=("$_DATA_DIR")
        if [ -n "${AGENT_HOME:-}" ]; then
          _a="$(realpath -m "$AGENT_HOME")"
          _STATE_INSIDE+=("$_a" "$_a-egress" "$_a-cri" "$_a-store")
        fi
        for _i in "${!_SHARE_NAMES[@]}"; do
          _v="${_SHARE_VARS[$_i]}"
          _h="${!_v:-}"
          if [ -z "$_h" ]; then
            echo "error: this VM shares a host directory at ${_SHARE_MP[$_i]} (share ${_SHARE_NAMES[$_i]}): set $_v=<host dir>" >&2
            exit 1
          fi
          if [ ! -d "$_h" ]; then
            echo "error: $_v=$_h is not a directory" >&2
            exit 1
          fi
          _h="$(realpath "$_h")"
          for _s in "${_STATE_IN[@]}"; do
            case "$_s/" in "${_h%/}"/*) echo "error: $_v=$_h contains $_s, this launcher's state; share a directory clear of it" >&2; exit 1 ;; esac
          done
          _ov="$(_runtime_overlap "$_h")"
          if [ -n "$_ov" ]; then
            echo "error: $_v=$_h $_ov, this launcher's state; share a directory clear of it" >&2
            exit 1
          fi
          for _s in "${_STATE_INSIDE[@]}"; do
            case "${_h%/}/" in "$_s"/*) echo "error: $_v=$_h is inside $_s, this launcher's state; share a directory clear of it" >&2; exit 1 ;; esac
          done
          _SHARE_HOST+=("$_h")
        done
        # MICROVM_CONTEXT is copied into the guest, so it may not be, or hold,
        # anything of the launcher's: the runtime roots (every running launch's
        # env file, API keys and all), the data dir (every agent home and its
        # sign-ins), or an explicit AGENT_HOME and its siblings. The same
        # checks as an extra share's, both ways, and before the copy. (This
        # launch's own instance dir is inside a runtime root, so an ancestor of
        # it is caught there.)
        if [ -n "$CONTEXT" ]; then
          for _s in "${_STATE_IN[@]}"; do
            case "$_s/" in "${CONTEXT%/}"/*) echo "error: MICROVM_CONTEXT=$CONTEXT contains $_s, this launcher's state; use a path clear of it" >&2; exit 1 ;; esac
          done
          _ov="$(_runtime_overlap "$CONTEXT")"
          if [ -n "$_ov" ]; then
            echo "error: MICROVM_CONTEXT=$CONTEXT $_ov, this launcher's state; use a path clear of it" >&2
            exit 1
          fi
          for _s in "${_STATE_INSIDE[@]}"; do
            case "${CONTEXT%/}/" in "$_s"/*) echo "error: MICROVM_CONTEXT=$CONTEXT is inside $_s, this launcher's state; use a path clear of it" >&2; exit 1 ;; esac
          done
        fi
        # EGRESS_ENDPOINTS' key files stay on the host: one inside a share is
        # in the guest's reach, read-only or not — the work share, an agent
        # home (the data dir holds them all, or AGENT_HOME), an extra share,
        # the context, the runtime roots the instance shares live in. Resolved,
        # as above.
        while IFS= read -r _cf; do
          _c="$(realpath -m "$_cf")"
          _where=""
          case "$_c/" in "$_W"/*) _where="inside WORK_DIR=$WORK" ;; esac
          case "$_c/" in "$_DATA_DIR"/*) _where="inside $_DATA_DIR, where the agent homes are" ;; esac
          if [ -n "${AGENT_HOME:-}" ]; then
            case "$_c/" in "$(realpath -m "$AGENT_HOME")"/*) _where="inside AGENT_HOME=$AGENT_HOME" ;; esac
          fi
          for _h in "${_SHARE_HOST[@]}"; do
            case "$_c/" in "${_h%/}"/*) _where="inside the share $_h" ;; esac
          done
          # The context is the guest's to read, whole.
          if [ -n "$CONTEXT" ]; then
            case "$_c/" in "${CONTEXT%/}"/*) _where="inside MICROVM_CONTEXT=$MICROVM_CONTEXT" ;; esac
            if [ "$_c" = "$CONTEXT" ]; then _where="MICROVM_CONTEXT=$MICROVM_CONTEXT itself"; fi
          fi
          if [ -z "$_where" ]; then _where="$(_runtime_overlap "$_c")"; _where="${_where#is }"; fi
          if [ -n "$_where" ]; then
            echo "error: EGRESS_ENDPOINTS: credential.file $_cf is $_where, in the guest's reach; keep it outside every share" >&2
            exit 1
          fi
        done < <(@av:jq@/bin/jq -r '.[].credential.file // empty' <<< "$_EGRESS_USER_EPS")
        # virtiofsd's --cache policy for the /work share; the agent-home share
        # keeps the default. See README "Work share caching".
        # Registry mirrors for the container runtimes, as
        # <registry>=http[s]://<host>[:<port>],... — see README "Registry
        # mirrors". Checked whole here, before anything touches the host; the
        # guest checks each entry again, since the env file is guest-writable.
        REGISTRY_MIRRORS="${REGISTRY_MIRRORS:-}"
        # EXTRA_ENV is written to the env file after REGISTRY_MIRRORS, so an
        # entry there wins. Resolve it now, so the value validated, warned
        # about, shown in the session contract and written for the guest is
        # one and the same. (A bare name forwards the host variable, which is
        # what REGISTRY_MIRRORS already holds.)
        if [ -n "${EXTRA_ENV:-}" ]; then
          _OLD_IFS="$IFS"
          IFS=','
          read -r -a _EM_ENTRIES <<< "$EXTRA_ENV"
          IFS="$_OLD_IFS"
          for _em in ${_EM_ENTRIES+"${_EM_ENTRIES[@]}"}; do
            read -r _em <<< "$_em" || true
            case "$_em" in
              REGISTRY_MIRRORS=*) REGISTRY_MIRRORS="${_em#*=}" ;;
            esac
          done
        fi
        # `read` below takes one line, so a newline would hide everything
        # after it from the checks.
        case "$REGISTRY_MIRRORS" in
          *$'\n'*)
            echo "error: REGISTRY_MIRRORS must not contain a newline" >&2
            exit 1 ;;
        esac
        if [ -n "$REGISTRY_MIRRORS" ]; then
          IFS=',' read -ra _MIRRORS <<< "$REGISTRY_MIRRORS"
          _MIRROR_SEEN=","
          for _m in "${_MIRRORS[@]}"; do
            if ! [[ "$_m" =~ ^[A-Za-z0-9][A-Za-z0-9.-]*(:[0-9]+)?=https?://[A-Za-z0-9][A-Za-z0-9.-]*(:[0-9]+)?/?$ ]]; then
              echo "error: REGISTRY_MIRRORS entries must be <registry>=http[s]://<host>[:<port>] (got '$_m')" >&2
              exit 1
            fi
            # One mirror per registry: the runtimes would not agree on which of
            # two to use.
            if [[ "$_MIRROR_SEEN" == *",${_m%%=*},"* ]]; then
              echo "error: REGISTRY_MIRRORS lists ${_m%%=*} more than once" >&2
              exit 1
            fi
            _MIRROR_SEEN="$_MIRROR_SEEN${_m%%=*},"
          done
        fi
        EGRESS_DIR=""
        EGRESS_PCAP=""
        EGRESS_UNIT=""
        EGRESS_ALERTS=""
        EGRESS_AUDIT=""
        EGRESS_USAGE=""
        _EGRESS_ALLOWLIST_FILE=""
        _EGRESS_PORTFILE=""
        _EGRESS_PROXY_CFG=""
        _EGRESS_CLOSED_HOSTS="[]"
        _EGRESS_RULES=""
        _CONTRACT_EXTRA=""
        # Colour for the session contract: only on a terminal, and never with
        # NO_COLOR set (https://no-color.org).
        if [ -t 1 ] && [ -z "${NO_COLOR:-}" ]; then
          _C_B=$'\e[1m' _C_D=$'\e[2m' _C_R=$'\e[31m' _C_G=$'\e[32m' _C_Y=$'\e[33m' _C_0=$'\e[0m'
        else
          _C_B="" _C_D="" _C_R="" _C_G="" _C_Y="" _C_0=""
        fi
        # Paths in the contract: $HOME shown as ~ to keep rows on screen. A
        # tail command keeps the ~ outside the quotes, so it still expands
        # when pasted.
        _tilde() { case "$1" in "$HOME"/*) printf '~/%s' "${1#"$HOME"/}" ;; *) printf '%s' "$1" ;; esac; }
        _tailf() { case "$1" in "$HOME"/*) printf "tail -f ~/'%s'" "${1#"$HOME"/}" ;; *) printf "tail -f '%s'" "$1" ;; esac; }

        # Volume size knobs are integers in MiB, checked with the settings
        # (above) before QEMU sees them: a bad value otherwise surfaces as a
        # mkfs failure or, worse, a store too small to hold a dev shell — which
        # looks like a Nix bug from inside the guest.
        if [ "$((10#$CRI_STORAGE_SIZE))" -eq 0 ] && [ -n "${ENABLE_CRI:-}" ]; then
          echo "warning: CRI_STORAGE_SIZE=0 with ENABLE_CRI=${ENABLE_CRI} — container storage will" >&2
          echo "         fall back to the VM's RAM-backed rootfs. Image pulls will consume memory," >&2
          echo "         and layer unpack may fail on ownership. Unset CRI_STORAGE_SIZE to get a disk." >&2
        fi

        # --- Instance dir (per launch, in the runtime dir) ---
        # Everything this launch keeps for itself lives under one directory,
        # and every path below is derived from it:
        #
        #   $XDG_RUNTIME_DIR/claude-microvm/     one root for every flavor (microvm-<ns>/ under a namespace)
        #     vms/<id>/                          this launch; 0700, sticky
        #       guest/                           its own --readonly virtiofsd → /run/microvm
        #         env  ca-certs/  nix-db.sqlite  context/
        #       instance.json                    what this is, for tools that list VMs
        #       lock                             held for the launch's lifetime
        #       qmp.sock                         QEMU's control socket
        #       winsize.in  winsize.out          the terminal's size, for the guest (with a terminal)
        #       work.sock  agent-home.sock  guest.sock   the three virtiofsd
        #       egress.port  egress.json         EGRESS_POLICY=shadow|enforce
        #       net.sock                         passt, the network: EGRESS_POLICY=open|monitor|alert
        #
        # The runtime dir rather than beside agent home: it is tmpfs, so the
        # env file's API keys never reach a disk, and if cleanup never runs (a
        # SIGKILL, a host crash) what is left goes at logout or reboot rather
        # than staying on disk; it is local and private to the user, where
        # agent home may be anywhere; and socket paths there stay well inside
        # the 107-byte limit. Only guest/ is exported, so the rest never
        # reaches the guest. The disk images stay beside agent home: they are
        # gigabytes.
        if [ ! -d "$RUNTIME" ]; then
          echo "error: no runtime directory: $RUNTIME does not exist (is XDG_RUNTIME_DIR set, with a user session?)" >&2
          exit 1
        fi
        INSTANCE_ROOT="$RUNTIME/$RUNTIME_NS"
        # Named by the launch ID alone, like every unit of the launch: a tool
        # with an ID has the path, with nothing to search or match. What the
        # launch is — project, flavor — is in its instance.json. vms/ leaves
        # the root free for what is not one VM's.
        INSTANCE_VMS="$INSTANCE_ROOT/vms"
        # Set only once this launch has created it, so cleanup removes exactly
        # what it made and never a directory it did not.
        INSTANCE_DIR=""
        _INSTANCE_PATH="$INSTANCE_VMS/$ID"
        INSTANCE_GUEST="$_INSTANCE_PATH/guest"
        INSTANCE_ENV="$INSTANCE_GUEST/env"
        QMP_SOCK="$_INSTANCE_PATH/qmp.sock"

        SOCK="$_INSTANCE_PATH/work.sock"
        UNIT="$UNIT_STEM-work"
        AGENT_SOCK="$_INSTANCE_PATH/agent-home.sock"
        AGENT_UNIT="$UNIT_STEM-agent-home"
        GUEST_SOCK="$_INSTANCE_PATH/guest.sock"
        GUEST_UNIT="$UNIT_STEM-guest"
        # passt, in the unsealed modes only; NET_UNIT is set once it is started.
        NET_SOCK="$_INSTANCE_PATH/net.sock"
        NET_UNIT=""
        # The host-loopback canary, in the unsealed modes without
        # HOST_LOOPBACK=1; CANARY_UNIT is set once it is started.
        CANARY_UNIT=""
        _SHARE_SOCK=() _SHARE_UNIT=()
        for _i in "${!_SHARE_NAMES[@]}"; do
          _SHARE_SOCK+=("$_INSTANCE_PATH/share-${_SHARE_NAMES[$_i]}.sock")
          _SHARE_UNIT+=("$UNIT_STEM-share-${_SHARE_NAMES[$_i]}")
        done
        # sun_path is 108 bytes, NUL included. The longest default is
        # /run/user/<uid>/claude-microvm/vms/<id>/agent-home.sock, 62 bytes for
        # a 4-digit uid, leaving room for longer uids and runtime dirs;
        # tests/instance-share.nix checks a 7-digit uid's. A namespace, with its
        # microvm- prefix, takes the place of claude-microvm/ and has no length
        # limit of its own, so this is also what bounds it: 51 characters under
        # /run/user/<4-digit uid>. A runtime dir or namespace long enough to break it
        # would otherwise surface as QEMU or virtiofsd failing to bind, after
        # the daemons before it had started.
        # The sockets go into QEMU's command line inside '…' and between
        # commas, where no escaping helps (60-qemu.sh): a ', a comma or a
        # newline in them is refused here, before anything starts. So is one
        # in where the agent home will be, for the disk images beside it:
        # AGENT_HOME, or the data dir of the default homes, whose own names
        # never have one. (40-daemons.sh checks the home again as resolved.)
        for _p in "AGENT_HOME=${AGENT_HOME:-}" "XDG_DATA_HOME=${XDG_DATA_HOME:-$HOME/.local/share}"; do
          case "${_p#*=}" in *[\',$'\n']*)
            echo "error: ${_p%%=*}=${_p#*=} holds a ', a comma or a newline, which QEMU's command line cannot take for the disk images in it" >&2
            exit 1 ;;
          esac
        done
        for _s in "$QMP_SOCK" "$SOCK" "$AGENT_SOCK" "$GUEST_SOCK" "$NET_SOCK" "${_SHARE_SOCK[@]}"; do
          case "$_s" in *[\',$'\n']*)
            echo "error: the socket path $_s holds a ', a comma or a newline, which QEMU's command line cannot take" >&2
            echo "       it is under XDG_RUNTIME_DIR=$RUNTIME${NAMESPACE:+ and MICROVM_NAMESPACE=$NAMESPACE}; one without them avoids this" >&2
            exit 1 ;;
          esac
          if [ "${#_s}" -gt 107 ]; then
            echo "error: socket path too long (${#_s} bytes, the limit is 107): $_s" >&2
            echo "       it is under XDG_RUNTIME_DIR=$RUNTIME${NAMESPACE:+ and MICROVM_NAMESPACE=$NAMESPACE}; a shorter one avoids this" >&2
            exit 1
          fi
        done
        AGENT_TEMP=""
        STORE_IMG=""
        STORE_STATE_DIR=""

        # Installed before the first daemon starts, so a refusal anywhere below
        # (a bad AGENT_SETTINGS, say) cannot leave a virtiofsd running and
        # exporting a host directory with nothing to stop it. Everything it
        # touches is initialised above for that reason.
        # virtiofsd removes neither its socket nor its `<socket>.pid` when
        # stopped with SIGTERM, which is what `systemctl stop` sends; both are
        # in the instance dir, which goes last, after every daemon has stopped.
        # A VM stopped from outside (microvm-stop, make stop, VM_TIMEOUT, a
        # stopped slice) ends without the agent's TUI switching off what it
        # switched on: mouse tracking, focus events, bracketed paste, the
        # kitty keyboard protocol, a hidden cursor. The host terminal then
        # types mouse reports into the shell ("35;63;49M": command not found)
        # until `reset`. Switched off right after QEMU, and again in cleanup,
        # which is all a signal reaches. After a normal exit they are off
        # already and this changes nothing; after SIGHUP the terminal may be
        # gone, which is fine too.
        _term_reset() {
          if [ -t 1 ]; then
            printf '\e[?1000l\e[?1002l\e[?1003l\e[?1005l\e[?1006l\e[?1015l\e[?1004l\e[?2004l\e[=0;1u\e[?25h\e[0m' 2>/dev/null || true
          fi
        }
        # The VM_TIMEOUT and terminal-size watchers (see below), gone, not
        # just signalled, before the launcher goes on: they hold what the
        # launcher's caller does, and so does a stop the first has under way,
        # so a caller that checks its lock the moment the launcher returns
        # must not find them still there. Both are told first, so that their
        # bounded waits run side by side. Once a watcher has been waited for
        # it is forgotten, so that cleanup, which runs this again on every
        # exit (a hangup included, which a watcher's stop, a session of its
        # own, does not get), neither signals a pid that may have been reused
        # nor waits twice.
        _end_watchers() {
          local _p
          for _p in "${_WINSIZE_PID:-}" "${_TIMEOUT_PID:-}" "${_CAPTURE_PID:-}"; do
            if [ -n "$_p" ]; then kill "$_p" 2>/dev/null || true; fi
          done
          # Each forgotten the moment it has been waited for: a hangup during
          # the other's wait runs this again, and must not signal a pid
          # already reaped.
          if [ -n "${_WINSIZE_PID:-}" ]; then
            wait "$_WINSIZE_PID" 2>/dev/null || true
            _WINSIZE_PID=""
          fi
          if [ -n "${_TIMEOUT_PID:-}" ]; then
            wait "$_TIMEOUT_PID" 2>/dev/null || true
            _TIMEOUT_PID=""
          fi
          if [ -n "${_CAPTURE_PID:-}" ]; then
            wait "$_CAPTURE_PID" 2>/dev/null || true
            _CAPTURE_PID=""
          fi
        }
        cleanup() {
          # On a signal, bash runs this at once, while QEMU may still be
          # ending (a stopped slice signals it too): wait, briefly, until it
          # lets go of qemu.lock, which only it inherited, so the reset comes
          # after its last output. After QEMU has returned, that lock is free
          # at once. The instance lock stays held until the launcher exits:
          # microvm-stop takes it being free to mean this cleanup is done.
          if [ -n "${_QEMU_LOCK_FD:-}" ]; then
            exec {_QEMU_LOCK_FD}>&-
            @av:util-linux@/bin/flock -w 10 "$INSTANCE_DIR/qemu.lock" true 2>/dev/null || true
          fi
          _term_reset
          _end_watchers
          @av:systemd@/bin/systemctl --user stop "$UNIT" 2>/dev/null || true
          @av:systemd@/bin/systemctl --user stop "$AGENT_UNIT" 2>/dev/null || true
          @av:systemd@/bin/systemctl --user stop "$GUEST_UNIT" 2>/dev/null || true
          for _u in "${_SHARE_UNIT[@]}"; do
            @av:systemd@/bin/systemctl --user stop "$_u" 2>/dev/null || true
          done
          if [ -n "$EGRESS_UNIT" ]; then
            @av:systemd@/bin/systemctl --user stop "$EGRESS_UNIT" 2>/dev/null || true
          fi
          if [ -n "$NET_UNIT" ]; then
            @av:systemd@/bin/systemctl --user stop "$NET_UNIT" 2>/dev/null || true
          fi
          if [ -n "$CANARY_UNIT" ]; then
            @av:systemd@/bin/systemctl --user stop "$CANARY_UNIT" 2>/dev/null || true
            if [ -n "$INSTANCE_DIR" ] && [ -e "$INSTANCE_DIR/loopback-canary-ended" ]; then
              echo "error: the canary on the host's loopback ended while the VM ran, so the launch was stopped: the guest's check that it cannot reach the host's loopback would have passed without it — see:" >&2
              echo "       journalctl --user -u $CANARY_UNIT" >&2
            fi
          fi
          # The summary report is the artifact that persists; the raw capture
          # goes unless the user asked to keep it.
          if [ -n "$EGRESS_PCAP" ] && [ "${EGRESS_KEEP_PCAP:-0}" != 1 ]; then
            rm -f "$EGRESS_PCAP"
          fi
          if [ -n "$STORE_IMG" ]; then
            rm -f "$STORE_IMG"
            # Leave nothing behind on the host: the dir is ours and the image is
            # gone, so drop it unless something else put files there.
            rmdir "$STORE_STATE_DIR" 2>/dev/null || true
          fi
          # An ephemeral agent home, with its CRI and store images. The guest
          # leaves read-only directories (Go's module cache, for one), so they
          # are made writable first.
          if [ -n "$AGENT_TEMP" ]; then
            chmod -R -P u+w "$AGENT_TEMP" 2>/dev/null || true
            rm -rf "$AGENT_TEMP"
          fi
          # This launch's instance dir goes with it: guest/ — env (API keys
          # included), CA certs, DB snapshot — and its sockets, lock and egress
          # files. Its finished files are read-only (see the guest share), so
          # they are made writable first. vms/ and the root stay, empty, until
          # logout: they are shared by concurrent launches, and removing them
          # here would race one that has just made sure they exist and is
          # about to create its own dir in them.
          #
          # Renamed out of the way first, while the lock is still held: the
          # dir and its lock leave their path in one step, so microvm-stop,
          # which tests that path, never sees the lock gone and the dir still
          # there (rm -rf would unlink the lock first). Into a dir made for it
          # here, so the target cannot already exist; the dot keeps the
          # remains out of the vms/*/ globs while they are removed.
          #
          # What cannot be removed is said, loudly: microvm-stop reports the
          # launch stopped once the launcher has gone, whatever is left, and
          # what is left may be guest/env, with the API keys.
          _left() {
            echo "microvm-run: could not remove $1 — it may still hold this launch's API keys (guest/env); remove it by hand" >&2
          }
          if [ -n "$INSTANCE_DIR" ]; then
            _gone=""
            if _gone="$(mktemp -d "$INSTANCE_VMS/.gone-XXXXXX" 2>/dev/null)" \
               && mv -T -- "$INSTANCE_DIR" "$_gone/$ID" 2>/dev/null; then
              chmod -R u+w "$_gone" 2>/dev/null || true
              rm -rf "$_gone" 2>/dev/null || _left "$_gone"
            else
              # Should the rename fail all the same, the secrets still go, and
              # the lock goes last: only the rmdir is left after it. If they
              # do not go, the lock stays too, with what is left.
              [ -z "$_gone" ] || rmdir "$_gone" 2>/dev/null || true
              chmod -R u+w "$INSTANCE_DIR" 2>/dev/null || true
              if find "$INSTANCE_DIR" -mindepth 1 -maxdepth 1 ! -name lock -exec rm -rf -- {} + 2>/dev/null; then
                rm -f "$INSTANCE_DIR/lock"
                rmdir "$INSTANCE_DIR" 2>/dev/null || true
              else
                _left "$INSTANCE_DIR"
              fi
            fi
          fi
        }
        trap cleanup EXIT
        # bash runs the EXIT trap on SIGTERM and SIGHUP too, which is what
        # `systemctl --user stop <scope>` and closing the terminal send.
        # Nothing runs it on SIGKILL; for that, the daemons are bound to the
        # launch scope (see "Launch scope").

        # Created before the first daemon, whose socket lives in it. The root
        # and vms/ may already exist (another launch); this launch's dir must
        # not, and mkdir without -p refuses if it does. Sticky, as the XDG spec
        # asks of runtime files that must survive its periodic clean-up of
        # anything untouched for six hours — a VM can run for days.
        mkdir -p "$INSTANCE_VMS"
        chmod 700 "$INSTANCE_ROOT" "$INSTANCE_VMS"
        mkdir -m 1700 "$_INSTANCE_PATH"
        INSTANCE_DIR="$_INSTANCE_PATH"
        mkdir -m 1700 "$INSTANCE_GUEST"
        # Held until this launch — QEMU included, which inherits the descriptor
        # — has gone, so a dir whose lock can be taken is one nobody is using.
        # Read-only once open: the descriptor keeps working, and the tools
        # that check it open it read-only.
        exec {_INSTANCE_LOCK_FD}>"$INSTANCE_DIR/lock"
        chmod 1400 "$INSTANCE_DIR/lock"
        @av:util-linux@/bin/flock -n "$_INSTANCE_LOCK_FD"

        # Every launch starts its own daemons: the unit and socket names carry
        # this launch's random $ID, so there is never one to reuse. The cleanup
        # trap stops them on exit, and systemd does if the launch scope empties
        # without it (see "Launch scope" above).
        #
        # virtiofsd runs unprivileged in a user namespace (--sandbox=namespace).
        # --uid-map / --gid-map: map host user to namespace root (single-entry, no /etc/subuid needed)
        # --translate-uid / --translate-gid: map guest uid/gid 1000 to namespace uid/gid 0 (= host user)
        @av:systemd@/bin/systemd-run --user --unit="$UNIT" --collect "${_UNIT_PROPS[@]}" "$(describe "virtiofsd for /work")" \
          -- @av:virtiofsd@/bin/virtiofsd \
            --socket-path="$SOCK" \
            --shared-dir="$WORK" \
            --sandbox=namespace \
            --uid-map ":0:$(id -u):1:" \
            --gid-map ":0:$(id -g):1:" \
            --translate-uid "map:1000:0:1" \
            --translate-gid "map:1000:0:1" \
            --socket-group="$(id -gn)" \
            --xattr \
            --cache="$WORK_CACHE"

        # Wait for socket
        for _ in $(seq 1 50); do
          [ -S "$SOCK" ] && break
          sleep 0.1
        done
        [ -S "$SOCK" ] || { echo "error: virtiofsd socket did not appear"; exit 1; }

