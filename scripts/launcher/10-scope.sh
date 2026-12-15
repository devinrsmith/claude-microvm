        set -euo pipefail
        # --- Launch record (LAUNCH_RECORD): where it may go ---
        # What this launch ran with, as JSON, for whatever drove it — written
        # just before boot, completed at exit; see README "Launch record".
        # Checked first of all, before anything else can refuse to start,
        # because an earlier launch's record at the path is removed here: a
        # launch that never boots must not leave the last one's standing for
        # its own. And checked before that removal, so a path that is refused
        # loses nothing. Paths are compared canonical (-m: nothing need exist
        # yet), so a symlinked parent is followed to where the file would be.
        #
        # Evidence, so nowhere the guest can write — the work share, this
        # launcher's state, agent home, a writable share — and in a directory
        # only this user can write, so no one else can swap the file or plant
        # one in its place.
        _RECORD=""
        if [ -n "${LAUNCH_RECORD:-}" ]; then
          _RECORD="$(realpath -m "$LAUNCH_RECORD")"
          _GUEST_WRITES=("$(realpath -m "${WORK_DIR:-$(pwd)}")" "$(realpath -m "${XDG_DATA_HOME:-$HOME/.local/share}/@av:dataDirName@")")
          if [ -n "${AGENT_HOME:-}" ]; then _GUEST_WRITES+=("$(realpath -m "$AGENT_HOME")"); fi
          for _v in @av:writableShareVars@; do
            if [ -n "${!_v:-}" ]; then _GUEST_WRITES+=("$(realpath -m "${!_v}")"); fi
          done
          for _g in "${_GUEST_WRITES[@]}"; do
            case "$_RECORD" in "${_g%/}"/*)
              echo "error: LAUNCH_RECORD=$LAUNCH_RECORD is inside $_g, which the guest can write" >&2
              exit 1 ;;
            esac
          done
          _RECORD_DIR="$(dirname "$_RECORD")"
          if [ ! -d "$_RECORD_DIR" ]; then
            echo "error: LAUNCH_RECORD=$LAUNCH_RECORD: $_RECORD_DIR is not a directory" >&2
            exit 1
          fi
          if [ -z "$(find "$_RECORD_DIR" -maxdepth 0 -user "$(id -u)" ! -perm /022)" ]; then
            echo "error: LAUNCH_RECORD=$LAUNCH_RECORD: $_RECORD_DIR must be yours and writable by no one else" >&2
            exit 1
          fi
          if [ -L "$LAUNCH_RECORD" ] || { [ -e "$_RECORD" ] && [ ! -f "$_RECORD" ]; }; then
            echo "error: LAUNCH_RECORD=$LAUNCH_RECORD is not a regular file" >&2
            exit 1
          fi
          if ! rm -f "$_RECORD" 2>/dev/null; then
            echo "error: cannot write LAUNCH_RECORD=$LAUNCH_RECORD: the earlier record cannot be removed" >&2
            exit 1
          fi
        fi
        WORK="$(realpath "${WORK_DIR:-$(pwd)}")"
        # --- Name ---
        # What this launch is called where people see it: QEMU's -name and the
        # process title (microvm@<name>-@av:hostname@), instance.json,
        # unit descriptions and the session contract; and the default agent
        # home (see "Agent home share"). MICROVM_NAME sets it, for a launcher
        # whose WORK_DIR basename says little (every one the same, say); else
        # it is that basename, cleaned and cut to 12 characters, as before:
        # the cut keeps a long directory name from swamping ps, and existing
        # default agent homes where they are. A name that is given is used
        # whole, and checked, not cleaned: it lands in QEMU's options, where a
        # comma separates them, and in sed replacements. Its length is
        # unlimited here; nothing takes it but free text and, with AGENT_HOME
        # unset, the agent home's directory name, which the filesystem caps.
        if [ -n "${MICROVM_NAME:-}" ]; then
          if ! [[ "$MICROVM_NAME" =~ ^[A-Za-z0-9][A-Za-z0-9_.-]*$ ]]; then
            echo "error: MICROVM_NAME=$MICROVM_NAME is not a name: letters, digits, '_', '.' and '-'," >&2
            echo "       starting with a letter or digit" >&2
            exit 1
          fi
          NAME="$MICROVM_NAME"
        else
          NAME="$(basename "$WORK" | tr -cd 'a-zA-Z0-9_-' | head -c 12)"
          [ -z "$NAME" ] && NAME="root"
        fi
        VM_ID="$NAME-@av:hostname@"
        # What units are described as being for: the project, and the name too
        # when one was given, since it is then not the project's basename.
        _FOR="$WORK"
        [ -z "${MICROVM_NAME:-}" ] || _FOR="$NAME ($WORK)"

        # --- Namespace ---
        # MICROVM_NAMESPACE names this launch's systemd units and its runtime
        # root, so a tool that launches VMs can keep its own apart from
        # everyone else's: with MICROVM_NAMESPACE=custom-namespace the units
        # are custom-namespace-<id>.*, in custom-namespace.slice — nested, by
        # the dash, in custom.slice — and the instance dir is
        # $XDG_RUNTIME_DIR/microvm-custom-namespace/vms/<id>/. The directory
        # carries a microvm- prefix because $XDG_RUNTIME_DIR is shared with
        # other programs' own (systemd, pulse, gnupg, doc), and a bare
        # namespace could name one of theirs, which this launcher then chmods.
        # microvm-stop reads
        # the same variable, and only the variable: it is
        # for tools that run launches of their own, not an everyday option.
        # Unset, the names are the ones that predate it: claude_microvm for
        # units, claude-microvm for the directory. One namespace for both, so
        # the two can never disagree about which launches belong together.
        NAMESPACE="${MICROVM_NAMESPACE:-}"
        if [ -n "$NAMESPACE" ]; then
          _NS_PATTERN=@av:namespacePatternArg@
          if ! [[ "$NAMESPACE" =~ $_NS_PATTERN ]]; then
            echo "error: MICROVM_NAMESPACE=$NAMESPACE is not a namespace: lowercase words (a-z, 0-9, _)" >&2
            echo "       joined by single dashes, starting with a letter" >&2
            exit 1
          fi
          case " @av:namespaceReserved@ " in
            *" $NAMESPACE "*)
              echo "error: MICROVM_NAMESPACE=$NAMESPACE is a name the default namespace uses; a namespace is" >&2
              echo "       always apart from it, so choose another" >&2
              exit 1 ;;
          esac
          UNIT_NS="$NAMESPACE"
          RUNTIME_NS="microvm-$NAMESPACE"
        else
          UNIT_NS="claude_microvm"
          RUNTIME_NS="claude-microvm"
        fi

        # --- Launch scope and slice ---
        # Every systemd --user unit of a launch shares one stem,
        # <ns>-<id>, and sits in its own slice of that name, nested in
        # <ns>.slice. By default <ns> is claude_microvm (a dash in a slice name
        # is a level of nesting, hence the underscore):
        #
        #   claude_microvm.slice
        #     claude_microvm-<id>.slice           this launch
        #       claude_microvm-<id>.scope         the launcher, and QEMU
        #       claude_microvm-<id>-work.service        virtiofsd for /work
        #       claude_microvm-<id>-agent-home.service  virtiofsd for agent home
        #       claude_microvm-<id>-guest.service       virtiofsd for the guest share
        #       claude_microvm-<id>-egress.service      EGRESS_POLICY=alert|shadow|enforce
        #       claude_microvm-<id>-net.service         passt, the network: EGRESS_POLICY=open|monitor|alert
        #
        # Unit names are global to the user manager, so the slice does not
        # namespace them: the ID keeps them apart, and each unit's description
        # says what it is and for which project. `systemctl --user status
        # claude_microvm-<id>.slice` shows a launch and `systemctl --user stop`
        # on it stops one. The slice is made on first use and, once empty,
        # stays until logout — instance.json and its lock, not the slice, say
        # whether a launch is live.
        #
        # The launcher re-runs itself, once, in the scope. QEMU runs as its
        # child, so the scope holds the VM's processes for as long as any of
        # them lives, and every daemon is bound to it (BindsTo= + After=): if
        # the launcher is killed outright, the trap that would stop them never
        # runs, but systemd stops them as soon as the scope empties — and not
        # before, since QEMU outliving the launcher means the VM still runs.
        # systemd-run --scope runs the command in this same process, so the
        # terminal, the environment and the PID carry over; the ID is passed
        # along so the units and the instance dir share it.
        #
        # The scope can be refused: systemd-run has to move this process into
        # the user manager's cgroups, which systemd 261 allows from a login
        # session and even from a system service, but other versions and
        # setups may not. A probe scope finds out first; without one the
        # launch goes ahead unbound, and says so. Its daemons still get the
        # slice.
        _DESCRIBE=@av:sliceDescriptionArg@
        if [ -z "${_MICROVM_SCOPE:-}" ]; then
          # The launch ID: 12 hex digits, 48 random bits — unique enough among
          # one user's launches (and mkdir refuses a clash rather than sharing
          # an instance dir), and short enough that its socket paths fit; a
          # whole UUID pushed them past the limit. The first 12 hex digits of a
          # v4 UUID are all random.
          _MICROVM_ID="$(cat /proc/sys/kernel/random/uuid)"
          _MICROVM_ID="${_MICROVM_ID//-/}"; _MICROVM_ID="${_MICROVM_ID:0:12}"
          if _SCOPE_ERR=$(@av:systemd@/bin/systemd-run --user --scope --quiet --collect -- true 2>&1); then
            _MICROVM_SCOPE="$UNIT_NS-$_MICROVM_ID.scope"
            export _MICROVM_ID _MICROVM_SCOPE
            exec @av:systemd@/bin/systemd-run --user --scope --quiet --collect \
              --unit="$_MICROVM_SCOPE" --slice="$UNIT_NS-$_MICROVM_ID.slice" \
              --description="$_DESCRIBE $_MICROVM_ID: the VM, for $_FOR" \
              -- "$0" "$@"
          fi
          echo "warning: cannot run this launch in a systemd --user scope: ${_SCOPE_ERR:-systemd-run failed}" >&2
          echo "         continuing without one — if the launcher is killed outright, nothing stops its daemons" >&2
          _MICROVM_SCOPE=""
        elif ! [[ "${_MICROVM_ID:-}" =~ ^[0-9a-f]{12}$ ]]; then
          echo "error: _MICROVM_SCOPE is set but _MICROVM_ID is not a launch ID (12 hex digits); unset both (they are the launcher's own)" >&2
          exit 1
        fi
        ID="$_MICROVM_ID"
        UNIT_STEM="$UNIT_NS-$ID"
        SLICE="$UNIT_STEM.slice"
        # Every daemon this launch starts: in its slice, tagged so
        # `journalctl MICROVM_ID=<id>` finds all of their logs, and bound to
        # the scope when there is one — BindsTo= a unit that does not exist
        # would stop them starting at all. Each call adds its own
        # --description, from describe().
        _UNIT_PROPS=(--slice="$SLICE" -p "LogExtraFields=MICROVM_ID=$ID")
        if [ -n "$_MICROVM_SCOPE" ]; then
          _UNIT_PROPS+=(-p "BindsTo=$_MICROVM_SCOPE" -p "After=$_MICROVM_SCOPE")
        fi
        describe () { printf -- '--description=%s %s: %s, for %s' "$_DESCRIBE" "$ID" "$1" "$_FOR"; }

        # DIRENV_ALLOW and DIRENV_REEVAL are gone: they evaluated the project's
        # Nix code on the host before boot, behind a fence whose memory lay in
        # the guest-writable agent home. A launch that still asks for them is
        # refused rather than started without the dev shell it expects.
        if [ "${DIRENV_ALLOW:-0}" != 0 ] || [ -n "${DIRENV_REEVAL:-}" ]; then
          echo "error: DIRENV_ALLOW and DIRENV_REEVAL were removed: the launcher no longer evaluates the project's dev shell on the host. Run nix develop in the VM instead, and unset them" >&2
          exit 1
        fi
        # Every setting's type, allowed values and egress modes, from
        # lib/settings.nix: unset ones get their defaults here. What the
        # schema cannot say (paths, files, formats of their own, settings that
        # must or must not go together) is checked below, by hand.
        @av:settingsChecks@
        # --- Context ---
        # MICROVM_CONTEXT is data the host hands this one launch — a prompt, a
        # task description, structured input — for its guest alone to find,
        # read-only, at /run/microvm/context. It is what tells apart launches
        # that share everything else: the same project, the same agent home,
        # the same image. A file lands there under its own name; a
        # directory's contents land there as they are. Copied into the guest
        # share just before it is exported (see "Guest share"), so the guest
        # sees it as it was at launch.
        #
        # Checked here, before anything starts: a launch whose context is
        # missing is not the launch that was asked for, so it is refused
        # rather than run without. Only regular files and directories are
        # taken. A symlink would mean one thing on the host and another in
        # the guest, which resolves it against its own filesystem; anything
        # else (a FIFO, a socket, a device) is not data that can be copied.
        CONTEXT=""
        if [ -n "${MICROVM_CONTEXT:-}" ]; then
          if ! CONTEXT="$(realpath -e -- "$MICROVM_CONTEXT" 2>/dev/null)"; then
            echo "error: MICROVM_CONTEXT=$MICROVM_CONTEXT does not exist" >&2
            exit 1
          fi
          # Where the path is, not only where it leads. Under a directory the
          # guest can write, the guest can put a symlink in the path's place
          # between launches, and the resolved path is then wherever it
          # pointed (~/.ssh, say), which passes every check on its own: so
          # the path as given and the path resolved must be in the same
          # directory. Compared against each directory both as named and as
          # resolved.
          _CTX_GIVEN="$(realpath -sm -- "$MICROVM_CONTEXT")"
          _CTX_WRITABLE=("${WORK_DIR:-$(pwd)}" "${XDG_DATA_HOME:-$HOME/.local/share}/@av:dataDirName@")
          if [ -n "${AGENT_HOME:-}" ]; then _CTX_WRITABLE+=("$AGENT_HOME"); fi
          for _v in @av:writableShareVars@; do
            if [ -n "${!_v:-}" ]; then _CTX_WRITABLE+=("${!_v}"); fi
          done
          for _g in "${_CTX_WRITABLE[@]}"; do
            _gr="$(realpath -m -- "$_g")"
            _gl="$(realpath -sm -- "$_g")"
            case "$_CTX_GIVEN/" in "${_gr%/}"/*|"${_gl%/}"/*)
              case "$CONTEXT/" in "${_gr%/}"/*) ;; *)
                echo "error: MICROVM_CONTEXT=$MICROVM_CONTEXT is under $_g, which the guest can write, but resolves to $CONTEXT, outside it" >&2
                echo "       (a symlink there is the guest's to place); name the real path." >&2
                exit 1 ;;
              esac ;;
            esac
          done
          if [ -d "$CONTEXT" ]; then
            # head ends each listing early; `|| true` keeps find's SIGPIPE from
            # failing the assignment under pipefail.
            _CONTEXT_ODD="$(find "$CONTEXT" -mindepth 1 ! -type f ! -type d -printf '  %P\n' 2>/dev/null | head -n 5 || true)"
            if [ -n "$_CONTEXT_ODD" ]; then
              echo "error: MICROVM_CONTEXT=$MICROVM_CONTEXT holds something other than regular files and" >&2
              echo "       directories (symlinks, FIFOs, sockets, devices are not copied), e.g.:" >&2
              printf '%s\n' "$_CONTEXT_ODD" >&2
              exit 1
            fi
            _CONTEXT_UNREADABLE="$(find "$CONTEXT" \( -type f ! -readable -o -type d ! \( -readable -executable \) \) -printf '  %p\n' 2>/dev/null | head -n 5 || true)"
            if [ -n "$_CONTEXT_UNREADABLE" ]; then
              echo "error: MICROVM_CONTEXT=$MICROVM_CONTEXT has entries this user cannot read, e.g.:" >&2
              printf '%s\n' "$_CONTEXT_UNREADABLE" >&2
              exit 1
            fi
          elif [ ! -f "$CONTEXT" ]; then
            echo "error: MICROVM_CONTEXT=$MICROVM_CONTEXT is not a regular file or a directory" >&2
            exit 1
          elif [ ! -r "$CONTEXT" ]; then
            echo "error: MICROVM_CONTEXT=$MICROVM_CONTEXT is not readable" >&2
            exit 1
          fi
          # The copy lives in the runtime dir, which is tmpfs: memory that every
          # launch and the user's session share. How much of it one launch may
          # take is a deliberate choice (MICROVM_CONTEXT_MAX, in MiB as VM_MEM
          # and VM_STORE_SIZE are, checked with the settings above), refused
          # with the size found, before anything is copied. What the source
          # takes on disk, so a tree of many small files counts as it will in
          # memory. 10#: the value is a decimal whatever zeros it starts with.
          _CONTEXT_MAX=$((10#$MICROVM_CONTEXT_MAX))
          _CONTEXT_KIB="$(du -sk -- "$CONTEXT" | cut -f1)"
          if [ "$_CONTEXT_KIB" -gt $((_CONTEXT_MAX * 1024)) ]; then
            echo "error: MICROVM_CONTEXT=$MICROVM_CONTEXT takes $(((_CONTEXT_KIB + 1023) / 1024)) MiB; the limit is $_CONTEXT_MAX MiB (MICROVM_CONTEXT_MAX)." >&2
            echo "       The context is copied into memory for the launch: put large data in the project." >&2
            exit 1
          fi
        fi
        # A wall-clock limit on the VM: when it is up, the power button, and
        # QEMU's quit if the guest has not gone VM_TIMEOUT_GRACE later — see
        # "Wall-clock limit" below. Seconds, or with an s/m/h suffix; 0 is none.
        _seconds () { case "$1" in *h) echo $(( 10#${1%h} * 3600 )) ;; *m) echo $(( 10#${1%m} * 60 )) ;; *s) echo $(( 10#${1%s} )) ;; *) echo $(( 10#$1 )) ;; esac; }
        _TIMEOUT_S="$(_seconds "$VM_TIMEOUT")"
        _GRACE_S="$(_seconds "$VM_TIMEOUT_GRACE")"
        RUNTIME="${XDG_RUNTIME_DIR:-/run/user/$(id -u)}"

