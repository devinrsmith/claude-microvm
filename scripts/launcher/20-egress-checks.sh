        # --- Egress policy (monitor / alert) ---
        # Passive observation of the guest's traffic via a QEMU filter-dump
        # object on the netdev. Neither mode blocks anything; the
        # enforcing modes (shadow, enforce) arrive with the egress proxy —
        # see README "Egress policy". Validated up front (with the settings,
        # above) so a typo cannot launch an unobserved session the user
        # believes is being watched.
        # EGRESS_BUILTIN=0 drops the built-in allowlists (microvm-policy's
        # common.txt and the flavor's own), leaving only EGRESS_ALLOWLIST and
        # EGRESS_ALLOW. The agent's model endpoints are on no allowlist — the
        # proxy reverse-proxies them under their own path grant — so they stay
        # reachable. (Checked with the settings, above.)
        # HOST_LOOPBACK=1 gives the unsealed modes back the path slirp always
        # had: the guest's gateway, 10.0.2.2 (fec0::2), is the host's loopback
        # — for a registry cache or a model server listening there. Off by
        # default. The sealed modes have no such path and ignore it. (Checked
        # with the settings, above.)
        # API_BUDGET_REQUESTS / API_BUDGET_TOKENS cap what the session may spend
        # on each model-API endpoint; the shadow/enforce proxy refuses past
        # them (403, audited over_budget). A spending limit asked for and not
        # applied is worse than none, so outside those policies it is an error,
        # not a warning (lib/settings.nix, above). What the schema cannot say:
        # a flavor whose tokens the proxy cannot count.
        @av:budgetTokensUncountable@
        # EGRESS_BUILTIN_TUNNEL: open|closed for the built-in model endpoints'
        # hosts, overriding each endpoint's default (egressEndpoints.tunnel;
        # README "Sealed modes"). Only the sealed modes have a proxy to apply it.
        # (Checked with the settings, above.)
        # EGRESS_ENDPOINTS: user-defined credentialed endpoints (README
        # "User-defined endpoints"), served by the sealed modes' proxy as the
        # model APIs are — the credential stays on the host. Checked here,
        # before anything starts, and normalised once (scripts/
        # egress-endpoints.jq) into _EGRESS_USER_EPS, which the proxy config,
        # the guest's env and git config, the contract and the launch record
        # all read; _EGRESS_USER_HOSTS feeds the contract's deny notes
        # (scripts/egress-rules.awk). Outside shadow/enforce it is an error, as
        # a budget is: nothing would hold the credential back (lib/settings.nix,
        # with the settings above).
        # tests/egress-config.nix extracts the region between these markers
        # and runs it on fixtures; keep it self-contained on EGRESS_ENDPOINTS,
        # EGRESS_POLICY, EXTRA_ENV and the credentials' own variables.
        # BEGIN egress-endpoints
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
        # END egress-endpoints
        # persistent: one agent home per project, kept across launches.
        # ephemeral: a fresh one for this launch, removed when it ends — see
        # "Agent home" below.
        case "$AGENT_HOME_MODE" in
          ephemeral)
            if [ -n "${AGENT_HOME:-}" ]; then
              echo "error: AGENT_HOME_MODE=ephemeral makes its own agent home for the launch; unset AGENT_HOME (got '$AGENT_HOME')" >&2
              exit 1
            fi ;;
        esac
        # The launcher's own host state — agent homes, the ephemeral ones and
        # their sweep, the egress logs beside them — must not lie inside the
        # work share, or the guest can write it: rewrite the record of its own
        # traffic, plant files in the next launch's home, or swap the paths
        # the sweep is about to remove. Nor may the work share lie inside that
        # state — the .ephemeral dir, another launch's home — which would hand
        # the guest every home there. An ephemeral launch refuses either; a
        # persistent one, which always ran like this, is warned.
        #
        # The data dir is checked both ways. An explicit AGENT_HOME is checked
        # by its parent, where its -egress/-cri/-store siblings live, and only
        # for lying inside the work share: a project beside ~/.my-agent-home
        # is inside that parent ($HOME) and is no overlap.
        _DATA_DIR="$(realpath -m "${XDG_DATA_HOME:-$HOME/.local/share}/@av:dataDirName@")"
        # Every launch's instance dir, its guest/env with API keys among them,
        # is in a runtime root: $RUNTIME/claude-microvm, or $RUNTIME/microvm-<ns>
        # for a namespace. A guest has no business in any of them, whichever
        # namespace it is in itself, so they are matched by their names, not
        # listed: that covers the roots of namespaces that have not launched
        # yet, and a tool's own microvm-* directory, which costs nothing.
        #
        # This is a guard against a mistaken WORK_DIR or share, such as
        # $XDG_RUNTIME_DIR itself, not a boundary: the files are the user's
        # own, and whoever can edit this launcher can remove the check. Paths
        # are compared as resolved (realpath), as for the data dir; a root that
        # is itself a symlink to somewhere else is not followed.
        #
        # Says how a resolved path meets a runtime root — it is inside one, or
        # contains them — and nothing if it clears them.
        _RT="$(realpath -m "$RUNTIME")"
        _runtime_overlap() { # resolved path
          local p="${1%/}" rel
          case "$p/" in
            "$_RT"/claude-microvm/*|"$_RT"/microvm-*/*)
              rel="${p#"$_RT"/}"
              echo "is inside $_RT/${rel%%/*}" ;;
            *)
              case "$_RT/" in "$p"/*) echo "contains $_RT/claude-microvm" ;; esac ;;
          esac
        }
        _STATE_IN=("$_DATA_DIR")
        if [ -n "${AGENT_HOME:-}" ]; then _STATE_IN+=("$(dirname "$(realpath -m "$AGENT_HOME")")"); fi
        # "" for WORK=/, so that "$_W"/* matches every absolute path.
        _W="${WORK%/}"
        _OVERLAP=""
        for _s in "${_STATE_IN[@]}"; do
          case "$_s/" in "$_W"/*) _OVERLAP="$_s is inside WORK_DIR=$WORK"; break ;; esac
        done
        case "$_W/" in "$_DATA_DIR"/*) _OVERLAP="WORK_DIR=$WORK is inside $_DATA_DIR" ;; esac
        if [ -n "$_OVERLAP" ]; then
          if [ "$AGENT_HOME_MODE" = ephemeral ]; then
            echo "error: $_OVERLAP, and the guest can write the work share; AGENT_HOME_MODE=ephemeral needs this launcher's state out of the guest's reach — use a WORK_DIR that neither contains it nor lies inside it" >&2
            exit 1
          fi
          echo "warning: $_OVERLAP: the guest can write this launcher's state through the work share (agent homes, egress logs)" >&2
        fi
        # The runtime root holds every running launch's env file, API keys and
        # all: a work share overlapping it would hand them to this guest. Not
        # one layout anyone relied on, so refused whatever the mode.
        _ov="$(_runtime_overlap "$_W")"
        if [ -n "$_ov" ]; then
          echo "error: WORK_DIR=$WORK $_ov, where every launch keeps its env file and API keys" >&2
          exit 1
        fi
