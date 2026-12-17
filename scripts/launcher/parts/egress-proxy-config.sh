            _EGRESS_EPS=""
            @av:egressEndpointJson@
            # EGRESS_ENDPOINTS', normalised up front (_EGRESS_USER_EPS): no budget,
            # and the tunnel as given — closed unless the user opened it.
            _EGRESS_EP_USER="$(@av:jq@/bin/jq -r 'map({prefix: ("/" + .name), upstream: .origin, header, allowedPaths, tunnel}
                + (if .credential.env then {keyEnv: .credential.env} else {keyFile: .credential.file} end)
                + (if .authScheme then {authScheme} else {} end) + (if .authUser then {authUser} else {} end) | tojson) | join(",")' <<< "${_EGRESS_USER_EPS:-[]}")"
            if [ -n "$_EGRESS_EP_USER" ]; then _EGRESS_EPS="$_EGRESS_EPS,$_EGRESS_EP_USER"; fi
            # Paths as jq strings, not pasted into the text: a \ or " in the
            # agent home would otherwise break the JSON, or add to it.
            @av:jq@/bin/jq -cn --arg mode "$_EGRESS_PROXY_MODE" --arg allow "$_EGRESS_ALLOWLIST_FILE" \
              --arg audit "$EGRESS_AUDIT" --arg port "$_EGRESS_PORTFILE" --arg usage "$_EGRESS_USAGE_FILE" \
              --argjson endpoints "[${_EGRESS_EPS#,}]" \
              '{listen: "127.0.0.1:0", mode: $mode, allowlistFile: $allow, auditLog: $audit, portFile: $port, usageFile: $usage, endpoints: $endpoints}' \
              > "$_EGRESS_PROXY_CFG"
            chmod 600 "$_EGRESS_PROXY_CFG"
