        _EGRESS_USER_EPS="[]"
        _EGRESS_USER_HOSTS=""
        if [ -n "${EGRESS_ENDPOINTS:-}" ]; then
          if [ ! -f "$EGRESS_ENDPOINTS" ] || [ ! -r "$EGRESS_ENDPOINTS" ]; then
            echo "error: EGRESS_ENDPOINTS=$EGRESS_ENDPOINTS is not a readable file" >&2
            exit 1
          fi
          if ! _EGRESS_EP_CHECK="$(@av:jq@/bin/jq -c \
                --argjson reserved @av:reservedEndpointNamesJson@ \
                --arg guest @av:egressGuestAddrArg@ \
                -f @av:egressEndpointsJq@ "$EGRESS_ENDPOINTS" 2>&1)"; then
            echo "error: EGRESS_ENDPOINTS=$EGRESS_ENDPOINTS is not valid JSON: $_EGRESS_EP_CHECK" >&2
            exit 1
          fi
          # jq reads an empty or blank file as no document at all, and says
          # nothing; [] is the way to name no endpoints.
          if [ -z "$_EGRESS_EP_CHECK" ]; then
            echo "error: EGRESS_ENDPOINTS=$EGRESS_ENDPOINTS holds no JSON document (an empty list is [])" >&2
            exit 1
          fi
          if [ "$(@av:jq@/bin/jq -r 'has("errors")' <<< "$_EGRESS_EP_CHECK")" = true ]; then
            echo "error: EGRESS_ENDPOINTS=$EGRESS_ENDPOINTS:" >&2
            @av:jq@/bin/jq -r '.errors[] | "       " + .' <<< "$_EGRESS_EP_CHECK" >&2
            exit 1
          fi
          _EGRESS_USER_EPS="$(@av:jq@/bin/jq -c '.endpoints' <<< "$_EGRESS_EP_CHECK")"
          # What only the host can tell: the credential is there. Names only
          # in every message, never a value.
          _EGRESS_EP_BAD=0
          while IFS=$'\t' read -r _n _kind _c; do
            _env="" _file=""
            if [ "$_kind" = env ]; then _env="$_c"; else _file="$_c"; fi
            if [ -n "$_env" ] && [ -z "${!_env:-}" ]; then
              echo "error: EGRESS_ENDPOINTS: $_n: credential.env $_env is not set (or empty) on the host" >&2
              _EGRESS_EP_BAD=1
            elif [ -n "$_file" ] && { [ ! -f "$_file" ] || [ ! -r "$_file" ]; }; then
              echo "error: EGRESS_ENDPOINTS: $_n: credential.file $_file is not a readable file" >&2
              _EGRESS_EP_BAD=1
            fi
            # EXTRA_ENV forwarding the same variable hands the guest what the
            # endpoint exists to keep out of it.
            _EX=",${EXTRA_ENV:-},"; _EX="${_EX//[[:space:]]/}"
            if [ -n "$_env" ] && [[ "$_EX" == *",$_env,"* || "$_EX" == *",$_env="* ]]; then
              echo "warning: EGRESS_ENDPOINTS: $_n: EXTRA_ENV forwards $_env, its credential, into the guest" >&2
            fi
          done < <(@av:jq@/bin/jq -r '.[] | [.name, (.credential | keys[0]), (.credential.env // .credential.file)] | @tsv' <<< "$_EGRESS_USER_EPS")
          [ "$_EGRESS_EP_BAD" = 0 ] || exit 1
          # "<host>\t<name>\t<rule>\t<rule>…", one line per endpoint.
          _EGRESS_USER_HOSTS="$(@av:jq@/bin/jq -r '.[] | [.host, .name] + .allowedPaths | join("\t")' <<< "$_EGRESS_USER_EPS")"
        fi
