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
                _l="EGRESS_ALLOWLIST · $(_tilde "$EGRESS_ALLOWLIST")"
                @av:gawk@/bin/awk -v l="${_l//\\/\\\\}" '{ print l "\t" $0 }' "$EGRESS_ALLOWLIST"
              fi
              if [ -n "${EGRESS_ALLOW:-}" ]; then
                printf '%s\n' "${EGRESS_ALLOW//,/ }" | tr ' ' '\n' | @av:gawk@/bin/awk '{ print "EGRESS_ALLOW\t" $0 }'
              fi
            } > "$_EGRESS_RULES.src"
            # awk -v reads escape sequences in a value, so every backslash in
            # one is doubled: a path or text that has one keeps it.
            _deny="${EGRESS_DENY:-}"
            @av:gawk@/bin/awk -f @av:egressRulesAwk@ \
              -v deny="${_deny//\\/\\\\}" -v mode="$EGRESS_POLICY" -v builtin="$EGRESS_BUILTIN" -v endpoints="${_EGRESS_EP_HOSTS//\\/\\\\}" \
              -v allowout="${_EGRESS_ALLOWLIST_FILE//\\/\\\\}" -v contractout="${_EGRESS_RULES//\\/\\\\}" \
              -v B="$_C_B" -v D="$_C_D" -v R="$_C_R" -v G="$_C_G" -v Y="$_C_Y" -v Z="$_C_0" \
              "$_EGRESS_RULES.src"
            rm -f "$_EGRESS_RULES.src"
