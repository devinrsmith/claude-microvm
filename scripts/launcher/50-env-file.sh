        # Write host env vars for the VM, into this launch's instance dir
        : > "$INSTANCE_ENV"
        # The file carries API keys and whatever EXTRA_ENV forwards — keep it
        # owner-only. In the guest it shows as the agent's, still 0600.
        chmod 600 "$INSTANCE_ENV"
        echo "ENABLE_CRI=${ENABLE_CRI:-}" >> "$INSTANCE_ENV"
        # Read by cri-registry-mirrors (modules/cri.nix) before any container
        # daemon starts.
        printf 'REGISTRY_MIRRORS=%q\n' "$REGISTRY_MIRRORS" >> "$INSTANCE_ENV"
        # %q produces a single-quoted/escaped form that survives `source`
        # so values like AGENTS_ARGS='-p "hi there"' round-trip intact.
        printf 'AGENTS_ARGS=%q\n' "${AGENTS_ARGS:-}" >> "$INSTANCE_ENV"
        # The guest reads the policy for the seal service and the ssh wrapper
        # (modules/egress.nix); it is informational in the open modes.
        echo "EGRESS_POLICY=$EGRESS_POLICY" >> "$INSTANCE_ENV"
        # Read by modules/workspace.nix: read-only binds over workspace paths
        # whose contents execute on the host later, and the ephemeral /work
        # overlay.
        echo "WORKSPACE_GUARD=${WORKSPACE_GUARD:-}" >> "$INSTANCE_ENV"
        echo "WORKSPACE_MODE=$WORKSPACE_MODE" >> "$INSTANCE_ENV"
        # Where MICROVM_CONTEXT is in the guest, set only when there is one,
        # so its presence alone says whether this launch was given any.
        if [ -n "$CONTEXT" ]; then
          echo "MICROVM_CONTEXT_DIR=/run/microvm/context" >> "$INSTANCE_ENV"
        fi
        # Where the guest starts the agent (checked at the top), set only when
        # given, so the guest's default stays its own. %q: the guest sources
        # this file, and a path may hold anything but a newline.
        if [ -n "$START_DIR" ]; then
          printf 'MICROVM_START_DIR=%q\n' "$START_DIR" >> "$INSTANCE_ENV"
        fi
        # Read by microvm-policy's host-loopback-probe (after v0.8.1): where the
        # canary above would be, were the gateway still the host's loopback.
        # Each must not connect; the agent does not start if one does.
        if [ -n "$_CANARY_PORT" ]; then
          echo "HOST_LOOPBACK_PROBE=10.0.2.2:$_CANARY_PORT${_CANARY_V6:+,[fec0::2]:$_CANARY_PORT}" >> "$INSTANCE_ENV"
        fi
        case "$EGRESS_POLICY" in
          shadow|enforce)
            # The key never enters the guest: the agent talks plaintext HTTP
            # to the proxy over the guestfwd hop (which never leaves the
            # host), and the proxy originates genuine TLS upstream. NO_PROXY
            # keeps the BASE_URL requests origin-form instead of routing
            # them through the CONNECT handler.
            echo "EGRESS_PROXY_ADDR=@av:egressGuestAddr@" >> "$INSTANCE_ENV"
            # Negative control for the guest's seal self-test (microvm-policy
            # v0.3.0+): slirp maps 10.0.2.2 to the host's loopback, so without
            # restrict=on this reaches the proxy's host listener. Sealed, it
            # must be refused; with no probe the self-test fails inconclusive.
            echo "EGRESS_SEAL_PROBE=10.0.2.2:$_EGRESS_PORT" >> "$INSTANCE_ENV"
            for _v in HTTP_PROXY HTTPS_PROXY http_proxy https_proxy; do
              echo "$_v=http://@av:egressGuestAddr@" >> "$INSTANCE_ENV"
            done
            echo "NO_PROXY=@av:egressGuestHost@,localhost,127.0.0.1" >> "$INSTANCE_ENV"
            echo "no_proxy=@av:egressGuestHost@,localhost,127.0.0.1" >> "$INSTANCE_ENV"
            @av:egressGuestEnv@
            @av:claudeTunnelClosed@
            # EGRESS_ENDPOINTS: each endpoint's URL on the proxy, and for those
            # with git: true, a git config that sends the forge's URLs there —
            # https, ssh:// and scp-like alike — so no repository needs
            # changing. The guest's microvm-endpoints-git installs it where
            # /etc/gitconfig includes it (modules/base.nix). Git never asks
            # for a password there: a request outside the rules gets the
            # proxy's 403, or in shadow the upstream's 401, and git should
            # fail on it rather than prompt. The empty helper drops any
            # other, and "quit" ends the credential lookup for that URL.
            @av:jq@/bin/jq -r '.[] | "\(.var)=\(.url)"' <<< "$_EGRESS_USER_EPS" >> "$INSTANCE_ENV"
            if [ "$(@av:jq@/bin/jq '[.[] | select(.git)] | length' <<< "$_EGRESS_USER_EPS")" -gt 0 ]; then
              @av:jq@/bin/jq -r '"# EGRESS_ENDPOINTS, git: true — this launch only; the proxy adds the credential.",
                (.[] | select(.git) | "[url \"\(.url)/\"]",
                  "\tinsteadOf = \(.upstream)/", "\tinsteadOf = ssh://git@\(.host)/", "\tinsteadOf = git@\(.host):",
                  "[credential \"\(.url)/\"]", "\thelper =", "\thelper = \"!f() { echo quit=1; }; f\"")' \
                <<< "$_EGRESS_USER_EPS" > "$INSTANCE_GUEST/gitconfig"
            fi
            ;;
          *)
            @av:apiKeyForwarding@
            ;;
        esac

        # Forward arbitrary host env vars into the guest, comma-separated:
        #   EXTRA_ENV="FOO=bar,HTTPS_PROXY"
        # An entry containing '=' is a literal assignment; a bare name forwards
        # that variable's value from the host environment, which keeps secrets
        # off the command line (where `ps` exposes them) and out of shell
        # history. Written last, so an entry here overrides an earlier key.
        if [ -n "${EXTRA_ENV:-}" ]; then
          _OLD_IFS="$IFS"
          IFS=','
          read -r -a _EXTRA_ENV_ENTRIES <<< "$EXTRA_ENV"
          IFS="$_OLD_IFS"
          for _entry in ${_EXTRA_ENV_ENTRIES+"${_EXTRA_ENV_ENTRIES[@]}"}; do
            # `read` into a single variable strips surrounding whitespace, so
            # "FOO=1, BAR=2 , BAZ" forwards BAR as "2", not "2 ". Whitespace
            # inside a value is preserved.
            read -r _entry <<< "$_entry" || true
            [ -z "$_entry" ] && continue
            # Split on the first '=' — everything after it is the value, so
            # values may contain '=' themselves.
            _name="${_entry%%=*}"
            # Resolved and written above, with the rest of REGISTRY_MIRRORS.
            [ "$_name" = REGISTRY_MIRRORS ] && continue
            if ! [[ "$_name" =~ ^[A-Za-z_][A-Za-z0-9_]*$ ]]; then
              echo "warning: EXTRA_ENV: invalid variable name '$_name', skipping"
              continue
            fi
            if [[ "$_entry" != *=* ]]; then
              if [ -z "${!_name+set}" ]; then
                echo "warning: EXTRA_ENV: $_name is not set on the host, skipping"
                continue
              fi
              _value="${!_name}"
            else
              _value="${_entry#*=}"
            fi
            # %q again: the guest sources this file, so an unescaped value
            # would be executable code, not data.
            printf '%s=%q\n' "$_name" "$_value" >> "$INSTANCE_ENV"
            _CONTRACT_EXTRA="$_CONTRACT_EXTRA $_name"
          done
        fi

        # Copy custom CA certificates into the instance dir for the VM
        if [ -n "${EXTRA_CA_CERTS:-}" ]; then
          _CA_DIR="$INSTANCE_GUEST/ca-certs"
          mkdir -p "$_CA_DIR"
          if [ -f "$EXTRA_CA_CERTS" ]; then
            cp "$EXTRA_CA_CERTS" "$_CA_DIR/"
          elif [ -d "$EXTRA_CA_CERTS" ]; then
            find "$EXTRA_CA_CERTS" -maxdepth 1 -type f \( -name '*.pem' -o -name '*.crt' -o -name '*.cer' \) -exec cp {} "$_CA_DIR/" \;
          else
            echo "warning: EXTRA_CA_CERTS=$EXTRA_CA_CERTS is not a file or directory, ignoring"
          fi
          if [ -d "$_CA_DIR" ] && [ -z "$(ls -A "$_CA_DIR" 2>/dev/null)" ]; then
            echo "warning: no certificate files found in EXTRA_CA_CERTS=$EXTRA_CA_CERTS"
            rm -rf "$_CA_DIR"
          fi
        fi

        # Snapshot host's nix store DB so the VM's DB knows about every path
        # visible via the /nix/.ro-store overlay lowerdir. Without this, the VM
        # treats host-provided paths as missing and substitutes them — copying
        # bytes that already exist on disk into the tmpfs upperdir.
        #
        # Plain `.backup` restarts from page 1 whenever the source db is
        # written by another connection (e.g. nix-daemon) mid-copy. On an
        # active host this can loop indefinitely, burning CPU without making
        # progress. Opening an explicit read transaction first pins a
        # snapshot on the same connection that runs the backup, so external
        # commits during the backup no longer invalidate copied pages.
        # See: https://sqlite.org/forum/info/cca839708d74a20014f7188b86a19b267602d497bfa90ec1d1e79111a5b24adb
        if [ -f /nix/var/nix/db/db.sqlite ]; then
          @av:sqlite@/bin/sqlite3 /nix/var/nix/db/db.sqlite \
            ".timeout 30000" \
            "BEGIN;" \
            "SELECT count(*) FROM sqlite_master;" \
            ".backup '$INSTANCE_GUEST/nix-db.sqlite'" \
            "COMMIT;" \
            > /dev/null \
            || rm -f "$INSTANCE_GUEST/nix-db.sqlite"
        fi


        # MICROVM_CONTEXT (checked at the top): a copy, not a link to the host
        # path, so what the guest reads is what was there at launch, and
        # stays this launch's alone while it runs; it goes with the instance
        # dir. The runtime dir is tmpfs, so it costs the host memory.
        #
        # The top's checks are of the source, and the source may change while
        # the launch waits (a prompt, the nix DB backup): what reaches the
        # guest is what is judged, on the copy, which only the launcher writes.
        #  - -P keeps a symlink a symlink, whichever it is, and -R a FIFO a
        #    FIFO, for that check to find (a plain cp would open a FIFO and
        #    wait for a writer).
        #  - The copy reads from a directory entered first: `cd -P` and a
        #    check that it is still where it was resolved to, so an ancestor
        #    swapped for a symlink in the meantime is not followed into host
        #    files. What is copied is then the entries of that directory.
        #  - --preserve=links keeps hardlinks as hardlinks within the copy
        #    (never to the source), as du counted them: otherwise 40 names for
        #    one file would take 40 times its size, before the check below.
        if [ -n "$CONTEXT" ]; then
          mkdir -m 700 "$INSTANCE_GUEST/context"
          if [ -d "$CONTEXT" ]; then _CTX_DIR="$CONTEXT"; _CTX_SRC="."; else _CTX_DIR="$(dirname "$CONTEXT")"; _CTX_SRC="$(basename "$CONTEXT")"; fi
          _CTX_RC=0
          ( cd -P -- "$_CTX_DIR" 2>/dev/null && [ "$(pwd -P)" = "$_CTX_DIR" ] || exit 97
            cp -R -P --preserve=links -- "$_CTX_SRC" "$INSTANCE_GUEST/context/" ) || _CTX_RC=$?
          if [ "$_CTX_RC" = 97 ]; then
            echo "error: MICROVM_CONTEXT=$MICROVM_CONTEXT changed while the launch was starting: $_CTX_DIR is no longer where it was" >&2
            exit 1
          elif [ "$_CTX_RC" != 0 ]; then
            echo "error: MICROVM_CONTEXT=$MICROVM_CONTEXT could not be copied" >&2
            exit 1
          fi
          # A copy keeps its source's modes, which may leave the owner (the
          # launcher, to whom the guest's agent is mapped) unable to read it:
          # a file of another user's with mode 0004 passed the check at the
          # top, and the pass below only takes permissions away.
          chmod -R u+rwX -- "$INSTANCE_GUEST/context"
          _CONTEXT_ODD="$(find "$INSTANCE_GUEST/context" -mindepth 1 ! -type f ! -type d -printf '  %P\n' | head -n 5 || true)"
          if [ -n "$_CONTEXT_ODD" ]; then
            echo "error: MICROVM_CONTEXT=$MICROVM_CONTEXT changed while the launch was starting: it now holds" >&2
            echo "       something other than regular files and directories, e.g.:" >&2
            printf '%s\n' "$_CONTEXT_ODD" >&2
            exit 1
          fi
          _CONTEXT_KIB="$(du -sk -- "$INSTANCE_GUEST/context" | cut -f1)"
          if [ "$_CONTEXT_KIB" -gt $((_CONTEXT_MAX * 1024)) ]; then
            echo "error: MICROVM_CONTEXT=$MICROVM_CONTEXT changed while the launch was starting: it now takes $(((_CONTEXT_KIB + 1023) / 1024)) MiB; the limit is $_CONTEXT_MAX MiB (MICROVM_CONTEXT_MAX)." >&2
            exit 1
          fi
        fi
