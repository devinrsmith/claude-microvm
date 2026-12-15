# The shadow/enforce proxy config is assembled by generated shell in the
# launcher, and its one hard requirement is invisible to eval-level checks:
# the JSON it emits must be exactly what microvm-policy's proxy parses — both
# sides of the contract reject unknown or malformed fields. Extract the region from the
# *built* claude runner (so Nix-to-shell escaping is covered, like
# settings-seed) and feed its output to the real egress-proxy binary, in both
# key modes: host key present (injection) and absent (OAuth passthrough),
# and with the API_BUDGET_* caps the launcher passes on.
#
# EGRESS_ENDPOINTS (README "User-defined endpoints"): the launcher's check
# and normalisation (its own region), the user endpoints in the proxy config
# and the real proxy applying their rules, base path and closed tunnel; every
# refusal of a bad file, before anything starts; and a whole launch, systemd
# and QEMU stubbed (tests/lib/stubbed-launcher.nix): the endpoint URLs in
# the guest env, the credential by name only, the git config git reads, and
# the session contract's rows.
{ pkgs, lib, runner, egressProxy }:

let
  harness = import ./lib/stubbed-launcher.nix { inherit pkgs runner; };
in
pkgs.runCommand "egress-config" { nativeBuildInputs = [ pkgs.jq pkgs.curl pkgs.git pkgs.socat pkgs.sqlite ]; } ''
  script=${runner}/bin/microvm-run
  awk '/# BEGIN egress-proxy-config/{f=1;next} /# END egress-proxy-config/{f=0} f' "$script" > region.sh
  if [ ! -s region.sh ]; then
    echo "FAIL: no egress-proxy-config region found in the runner — did the markers move?" >&2
    exit 1
  fi

  echo "github.com" > allow.txt
  export _EGRESS_PROXY_CFG=$PWD/cfg.json
  export _EGRESS_PROXY_MODE=enforce
  export _EGRESS_ALLOWLIST_FILE=$PWD/allow.txt
  export EGRESS_AUDIT=$PWD/audit.jsonl
  export _EGRESS_PORTFILE=$PWD/port
  export _EGRESS_USAGE_FILE=$PWD/usage.json _EGRESS_BUDGET_REQUESTS= _EGRESS_BUDGET_TOKENS=

  fail=0
  ok ()  { echo "ok: $1"; }
  bad () { echo "FAIL: $1" >&2; fail=1; }

  # The proxy exits 0 only on a served shutdown, so "came up" is the portfile
  # appearing; a config the loader rejects dies before writing it.
  starts () {
    rm -f port
    env "$@" ${egressProxy}/bin/egress-proxy -config cfg.json > proxy.log 2>&1 &
    _pid=$!
    for _ in $(seq 1 50); do
      [ -s port ] && break
      sleep 0.1
    done
    kill $_pid 2>/dev/null || true
    wait $_pid 2>/dev/null || true
    [ -s port ]
  }

  ( set -euo pipefail; export ANTHROPIC_API_KEY=host-held; . ./region.sh )
  if grep -q '"keyEnv":"ANTHROPIC_API_KEY"' cfg.json; then
    ok "a host-held key is named for injection"
  else
    bad "config does not name the key env: $(cat cfg.json)"
  fi
  # microvm-policy#14: Claude's endpoint closes api.anthropic.com's tunnel by
  # default; EGRESS_BUILTIN_TUNNEL=open opens it again.
  if [ "$(jq -c '[.endpoints[].tunnel] | unique' cfg.json)" = '["closed"]' ]; then
    ok "the built-in Claude endpoint closes its tunnel by default"
  else
    bad "built-in endpoint tunnel: $(cat cfg.json)"
  fi
  ( set -euo pipefail; export EGRESS_BUILTIN_TUNNEL=open; . ./region.sh )
  if [ "$(jq -c '[.endpoints[].tunnel] | unique' cfg.json)" = '["open"]' ]; then
    ok "EGRESS_BUILTIN_TUNNEL=open opens it"
  else
    bad "EGRESS_BUILTIN_TUNNEL=open: $(cat cfg.json)"
  fi
  ( set -euo pipefail; export ANTHROPIC_API_KEY=host-held; . ./region.sh )
  if [ "$(stat -c %a cfg.json)" = "600" ]; then
    ok "config file is mode 600"
  else
    bad "config file is not mode 600"
  fi
  if starts ANTHROPIC_API_KEY=host-held; then
    ok "egress-proxy accepts the generated config (injection mode)"
  else
    bad "egress-proxy refused the generated config: $(cat proxy.log)"
  fi

  ( set -euo pipefail; . ./region.sh )
  if grep -q '"keyEnv":""' cfg.json; then
    ok "an absent host key becomes OAuth passthrough"
  else
    bad "config did not fall back to passthrough: $(cat cfg.json)"
  fi
  if starts; then
    ok "egress-proxy accepts the generated config (passthrough mode)"
  else
    bad "egress-proxy refused the passthrough config: $(cat proxy.log)"
  fi

  if [ "$(jq -c '.endpoints[0] | [.usage, .budget]' cfg.json)" = '["anthropic",null]' ] && [ "$(jq -r .usageFile cfg.json)" = "$PWD/usage.json" ]; then
    ok "without API_BUDGET_* the endpoint is metered, uncapped, and the usage file named"
  else
    bad "unbudgeted config: $(cat cfg.json)"
  fi
  [ -s usage.json ] && ok "the proxy writes the usage file as it starts" || bad "no usage file at start: $(cat proxy.log)"

  # API_BUDGET_REQUESTS / API_BUDGET_TOKENS, as the launcher passes them on;
  # either alone is a budget, the other limit 0 (none).
  for b in "3 1000" "3 -" "- 1000"; do
    set -- $b
    r=$1 t=$2; [ "$r" = - ] && r=""; [ "$t" = - ] && t=""
    ( set -euo pipefail; export _EGRESS_BUDGET_REQUESTS=$r _EGRESS_BUDGET_TOKENS=$t; . ./region.sh )
    want="{\"maxRequests\":''${r:-0},\"maxTokens\":''${t:-0}}"
    if [ "$(jq -c '.endpoints[0].budget' cfg.json)" = "$want" ] && starts; then
      ok "a budget of $b is passed on as $want, and the proxy accepts it"
    else
      bad "budget $b: $(jq -c '.endpoints[0]' cfg.json), proxy: $(cat proxy.log)"
    fi
  done

  # --- EGRESS_ENDPOINTS (README "User-defined endpoints") ----------------------
  # The launcher's check and normalisation, extracted like the proxy config;
  # its output feeds the region above, and the result the real proxy.
  awk '/# BEGIN egress-endpoints/{f=1;next} /# END egress-endpoints/{f=0} f' "$script" > endpoints.sh
  [ -s endpoints.sh ] || { echo "FAIL: no egress-endpoints region in the runner" >&2; exit 1; }
  echo '{"value":"file-held","expires_at":"2099-01-01T00:00:00Z"}' > key.json
  cat > eps.json <<EOF
  [ { "name": "forge", "upstream": "https://forgejo.example", "credential": {"env": "FORGE_TOKEN"},
      "auth": {"scheme": "basic", "user": "agent-bot"},
      "rules": ["GET /team/app.git/info/refs", "POST /team/app.git/git-upload-pack\$", "POST  /team/*/git-receive-pack\$"],
      "git": true },
    { "name": "reg-1", "upstream": "https://reg.example:8443/api", "credential": {"file": "$PWD/key.json"},
      "header": "private-token", "rules": ["/v2"], "tunnel": "open" } ]
  EOF
  endpoints () { # then env assignments; leaves user-eps.json and user-hosts.txt
    ( set -euo pipefail; export "$@"; . ./endpoints.sh
      printf '%s' "$_EGRESS_USER_EPS" > user-eps.json; printf '%s' "$_EGRESS_USER_HOSTS" > user-hosts.txt )
  }
  if endpoints EGRESS_POLICY=enforce EGRESS_ENDPOINTS=$PWD/eps.json FORGE_TOKEN=forge-secret 2>ep.err; then
    ok "a valid EGRESS_ENDPOINTS passes the launcher's check"
  else bad "a valid EGRESS_ENDPOINTS was refused: $(cat ep.err)"; fi
  if [ "$(jq -c '[.[] | [.var, .url, .tunnel, .git, .rules[2]]]' user-eps.json)" = \
       '[["EGRESS_ENDPOINT_FORGE_URL","http://10.0.2.100:3128/forge","closed",true,"POST /team/*/git-receive-pack$"],["EGRESS_ENDPOINT_REG_1_URL","http://10.0.2.100:3128/reg-1/api","open",false,null]]' ]; then
    ok "each endpoint gets EGRESS_ENDPOINT_<NAME>_URL (a base path included), tunnel closed unless opened, rules normalised"
  else bad "normalised: $(cat user-eps.json)"; fi
  if [ "$(cut -f1,2,3 user-hosts.txt | tr '\t' '|' | paste -sd';')" = 'forgejo.example|forge|GET /team/app.git/info/refs;reg.example|reg-1|/api/v2' ]; then
    ok "the contract's endpoint hosts are tab-separated, so a rule with a method survives"
  else bad "endpoint hosts: $(cat -A user-hosts.txt)"; fi

  ( set -euo pipefail; _EGRESS_USER_EPS=$(cat user-eps.json); . ./region.sh )
  if [ "$(jq -c '.endpoints[1:]' cfg.json)" = '[{"prefix":"/forge","upstream":"https://forgejo.example","header":"authorization","allowedPaths":["GET /team/app.git/info/refs","POST /team/app.git/git-upload-pack$","POST /team/*/git-receive-pack$"],"tunnel":"closed","keyEnv":"FORGE_TOKEN","authScheme":"basic","authUser":"agent-bot"},{"prefix":"/reg-1","upstream":"https://reg.example:8443","header":"private-token","allowedPaths":["/api/v2"],"tunnel":"open","keyFile":"'"$PWD"'/key.json"}]' ]; then
    ok "user endpoints follow the built-in one: origin upstream, base path in the rules, keyEnv/keyFile, auth scheme, tunnel"
  else bad "proxy config: $(jq -c '.endpoints' cfg.json)"; fi
  if grep -q 'forge-secret\|file-held' cfg.json; then bad "a credential value is in the proxy config"; else ok "no credential value in the proxy config"; fi

  # The real proxy on it. No network here: a request the rules grant gets as
  # far as dialing upstream (502), one they do not is refused (403), and the
  # forge's closed tunnel refuses CONNECT to its host though it is allowlisted.
  printf 'github.com\nforgejo.example\n' > allow.txt
  rm -f port  # the port of the proxy that starts() ran above, gone
  FORGE_TOKEN=forge-secret ${egressProxy}/bin/egress-proxy -config cfg.json > proxy.log 2>&1 &
  pid=$!
  for _ in $(seq 1 50); do [ -s port ] && break; sleep 0.1; done
  [ -s port ] || bad "egress-proxy refused the config with user endpoints: $(cat proxy.log)"
  addr="$(cat port)"; addr="127.0.0.1:''${addr##*:}"
  code () { curl -s -o /dev/null -w '%{http_code}' --max-time 10 "$@" || true; }
  [ "$(code "http://$addr/forge/team/app.git/info/refs?service=git-upload-pack")" = 502 ] \
    && ok "a granted git request passes the proxy's rules" || bad "granted fetch: not 502"
  [ "$(code -X POST -d x "http://$addr/forge/team/other.git/git-receive-pack")" = 502 ] \
    && ok "* grants a push to any repository of the owner" || bad "owner-scoped push: not 502"
  [ "$(code "http://$addr/forge/other/app.git/info/refs")" = 403 ] \
    && ok "a request outside the rules is refused" || bad "ungranted path: not 403"
  [ "$(code -X POST -d x "http://$addr/forge/team/app.git/info/refs")" = 403 ] \
    && ok "a rule's method binds: POST to a GET rule is refused" || bad "method: not 403"
  [ "$(code "http://$addr/reg-1/api/v2/x")" = 502 ] && [ "$(code "http://$addr/reg-1/v2/x")" = 403 ] \
    && ok "an upstream's base path prefixes every rule" || bad "base path: $(code "http://$addr/reg-1/api/v2/x") $(code "http://$addr/reg-1/v2/x")"
  if curl -sS -o /dev/null --max-time 10 -p -x "http://$addr" https://forgejo.example/ 2>curl.err; then bad "CONNECT to the closed endpoint's host went through"
  elif grep -q 403 curl.err; then ok "CONNECT to a closed endpoint's host is refused, allowlisted or not"
  else bad "CONNECT forgejo.example failed, but not with 403: $(cat curl.err)"; fi
  kill $pid 2>/dev/null || true; wait $pid 2>/dev/null || true

  # The launcher itself refuses a bad file before anything starts.
  mkdir -p w
  refused () { # message, then env assignments
    want=$1; shift
    if env "$@" WORK_DIR=$PWD/w "$script" >/dev/null 2>launch.err; then bad "accepted: $*"
    elif grep -qF -- "$want" launch.err; then ok "refused ($*): $want"
    else bad "refused ($*), but not with \"$want\":"; cat launch.err >&2; fi
  }
  refused "EGRESS_ENDPOINTS needs EGRESS_POLICY=shadow|enforce" EGRESS_POLICY=alert EGRESS_ENDPOINTS=$PWD/eps.json FORGE_TOKEN=x
  refused "is not a readable file" EGRESS_POLICY=enforce EGRESS_ENDPOINTS=$PWD/missing.json
  refused "EGRESS_BUILTIN_TUNNEL must be open or closed" EGRESS_POLICY=enforce EGRESS_BUILTIN_TUNNEL=shut
  echo '[1' > broken.json
  refused "is not valid JSON" EGRESS_POLICY=enforce EGRESS_ENDPOINTS=$PWD/broken.json
  : > empty.json; printf ' \n\t\n' > blank.json
  refused "holds no JSON document (an empty list is [])" EGRESS_POLICY=enforce EGRESS_ENDPOINTS=$PWD/empty.json
  refused "holds no JSON document (an empty list is [])" EGRESS_POLICY=enforce EGRESS_ENDPOINTS=$PWD/blank.json
  # A key file the guest could read through a share is no credential kept back.
  cp key.json w/key.json
  jq --arg f "$PWD/w/key.json" '.[1].credential.file = $f' eps.json > inwork.json
  refused "credential.file $PWD/w/key.json is inside WORK_DIR=$PWD/w, in the guest's reach" EGRESS_POLICY=enforce EGRESS_ENDPOINTS=$PWD/inwork.json FORGE_TOKEN=x
  # ...and the context is the guest's to read, whole.
  mkdir -p ctx; cp key.json ctx/key.json
  jq --arg f "$PWD/ctx/key.json" '.[1].credential.file = $f' eps.json > inctx.json
  refused "credential.file $PWD/ctx/key.json is inside MICROVM_CONTEXT=$PWD/ctx, in the guest's reach" EGRESS_POLICY=enforce EGRESS_ENDPOINTS=$PWD/inctx.json FORGE_TOKEN=x MICROVM_CONTEXT=$PWD/ctx
  refused "credential.file $PWD/ctx/key.json is MICROVM_CONTEXT=$PWD/ctx/key.json itself, in the guest's reach" EGRESS_POLICY=enforce EGRESS_ENDPOINTS=$PWD/inctx.json FORGE_TOKEN=x MICROVM_CONTEXT=$PWD/ctx/key.json
  refused "forge: credential.env FORGE_TOKEN is not set" EGRESS_POLICY=shadow EGRESS_ENDPOINTS=$PWD/eps.json
  jq '.[1].credential.file = "/nonexistent/key.json"' eps.json > nokey.json
  refused "reg-1: credential.file /nonexistent/key.json is not a readable file" EGRESS_POLICY=enforce EGRESS_ENDPOINTS=$PWD/nokey.json FORGE_TOKEN=x
  cat > bad.json <<'EOF'
  [ { "name": "openai", "upstream": "https://h.example/", "credential": {"env": "T"}, "auth": {"scheme": "basic"},
      "rules": ["get /x", "/a//b", "/a/b*"], "tunnel": "shut", "colour": 1 },
    { "name": "f", "upstream": "https://h.example", "credential": {"file": "rel"}, "auth": {"scheme": "token"}, "header": "x-k", "rules": [] },
    { "name": "f", "upstream": "https://h.example/x", "credential": {"env": "T"}, "rules": ["/ok"], "git": true },
    { "name": "g", "upstream": "https://h.example/y", "credential": {"env": "T"}, "rules": ["/ok"], "git": true } ]
  EOF
  for m in '[0] openai: unknown field "colour"' "[0] openai: name \"openai\" is a built-in endpoint's" \
           '[0] openai: upstream must be https://' '[0] openai: auth.user is required with scheme basic' \
           '[0] openai: rule "get /x" must be' '[0] openai: rule "/a//b": the path must be clean' '[0] openai: rule "/a/b*": the path' \
           '[0] openai: tunnel must be closed or open' '[1] f: credential.file must be an absolute path' \
           '[1] f: auth and header are exclusive' '[1] f: rules must be a non-empty list' 'name "f" is used 2 times' \
           'git: true on 2 endpoints for h.example'; do
    refused "$m" EGRESS_POLICY=enforce EGRESS_ENDPOINTS=$PWD/bad.json T=x
  done
  # A warning, then a refusal checked after it (a malformed registry mirror),
  # so that the launch stops before it starts anything.
  refused "EXTRA_ENV forwards FORGE_TOKEN, its credential, into the guest" EGRESS_POLICY=enforce EGRESS_ENDPOINTS=$PWD/eps.json FORGE_TOKEN=x EXTRA_ENV="A=1, FORGE_TOKEN" REGISTRY_MIRRORS=bogus

  # --- a whole launch, systemd and QEMU stubbed, the proxy real -----------------
  ${harness.preamble}
  export XDG_DATA_HOME=$TMPDIR/data XDG_RUNTIME_DIR=$TMPDIR/rt HOME=$TMPDIR/home NO_PAUSE=1
  mkdir -p $XDG_DATA_HOME $XDG_RUNTIME_DIR $HOME $TMPDIR/proj
  export HOST_DB=$TMPDIR/host-db.sqlite
  sqlite3 $HOST_DB "CREATE TABLE ValidPaths (path TEXT);"
  launch sealed WORK_DIR=$TMPDIR/proj EGRESS_POLICY=shadow EGRESS_BUILTIN=0 EGRESS_ENDPOINTS=$PWD/eps.json FORGE_TOKEN=forge-secret
  L=$TMPDIR/sealed
  if [ "$(cat $L/rc)" = 0 ] && [ -e $L/started ]; then ok "a sealed launch with EGRESS_ENDPOINTS reaches the VM"
  else bad "the launch did not reach the VM (rc $(cat $L/rc))"; cat $L/out >&2; fi
  grep -qx 'EGRESS_ENDPOINT_FORGE_URL=http://10.0.2.100:3128/forge' $L/boot/env && grep -qx 'EGRESS_ENDPOINT_REG_1_URL=http://10.0.2.100:3128/reg-1/api' $L/boot/env \
    && ok "the guest's env has each endpoint's URL" || { bad "no endpoint URLs in the guest env"; cat $L/boot/env >&2; }
  if grep -rq 'forge-secret\|file-held' $L/boot; then bad "a credential value is on the guest share"; else ok "no credential value on the guest share"; fi
  # microvm-policy#14: the closed tunnel comes with Claude Code's nonessential
  # traffic off, and the contract says what the tunnel is.
  grep -qx 'CLAUDE_CODE_DISABLE_NONESSENTIAL_TRAFFIC=1' $L/boot/env \
    && ok "a closed tunnel turns Claude Code's nonessential traffic off" || { bad "no CLAUDE_CODE_DISABLE_NONESSENTIAL_TRAFFIC in the guest env"; cat $L/boot/env >&2; }
  # This launch is shadow: the tunnel is closed in enforce only, and it says so.
  sed 's/\x1b\[[0-9;]*m//g' $L/out | grep -qF "api.anthropic.com: tunnel closed in enforce only — shadow records it (would_deny)" \
    && ok "in shadow the contract says the tunnel is closed in enforce only" || { bad "no shadow closed-tunnel line in the contract"; cat $L/out >&2; }
  launch opened WORK_DIR=$TMPDIR/proj EGRESS_POLICY=enforce EGRESS_BUILTIN=0 EGRESS_BUILTIN_TUNNEL=open
  if grep -q 'CLAUDE_CODE_DISABLE_NONESSENTIAL_TRAFFIC' $TMPDIR/opened/boot/env; then bad "nonessential traffic turned off although the tunnel is open"
  else ok "an open tunnel leaves Claude Code's nonessential traffic alone"; fi
  sed 's/\x1b\[[0-9;]*m//g' $TMPDIR/opened/out | grep -qF "api.anthropic.com: tunnel open — a token of the guest's own reaches every path" \
    && ok "the contract shows api.anthropic.com's tunnel open, bypassable" || { bad "no open-tunnel line in the contract"; cat $TMPDIR/opened/out >&2; }
  grep -qx -- '--setenv=FORGE_TOKEN' $L/*-egress.opts && ok "the proxy gets FORGE_TOKEN by name (--setenv)" || { bad "no --setenv=FORGE_TOKEN"; cat $L/*-egress.opts >&2; }
  # The git config the guest installs (modules/base.nix), as git reads it.
  if [ -f $L/boot/gitconfig ]; then
    git init -q repo
    for u in https://forgejo.example/team/app.git ssh://git@forgejo.example/team/app.git git@forgejo.example:team/app.git; do
      got=$(cd repo && GIT_CONFIG_GLOBAL=$L/boot/gitconfig git ls-remote --get-url "$u")
      [ "$got" = http://10.0.2.100:3128/forge/team/app.git ] && ok "git sends $u to the proxy's endpoint" || bad "git rewrites $u to $got"
    done
    got=$(cd repo && GIT_CONFIG_GLOBAL=$L/boot/gitconfig git ls-remote --get-url https://reg.example:8443/api/x.git)
    [ "$got" = https://reg.example:8443/api/x.git ] && ok "an endpoint without git: true is left alone" || bad "reg-1 rewritten to $got"
    # No credential prompt: the helper quits the lookup for the endpoint.
    if cred=$(cd repo && printf 'url=http://10.0.2.100:3128/forge/team/app.git\n\n' | GIT_CONFIG_GLOBAL=$L/boot/gitconfig GIT_TERMINAL_PROMPT=0 git credential fill 2>&1); then
      bad "git credential fill succeeded for the endpoint"
    else
      case "$cred" in
        *"told us to quit"*) ok "git never asks for a credential for the endpoint" ;;
        *) bad "the credential lookup did not quit: $cred" ;;
      esac
    fi
  else bad "no gitconfig on the guest share"; ls -l $L/boot >&2; fi
  if grep -q 'tunnel closed refuses' $L/out; then bad "a closed tunnel warned although nothing allowlists its host"; else ok "no closed-tunnel warning without an allowlist entry"; fi
  # A closed endpoint whose host the allowlist grants: warned, the open one not.
  launch allowed WORK_DIR=$TMPDIR/proj EGRESS_POLICY=enforce EGRESS_BUILTIN=0 EGRESS_ALLOW=forgejo.example,reg.example EGRESS_ENDPOINTS=$PWD/eps.json FORGE_TOKEN=forge-secret
  if grep -q 'warning: EGRESS_ENDPOINTS: forge: tunnel closed refuses every other connection to forgejo.example' $TMPDIR/allowed/out \
     && ! grep -q 'reg-1: tunnel closed' $TMPDIR/allowed/out \
     && sed 's/\x1b\[[0-9;]*m//g' $TMPDIR/allowed/out | grep -qF "api.anthropic.com: tunnel closed — the guest's own token reaches only the endpoint's paths"; then
    ok "a closed tunnel over an allowlisted host is warned about; in enforce the contract shows the built-in tunnel closed"
  else bad "no closed-tunnel warning for forgejo.example"; cat $TMPDIR/allowed/out >&2; fi
  # The default agent home as a symlink to a directory outside the data dir:
  # a key file there is in the guest's reach, though not under the data dir.
  mkdir -p $TMPDIR/proj2 $TMPDIR/home-elsewhere $XDG_DATA_HOME/claude-microvm
  ln -s $TMPDIR/home-elsewhere "$XDG_DATA_HOME/claude-microvm/proj2-$(echo -n "$TMPDIR/proj2" | sha256sum | cut -c1-12)"
  cp key.json $TMPDIR/home-elsewhere/key.json
  jq --arg f "$TMPDIR/home-elsewhere/key.json" '.[1].credential.file = $f' eps.json > inhome.json
  launch inhome WORK_DIR=$TMPDIR/proj2 EGRESS_POLICY=enforce EGRESS_BUILTIN=0 EGRESS_ENDPOINTS=$PWD/inhome.json FORGE_TOKEN=forge-secret
  if [ "$(cat $TMPDIR/inhome/rc)" != 0 ] && [ ! -e $TMPDIR/inhome/started ] \
     && grep -qF "credential.file $TMPDIR/home-elsewhere/key.json is inside the agent home $TMPDIR/home-elsewhere, in the guest's reach" $TMPDIR/inhome/out; then
    ok "a key file inside the default agent home's symlink target is refused before boot"
  else bad "a key file inside the resolved agent home was not refused (rc $(cat $TMPDIR/inhome/rc))"; cat $TMPDIR/inhome/out >&2; fi
  # The session contract: one row per endpoint, names never values.
  sed 's/\x1b\[[0-9;]*m//g' $L/out > contract.txt
  if grep -qF 'endpoint    ● forge → https://forgejo.example, credential FORGE_TOKEN (basic agent-bot), tunnel closed in enforce (shadow records it)' contract.txt \
     && grep -qF '3 rules: GET /team/app.git/info/refs, POST /team/app.git/git-upload-pack$, POST /team/*/git-receive-pack$' contract.txt \
     && grep -qF "endpoint    ● reg-1 → https://reg.example:8443/api, credential $PWD/key.json (private-token), tunnel open (bypassable)" contract.txt \
     && grep -qF 'EGRESS_ENDPOINT_FORGE_URL · git: https://forgejo.example/, ssh://git@forgejo.example/, git@forgejo.example: go through it' contract.txt \
     && grep -qF "shadow forwards every request, a closed tunnel's too, but adds an endpoint's credential only where its rules allow" contract.txt \
     && grep -qF 'git config (EGRESS_ENDPOINTS)' contract.txt; then
    ok "the contract has a row per endpoint: upstream, credential name, rules, tunnel, URL and git"
  else bad "contract:"; cat contract.txt >&2; fi
  grep -q 'forge-secret\|file-held' $L/out && bad "a credential value is in the launcher's output" || ok "no credential value in the launcher's output"

  [ "$fail" -eq 0 ] || exit 1
  touch $out
''
