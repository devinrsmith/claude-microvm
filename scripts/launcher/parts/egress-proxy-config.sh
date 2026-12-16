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
