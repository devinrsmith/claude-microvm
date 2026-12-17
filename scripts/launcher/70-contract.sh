@av:part-configure@
        # --- Session contract (Phase 11): what this run can reach, printed
        # before boot so a surprise is visible while it is still cheap. Names
        # only for credentials — values never appear here.
        _CONTRACT_KEYS=""
        @av:contractKeyChecks@
        # One row per concern: label, a status dot (green: contained, yellow:
        # worth knowing, red: the host is exposed), what it means, and a dim
        # hint at the knob that changes it.
        _dot() { case "$1" in ok) printf '%s● %s' "$_C_G" "$_C_0" ;; warn) printf '%s● %s' "$_C_Y" "$_C_0" ;; bad) printf '%s● %s' "$_C_R" "$_C_0" ;; *) printf '  ' ;; esac; }
        _row() { printf '  %s%-11s%s %s%s\n' "$_C_B" "$1" "$_C_0" "$(_dot "$2")" "$3"; }
        _cont() { printf '                %s\n' "$1"; }
        _hint() { printf '                %s%s%s\n' "$_C_D" "$1" "$_C_0"; }
        echo
        echo "$_C_B── session contract$_C_0 $_C_D· @av:agentName@$_C_0 @av:contractRule@"
        if [ "$WORKSPACE_MODE" = "ephemeral" ]; then
          _row project ok "$(_tilde "$WORK") → /work, EPHEMERAL"
          _cont "writes stay in the VM and vanish at poweroff"
          _hint "vm-work-diff lists them; copy keepers to /home/agent"
        else
          _row project warn "$(_tilde "$WORK") → /work, read-write"
          _cont "edits appear on the host instantly"
          _hint "WORKSPACE_MODE=ephemeral keeps them in the VM"
        fi
        if [ "$WORK_CACHE" != "auto" ]; then
          _cont "virtiofs cache: $WORK_CACHE"
        fi
        if [ -n "$START_DIR" ]; then
          _cont "the agent starts in $START_DIR"
        fi
        _row "agent home" "" "$(_tilde "$AGENT_DIR") → /home/agent"
        if [ "$AGENT_HOME_MODE" = ephemeral ]; then
          _cont "this launch only: removed when it ends, CRI and store images with it"
          _cont "egress logs kept in $(_tilde "$PROJECT_HOME")-egress"
        else
          _cont "persists across sessions"
          _hint "AGENT_HOME_MODE=ephemeral starts from an empty one"
        fi
        # The third share, and the one API keys arrive by: what this launch
        # hands the guest (see "Instance dir"). Listed as it actually is.
        _GUEST_HOLDS="env"
        if [ -d "$INSTANCE_GUEST/ca-certs" ]; then _GUEST_HOLDS="$_GUEST_HOLDS, CA certs"; fi
        if [ -f "$INSTANCE_GUEST/nix-db.sqlite" ]; then _GUEST_HOLDS="$_GUEST_HOLDS, nix DB snapshot"; fi
        if [ -n "$CONTEXT" ]; then _GUEST_HOLDS="$_GUEST_HOLDS, context"; fi
        if [ -f "$INSTANCE_GUEST/gitconfig" ]; then _GUEST_HOLDS="$_GUEST_HOLDS, git config (EGRESS_ENDPOINTS)"; fi
        _row "guest share" ok "this launch only → /run/microvm, read-only to the guest"
        _cont "$_GUEST_HOLDS; removed when the launch ends"
        # The context is what sets this launch apart from others like it, so
        # where it came from and how much of it there is are shown. Files are
        # counted one character each, so a name with a newline in it is one.
        if [ -n "$CONTEXT" ]; then
          _CONTEXT_FILES="$(find "$INSTANCE_GUEST/context" -type f -printf x | wc -c)"
          _CONTEXT_SIZE="$(du -sh "$INSTANCE_GUEST/context" | cut -f1)"
          _cont "context: $(_tilde "$CONTEXT") → /run/microvm/context ($_CONTEXT_FILES file$([ "$_CONTEXT_FILES" = 1 ] || echo s), $_CONTEXT_SIZE)"
        else
          _hint "MICROVM_CONTEXT=<file or dir> hands this launch data of its own"
        fi
        for _i in "${!_SHARE_NAMES[@]}"; do
          if [ "${_SHARE_RO[$_i]}" = 1 ]; then
            _row share ok "$(_tilde "${_SHARE_HOST[$_i]}") → ${_SHARE_MP[$_i]}, read-only to the guest"
          else
            _row share warn "$(_tilde "${_SHARE_HOST[$_i]}") → ${_SHARE_MP[$_i]}, read-write"
            _cont "the guest's writes land on the host"
          fi
          _hint "${_SHARE_NAMES[$_i]}, from ${_SHARE_VARS[$_i]}"
        done
        if [ "${WORKSPACE_GUARD:-}" = "1" ]; then
          _row workspace ok "guard on — host-executed config is read-only in the guest"
          _hint ".git/hooks, .git/config, .mcp.json, .claude/{commands,agents}, .envrc@av:guardDepthHint@"
        else
          _row workspace warn "guard off — the guest may write host-executed config"
          _hint "WORKSPACE_GUARD=1 makes .git/hooks, .mcp.json, .envrc, … read-only"
        fi
        case "$EGRESS_POLICY" in
          open)
            _row egress bad "open — unrestricted, nothing recorded"
            _hint "EGRESS_POLICY=monitor to observe, shadow/enforce to seal" ;;
          monitor)
            _row egress warn "monitor — every flow recorded, nothing blocked"
            _hint "summary at session end; reports in $(_tilde "$EGRESS_DIR")" ;;
          alert)
            _row egress warn "alert — every flow recorded, off-list ones flagged live"
            _hint "$(_tailf "$EGRESS_DIR/latest.alerts.log")" ;;
          shadow)
            _row egress warn "shadow — sealed; the proxy is the only way out but blocks nothing"
            _cont "would_deny lines show what enforce would block"
            _hint "$(_tailf "$EGRESS_DIR/latest.audit.jsonl")" ;;
          enforce)
            _row egress ok "enforce — sealed; the proxy is the only way out, allowlist enforced"
            _cont "tools see only '403 from proxy' for a denied host"
            _hint "$(_tailf "$EGRESS_DIR/latest.audit.jsonl")" ;;
        esac
        case "$EGRESS_POLICY" in open|monitor|alert)
          if [ "$HOST_LOOPBACK" = 1 ]; then
            _row loopback bad "the host's: 10.0.2.2 and fec0::2 reach its 127.0.0.1 and ::1"
            _hint "without HOST_LOOPBACK=1 they do not"
          else
            _row loopback ok "the host's is out of reach: 10.0.2.2 is not the host (passt)"
            _cont "checked at boot: if the guest reaches a canary there (port $_CANARY_PORT), the agent does not start"
            _hint "HOST_LOOPBACK=1 opens it, e.g. for a registry cache there"
          fi ;;
        esac
        if [ -n "$_EGRESS_RULES" ] && [ -f "$_EGRESS_RULES" ]; then
          cat "$_EGRESS_RULES"
        fi
        case "$EGRESS_POLICY" in
          shadow|enforce)
            if [ -n "$_CONTRACT_KEYS" ]; then
              _row "credentials" ok "${_CONTRACT_KEYS# } — placeholders in the guest, real keys stay with the proxy"
            else
              _row "credentials" "" "no API keys (OAuth passes through the proxy)"
            fi
            # The built-in endpoints' tunnels (egressEndpoints.tunnel,
            # EGRESS_BUILTIN_TUNNEL): closed keeps a token of the guest's own
            # on the endpoint's paths and budget — in enforce. Shadow refuses
            # nothing: it records the tunnel as would_deny and lets it through.
            while IFS=$'\t' read -r _h _t; do
              if [ "$_t" = closed ] && [ "$EGRESS_POLICY" = shadow ]; then
                _hint "$_h: tunnel closed in enforce only — shadow records it (would_deny) and lets a token of the guest's own through"
              elif [ "$_t" = closed ]; then
                _cont "$_h: tunnel closed — the guest's own token reaches only the endpoint's paths"
              else
                _hint "$_h: tunnel open — a token of the guest's own reaches every path (EGRESS_BUILTIN_TUNNEL=closed)"
              fi
            done < <(@av:jq@/bin/jq -r --argjson builtin @av:endpointPrefixesJson@ \
              '.endpoints[] | select(.prefix as $p | $builtin | index($p)) | [(.upstream | sub("^https://"; "")), .tunnel] | @tsv' "$_EGRESS_PROXY_CFG")
            if [ -n "${API_BUDGET_REQUESTS:-}${API_BUDGET_TOKENS:-}" ]; then
              _BUDGET_DESC=""
              [ -n "${API_BUDGET_REQUESTS:-}" ] && _BUDGET_DESC="$API_BUDGET_REQUESTS requests"
              [ -n "${API_BUDGET_TOKENS:-}" ] && _BUDGET_DESC="${_BUDGET_DESC:+$_BUDGET_DESC, }$API_BUDGET_TOKENS tokens"
              _row "api budget" ok "$_BUDGET_DESC per model endpoint — refused (403) past it"
              @av:meteredOnlyNote@
            else
              _row "api budget" "" "none — the proxy records what the session spends"
              _hint "API_BUDGET_TOKENS / API_BUDGET_REQUESTS cap it"
            fi
            # EGRESS_ENDPOINTS, one row each: the credential by its name or
            # key file, never its value. An open tunnel is the endpoint's way
            # round: a credential of the guest's own reaches every path.
            while IFS=$'\t' read -r _n _up _nr _rules _cred _tun _var _git; do
              if [ "$_tun" = closed ] && [ "$EGRESS_POLICY" = shadow ]; then
                _row endpoint ok "$_n → $_up, credential $_cred, tunnel closed in enforce (shadow records it)"
              elif [ "$_tun" = closed ]; then
                _row endpoint ok "$_n → $_up, credential $_cred, tunnel closed"
              else
                _row endpoint warn "$_n → $_up, credential $_cred, tunnel open (bypassable)"
              fi
              _cont "$_nr: $_rules"
              _hint "$_var${_git:+ · git: $_git}"
            done < <(@av:jq@/bin/jq -r --arg home "$HOME" '.[] | [.name, .upstream,
                "\(.rules | length) rule\(if (.rules | length) == 1 then "" else "s" end)", (.rules | join(", ")),
                ((if .credential.env then .credential.env else (.credential.file | if startswith($home + "/") then "~" + ltrimstr($home) else . end) end)
                  + " (" + (if .header == "authorization" then .authScheme + (if .authUser then " " + .authUser else "" end) else .header end) + ")"),
                .tunnel, .var, (if .git then "\(.upstream)/, ssh://git@\(.host)/, git@\(.host): go through it" else "" end)] | join("\t")' <<< "$_EGRESS_USER_EPS")
            if [ "$EGRESS_POLICY" = shadow ] && [ "$_EGRESS_USER_EPS" != "[]" ]; then
              _cont "shadow forwards every request, a closed tunnel's too, but adds an endpoint's credential only where its rules allow"
            fi ;;
          *)
            if [ -n "$_CONTRACT_KEYS" ]; then
              _row "credentials" warn "${_CONTRACT_KEYS# } — real keys inside the guest"
              _hint "EGRESS_POLICY=shadow|enforce keeps them with the host-side proxy"
            else
              _row "credentials" "" "no API keys"
            fi ;;
        esac
        if [ -n "$_CONTRACT_EXTRA" ]; then
          _row "extra env" warn "${_CONTRACT_EXTRA# } (EXTRA_ENV, values not shown)"
        fi
        # A host variable named like the agent's own settings, which the
        # guest does not get: exported on the host, it does nothing.
        _UNFORWARDED="$(_cfg_unforwarded "$_CONTRACT_EXTRA")"
        if [ -n "$_UNFORWARDED" ]; then
          _row "host env" warn "${_UNFORWARDED// /, }: set on the host, not passed to the guest"
          _hint "EXTRA_ENV=<name> forwards one"
        fi
        if [ "$CRI_ATTACH" -eq 1 ]; then
          if [ -n "${ENABLE_CRI:-}" ]; then
            _row containers "" "$ENABLE_CRI — storage disk attached, ${CRI_STORAGE_SIZE} MiB cap at creation"
          else
            _row containers "" "runtimes off; the existing storage disk stays attached"
          fi
        else
          _row containers "" "off"
        fi
        if [ -n "$REGISTRY_MIRRORS" ]; then
          case "$EGRESS_POLICY" in
            shadow|enforce) _cont "registry mirrors: ignored under the seal" ;;
            *)              _cont "registry mirrors: ${REGISTRY_MIRRORS//,/, }" ;;
          esac
        fi
        _row resources "" "${VM_MEM} MiB RAM · $VM_VCPU vCPUs@av:storeResources@"
        if [ "$_TIMEOUT_S" -gt 0 ]; then
          _cont "wall-clock limit $VM_TIMEOUT: then the power button, and quit $VM_TIMEOUT_GRACE later"
        fi
        # Where the settings that are not defaults came from (05-config.sh).
        _CFG_LINES="$(_cfg_contract)"
        if [ -n "$_CFG_LINES" ]; then
          _first=1
          while IFS= read -r _l; do
            if [ "$_first" = 1 ]; then _row settings "" "$_l"; _first=0; else _cont "$_l"; fi
          done <<< "$_CFG_LINES"
          _hint "--show-config lists every setting, its value and where it came from"
        fi
        # The handle on this launch from outside the VM: its units, its slice,
        # its journal tag and its instance dir all carry the ID.
        _row launch "" "$NAME · $ID · $INSTANCE_DIR/"
        # microvm-stop presses the VM's power button over QMP, so the guest
        # shuts down cleanly and this launcher cleans up — with or without a
        # scope. Stopping the slice is no substitute: it kills QEMU outright,
        # and without a scope it would stop only the daemons, leaving the VM
        # running on shares that have gone. Named as this launcher was run,
        # since it ships beside it (./result/bin/microvm-stop after `make`).
        case "$0" in
          */*) _STOP_CMD="$(dirname -- "$0")/microvm-stop" ;;
          *) _STOP_CMD=microvm-stop ;;
        esac
        [ -x "$_STOP_CMD" ] || _STOP_CMD=microvm-stop
        _hint "stop: ${NAMESPACE:+MICROVM_NAMESPACE=$NAMESPACE }$_STOP_CMD $ID"
        echo "$_C_D────────────────────────────────────────────────────────────────────────────────$_C_0"
        # The contract is the last thing before the kernel's boot log scrolls
        # it away, so pause on it — but only with a terminal to read it and a
        # human to press the key. A pipe or NO_PAUSE=1 skips straight to boot;
        # a one-shot run (AGENTS_ARGS with -p) started at a terminal still waits.
        # At the pause, c configures (parts/configure.sh): with changes, this
        # launch stops what it started and starts over, so the contract is
        # shown again for the new settings.
        if [ -t 0 ] && [ "${NO_PAUSE:-0}" != "1" ]; then
          while :; do
            read -r -p "press Enter to boot, or c and Enter to configure (NO_PAUSE=1 to skip this) … " _ans || _ans=""
            case "$_ans" in
              c|C)
                if [ -z "${_MICROVM_ENV0_FD:-}" ]; then
                  echo "configure is not available: the launcher could not keep the environment it started with (no temporary file)" >&2
                elif _configure; then
                  echo "starting over with the new settings" >&2
                  cleanup
                  trap - EXIT
                  # Its locks are this launch's: the next one takes its own.
                  for _fd in "${_INSTANCE_LOCK_FD:-}" "${_EPHEMERAL_LOCK_FD:-}"; do
                    if [ -n "$_fd" ]; then exec {_fd}>&-; fi
                  done
                  _relaunch ${_UI_ENV+"${_UI_ENV[@]}"}
                fi ;;
              *) break ;;
            esac
          done
        fi
        # The start's environment is for starting over at the pause, which
        # is past: nothing after this, QEMU least of all, gets it.
        if [ -n "${_MICROVM_ENV0_FD:-}" ]; then
          exec {_MICROVM_ENV0_FD}<&-
          unset _MICROVM_ENV0_FD
        fi

        # The launch record, as of boot. Names only, never values, as in the
        # contract. Written whole: a file of its own, made owner-only and new
        # by mktemp (never one that was there before), renamed into place.
        # Fails, leaving no temporary file, on any error: the caller decides
        # what a record it could not write means.
        _record_write () { # json
          local tmp
          [ -n "$1" ] || return 1
          tmp="$(mktemp "$_RECORD.XXXXXX" 2>/dev/null)" || return 1
          if ! { printf '%s\n' "$1" > "$tmp" && mv -f "$tmp" "$_RECORD"; } 2>/dev/null; then
            rm -f "$tmp"
            return 1
          fi
        }
        _RECORD_JSON=""
        if [ -n "$_RECORD" ]; then
          # Split on spaces only: set -f, in a subshell of its own, keeps a deny
          # such as *.example.org from matching files.
          _words () ( set -f; @av:jq@/bin/jq -cn '$ARGS.positional' --args $1 )
          _DENY_WORDS="${EGRESS_DENY:-}"; _DENY_WORDS="${_DENY_WORDS//,/ }"
          _ALLOW_SHA=""
          if [ -n "$_EGRESS_ALLOWLIST_FILE" ] && [ -f "$_EGRESS_ALLOWLIST_FILE" ]; then
            _ALLOW_SHA="$(sha256sum "$_EGRESS_ALLOWLIST_FILE" | cut -d' ' -f1)"
          fi
          # What the guest was handed as context: the host path and what the copy holds.
          _REC_CONTEXT_FILES=0; _REC_CONTEXT_BYTES=0
          if [ -n "$CONTEXT" ]; then
            _REC_CONTEXT_FILES="$(find "$INSTANCE_GUEST/context" -type f -printf x | wc -c)"
            _REC_CONTEXT_BYTES="$(find "$INSTANCE_GUEST/context" -type f -printf '%s\n' | @av:gawk@/bin/awk '{ s += $1 } END { print s + 0 }')"
          fi
          _RECORD_JSON="$(@av:jq@/bin/jq -cn \
            --arg context "$CONTEXT" --argjson contextFiles "$_REC_CONTEXT_FILES" --argjson contextBytes "$_REC_CONTEXT_BYTES" \
            --arg id "$ID" --arg flavor @av:agentNameArg@ --arg booted "$(date -u +%Y-%m-%dT%H:%M:%SZ)" \
            --arg work "$WORK" --arg workspaceMode "$WORKSPACE_MODE" --arg guard "${WORKSPACE_GUARD:-}" \
            --arg agentHome "$AGENT_DIR" --arg agentHomeMode "$AGENT_HOME_MODE" \
            --argjson shares "$_SHARES_JSON" \
            --argjson timeout "$_TIMEOUT_S" --argjson grace "$_GRACE_S" \
            --arg mem "$VM_MEM" --arg vcpu "$VM_VCPU" \
            --arg policy "$EGRESS_POLICY" --arg builtin "$EGRESS_BUILTIN" \
            --argjson deny "$(_words "$_DENY_WORDS")" \
            --arg allowlist "$_EGRESS_ALLOWLIST_FILE" --arg allowlistSha256 "$_ALLOW_SHA" --arg auditLog "$EGRESS_AUDIT" \
            --arg usageFile "$EGRESS_USAGE" --arg budgetRequests "${API_BUDGET_REQUESTS:-}" --arg budgetTokens "${API_BUDGET_TOKENS:-}" \
            --argjson endpoints @av:builtinEndpointsJson@ \
            --arg builtinTunnel "${EGRESS_BUILTIN_TUNNEL:-}" \
            --argjson userEndpoints "$(@av:jq@/bin/jq -c 'map({name, prefix: ("/" + .name), upstream, allowedPaths: .rules, usage: null, tunnel, builtin: false, credential, git})' <<< "$_EGRESS_USER_EPS")" \
            --argjson keys "$(_words "$_CONTRACT_KEYS")" --argjson extraEnv "$(_words "$_CONTRACT_EXTRA")" \
            --arg userFile "$_CFG_USER_USED" --arg projectFile "$_CFG_PROJECT" --arg projectSha "$_CFG_PROJECT_SHA" --arg profile "$_CFG_PROFILE" \
            --argjson origins "$(_cfg_origins_json)" \
            '{version: 1, id: $id, flavor: $flavor, booted: $booted,
              workspace: {dir: $work, mode: $workspaceMode, guard: ($guard == "1")},
              agentHome: {dir: $agentHome, mode: $agentHomeMode},
              context: (if $context == "" then null else {path: $context, files: $contextFiles, bytes: $contextBytes} end),
              shares: $shares,
              timeout: (if $timeout == 0 then null else {seconds: $timeout, graceSeconds: $grace} end),
              resources: {memMiB: ($mem | tonumber? // $mem), vcpus: ($vcpu | tonumber? // $vcpu)},
              egress: {policy: $policy, builtinAllowlists: ($builtin == "1"), deny: $deny,
                       allowlist: (if $allowlist == "" then null else {file: $allowlist, sha256: $allowlistSha256} end),
                       auditLog: (if $auditLog == "" then null else $auditLog end),
                       usageFile: (if $usageFile == "" then null else $usageFile end),
                       apiBudget: (if $budgetRequests == "" and $budgetTokens == "" then null
                                   else {maxRequests: ($budgetRequests | tonumber? // null), maxTokens: ($budgetTokens | tonumber? // null)} end),
                       endpoints: (if ($policy == "shadow" or $policy == "enforce") then ($endpoints | map(if $builtinTunnel != "" then .tunnel = $builtinTunnel else . end)) + $userEndpoints else [] end)},
              env: {apiKeys: $keys, extraEnv: $extraEnv, devShellFromHost: false},
              config: {userFile: (if $userFile == "" then null else $userFile end),
                       projectFile: (if $projectFile == "" then null else {path: $projectFile, sha256: $projectSha} end),
                       profile: (if $profile == "" then null else $profile end),
                       origins: $origins},
              ended: null}')"
          # Evidence the launch cannot give is a launch that should not run.
          if ! _record_write "$_RECORD_JSON"; then
            echo "error: cannot write LAUNCH_RECORD=$LAUNCH_RECORD" >&2
            exit 1
          fi
        fi

