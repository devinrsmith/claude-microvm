{
  description = "Claude Code microVM";

  # microvm.nix's `optimize.enable` builds QEMU as
  # qemu_kvm.override { nixosTestRunner = true; } — a hostCpuOnly +
  # nixosTestRunner combination that Hydra stopped building when nixpkgs
  # dropped hostCpuOnly from qemu_test (NixOS/nixpkgs#541354, 2026-07-21).
  # It is absent from cache.nixos.org, so without these caches every user
  # compiles QEMU from source (~20 min) after each flake.lock bump.
  # See README "Binary caches" — these are opt-in; Nix ignores them (or
  # prompts) unless you are a trusted user.
  nixConfig = {
    extra-substituters = [
      "https://nix-gizmos.cachix.org"
      "https://microvm-tools.cachix.org"
      "https://systemstart.cachix.org"
      "https://microvm.cachix.org"
    ];
    extra-trusted-public-keys = [
      "nix-gizmos.cachix.org-1:a8qWp7lYufNBEKQEpJf54r0WVE0ksypqnFxOyemSlX4="
      "microvm-tools.cachix.org-1:OmNkdhRACxrceImh52cuegLuzJCj5hZFwFA8scRBk7A="
      "systemstart.cachix.org-1:hSTfDlXstyuVVukogR0sEmt8wJsaplp7NvisgUugNpE="
      "microvm.cachix.org-1:oXnBc6hRE3eX5rSYdRyMYXnfzcCxC7yKPTbZXALsqys="
    ];
  };

  inputs = {
    nixpkgs.url = "github:NixOS/nixpkgs/nixos-unstable";
    microvm = {
      url = "github:microvm-nix/microvm.nix";
      inputs.nixpkgs.follows = "nixpkgs";
    };
    # The egress/workspace policy layer: guest modules (sealed egress,
    # workspace write-guard, ephemeral mode), the host-side egress proxy and
    # egress-report, and the generic allowlist. This flake keeps only the
    # consumer glue — the launcher and the agent-specific allowlists.
    microvm-policy = {
      url = "github:nix-gizmos/microvm-policy/v0.8.1";
      inputs.nixpkgs.follows = "nixpkgs";
    };
  };

  outputs = { self, nixpkgs, microvm, microvm-policy }:
    let
      lib = nixpkgs.lib;
      linuxSystems = [ "x86_64-linux" "aarch64-linux" ];
      forSystems = lib.genAttrs linuxSystems;

      vmFlavors = {
        claude = { suffix = "";        agentModule = ./modules/agents/claude.nix; dataDirName = "claude-microvm"; apiKeyVars = [ "ANTHROPIC_API_KEY" ]; settingsFile = ".claude/settings.json"; egressAllowlists = [ ./modules/egress/allowlist-claude.txt ]; };
        gemini = { suffix = "-gemini"; agentModule = ./modules/agents/gemini.nix; dataDirName = "gemini-microvm"; apiKeyVars = [ "GEMINI_API_KEY" ]; settingsFile = ".gemini/settings.json"; egressAllowlists = [ ./modules/egress/allowlist-gemini.txt ]; };
        codex  = { suffix = "-codex";  agentModule = ./modules/agents/codex.nix;  dataDirName = "codex-microvm";  apiKeyVars = [ "OPENAI_API_KEY" ]; settingsFile = ".codex/config.toml"; egressAllowlists = [ ./modules/egress/allowlist-codex.txt ]; };
        pi     = { suffix = "-pi";    agentModule = ./modules/agents/pi.nix;    dataDirName = "pi-microvm";    apiKeyVars = [ "ANTHROPIC_API_KEY" "OPENAI_API_KEY" "GEMINI_API_KEY" ]; settingsFile = null; egressAllowlists = [ ./modules/egress/allowlist-claude.txt ./modules/egress/allowlist-gemini.txt ./modules/egress/allowlist-codex.txt ]; };
      };

      # Reverse-proxied LLM endpoints per flavor, consumed by the
      # shadow/enforce wiring below: the guest's <baseUrlVar> points at
      # <prefix> on the proxy, which strips client-supplied credentials and
      # injects $<keyVar> as <header> upstream — or passes the client's own
      # token through when the var is unset on the host (OAuth mode).
      # allowedPaths is a per-host capability grant (an entry covers its
      # subtree; a trailing $ only that exact path); shadow mode's audit log
      # is how it gets extended when a client needs more.
      # usage names the proxy's token parser for the endpoint's responses
      # (only "anthropic" exists): set, the session's tokens are counted, and
      # API_BUDGET_TOKENS can cap them; unset, only requests are.
      # tunnel is the default for the proxy's CONNECT to the upstream host
      # (EGRESS_BUILTIN_TUNNEL overrides it): "closed" refuses it, so a token
      # the guest holds itself (OAuth) reaches only the granted paths, within
      # the budget (microvm-policy#14). Claude Code sends only /v1/messages
      # through the endpoint and some calls to api.anthropic.com directly;
      # measured, it works with those refused (prompts, tools, /status,
      # /usage; the OAuth refresh goes to platform.claude.com). Gemini's and
      # Codex's hosts are not measured yet, so they stay "open".
      egressEndpoints = rec {
        claude = [ { prefix = "/anthropic"; upstream = "https://api.anthropic.com"; keyVar = "ANTHROPIC_API_KEY"; header = "x-api-key"; baseUrlVar = "ANTHROPIC_BASE_URL"; allowedPaths = [ "/v1/messages$" "/v1/messages/count_tokens$" ]; usage = "anthropic"; tunnel = "closed"; } ];
        gemini = [ { prefix = "/gemini"; upstream = "https://generativelanguage.googleapis.com"; keyVar = "GEMINI_API_KEY"; header = "x-goog-api-key"; baseUrlVar = "GOOGLE_GEMINI_BASE_URL"; allowedPaths = [ "/v1beta/models" "/v1/models" ]; tunnel = "open"; } ];
        codex  = [ { prefix = "/openai"; upstream = "https://api.openai.com"; keyVar = "OPENAI_API_KEY"; header = "authorization"; baseUrlVar = "OPENAI_BASE_URL"; allowedPaths = [ "/v1/responses" "/v1/chat/completions" "/v1/models" ]; tunnel = "open"; } ];
        pi = claude ++ gemini ++ codex;
      };

      # Where the guest reaches the proxy: a slirp-internal address that
      # guestfwd maps onto the host-side listener. Chosen to dodge 10.0.2.2
      # (host), 10.0.2.3 (DNS) and 10.0.2.15 (guest). microvm-policy's
      # egress module ssh wrapper learns it from EGRESS_PROXY_ADDR in the
      # launcher's env file.
      egressGuestAddr = "10.0.2.100:3128";

      # The unsealed modes' network: passt, a userspace stack in a process of
      # its own, in place of QEMU's slirp. Both map the guest's gateway to
      # the host's loopback by default, slirp with no way to turn that off
      # short of restrict=on; passt has --no-map-gw (passtNoHostLoopback),
      # which the launcher adds unless HOST_LOOPBACK=1. The addresses are
      # slirp's, so the guest sees the network it always has: 10.0.2.15/24,
      # gateway 10.0.2.2, DNS 10.0.2.3, IPv6 in fec0::/64 by way of fec0::2.
      # --dns-forward is what keeps DNS working on a host whose resolver
      # listens on loopback (systemd-resolved's 127.0.0.53): only DNS to
      # 10.0.2.3 goes to the host's resolver; the gateway itself is no
      # longer the host. tests/passt-host-loopback.nix runs these with a
      # real QEMU and passt.
      passtArgs = [
        "--address" "10.0.2.15" "--netmask" "24" "--gateway" "10.0.2.2"
        "--address" "fec0::15" "--gateway" "fec0::2"
        "--dns-forward" "10.0.2.3"
      ];
      passtNoHostLoopback = [ "--no-map-gw" ];

      # What MICROVM_NAMESPACE may be (see "Namespace" in the launcher). It
      # names systemd units and a directory, and a dash in a slice name is a
      # level of nesting, so: lowercase words of letters, digits and
      # underscores, joined by single dashes. No length of its own: what
      # bounds it is the launcher's check on the socket paths under it. The
      # launcher and the tools check against this one pattern.
      namespacePattern = "^[a-z][a-z0-9_]*(-[a-z0-9_]+)*$";
      # ...and the names the default namespace uses, which fit the pattern but
      # would put a launch half in the default one: claude_microvm for units,
      # claude-microvm for the directory. A namespace is always apart from it.
      namespaceReserved = "claude_microvm claude-microvm";

      # Tools for launches from outside the VM, flavor-independent since every
      # launch's instance dir is under the same root (per namespace); each is
      # its own script after scripts/microvm-instances.sh, which they share.
      #   microvm-stop  presses a launch's power button over QMP
      mkMicrovmTool = pkgs: name: pkgs.writeShellApplication {
        inherit name;
        runtimeInputs = with pkgs; [ coreutils gnugrep jq procps socat util-linux ];
        text = ''
          ns_pattern=${lib.escapeShellArg namespacePattern}
          ns_reserved=${lib.escapeShellArg namespaceReserved}
        '' + builtins.readFile ./scripts/microvm-instances.sh
          + builtins.readFile ./scripts/${name}.sh;
      };
      microvmTools = pkgs: map (mkMicrovmTool pkgs) [ "microvm-stop" ];

      mkRunnerScript = { pkgs, runner, dataDirName, apiKeyVars, agentName, settingsFile, defaultMem, defaultVcpu, defaultCriSize, storeDiskBacked, defaultStoreSize, egressReport, egressAllowlistSources, egressProxy, flavorEndpoints, shares ? { }, guardRepoDepth }:
        let
          virtiofsd = pkgs.virtiofsd;
          hostname = "${agentName}-vm";
          apiKeyForwarding = lib.concatStringsSep "\n" (map (var:
            ''[ -n "''${${var}:-}" ] && echo "${var}=''${${var}}" >> "$INSTANCE_ENV"''
          ) apiKeyVars);
          # Bash fragments for the shadow/enforce wiring, one per endpoint.
          # keyEnv is decided at launch: the var's presence on the host picks
          # between injection and OAuth passthrough.
          # "<host>\t\t<rule>\t<rule>…" per endpoint, one per line, for the
          # contract's note on a deny that covers one (scripts/egress-rules.awk);
          # the empty field is a user endpoint's name (EGRESS_ENDPOINTS). Tabs,
          # since a rule with a method holds a space.
          egressEndpointHosts = lib.concatMapStringsSep "\n" (ep: lib.concatStringsSep "\t"
            ([ (lib.head (lib.splitString "/" (lib.removePrefix "https://" ep.upstream))) "" ] ++ ep.allowedPaths)) flavorEndpoints;
          egressEndpointJson = lib.concatMapStringsSep "\n" (ep: ''
            _EGRESS_EP_KEYENV=""
            if [ -n "''${${ep.keyVar}:-}" ]; then _EGRESS_EP_KEYENV="${ep.keyVar}"; fi
            # The budget is per endpoint; its token cap only where the proxy
            # can count tokens. Both limits are digits, checked up front.
            _EGRESS_EP_BUDGET=""
            _EGRESS_EP_TOKENS=${if ep ? usage then ''"$_EGRESS_BUDGET_TOKENS"'' else ''""''}
            if [ -n "$_EGRESS_BUDGET_REQUESTS$_EGRESS_EP_TOKENS" ]; then
              _EGRESS_EP_BUDGET=",\"budget\":{\"maxRequests\":''${_EGRESS_BUDGET_REQUESTS:-0},\"maxTokens\":''${_EGRESS_EP_TOKENS:-0}}"
            fi
            _EGRESS_EPS="$_EGRESS_EPS,{\"prefix\":\"${ep.prefix}\",\"upstream\":\"${ep.upstream}\",\"keyEnv\":\"$_EGRESS_EP_KEYENV\",\"header\":\"${ep.header}\",\"allowedPaths\":${lib.replaceStrings [ "\"" ] [ "\\\"" ] (builtins.toJSON ep.allowedPaths)},\"tunnel\":\"''${EGRESS_BUILTIN_TUNNEL:-${ep.tunnel}}\"${lib.optionalString (ep ? usage) ",\\\"usage\\\":\\\"${ep.usage}\\\""}$_EGRESS_EP_BUDGET}"'') flavorEndpoints;
          # The endpoints whose tokens the proxy can count.
          egressMetered = lib.filter (ep: ep ? usage) flavorEndpoints;
          egressProxySetenv = lib.concatMapStringsSep "\n" (ep: ''
            if [ -n "''${${ep.keyVar}:-}" ]; then _EGRESS_SETENV+=("--setenv=${ep.keyVar}"); fi'') flavorEndpoints;
          # Session-contract fragment: which credential vars the host holds,
          # names only — values never appear anywhere near a terminal.
          contractKeyChecks = lib.concatStringsSep "\n" (map (var: ''
            if [ -n "''${${var}:-}" ]; then _CONTRACT_KEYS="$_CONTRACT_KEYS ${var}"; fi'') apiKeyVars);
          # claude-vm.shares, in a fixed order the bash arrays below share.
          sharesList = lib.imap0 (i: s: s // { idx = i; var = "SHARE_" + lib.toUpper (lib.replaceStrings [ "-" ] [ "_" ] s.name); })
            (lib.mapAttrsToList (name: s: s // { inherit name; }) shares);
          shareArray = f: "(${lib.concatMapStringsSep " " (s: lib.escapeShellArg (f s)) sharesList})";
          egressGuestEnv = lib.concatMapStringsSep "\n" (ep: ''
            echo "${ep.baseUrlVar}=http://${egressGuestAddr}${ep.prefix}" >> "$INSTANCE_ENV"
            if [ -n "''${${ep.keyVar}:-}" ]; then
              # Clients insist on a key being present; the proxy strips and
              # replaces whatever travels, so a placeholder satisfies them
              # and the real key never enters the guest.
              echo "${ep.keyVar}=egress-proxy-placeholder" >> "$INSTANCE_ENV"
            fi'') flavorEndpoints;
          launcher = pkgs.writeShellScriptBin "microvm-run" ''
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
        if [ -n "''${LAUNCH_RECORD:-}" ]; then
          _RECORD="$(realpath -m "$LAUNCH_RECORD")"
          _GUEST_WRITES=("$(realpath -m "''${WORK_DIR:-$(pwd)}")" "$(realpath -m "''${XDG_DATA_HOME:-$HOME/.local/share}/${dataDirName}")")
          if [ -n "''${AGENT_HOME:-}" ]; then _GUEST_WRITES+=("$(realpath -m "$AGENT_HOME")"); fi
          for _v in ${lib.concatMapStringsSep " " (s: s.var) (lib.filter (s: !s.readOnly) sharesList)}; do
            if [ -n "''${!_v:-}" ]; then _GUEST_WRITES+=("$(realpath -m "''${!_v}")"); fi
          done
          for _g in "''${_GUEST_WRITES[@]}"; do
            case "$_RECORD" in "''${_g%/}"/*)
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
        WORK="$(realpath "''${WORK_DIR:-$(pwd)}")"
        # --- Name ---
        # What this launch is called where people see it: QEMU's -name and the
        # process title (microvm@<name>-${hostname}), instance.json,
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
        if [ -n "''${MICROVM_NAME:-}" ]; then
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
        VM_ID="$NAME-${hostname}"
        # What units are described as being for: the project, and the name too
        # when one was given, since it is then not the project's basename.
        _FOR="$WORK"
        [ -z "''${MICROVM_NAME:-}" ] || _FOR="$NAME ($WORK)"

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
        NAMESPACE="''${MICROVM_NAMESPACE:-}"
        if [ -n "$NAMESPACE" ]; then
          _NS_PATTERN=${lib.escapeShellArg namespacePattern}
          if ! [[ "$NAMESPACE" =~ $_NS_PATTERN ]]; then
            echo "error: MICROVM_NAMESPACE=$NAMESPACE is not a namespace: lowercase words (a-z, 0-9, _)" >&2
            echo "       joined by single dashes, starting with a letter" >&2
            exit 1
          fi
          case " ${namespaceReserved} " in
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
        if [ -n "''${MICROVM_CONTEXT:-}" ]; then
          if ! CONTEXT="$(realpath -e -- "$MICROVM_CONTEXT" 2>/dev/null)"; then
            echo "error: MICROVM_CONTEXT=$MICROVM_CONTEXT does not exist" >&2
            exit 1
          fi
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
          # take is a deliberate choice (MiB, as VM_MEM and VM_STORE_SIZE are),
          # refused with the size found, before anything is copied. What the
          # source takes on disk, so a tree of many small files counts as it
          # will in memory.
          _CONTEXT_MAX="''${MICROVM_CONTEXT_MAX:-32}"
          if ! [[ "$_CONTEXT_MAX" =~ ^[0-9]+$ ]] || [ "$_CONTEXT_MAX" -lt 1 ]; then
            echo "error: MICROVM_CONTEXT_MAX must be an integer of at least 1 (MiB)." >&2
            exit 1
          fi
          _CONTEXT_KIB="$(du -sk -- "$CONTEXT" | cut -f1)"
          if [ "$_CONTEXT_KIB" -gt $((_CONTEXT_MAX * 1024)) ]; then
            echo "error: MICROVM_CONTEXT=$MICROVM_CONTEXT takes $(((_CONTEXT_KIB + 1023) / 1024)) MiB; the limit is $_CONTEXT_MAX MiB (MICROVM_CONTEXT_MAX)." >&2
            echo "       The context is copied into memory for the launch: put large data in the project." >&2
            exit 1
          fi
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
        _DESCRIBE=${lib.escapeShellArg "${agentName} microvm"}
        if [ -z "''${_MICROVM_SCOPE:-}" ]; then
          # The launch ID: 12 hex digits, 48 random bits — unique enough among
          # one user's launches (and mkdir refuses a clash rather than sharing
          # an instance dir), and short enough that its socket paths fit; a
          # whole UUID pushed them past the limit. The first 12 hex digits of a
          # v4 UUID are all random.
          _MICROVM_ID="$(cat /proc/sys/kernel/random/uuid)"
          _MICROVM_ID="''${_MICROVM_ID//-/}"; _MICROVM_ID="''${_MICROVM_ID:0:12}"
          if _SCOPE_ERR=$(${pkgs.systemd}/bin/systemd-run --user --scope --quiet --collect -- true 2>&1); then
            _MICROVM_SCOPE="$UNIT_NS-$_MICROVM_ID.scope"
            export _MICROVM_ID _MICROVM_SCOPE
            exec ${pkgs.systemd}/bin/systemd-run --user --scope --quiet --collect \
              --unit="$_MICROVM_SCOPE" --slice="$UNIT_NS-$_MICROVM_ID.slice" \
              --description="$_DESCRIBE $_MICROVM_ID: the VM, for $_FOR" \
              -- "$0" "$@"
          fi
          echo "warning: cannot run this launch in a systemd --user scope: ''${_SCOPE_ERR:-systemd-run failed}" >&2
          echo "         continuing without one — if the launcher is killed outright, nothing stops its daemons" >&2
          _MICROVM_SCOPE=""
        elif ! [[ "''${_MICROVM_ID:-}" =~ ^[0-9a-f]{12}$ ]]; then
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

        VM_MEM="''${VM_MEM:-${toString defaultMem}}"
        VM_VCPU="''${VM_VCPU:-${toString defaultVcpu}}"
        # A wall-clock limit on the VM: when it is up, the power button, and
        # QEMU's quit if the guest has not gone VM_TIMEOUT_GRACE later — see
        # "Wall-clock limit" below. Seconds, or with an s/m/h suffix; 0 is none.
        VM_TIMEOUT="''${VM_TIMEOUT:-0}"
        VM_TIMEOUT_GRACE="''${VM_TIMEOUT_GRACE:-60}"
        _seconds () { case "$1" in *h) echo $(( 10#''${1%h} * 3600 )) ;; *m) echo $(( 10#''${1%m} * 60 )) ;; *s) echo $(( 10#''${1%s} )) ;; *) echo $(( 10#$1 )) ;; esac; }
        for _v in VM_TIMEOUT VM_TIMEOUT_GRACE; do
          if ! [[ "''${!_v}" =~ ^[0-9]+[smh]?$ ]]; then
            echo "error: $_v must be seconds, or a number with s, m or h (got '$(printf '%s' "''${!_v}")')" >&2
            exit 1
          fi
        done
        _TIMEOUT_S="$(_seconds "$VM_TIMEOUT")"
        _GRACE_S="$(_seconds "$VM_TIMEOUT_GRACE")"
        CRI_STORAGE_SIZE="''${CRI_STORAGE_SIZE:-${toString defaultCriSize}}"
        ${lib.optionalString storeDiskBacked ''VM_STORE_SIZE="''${VM_STORE_SIZE:-${toString defaultStoreSize}}"''}
        RUNTIME="''${XDG_RUNTIME_DIR:-/run/user/$(id -u)}"

        # --- Egress policy (monitor / alert) ---
        # Passive observation of the guest's traffic via a QEMU filter-dump
        # object on the netdev. Neither mode blocks anything; the
        # enforcing modes (shadow, enforce) arrive with the egress proxy —
        # see README "Egress policy". Validated up front so a typo cannot
        # launch an unobserved session the user believes is being watched.
        EGRESS_POLICY="''${EGRESS_POLICY:-open}"
        case "$EGRESS_POLICY" in
          open|monitor|alert|shadow|enforce) ;;
          *)
            echo "error: EGRESS_POLICY must be open, monitor, alert, shadow or enforce (got '$EGRESS_POLICY')" >&2
            exit 1 ;;
        esac
        case "$EGRESS_POLICY" in
          open|monitor)
            if [ -n "''${EGRESS_ALLOW:-}" ] || [ -n "''${EGRESS_ALLOWLIST:-}" ] || [ -n "''${EGRESS_DENY:-}" ]; then
              echo "warning: EGRESS_ALLOW / EGRESS_ALLOWLIST / EGRESS_DENY are only read by EGRESS_POLICY=alert|shadow|enforce — ignored" >&2
            fi ;;
        esac
        # EGRESS_BUILTIN=0 drops the built-in allowlists (microvm-policy's
        # common.txt and the flavor's own), leaving only EGRESS_ALLOWLIST and
        # EGRESS_ALLOW. The agent's model endpoints are on no allowlist — the
        # proxy reverse-proxies them under their own path grant — so they stay
        # reachable.
        EGRESS_BUILTIN="''${EGRESS_BUILTIN:-1}"
        case "$EGRESS_BUILTIN" in
          0|1) ;;
          *)
            echo "error: EGRESS_BUILTIN must be 1 (the built-in allowlists apply) or 0 (only EGRESS_ALLOWLIST and EGRESS_ALLOW) (got '$EGRESS_BUILTIN')" >&2
            exit 1 ;;
        esac
        if [ "$EGRESS_BUILTIN" = 0 ]; then
          case "$EGRESS_POLICY" in
            open|monitor) echo "warning: EGRESS_BUILTIN is only read by EGRESS_POLICY=alert|shadow|enforce — ignored" >&2 ;;
          esac
        fi
        # HOST_LOOPBACK=1 gives the unsealed modes back the path slirp always
        # had: the guest's gateway, 10.0.2.2 (fec0::2), is the host's loopback
        # — for a registry cache or a model server listening there. Off by
        # default. The sealed modes have no such path and ignore it.
        HOST_LOOPBACK="''${HOST_LOOPBACK:-0}"
        case "$HOST_LOOPBACK" in
          0|1) ;;
          *)
            echo "error: HOST_LOOPBACK must be 0 or 1 (got '$HOST_LOOPBACK')" >&2
            exit 1 ;;
        esac
        case "$EGRESS_POLICY" in
          shadow|enforce)
            if [ "$HOST_LOOPBACK" = 1 ]; then
              echo "warning: HOST_LOOPBACK=1 is ignored under EGRESS_POLICY=$EGRESS_POLICY — the seal leaves no direct path to the host" >&2
            fi ;;
        esac
        # API_BUDGET_REQUESTS / API_BUDGET_TOKENS cap what the session may spend
        # on each model-API endpoint; the shadow/enforce proxy refuses past
        # them (403, audited over_budget). A spending limit asked for and not
        # applied is worse than none, so outside those policies it is an error,
        # not a warning.
        for _v in API_BUDGET_REQUESTS API_BUDGET_TOKENS; do
          if [ -n "''${!_v:-}" ] && ! [[ "''${!_v}" =~ ^[1-9][0-9]{0,17}$ ]]; then
            echo "error: $_v must be a positive integer (got: ''${!_v})" >&2
            exit 1
          fi
        done
        if [ -n "''${API_BUDGET_REQUESTS:-}''${API_BUDGET_TOKENS:-}" ]; then
          case "$EGRESS_POLICY" in
            shadow|enforce) ;;
            *)
              echo "error: API_BUDGET_REQUESTS / API_BUDGET_TOKENS need EGRESS_POLICY=shadow|enforce: the egress proxy is what enforces them" >&2
              exit 1 ;;
          esac
        fi
        ${if egressMetered == [ ] then ''
        if [ -n "''${API_BUDGET_TOKENS:-}" ]; then
          echo "error: API_BUDGET_TOKENS: the egress proxy cannot count ${agentName}'s tokens (it reads only Anthropic's usage); API_BUDGET_REQUESTS caps it by requests" >&2
          exit 1
        fi'' else ""}
        # EGRESS_BUILTIN_TUNNEL: open|closed for the built-in model endpoints'
        # hosts, overriding each endpoint's default (egressEndpoints.tunnel;
        # README "Sealed modes"). Only the sealed modes have a proxy to apply it.
        case "''${EGRESS_BUILTIN_TUNNEL:-}" in
          "" | open | closed) ;;
          *)
            echo "error: EGRESS_BUILTIN_TUNNEL must be open or closed, not '$EGRESS_BUILTIN_TUNNEL'" >&2
            exit 1 ;;
        esac
        if [ -n "''${EGRESS_BUILTIN_TUNNEL:-}" ] && [ "$EGRESS_POLICY" != shadow ] && [ "$EGRESS_POLICY" != enforce ]; then
          echo "warning: EGRESS_BUILTIN_TUNNEL is only read by EGRESS_POLICY=shadow|enforce — ignored" >&2
        fi
        # EGRESS_ENDPOINTS: user-defined credentialed endpoints (README
        # "User-defined endpoints"), served by the sealed modes' proxy as the
        # model APIs are — the credential stays on the host. Checked here,
        # before anything starts, and normalised once (scripts/
        # egress-endpoints.jq) into _EGRESS_USER_EPS, which the proxy config,
        # the guest's env and git config, the contract and the launch record
        # all read; _EGRESS_USER_HOSTS feeds the contract's deny notes
        # (scripts/egress-rules.awk). Outside shadow/enforce it is an error, as
        # a budget is: nothing would hold the credential back.
        # tests/egress-config.nix extracts the region between these markers
        # and runs it on fixtures; keep it self-contained on EGRESS_ENDPOINTS,
        # EGRESS_POLICY, EXTRA_ENV and the credentials' own variables.
        # BEGIN egress-endpoints
        _EGRESS_USER_EPS="[]"
        _EGRESS_USER_HOSTS=""
        if [ -n "''${EGRESS_ENDPOINTS:-}" ]; then
          case "$EGRESS_POLICY" in
            shadow|enforce) ;;
            *)
              echo "error: EGRESS_ENDPOINTS needs EGRESS_POLICY=shadow|enforce: the egress proxy is what holds the credentials and applies the rules" >&2
              exit 1 ;;
          esac
          if [ ! -f "$EGRESS_ENDPOINTS" ] || [ ! -r "$EGRESS_ENDPOINTS" ]; then
            echo "error: EGRESS_ENDPOINTS=$EGRESS_ENDPOINTS is not a readable file" >&2
            exit 1
          fi
          if ! _EGRESS_EP_CHECK="$(${pkgs.jq}/bin/jq -c \
                --argjson reserved ${lib.escapeShellArg (builtins.toJSON (map (ep: lib.removePrefix "/" ep.prefix) egressEndpoints.pi))} \
                --arg guest ${lib.escapeShellArg egressGuestAddr} \
                -f ${./scripts/egress-endpoints.jq} "$EGRESS_ENDPOINTS" 2>&1)"; then
            echo "error: EGRESS_ENDPOINTS=$EGRESS_ENDPOINTS is not valid JSON: $_EGRESS_EP_CHECK" >&2
            exit 1
          fi
          # jq reads an empty or blank file as no document at all, and says
          # nothing; [] is the way to name no endpoints.
          if [ -z "$_EGRESS_EP_CHECK" ]; then
            echo "error: EGRESS_ENDPOINTS=$EGRESS_ENDPOINTS holds no JSON document (an empty list is [])" >&2
            exit 1
          fi
          if [ "$(${pkgs.jq}/bin/jq -r 'has("errors")' <<< "$_EGRESS_EP_CHECK")" = true ]; then
            echo "error: EGRESS_ENDPOINTS=$EGRESS_ENDPOINTS:" >&2
            ${pkgs.jq}/bin/jq -r '.errors[] | "       " + .' <<< "$_EGRESS_EP_CHECK" >&2
            exit 1
          fi
          _EGRESS_USER_EPS="$(${pkgs.jq}/bin/jq -c '.endpoints' <<< "$_EGRESS_EP_CHECK")"
          # What only the host can tell: the credential is there. Names only
          # in every message, never a value.
          _EGRESS_EP_BAD=0
          while IFS=$'\t' read -r _n _kind _c; do
            _env="" _file=""
            if [ "$_kind" = env ]; then _env="$_c"; else _file="$_c"; fi
            if [ -n "$_env" ] && [ -z "''${!_env:-}" ]; then
              echo "error: EGRESS_ENDPOINTS: $_n: credential.env $_env is not set (or empty) on the host" >&2
              _EGRESS_EP_BAD=1
            elif [ -n "$_file" ] && { [ ! -f "$_file" ] || [ ! -r "$_file" ]; }; then
              echo "error: EGRESS_ENDPOINTS: $_n: credential.file $_file is not a readable file" >&2
              _EGRESS_EP_BAD=1
            fi
            # EXTRA_ENV forwarding the same variable hands the guest what the
            # endpoint exists to keep out of it.
            _EX=",''${EXTRA_ENV:-},"; _EX="''${_EX//[[:space:]]/}"
            if [ -n "$_env" ] && [[ "$_EX" == *",$_env,"* || "$_EX" == *",$_env="* ]]; then
              echo "warning: EGRESS_ENDPOINTS: $_n: EXTRA_ENV forwards $_env, its credential, into the guest" >&2
            fi
          done < <(${pkgs.jq}/bin/jq -r '.[] | [.name, (.credential | keys[0]), (.credential.env // .credential.file)] | @tsv' <<< "$_EGRESS_USER_EPS")
          [ "$_EGRESS_EP_BAD" = 0 ] || exit 1
          # "<host>\t<name>\t<rule>\t<rule>…", one line per endpoint.
          _EGRESS_USER_HOSTS="$(${pkgs.jq}/bin/jq -r '.[] | [.host, .name] + .allowedPaths | join("\t")' <<< "$_EGRESS_USER_EPS")"
        fi
        # END egress-endpoints
        if ! [[ "''${EGRESS_PCAP_MAXLEN:-4096}" =~ ^[0-9]+$ ]]; then
          echo "error: EGRESS_PCAP_MAXLEN must be an integer (captured bytes per packet)" >&2
          exit 1
        fi
        WORKSPACE_MODE="''${WORKSPACE_MODE:-passthrough}"
        case "$WORKSPACE_MODE" in
          passthrough|ephemeral) ;;
          *)
            echo "error: WORKSPACE_MODE must be passthrough or ephemeral (got '$WORKSPACE_MODE')" >&2
            exit 1 ;;
        esac
        # persistent: one agent home per project, kept across launches.
        # ephemeral: a fresh one for this launch, removed when it ends — see
        # "Agent home" below.
        AGENT_HOME_MODE="''${AGENT_HOME_MODE:-persistent}"
        case "$AGENT_HOME_MODE" in
          persistent) ;;
          ephemeral)
            if [ -n "''${AGENT_HOME:-}" ]; then
              echo "error: AGENT_HOME_MODE=ephemeral makes its own agent home for the launch; unset AGENT_HOME (got '$AGENT_HOME')" >&2
              exit 1
            fi
            # The dev-shell fence prompts before re-evaluating Nix files that
            # changed since its last evaluation, which it remembers in agent
            # home. A fresh one remembers nothing, so every evaluation would
            # pass as a first one — including of a flake.nix an earlier guest
            # rewrote.
            if [ "''${DIRENV_ALLOW:-0}" = 1 ]; then
              echo "error: DIRENV_ALLOW=1 cannot be combined with AGENT_HOME_MODE=ephemeral: with no agent home to remember what it evaluated, every launch would evaluate the project's Nix code on the host unprompted" >&2
              exit 1
            fi ;;
          *)
            echo "error: AGENT_HOME_MODE must be persistent or ephemeral (got '$AGENT_HOME_MODE')" >&2
            exit 1 ;;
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
        _DATA_DIR="$(realpath -m "''${XDG_DATA_HOME:-$HOME/.local/share}/${dataDirName}")"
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
          local p="''${1%/}" rel
          case "$p/" in
            "$_RT"/claude-microvm/*|"$_RT"/microvm-*/*)
              rel="''${p#"$_RT"/}"
              echo "is inside $_RT/''${rel%%/*}" ;;
            *)
              case "$_RT/" in "$p"/*) echo "contains $_RT/claude-microvm" ;; esac ;;
          esac
        }
        _STATE_IN=("$_DATA_DIR")
        if [ -n "''${AGENT_HOME:-}" ]; then _STATE_IN+=("$(dirname "$(realpath -m "$AGENT_HOME")")"); fi
        # "" for WORK=/, so that "$_W"/* matches every absolute path.
        _W="''${WORK%/}"
        _OVERLAP=""
        for _s in "''${_STATE_IN[@]}"; do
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
        # --- Extra shares (claude-vm.shares) ---
        # The guest declares them, so QEMU expects each one's socket: each must
        # be given its host directory, SHARE_<NAME>, or the VM could not start.
        # None may overlap this launcher's state, either way, read-only or not:
        # agent homes hold other projects' sign-ins, and the egress logs are
        # the guest's own record.
        _SHARE_NAMES=${shareArray (s: s.name)}
        _SHARE_VARS=${shareArray (s: s.var)}
        _SHARE_RO=${shareArray (s: if s.readOnly then "1" else "0")}
        _SHARE_MP=${shareArray (s: s.mountPoint)}
        _SHARE_HOST=()
        # What a share may not lie inside: the data dir, and an explicit
        # AGENT_HOME with the siblings beside it. (The runtime roots are
        # checked by _runtime_overlap, both ways.)
        _STATE_INSIDE=("$_DATA_DIR")
        if [ -n "''${AGENT_HOME:-}" ]; then
          _a="$(realpath -m "$AGENT_HOME")"
          _STATE_INSIDE+=("$_a" "$_a-egress" "$_a-cri" "$_a-store")
        fi
        for _i in "''${!_SHARE_NAMES[@]}"; do
          _v="''${_SHARE_VARS[$_i]}"
          _h="''${!_v:-}"
          if [ -z "$_h" ]; then
            echo "error: this VM shares a host directory at ''${_SHARE_MP[$_i]} (share ''${_SHARE_NAMES[$_i]}): set $_v=<host dir>" >&2
            exit 1
          fi
          if [ ! -d "$_h" ]; then
            echo "error: $_v=$_h is not a directory" >&2
            exit 1
          fi
          _h="$(realpath "$_h")"
          for _s in "''${_STATE_IN[@]}"; do
            case "$_s/" in "''${_h%/}"/*) echo "error: $_v=$_h contains $_s, this launcher's state; share a directory clear of it" >&2; exit 1 ;; esac
          done
          _ov="$(_runtime_overlap "$_h")"
          if [ -n "$_ov" ]; then
            echo "error: $_v=$_h $_ov, this launcher's state; share a directory clear of it" >&2
            exit 1
          fi
          for _s in "''${_STATE_INSIDE[@]}"; do
            case "''${_h%/}/" in "$_s"/*) echo "error: $_v=$_h is inside $_s, this launcher's state; share a directory clear of it" >&2; exit 1 ;; esac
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
          for _s in "''${_STATE_IN[@]}"; do
            case "$_s/" in "''${CONTEXT%/}"/*) echo "error: MICROVM_CONTEXT=$CONTEXT contains $_s, this launcher's state; use a path clear of it" >&2; exit 1 ;; esac
          done
          _ov="$(_runtime_overlap "$CONTEXT")"
          if [ -n "$_ov" ]; then
            echo "error: MICROVM_CONTEXT=$CONTEXT $_ov, this launcher's state; use a path clear of it" >&2
            exit 1
          fi
          for _s in "''${_STATE_INSIDE[@]}"; do
            case "''${CONTEXT%/}/" in "$_s"/*) echo "error: MICROVM_CONTEXT=$CONTEXT is inside $_s, this launcher's state; use a path clear of it" >&2; exit 1 ;; esac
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
          if [ -n "''${AGENT_HOME:-}" ]; then
            case "$_c/" in "$(realpath -m "$AGENT_HOME")"/*) _where="inside AGENT_HOME=$AGENT_HOME" ;; esac
          fi
          for _h in "''${_SHARE_HOST[@]}"; do
            case "$_c/" in "''${_h%/}"/*) _where="inside the share $_h" ;; esac
          done
          # The context is the guest's to read, whole.
          if [ -n "$CONTEXT" ]; then
            case "$_c/" in "''${CONTEXT%/}"/*) _where="inside MICROVM_CONTEXT=$MICROVM_CONTEXT" ;; esac
            if [ "$_c" = "$CONTEXT" ]; then _where="MICROVM_CONTEXT=$MICROVM_CONTEXT itself"; fi
          fi
          if [ -z "$_where" ]; then _where="$(_runtime_overlap "$_c")"; _where="''${_where#is }"; fi
          if [ -n "$_where" ]; then
            echo "error: EGRESS_ENDPOINTS: credential.file $_cf is $_where, in the guest's reach; keep it outside every share" >&2
            exit 1
          fi
        done < <(${pkgs.jq}/bin/jq -r '.[].credential.file // empty' <<< "$_EGRESS_USER_EPS")
        # virtiofsd's --cache policy for the /work share; the agent-home share
        # keeps the default. See README "Work share caching".
        WORK_CACHE="''${WORK_CACHE:-auto}"
        case "$WORK_CACHE" in
          auto|always|never|metadata) ;;
          *)
            echo "error: WORK_CACHE must be auto, always, never or metadata (got '$WORK_CACHE')" >&2
            exit 1 ;;
        esac
        # Registry mirrors for the container runtimes, as
        # <registry>=http[s]://<host>[:<port>],... — see README "Registry
        # mirrors". Checked whole here, before anything touches the host; the
        # guest checks each entry again, since the env file is guest-writable.
        REGISTRY_MIRRORS="''${REGISTRY_MIRRORS:-}"
        # EXTRA_ENV is written to the env file after REGISTRY_MIRRORS, so an
        # entry there wins. Resolve it now, so the value validated, warned
        # about, shown in the session contract and written for the guest is
        # one and the same. (A bare name forwards the host variable, which is
        # what REGISTRY_MIRRORS already holds.)
        if [ -n "''${EXTRA_ENV:-}" ]; then
          _OLD_IFS="$IFS"
          IFS=','
          read -r -a _EM_ENTRIES <<< "$EXTRA_ENV"
          IFS="$_OLD_IFS"
          for _em in ''${_EM_ENTRIES+"''${_EM_ENTRIES[@]}"}; do
            read -r _em <<< "$_em" || true
            case "$_em" in
              REGISTRY_MIRRORS=*) REGISTRY_MIRRORS="''${_em#*=}" ;;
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
          for _m in "''${_MIRRORS[@]}"; do
            if ! [[ "$_m" =~ ^[A-Za-z0-9][A-Za-z0-9.-]*(:[0-9]+)?=https?://[A-Za-z0-9][A-Za-z0-9.-]*(:[0-9]+)?/?$ ]]; then
              echo "error: REGISTRY_MIRRORS entries must be <registry>=http[s]://<host>[:<port>] (got '$_m')" >&2
              exit 1
            fi
            # One mirror per registry: the runtimes would not agree on which of
            # two to use.
            if [[ "$_MIRROR_SEEN" == *",''${_m%%=*},"* ]]; then
              echo "error: REGISTRY_MIRRORS lists ''${_m%%=*} more than once" >&2
              exit 1
            fi
            _MIRROR_SEEN="$_MIRROR_SEEN''${_m%%=*},"
          done
          case "$EGRESS_POLICY" in
            shadow|enforce)
              echo "warning: REGISTRY_MIRRORS is ignored under EGRESS_POLICY=$EGRESS_POLICY — the seal blocks direct connections, so pulls go through the egress proxy" >&2 ;;
          esac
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
        if [ -t 1 ] && [ -z "''${NO_COLOR:-}" ]; then
          _C_B=$'\e[1m' _C_D=$'\e[2m' _C_R=$'\e[31m' _C_G=$'\e[32m' _C_Y=$'\e[33m' _C_0=$'\e[0m'
        else
          _C_B="" _C_D="" _C_R="" _C_G="" _C_Y="" _C_0=""
        fi
        # Paths in the contract: $HOME shown as ~ to keep rows on screen. A
        # tail command keeps the ~ outside the quotes, so it still expands
        # when pasted.
        _tilde() { case "$1" in "$HOME"/*) printf '~/%s' "''${1#"$HOME"/}" ;; *) printf '%s' "$1" ;; esac; }
        _tailf() { case "$1" in "$HOME"/*) printf "tail -f ~/'%s'" "''${1#"$HOME"/}" ;; *) printf "tail -f '%s'" "$1" ;; esac; }

        # Volume size knobs are integers in MiB. Validate before QEMU sees them:
        # a bad value otherwise surfaces as a mkfs failure or, worse, a store
        # too small to hold a dev shell — which looks like a Nix bug from inside
        # the guest.
        if ! [[ "$CRI_STORAGE_SIZE" =~ ^[0-9]+$ ]]; then
          echo "error: CRI_STORAGE_SIZE must be an integer in MiB (0 disables the disk)" >&2
          exit 1
        fi
        if [ "$CRI_STORAGE_SIZE" -ne 0 ] && [ "$CRI_STORAGE_SIZE" -lt 1024 ]; then
          echo "error: CRI_STORAGE_SIZE must be at least 1024 MiB, or 0 to run without container storage" >&2
          exit 1
        fi
        if [ "$CRI_STORAGE_SIZE" -eq 0 ] && [ -n "''${ENABLE_CRI:-}" ]; then
          echo "warning: CRI_STORAGE_SIZE=0 with ENABLE_CRI=''${ENABLE_CRI} — container storage will" >&2
          echo "         fall back to the VM's RAM-backed rootfs. Image pulls will consume memory," >&2
          echo "         and layer unpack may fail on ownership. Unset CRI_STORAGE_SIZE to get a disk." >&2
        fi${lib.optionalString storeDiskBacked ''

        if ! [[ "$VM_STORE_SIZE" =~ ^[0-9]+$ ]] || [ "$VM_STORE_SIZE" -lt 1024 ]; then
          echo "error: VM_STORE_SIZE must be an integer of at least 1024 (MiB)." >&2
          echo "       Unlike CRI_STORAGE_SIZE, 0 is not accepted: the writable store is mounted" >&2
          echo "       in the initrd and /nix/store's overlay requires it, so a missing disk is a" >&2
          echo "       failed boot, not a fallback to RAM. Build with claude-vm.store.diskBacked" >&2
          echo "       = false for the RAM-backed store (see README)." >&2
          exit 1
        fi''}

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
        _SHARE_SOCK=() _SHARE_UNIT=()
        for _i in "''${!_SHARE_NAMES[@]}"; do
          _SHARE_SOCK+=("$_INSTANCE_PATH/share-''${_SHARE_NAMES[$_i]}.sock")
          _SHARE_UNIT+=("$UNIT_STEM-share-''${_SHARE_NAMES[$_i]}")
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
        for _s in "$QMP_SOCK" "$SOCK" "$AGENT_SOCK" "$GUEST_SOCK" "$NET_SOCK" "''${_SHARE_SOCK[@]}"; do
          if [ "''${#_s}" -gt 107 ]; then
            echo "error: socket path too long (''${#_s} bytes, the limit is 107): $_s" >&2
            echo "       it is under XDG_RUNTIME_DIR=$RUNTIME''${NAMESPACE:+ and MICROVM_NAMESPACE=$NAMESPACE}; a shorter one avoids this" >&2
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
          for _p in "''${_WINSIZE_PID:-}" "''${_TIMEOUT_PID:-}"; do
            if [ -n "$_p" ]; then kill "$_p" 2>/dev/null || true; fi
          done
          # Each forgotten the moment it has been waited for: a hangup during
          # the other's wait runs this again, and must not signal a pid
          # already reaped.
          if [ -n "''${_WINSIZE_PID:-}" ]; then
            wait "$_WINSIZE_PID" 2>/dev/null || true
            _WINSIZE_PID=""
          fi
          if [ -n "''${_TIMEOUT_PID:-}" ]; then
            wait "$_TIMEOUT_PID" 2>/dev/null || true
            _TIMEOUT_PID=""
          fi
        }
        cleanup() {
          # On a signal, bash runs this at once, while QEMU may still be
          # ending (a stopped slice signals it too): wait, briefly, until it
          # lets go of qemu.lock, which only it inherited, so the reset comes
          # after its last output. After QEMU has returned, that lock is free
          # at once. The instance lock stays held until the launcher exits:
          # microvm-stop takes it being free to mean this cleanup is done.
          if [ -n "''${_QEMU_LOCK_FD:-}" ]; then
            exec {_QEMU_LOCK_FD}>&-
            ${pkgs.util-linux}/bin/flock -w 10 "$INSTANCE_DIR/qemu.lock" true 2>/dev/null || true
          fi
          _term_reset
          _end_watchers
          ${pkgs.systemd}/bin/systemctl --user stop "$UNIT" 2>/dev/null || true
          ${pkgs.systemd}/bin/systemctl --user stop "$AGENT_UNIT" 2>/dev/null || true
          ${pkgs.systemd}/bin/systemctl --user stop "$GUEST_UNIT" 2>/dev/null || true
          for _u in "''${_SHARE_UNIT[@]}"; do
            ${pkgs.systemd}/bin/systemctl --user stop "$_u" 2>/dev/null || true
          done
          if [ -n "$EGRESS_UNIT" ]; then
            ${pkgs.systemd}/bin/systemctl --user stop "$EGRESS_UNIT" 2>/dev/null || true
          fi
          if [ -n "$NET_UNIT" ]; then
            ${pkgs.systemd}/bin/systemctl --user stop "$NET_UNIT" 2>/dev/null || true
          fi
          # The summary report is the artifact that persists; the raw capture
          # goes unless the user asked to keep it.
          if [ -n "$EGRESS_PCAP" ] && [ -z "''${EGRESS_KEEP_PCAP:-}" ]; then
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
        ${pkgs.util-linux}/bin/flock -n "$_INSTANCE_LOCK_FD"

        # Every launch starts its own daemons: the unit and socket names carry
        # this launch's random $ID, so there is never one to reuse. The cleanup
        # trap stops them on exit, and systemd does if the launch scope empties
        # without it (see "Launch scope" above).
        #
        # virtiofsd runs unprivileged in a user namespace (--sandbox=namespace).
        # --uid-map / --gid-map: map host user to namespace root (single-entry, no /etc/subuid needed)
        # --translate-uid / --translate-gid: map guest uid/gid 1000 to namespace uid/gid 0 (= host user)
        ${pkgs.systemd}/bin/systemd-run --user --unit="$UNIT" --collect "''${_UNIT_PROPS[@]}" "$(describe "virtiofsd for /work")" \
          -- ${virtiofsd}/bin/virtiofsd \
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
        for i in $(seq 1 50); do
          [ -S "$SOCK" ] && break
          sleep 0.1
        done
        [ -S "$SOCK" ] || { echo "error: virtiofsd socket did not appear"; exit 1; }

        # --- Agent home share (virtiofsd) ---
        DATA_HOME="''${XDG_DATA_HOME:-$HOME/.local/share}"
        # The project's own agent home, which a launch uses unless it is
        # ephemeral or AGENT_HOME says otherwise. The default is per project:
        # <name>-<hash of WORK>, the hash keeping apart two directories that
        # share a basename (or its first 12 characters). A name that was given
        # is a handle someone chose, and is the key by itself: launches with
        # the same MICROVM_NAME share an agent home, whatever their WORK_DIR —
        # and with it everything derived from its path below (-cri, -store,
        # -egress). A name gets a directory of its own, by-name/<name>/, with
        # the home in it: its siblings (home-egress, home-cri, home-store) are
        # then names no other name can produce. Beside the home in the data
        # dir they could be another name's home (a launch named review-cri
        # would take review's container storage as its agent home), and
        # by-name is no default home's name, which end in 12 hex digits. An
        # ephemeral launch does not use it, but its egress logs still go
        # beside it (EGRESS_DIR below): they are the record of what the
        # launch did, and outlive it on purpose.
        if [ -n "''${MICROVM_NAME:-}" ]; then
          PROJECT_HOME="$DATA_HOME/${dataDirName}/by-name/$NAME/home"
        else
          WORK_HASH="$(echo -n "$WORK" | sha256sum | cut -c1-12)"
          PROJECT_HOME="$DATA_HOME/${dataDirName}/$NAME-$WORK_HASH"
        fi
        if [ "$AGENT_HOME_MODE" = ephemeral ]; then
          # On disk, not in the runtime dir: an agent home holds caches that
          # run to gigabytes. Named by the launch ID, like the instance dir,
          # and holding what would otherwise be agent home's siblings — the
          # CRI and store images — so that nothing of the launch outlives it
          # but its egress logs. A container image cache kept across launches
          # would carry state from one into the next.
          _EPHEMERAL_ROOT="$DATA_HOME/${dataDirName}/.ephemeral"
          mkdir -p "$_EPHEMERAL_ROOT"
          chmod 700 "$_EPHEMERAL_ROOT"
          # Each home is locked by its own directory, held — by this launcher
          # and, inherited, by QEMU — for as long as the launch runs. Not by
          # the instance lock: that is under XDG_RUNTIME_DIR, this under
          # XDG_DATA_HOME, and two launches sharing one need not share the
          # other. The dir is made under a name the sweep below ignores and
          # locked before it is renamed into place, so no sweep ever sees it
          # unlocked; the rename keeps the inode, and with it the lock.
          mkdir -m 700 "$_EPHEMERAL_ROOT/$ID.new"
          exec {_EPHEMERAL_LOCK_FD}<"$_EPHEMERAL_ROOT/$ID.new"
          ${pkgs.util-linux}/bin/flock -n "$_EPHEMERAL_LOCK_FD"
          mv -T "$_EPHEMERAL_ROOT/$ID.new" "$_EPHEMERAL_ROOT/$ID"
          AGENT_TEMP="$_EPHEMERAL_ROOT/$ID"
          # What a launcher killed outright left behind: a home whose lock can
          # be taken. It is removed while holding that lock, so a launch still
          # running is never touched. Symlinks are skipped and never followed
          # (-P): should XDG_DATA_HOME sit inside a share, a guest could plant
          # one here pointing anywhere.
          # A <id>.new is one killed before its rename; it is taken only once
          # it is ten minutes old, so a launch between its mkdir and its flock
          # never loses it.
          for _d in "$_EPHEMERAL_ROOT"/*; do
            _n="$(basename "$_d")"
            [[ "$_n" =~ ^[0-9a-f]{12}(\.new)?$ ]] && [ "''${_n%.new}" != "$ID" ] || continue
            [ -d "$_d" ] && [ ! -L "$_d" ] || continue
            if [[ "$_n" == *.new ]] && [ -z "$(find "$_d" -maxdepth 0 -mmin +10)" ]; then continue; fi
            { exec {_fd}<"$_d"; } 2>/dev/null || continue
            if ${pkgs.util-linux}/bin/flock -n "$_fd"; then
              chmod -R -P u+w "$_d" 2>/dev/null || true
              rm -rf "$_d"
            fi
            exec {_fd}<&-
          done
          AGENT_HOME="$AGENT_TEMP/home"
        elif [ -z "''${AGENT_HOME:-}" ]; then
          AGENT_HOME="$PROJECT_HOME"
        fi
        AGENT_DIR="$(realpath "$AGENT_HOME" 2>/dev/null || echo "$AGENT_HOME")"
        if [ ! -d "$AGENT_DIR" ]; then
          mkdir -p "$AGENT_DIR"
        fi
        # EGRESS_ENDPOINTS' key files against the agent home as it resolves,
        # now that it is chosen: a default home may be a symlink to somewhere
        # outside the data dir, which the check above does not reach.
        while IFS= read -r _cf; do
          case "$(realpath -m "$_cf")/" in "''${AGENT_DIR%/}"/*)
            echo "error: EGRESS_ENDPOINTS: credential.file $_cf is inside the agent home $AGENT_DIR, in the guest's reach; keep it outside every share" >&2
            exit 1 ;;
          esac
        done < <(${pkgs.jq}/bin/jq -r '.[].credential.file // empty' <<< "$_EGRESS_USER_EPS")

        # What this instance is, for anything that lists running VMs: read
        # this rather than parsing the directory name. `units` are the
        # systemd --user units this launch starts; the egress one exists only
        # for the policies that run something on the host (the alert follower,
        # the shadow/enforce proxy), and is null otherwise.
        _EGRESS_UNIT_NAME=""
        case "$EGRESS_POLICY" in alert|shadow|enforce) _EGRESS_UNIT_NAME="$UNIT_STEM-egress" ;; esac
        _NET_UNIT_NAME="" _NET_SOCK_NAME=""
        case "$EGRESS_POLICY" in open|monitor|alert) _NET_UNIT_NAME="$UNIT_STEM-net" _NET_SOCK_NAME="$NET_SOCK" ;; esac
        _SHARES_JSON="[]"
        for _i in "''${!_SHARE_NAMES[@]}"; do
          _SHARES_JSON="$(${pkgs.jq}/bin/jq -c \
            --arg name "''${_SHARE_NAMES[$_i]}" --arg host "''${_SHARE_HOST[$_i]}" --arg guest "''${_SHARE_MP[$_i]}" \
            --argjson readOnly "$([ "''${_SHARE_RO[$_i]}" = 1 ] && echo true || echo false)" \
            --arg socket "''${_SHARE_SOCK[$_i]}" --arg unit "''${_SHARE_UNIT[$_i]}" \
            '. + [{name: $name, host: $host, guest: $guest, readOnly: $readOnly, socket: $socket, unit: $unit}]' <<< "$_SHARES_JSON")"
        done
        ${pkgs.jq}/bin/jq -n \
          --argjson shares "$_SHARES_JSON" \
          --argjson timeout "$_TIMEOUT_S" --argjson timeoutGrace "$_GRACE_S" \
          --argjson pid "$$" --arg flavor ${lib.escapeShellArg agentName} \
          --arg name "$NAME" --arg vmId "$VM_ID" --arg id "$ID" --arg started "$(date -u +%Y-%m-%dT%H:%M:%SZ)" \
          --arg work "$WORK" --arg agentHome "$AGENT_DIR" --arg agentHomeMode "$AGENT_HOME_MODE" --arg guest "$INSTANCE_GUEST" \
          --arg egressPolicy "$EGRESS_POLICY" --arg namespace "$NAMESPACE" --arg context "$CONTEXT" \
          --arg qmp "$QMP_SOCK" --arg workSock "$SOCK" --arg agentHomeSock "$AGENT_SOCK" --arg guestSock "$GUEST_SOCK" \
          --arg scopeUnit "$_MICROVM_SCOPE" --arg slice "$SLICE" \
          --arg workUnit "$UNIT" --arg agentHomeUnit "$AGENT_UNIT" --arg guestUnit "$GUEST_UNIT" --arg egressUnit "$_EGRESS_UNIT_NAME" \
          --arg netUnit "$_NET_UNIT_NAME" --arg netSock "$_NET_SOCK_NAME" \
          '{version: 1, pid: $pid, flavor: $flavor, name: $name, vmId: $vmId, id: $id, started: $started,
            work: $work, agentHome: $agentHome, agentHomeMode: $agentHomeMode, guest: $guest, guestMount: "/run/microvm",
            egressPolicy: $egressPolicy,
            shares: $shares,
            timeout: (if $timeout == 0 then null else {seconds: $timeout, graceSeconds: $timeoutGrace} end),
            context: (if $context == "" then null else $context end),
            namespace: (if $namespace == "" then null else $namespace end),
            sockets: ({qmp: $qmp, work: $workSock, agentHome: $agentHomeSock, guest: $guestSock}
                      + (if $netSock == "" then {} else {net: $netSock} end)),
            slice: $slice,
            units: {scope: (if $scopeUnit == "" then null else $scopeUnit end), work: $workUnit, agentHome: $agentHomeUnit, guest: $guestUnit,
                    egress: (if $egressUnit == "" then null else $egressUnit end),
                    net: (if $netUnit == "" then null else $netUnit end)}}' \
          > "$INSTANCE_DIR/instance.json.new"
        # Read-only, against accidental edits, and put in place whole, so a
        # tool never reads half of it. It describes the launch; the tools here
        # take nothing from it that the layout already says (the QMP socket is
        # always qmp.sock), and refuse one whose id is not its dir's name.
        chmod 1400 "$INSTANCE_DIR/instance.json.new"
        mv "$INSTANCE_DIR/instance.json.new" "$INSTANCE_DIR/instance.json"

        # What this launch hands the guest — the env file, EXTRA_CA_CERTS, the
        # nix DB snapshot — goes to the instance dir's guest/, not agent home.
        # Agent home is shared by every launch on the project and writable from
        # the guest, so files there were overwritten by the next launch and
        # could be rewritten by any of them, while root services in the guest
        # act on all three. Earlier launchers left them here, the env file with
        # API keys in it; nothing reads them here any more.
        rm -rf "$AGENT_DIR/.microvm-env" "$AGENT_DIR/.microvm-ca-certs" "$AGENT_DIR/.microvm-nix-db.sqlite"

        # Every mode rewrites the QEMU command line's netdev — the unsealed
        # ones onto passt, the sealed ones into the seal — so the anchor must
        # exist. If microvm.nix ever changes the emitted netdev text, fail
        # loudly rather than silently launching unobserved, unsealed, or with
        # the host's loopback open — an unnoticed policy failure is exactly
        # the failure mode this feature exists to remove.
        if ! grep -qF -- "-netdev 'user,id=usernet'" ${runner}/bin/microvm-run; then
          echo "error: EGRESS_POLICY=$EGRESS_POLICY could not hook the QEMU command line:" >&2
          echo "       the generated runner no longer contains \"-netdev 'user,id=usernet'\"." >&2
          echo "       Report this as a bug." >&2
          exit 1
        fi

        # --- Egress setup (EGRESS_POLICY != open) ---
        if [ "$EGRESS_POLICY" != "open" ]; then
          # Host-only sibling of the agent dir, like the CRI image: $AGENT_DIR
          # itself is exported into the guest, and the guest must not be able
          # to rewrite the record of its own traffic. Traffic metadata is
          # sensitive, so the directory is owner-only. An ephemeral agent home
          # goes with its launch, so its egress logs go beside the project's
          # own home instead, where every launch on the project keeps them.
          if [ "$AGENT_HOME_MODE" = ephemeral ]; then
            EGRESS_DIR="$PROJECT_HOME-egress"
          else
            EGRESS_DIR="$AGENT_DIR-egress"
          fi
          mkdir -p "$EGRESS_DIR"
          chmod 700 "$EGRESS_DIR"
          _EGRESS_STAMP="$(date +%Y%m%d-%H%M%S)-''${ID%%-*}"

          case "$EGRESS_POLICY" in monitor|alert)
            EGRESS_PCAP="$EGRESS_DIR/session-$_EGRESS_STAMP.pcap"
            # Pre-create the capture so the alert follower's tail -F starts
            # at byte 0 deterministically; QEMU's O_TRUNC open of the empty
            # file is a no-op.
            : > "$EGRESS_PCAP"
            _EGRESS_PCAP_ESC=$(printf '%s' "$EGRESS_PCAP" | ${pkgs.gnused}/bin/sed -e 's/[\\&|]/\\&/g')
          ;; esac

          case "$EGRESS_POLICY" in alert|shadow|enforce)
            # Effective allowlist = the built-in lists (common + flavor), plus
            # an optional org/project file, plus per-session additions, minus
            # EGRESS_DENY — assembled into one file so every consumer (the live
            # matcher, the final report, the proxy) sees the same list. Each
            # line is tagged with its source first, so the session contract
            # can show where every rule comes from and what overrode it.
            _EGRESS_ALLOWLIST_FILE="$EGRESS_DIR/session-$_EGRESS_STAMP.allowlist"
            _EGRESS_RULES="$_EGRESS_ALLOWLIST_FILE.rules"
            # tests/egress-builtin.nix extracts the region between these
            # markers and runs it against the real proxy, so keep it
            # self-contained on EGRESS_BUILTIN, EGRESS_ALLOWLIST, EGRESS_ALLOW,
            # EGRESS_DENY, EGRESS_POLICY and the _EGRESS_* / _C_* variables.
            # BEGIN egress-allowlist
            _EGRESS_EP_HOSTS=${lib.escapeShellArg egressEndpointHosts}
            if [ -n "''${_EGRESS_USER_HOSTS:-}" ]; then _EGRESS_EP_HOSTS="$_EGRESS_EP_HOSTS"$'\n'"$_EGRESS_USER_HOSTS"; fi
            {
              if [ "$EGRESS_BUILTIN" = 1 ]; then
              ${lib.concatMapStrings (s: ''
              ${pkgs.gawk}/bin/awk -v l=${lib.escapeShellArg s.label} '{ print l "\t" $0 }' ${s.file}
              '') egressAllowlistSources}
              fi
              if [ -n "''${EGRESS_ALLOWLIST:-}" ]; then
                if [ ! -f "$EGRESS_ALLOWLIST" ]; then
                  echo "error: EGRESS_ALLOWLIST=$EGRESS_ALLOWLIST is not a file" >&2
                  exit 1
                fi
                ${pkgs.gawk}/bin/awk -v l="EGRESS_ALLOWLIST · $(_tilde "$EGRESS_ALLOWLIST")" '{ print l "\t" $0 }' "$EGRESS_ALLOWLIST"
              fi
              if [ -n "''${EGRESS_ALLOW:-}" ]; then
                printf '%s\n' "''${EGRESS_ALLOW//,/ }" | tr ' ' '\n' | ${pkgs.gawk}/bin/awk '{ print "EGRESS_ALLOW\t" $0 }'
              fi
            } > "$_EGRESS_RULES.src"
            ${pkgs.gawk}/bin/awk -f ${./scripts/egress-rules.awk} \
              -v deny="''${EGRESS_DENY:-}" -v mode="$EGRESS_POLICY" -v builtin="$EGRESS_BUILTIN" -v endpoints="$_EGRESS_EP_HOSTS" \
              -v allowout="$_EGRESS_ALLOWLIST_FILE" -v contractout="$_EGRESS_RULES" \
              -v B="$_C_B" -v D="$_C_D" -v R="$_C_R" -v G="$_C_G" -v Y="$_C_Y" -v Z="$_C_0" \
              "$_EGRESS_RULES.src"
            rm -f "$_EGRESS_RULES.src"
            # END egress-allowlist
            # A closed endpoint takes its host out of the allowlist for
            # everything else (github.com: Nix fetches, git over ssh). Say so
            # where an allowlist entry covers that host, since the entry now
            # does nothing for it.
            if [ "$EGRESS_POLICY" = shadow ] || [ "$EGRESS_POLICY" = enforce ]; then
              while IFS=$'\t' read -r _n _h; do
                if ${pkgs.gawk}/bin/awk -v h="$_h" '
                    { sub(/#.*/, ""); gsub(/[ \t\r]/, ""); sub(/:[0-9]+$/, ""); sub(/^\*\./, "") }
                    $0 != "" && (h == $0 || substr(h, length(h) - length($0)) == "." $0) { f = 1; exit }
                    END { exit !f }' "$_EGRESS_ALLOWLIST_FILE"; then
                  echo "warning: EGRESS_ENDPOINTS: $_n: tunnel closed refuses every other connection to $_h (in enforce; shadow records them), which the allowlist grants (Nix fetches, git over ssh, …); \"tunnel\": \"open\" keeps them, bypassable" >&2
                fi
              done < <(${pkgs.jq}/bin/jq -r '.[] | select(.tunnel == "closed") | [.name, .host] | @tsv' <<< "$_EGRESS_USER_EPS")
            fi
          ;; esac

          if [ "$EGRESS_POLICY" = "alert" ]; then
            EGRESS_ALERTS="$EGRESS_DIR/session-$_EGRESS_STAMP.alerts.log"
            : > "$EGRESS_ALERTS"
            # Stable name, because the session-stamped path printed at launch
            # scrolls away once the agent takes over the console.
            ln -sfn "$(basename "$EGRESS_ALERTS")" "$EGRESS_DIR/latest.alerts.log"
          fi

          case "$EGRESS_POLICY" in shadow|enforce)
            # The proxy is the only hole in the sealed netdev. It runs on the
            # host under the user's systemd, holds the API keys (passed by
            # name via --setenv, never on a command line), and writes one
            # JSONL line per decision.
            EGRESS_AUDIT="$EGRESS_DIR/session-$_EGRESS_STAMP.audit.jsonl"
            : > "$EGRESS_AUDIT"
            ln -sfn "$(basename "$EGRESS_AUDIT")" "$EGRESS_DIR/latest.audit.jsonl"
            _EGRESS_PORTFILE="$INSTANCE_DIR/egress.port"
            _EGRESS_PROXY_CFG="$INSTANCE_DIR/egress.json"
            # What the session spent on the model API, per endpoint, rewritten
            # by the proxy after every response; API_BUDGET_* caps it.
            EGRESS_USAGE="$EGRESS_DIR/session-$_EGRESS_STAMP.usage.json"
            ln -sfn "$(basename "$EGRESS_USAGE")" "$EGRESS_DIR/latest.usage.json"
            _EGRESS_USAGE_FILE="$EGRESS_USAGE"
            _EGRESS_BUDGET_REQUESTS="''${API_BUDGET_REQUESTS:-}"
            _EGRESS_BUDGET_TOKENS="''${API_BUDGET_TOKENS:-}"
            _EGRESS_PROXY_MODE="enforce"
            [ "$EGRESS_POLICY" = "shadow" ] && _EGRESS_PROXY_MODE="log"
            # tests/egress-config.nix extracts the region between these
            # markers and feeds the result to the real egress-proxy binary,
            # so keep it self-contained on the _EGRESS_* variables above and
            # the per-endpoint lines generated at eval time.
            # BEGIN egress-proxy-config
            _EGRESS_EPS=""
            ${egressEndpointJson}
            # EGRESS_ENDPOINTS', normalised up front (_EGRESS_USER_EPS): no budget,
            # and the tunnel as given — closed unless the user opened it.
            _EGRESS_EP_USER="$(${pkgs.jq}/bin/jq -r 'map({prefix: ("/" + .name), upstream: .origin, header, allowedPaths, tunnel}
                + (if .credential.env then {keyEnv: .credential.env} else {keyFile: .credential.file} end)
                + (if .authScheme then {authScheme} else {} end) + (if .authUser then {authUser} else {} end) | tojson) | join(",")' <<< "''${_EGRESS_USER_EPS:-[]}")"
            if [ -n "$_EGRESS_EP_USER" ]; then _EGRESS_EPS="$_EGRESS_EPS,$_EGRESS_EP_USER"; fi
            cat > "$_EGRESS_PROXY_CFG" <<EOF
{"listen":"127.0.0.1:0","mode":"$_EGRESS_PROXY_MODE","allowlistFile":"$_EGRESS_ALLOWLIST_FILE","auditLog":"$EGRESS_AUDIT","portFile":"$_EGRESS_PORTFILE","usageFile":"$_EGRESS_USAGE_FILE","endpoints":[''${_EGRESS_EPS#,}]}
EOF
            chmod 600 "$_EGRESS_PROXY_CFG"
            # END egress-proxy-config
            # The hosts whose tunnel is closed, for the exit summary: a refused
            # CONNECT there is the closed tunnel doing its job, not a host the
            # allowlist lacks.
            _EGRESS_CLOSED_HOSTS="$(${pkgs.jq}/bin/jq -c '[.endpoints[] | select(.tunnel == "closed") | .upstream | sub("^https?://"; "") | sub("[:/].*$"; "")] | unique' "$_EGRESS_PROXY_CFG")"
            EGRESS_UNIT="$_EGRESS_UNIT_NAME"
            _EGRESS_SETENV=()
            ${egressProxySetenv}
            while IFS= read -r _v; do _EGRESS_SETENV+=("--setenv=$_v"); done \
              < <(${pkgs.jq}/bin/jq -r '.[].credential.env // empty' <<< "$_EGRESS_USER_EPS")
            ${pkgs.systemd}/bin/systemd-run --user --unit="$EGRESS_UNIT" --collect "''${_UNIT_PROPS[@]}" "$(describe "egress proxy, EGRESS_POLICY=$EGRESS_POLICY")" \
              ''${_EGRESS_SETENV[@]+"''${_EGRESS_SETENV[@]}"} \
              -- ${egressProxy}/bin/egress-proxy -config "$_EGRESS_PROXY_CFG"
            for i in $(seq 1 50); do
              [ -s "$_EGRESS_PORTFILE" ] && break
              sleep 0.1
            done
            if [ ! -s "$_EGRESS_PORTFILE" ]; then
              echo "error: the egress proxy did not come up — see:" >&2
              echo "       journalctl --user -u $EGRESS_UNIT" >&2
              exit 1
            fi
            _EGRESS_PORT="$(cat "$_EGRESS_PORTFILE")"
            _EGRESS_PORT="''${_EGRESS_PORT##*:}"
          ;; esac
        fi

        # --- Network (passt), EGRESS_POLICY=open|monitor|alert ---
        # slirp, inside QEMU, maps the guest's gateway to the host's loopback
        # and has no way to stop doing so short of restrict=on, which is the
        # seal. So the unsealed modes run on passt instead, with --no-map-gw:
        # 10.0.2.2 and fec0::2 are then no longer the host, and a service that
        # listens only on the host's loopback is out of the guest's reach —
        # held on the host side, where root in the guest cannot undo it. The
        # sealed modes stay on slirp: restrict=on plus the guestfwd hole to
        # the proxy, which passt has no equivalent of.
        #
        # The launcher starts passt, not QEMU: -netdev passt would have QEMU
        # spawn it, and the child inherits QEMU's seccomp filter, whose
        # default set alone (-sandbox on) kills passt (SIGSYS) when it sets up
        # its own sandbox. As its own unit, like virtiofsd, it sandboxes itself
        # (namespaces, seccomp; no capabilities, as your user), the cleanup
        # trap stops it, and systemd does if the launch scope empties without
        # it. --one-off ends it when QEMU closes the socket, so it does not
        # outlive the VM even with nothing to stop it. QEMU connects to its
        # socket with -netdev stream, which filter-dump attaches to as it did
        # to slirp.
        case "$EGRESS_POLICY" in open|monitor|alert)
          NET_UNIT="$_NET_UNIT_NAME"
          _PASST_HOST=(${lib.escapeShellArgs passtNoHostLoopback})
          if [ "$HOST_LOOPBACK" = 1 ]; then _PASST_HOST=(); fi
          ${pkgs.systemd}/bin/systemd-run --user --unit="$NET_UNIT" --collect "''${_UNIT_PROPS[@]}" "$(describe "passt, the network")" \
            -- ${pkgs.passt}/bin/passt --foreground --quiet --one-off \
              --socket-path="$NET_SOCK" \
              ${lib.escapeShellArgs passtArgs} \
              ''${_PASST_HOST[@]+"''${_PASST_HOST[@]}"}
          for i in $(seq 1 50); do
            [ -S "$NET_SOCK" ] && break
            sleep 0.1
          done
          if [ ! -S "$NET_SOCK" ]; then
            echo "error: passt, the network, did not come up — see:" >&2
            echo "       journalctl --user -u $NET_UNIT" >&2
            exit 1
          fi
          _NET_SOCK_ESC=$(printf '%s' "$NET_SOCK" | ${pkgs.gnused}/bin/sed -e 's/[\\&|]/\\&/g')
        ;; esac

        # --- Agent settings seed ---
        ${if settingsFile != null then ''
        # AGENT_SETTINGS pre-seeds the agent's own config file into the agent
        # home before boot, so a fresh workspace starts with your settings
        # instead of the agent's defaults. Seed, not sync: the copy happens when
        # the destination is missing or when the *source* has changed since the
        # last seed (hash sidecar), so settings changed inside the VM persist
        # across launches until the host file moves — at which point the host
        # wins, whole-file. This is convenience, not enforcement: the guest can
        # rewrite the file mid-session like any other agent-home state.
        # tests/settings-seed.nix extracts the region between these markers and
        # drives it against fixtures; keep it self-contained on AGENT_SETTINGS,
        # AGENT_DIR and the tools in the runner closure.
        # BEGIN settings-seed
        if [ -n "''${AGENT_SETTINGS:-}" ]; then
          if [ ! -f "$AGENT_SETTINGS" ]; then
            echo "error: AGENT_SETTINGS=$AGENT_SETTINGS is not a file" >&2
            exit 1
          fi
          ${lib.optionalString (lib.hasSuffix ".json" settingsFile) ''
          # A malformed settings file would not fail loudly in the guest — the
          # agent just behaves as if unconfigured. Catch it before boot.
          if ! ${pkgs.jq}/bin/jq empty "$AGENT_SETTINGS" 2>/dev/null; then
            echo "error: AGENT_SETTINGS=$AGENT_SETTINGS is not valid JSON" >&2
            exit 1
          fi''}
          _SETTINGS_DEST="$AGENT_DIR/${settingsFile}"
          _SETTINGS_HASH="$(sha256sum < "$AGENT_SETTINGS" | cut -c1-16)"
          _SEEDED_HASH=""
          [ -f "$AGENT_DIR/.microvm-settings.hash" ] && _SEEDED_HASH="$(cat "$AGENT_DIR/.microvm-settings.hash")"
          if [ ! -f "$_SETTINGS_DEST" ] || [ "$_SETTINGS_HASH" != "$_SEEDED_HASH" ]; then
            if [ -f "$_SETTINGS_DEST" ] && [ -z "$_SEEDED_HASH" ]; then
              # The destination exists but was never seeded by us: it was
              # written inside a VM. Passing AGENT_SETTINGS says "use mine",
              # but destroying the only copy silently would be rude.
              cp "$_SETTINGS_DEST" "$_SETTINGS_DEST.pre-seed"
              echo "note: replacing existing ${settingsFile} (backup: ${settingsFile}.pre-seed)"
            fi
            mkdir -p "$(dirname "$_SETTINGS_DEST")"
            install -m 600 "$AGENT_SETTINGS" "$_SETTINGS_DEST"
            echo "$_SETTINGS_HASH" > "$AGENT_DIR/.microvm-settings.hash"
            echo "seeded ${settingsFile} from $AGENT_SETTINGS"
          fi
        fi
        # END settings-seed'' else ''
        if [ -n "''${AGENT_SETTINGS:-}" ]; then
          echo "warning: AGENT_SETTINGS is not supported for the ${agentName} flavor — ignored" >&2
        fi''}

        # --- CRI storage volume (ext4 block image) ---
        # Container runtimes need a real block-backed fs that permits lchown to
        # arbitrary UIDs during image unpack — a virtiofs share cannot (rootless
        # virtiofsd has a single-ID uid map). The image is a sparse ext4 disk
        # created on first boot by microvm.nix's createVolumesScript. It must NOT
        # live inside $AGENT_DIR: that directory is exported into the guest via
        # the agent-home virtiofs share, so the guest could read or tamper with
        # its own raw storage backing file. Keep it in a host-only sibling state
        # dir that persists across runs but is never shared into the guest. The
        # CRI module declares the image as "cri-storage.img"; rewrite it to this
        # absolute path below.
        # Whether to attach the container storage disk at all. The guest's mount
        # for it carries `nofail`, so a launch without the drive boots fine and
        # /var/lib/containers stays an ordinary directory.
        #
        #   CRI_STORAGE_SIZE=0   never — explicit opt-out, even for CRI runs
        #   ENABLE_CRI set       yes, creating the image if it does not exist
        #   ENABLE_CRI empty     only if the image already exists
        #
        # The last rule is what keeps this honest in both directions. A user who
        # never touches containers never gets a ~133 MiB image they did not ask
        # for; a user who has one keeps it attached on every launch, so a run
        # without ENABLE_CRI cannot make an existing image cache or KinD cluster
        # look like it evaporated — and starting a runtime by hand still finds a
        # real disk rather than silently writing to RAM.
        #
        # Nothing here ever deletes the image: detaching is reversible, deleting
        # is not.
        CRI_STATE_DIR="$AGENT_DIR-cri"
        CRI_IMG="$CRI_STATE_DIR/cri-storage.img"
        CRI_ATTACH=1
        if [ "$CRI_STORAGE_SIZE" -eq 0 ]; then
          CRI_ATTACH=0
        elif [ -z "''${ENABLE_CRI:-}" ] && [ ! -e "$CRI_IMG" ]; then
          CRI_ATTACH=0
        fi
        if [ "$CRI_ATTACH" -eq 1 ]; then
          mkdir -p "$CRI_STATE_DIR"
        fi

        ${lib.optionalString storeDiskBacked ''
        # --- Writable /nix/store overlay volume (ext4 block image) ---
        # The guest's writable store lives on this disk rather than on its
        # RAM-backed rootfs: `nix develop` snapshots the whole working tree into
        # the store whenever a flake input is a dirty git worktree, and a day of
        # those fills tmpfs and takes the VM down with ENOSPC. Host-only sibling
        # dir for the same reason as the CRI image — never exported through the
        # agent-home share, so the guest cannot reach its own backing file.
        #
        # Deliberately recreated empty on every launch. The guest imports a
        # snapshot of the *host's* nix DB at boot, which knows nothing about
        # paths a previous run built, so a persistent image would accumulate
        # store paths that nix considers invalid and never reuses — and it would
        # break the documented "restart the VM to get a clean store" escape
        # hatch. A VM still running off this image keeps its own open fd, so the
        # unlink below does not disturb it.
        STORE_STATE_DIR="$AGENT_DIR-store"
        mkdir -p "$STORE_STATE_DIR"
        STORE_IMG="$STORE_STATE_DIR/nix-store-overlay.img"
        rm -f "$STORE_IMG"
        ''}

        ${pkgs.systemd}/bin/systemd-run --user --unit="$AGENT_UNIT" --collect "''${_UNIT_PROPS[@]}" "$(describe "virtiofsd for agent home")" \
          -- ${virtiofsd}/bin/virtiofsd \
            --socket-path="$AGENT_SOCK" \
            --shared-dir="$AGENT_DIR" \
            --sandbox=namespace \
            --uid-map ":0:$(id -u):1:" \
            --gid-map ":0:$(id -g):1:" \
            --translate-uid "map:1000:0:1" \
            --translate-gid "map:1000:0:1" \
            --socket-group="$(id -gn)" \
            --xattr

        for i in $(seq 1 50); do
          [ -S "$AGENT_SOCK" ] && break
          sleep 0.1
        done
        [ -S "$AGENT_SOCK" ] || { echo "error: agent-home virtiofsd socket did not appear"; exit 1; }

        # Write host env vars for the VM, into this launch's instance dir
        echo "DIRENV_ALLOW=''${DIRENV_ALLOW:-0}" > "$INSTANCE_ENV"
        # The file carries API keys and whatever EXTRA_ENV forwards — keep it
        # owner-only. In the guest it shows as the agent's, still 0600.
        chmod 600 "$INSTANCE_ENV"
        echo "ENABLE_CRI=''${ENABLE_CRI:-}" >> "$INSTANCE_ENV"
        # Read by cri-registry-mirrors (modules/cri.nix) before any container
        # daemon starts.
        printf 'REGISTRY_MIRRORS=%q\n' "$REGISTRY_MIRRORS" >> "$INSTANCE_ENV"
        # %q produces a single-quoted/escaped form that survives `source`
        # so values like AGENTS_ARGS='-p "hi there"' round-trip intact.
        printf 'AGENTS_ARGS=%q\n' "''${AGENTS_ARGS:-}" >> "$INSTANCE_ENV"
        # The guest reads the policy for the seal service and the ssh wrapper
        # (modules/egress.nix); it is informational in the open modes.
        echo "EGRESS_POLICY=$EGRESS_POLICY" >> "$INSTANCE_ENV"
        # Read by modules/workspace.nix: read-only binds over workspace paths
        # whose contents execute on the host later, and the ephemeral /work
        # overlay.
        echo "WORKSPACE_GUARD=''${WORKSPACE_GUARD:-}" >> "$INSTANCE_ENV"
        echo "WORKSPACE_MODE=$WORKSPACE_MODE" >> "$INSTANCE_ENV"
        # Where MICROVM_CONTEXT is in the guest, set only when there is one,
        # so its presence alone says whether this launch was given any.
        if [ -n "$CONTEXT" ]; then
          echo "MICROVM_CONTEXT_DIR=/run/microvm/context" >> "$INSTANCE_ENV"
        fi
        case "$EGRESS_POLICY" in
          shadow|enforce)
            # The key never enters the guest: the agent talks plaintext HTTP
            # to the proxy over the guestfwd hop (which never leaves the
            # host), and the proxy originates genuine TLS upstream. NO_PROXY
            # keeps the BASE_URL requests origin-form instead of routing
            # them through the CONNECT handler.
            echo "EGRESS_PROXY_ADDR=${egressGuestAddr}" >> "$INSTANCE_ENV"
            # Negative control for the guest's seal self-test (microvm-policy
            # v0.3.0+): slirp maps 10.0.2.2 to the host's loopback, so without
            # restrict=on this reaches the proxy's host listener. Sealed, it
            # must be refused; with no probe the self-test fails inconclusive.
            echo "EGRESS_SEAL_PROBE=10.0.2.2:$_EGRESS_PORT" >> "$INSTANCE_ENV"
            for _v in HTTP_PROXY HTTPS_PROXY http_proxy https_proxy; do
              echo "$_v=http://${egressGuestAddr}" >> "$INSTANCE_ENV"
            done
            echo "NO_PROXY=${lib.head (lib.splitString ":" egressGuestAddr)},localhost,127.0.0.1" >> "$INSTANCE_ENV"
            echo "no_proxy=${lib.head (lib.splitString ":" egressGuestAddr)},localhost,127.0.0.1" >> "$INSTANCE_ENV"
            ${egressGuestEnv}
            ${lib.optionalString (agentName == "claude") ''
            # api.anthropic.com's tunnel is closed by default (egressEndpoints):
            # Claude Code then sends only the model API through the endpoint,
            # and with its nonessential traffic off it tries the direct calls
            # far less (microvm-policy#14). EXTRA_ENV, written below, can set
            # it otherwise.
            if [ "''${EGRESS_BUILTIN_TUNNEL:-closed}" = closed ]; then
              echo "CLAUDE_CODE_DISABLE_NONESSENTIAL_TRAFFIC=1" >> "$INSTANCE_ENV"
            fi''}
            # EGRESS_ENDPOINTS: each endpoint's URL on the proxy, and for those
            # with git: true, a git config that sends the forge's URLs there —
            # https, ssh:// and scp-like alike — so no repository needs
            # changing. The guest's microvm-endpoints-git installs it where
            # /etc/gitconfig includes it (modules/base.nix). Git never asks
            # for a password there: a request outside the rules gets the
            # proxy's 403, or in shadow the upstream's 401, and git should
            # fail on it rather than prompt. The empty helper drops any
            # other, and "quit" ends the credential lookup for that URL.
            ${pkgs.jq}/bin/jq -r '.[] | "\(.var)=\(.url)"' <<< "$_EGRESS_USER_EPS" >> "$INSTANCE_ENV"
            if [ "$(${pkgs.jq}/bin/jq '[.[] | select(.git)] | length' <<< "$_EGRESS_USER_EPS")" -gt 0 ]; then
              ${pkgs.jq}/bin/jq -r '"# EGRESS_ENDPOINTS, git: true — this launch only; the proxy adds the credential.",
                (.[] | select(.git) | "[url \"\(.url)/\"]",
                  "\tinsteadOf = \(.upstream)/", "\tinsteadOf = ssh://git@\(.host)/", "\tinsteadOf = git@\(.host):",
                  "[credential \"\(.url)/\"]", "\thelper =", "\thelper = \"!f() { echo quit=1; }; f\"")' \
                <<< "$_EGRESS_USER_EPS" > "$INSTANCE_GUEST/gitconfig"
            fi
            ;;
          *)
            ${apiKeyForwarding}
            ;;
        esac

        # Forward arbitrary host env vars into the guest, comma-separated:
        #   EXTRA_ENV="FOO=bar,HTTPS_PROXY"
        # An entry containing '=' is a literal assignment; a bare name forwards
        # that variable's value from the host environment, which keeps secrets
        # off the command line (where `ps` exposes them) and out of shell
        # history. Written last, so an entry here overrides an earlier key.
        if [ -n "''${EXTRA_ENV:-}" ]; then
          _OLD_IFS="$IFS"
          IFS=','
          read -r -a _EXTRA_ENV_ENTRIES <<< "$EXTRA_ENV"
          IFS="$_OLD_IFS"
          for _entry in ''${_EXTRA_ENV_ENTRIES+"''${_EXTRA_ENV_ENTRIES[@]}"}; do
            # `read` into a single variable strips surrounding whitespace, so
            # "FOO=1, BAR=2 , BAZ" forwards BAR as "2", not "2 ". Whitespace
            # inside a value is preserved.
            read -r _entry <<< "$_entry" || true
            [ -z "$_entry" ] && continue
            # Split on the first '=' — everything after it is the value, so
            # values may contain '=' themselves.
            _name="''${_entry%%=*}"
            # Resolved and written above, with the rest of REGISTRY_MIRRORS.
            [ "$_name" = REGISTRY_MIRRORS ] && continue
            if ! [[ "$_name" =~ ^[A-Za-z_][A-Za-z0-9_]*$ ]]; then
              echo "warning: EXTRA_ENV: invalid variable name '$_name', skipping"
              continue
            fi
            if [[ "$_entry" != *=* ]]; then
              if [ -z "''${!_name+set}" ]; then
                echo "warning: EXTRA_ENV: $_name is not set on the host, skipping"
                continue
              fi
              _value="''${!_name}"
            else
              _value="''${_entry#*=}"
            fi
            # %q again: the guest sources this file, so an unescaped value
            # would be executable code, not data.
            printf '%s=%q\n' "$_name" "$_value" >> "$INSTANCE_ENV"
            _CONTRACT_EXTRA="$_CONTRACT_EXTRA $_name"
          done
        fi

        # Copy custom CA certificates into the instance dir for the VM
        if [ -n "''${EXTRA_CA_CERTS:-}" ]; then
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

        # Pre-cache dev shell environment on host (fast) so the VM doesn't have to evaluate nix
        _DEVSHELL_CACHE="$AGENT_DIR/.microvm-devshell"
        if [ "''${DIRENV_ALLOW:-0}" = "1" ]; then
          # Detection only — no evaluation, no side effects, and reached only
          # with DIRENV_ALLOW=1, which is what keeps `nix print-dev-env` off an
          # untrusted $WORK. tests/devshell-detection.nix extracts the region
          # between these markers and drives it against fixture directories, so
          # keep it free of anything that touches the host.
          #
          # devenv.nix is the marker for a devenv project: it is what `devenv
          # init` writes and what gets committed. .devenv.flake.nix is generated
          # state — devenv's own .gitignore starts with `.devenv*`, and it does
          # not exist until a first build — so it stays as a fallback for older
          # layouts rather than as the thing detection depends on. See issue #19.
          # BEGIN devshell-detect
          _DEVSHELL_ELIGIBLE=0
          _CACHE_CMD=""
          if [ -f "$WORK/flake.nix" ] || [ -f "$WORK/devenv.nix" ] || [ -f "$WORK/.devenv.flake.nix" ]; then
            _DEVSHELL_ELIGIBLE=1
            # No flake.nix at the top level means there is nothing for
            # `nix print-dev-env` to evaluate, whichever devenv files are present.
            if ! [ -f "$WORK/flake.nix" ]; then
              _CACHE_CMD="devenv print-dev-env"
            elif [ -f "$WORK/devenv.nix" ]; then
              _CACHE_CMD="nix print-dev-env --no-update-lock-file --impure $WORK"
            else
              _CACHE_CMD="nix print-dev-env --no-update-lock-file $WORK"
            fi
          fi
          # END devshell-detect

          if [ "$_DEVSHELL_ELIGIBLE" = "0" ]; then
            echo "warning: DIRENV_ALLOW=1 but $WORK has no flake.nix or devenv.nix — no dev shell to load"
          else
            _CURRENT_HASH="$( (cat "$WORK/flake.nix" "$WORK/flake.lock" "$WORK/.devenv.flake.nix" "$WORK/devenv.nix" "$WORK/devenv.yaml" "$WORK/devenv.lock" 2>/dev/null || true) | sha256sum | cut -c1-16)"
            _CACHED_HASH=""
            [ -f "$_DEVSHELL_CACHE.hash" ] && _CACHED_HASH="$(cat "$_DEVSHELL_CACHE.hash")"
            # The guest can write /work, so Nix files changed since the last
            # evaluation may have been edited by the agent — and this cache
            # step evaluates them ON THE HOST. A first-time eval is the user's
            # own fresh DIRENV_ALLOW=1; a *changed* input is exactly the
            # guest-to-host path the README warns about, so it needs a human
            # (or an explicit DIRENV_REEVAL=1) to proceed.
            if [ -n "$_CACHED_HASH" ] && [ "$_CURRENT_HASH" != "$_CACHED_HASH" ] \
               && [ -z "''${DIRENV_REEVAL:-}" ]; then
              echo "note: the project's Nix files (flake.nix/devenv.*) changed since the dev"
              echo "      shell was last cached — by your own host edits, or by a previous VM"
              echo "      session writing /work. Re-evaluating runs their Nix code on the HOST,"
              echo "      so it is gated when the source is not already trusted."
              echo "      (DIRENV_REEVAL=1 skips this prompt; DIRENV_ALLOW=0 skips the dev shell.)"
              _DIRENV_ANSWER=""
              if [ -t 0 ]; then
                read -r -p "re-evaluate on the host? [y/N] " _DIRENV_ANSWER
              fi
              case "$_DIRENV_ANSWER" in
                y|Y|yes) ;;
                *)
                  echo "not evaluating. The previous dev shell cache (if any) is used as-is;"
                  echo "review the changes and relaunch, or set DIRENV_REEVAL=1 to re-evaluate"
                  echo "without this prompt."
                  _DEVSHELL_SKIP_EVAL=1
                  ;;
              esac
            fi
            if [ -z "''${_DEVSHELL_SKIP_EVAL:-}" ] \
               && { [ "$_CURRENT_HASH" != "$_CACHED_HASH" ] || [ ! -s "$_DEVSHELL_CACHE" ]; }; then
              echo "caching dev shell environment..."
              case "$_CACHE_CMD" in
                devenv\ *)
                  if ! command -v devenv >/dev/null 2>&1; then
                    echo "warning: $WORK is a devenv project, but devenv is not on PATH — the dev shell will not be available in the VM"
                  fi
                  ;;
              esac
              if (cd "$WORK" && eval "$_CACHE_CMD") > "$_DEVSHELL_CACHE.tmp" 2>"$_DEVSHELL_CACHE.err"; then
                mv "$_DEVSHELL_CACHE.tmp" "$_DEVSHELL_CACHE"
                echo "$_CURRENT_HASH" > "$_DEVSHELL_CACHE.hash"
                rm -f "$_DEVSHELL_CACHE.err"
              else
                rm -f "$_DEVSHELL_CACHE.tmp"
                echo "warning: could not cache the dev shell; see ~/.microvm-devshell.err in the VM"
              fi
            fi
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
          ${pkgs.sqlite}/bin/sqlite3 /nix/var/nix/db/db.sqlite \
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
        # -P keeps a symlink a symlink, whichever it is, for that check to find.
        if [ -n "$CONTEXT" ]; then
          mkdir -m 700 "$INSTANCE_GUEST/context"
          if [ -d "$CONTEXT" ]; then
            cp -R -P -- "$CONTEXT/." "$INSTANCE_GUEST/context/"
          else
            cp -P -- "$CONTEXT" "$INSTANCE_GUEST/context/"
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

        # --- Guest share (virtiofsd, read-only) ---
        # Exports guest/ only, never the instance dir around it. Started last,
        # once everything above has written its file: from here on guest/ is
        # only read, so it is made read-only and owner-only now — files 0400,
        # dirs 0500 — against accidental edits or removal on the host, and
        # sticky (see the instance dir's creation). --readonly is the guarantee
        # against the guest — virtiofsd refuses every write, so root in the
        # guest cannot change these files whatever it remounts; the modes do
        # not add to it. --translate-uid shows them as the agent's, so the
        # 0400 env file stays readable by the agent and by no one else.
        chmod -R a-w,go-rwx,+t "$INSTANCE_GUEST"
        ${pkgs.systemd}/bin/systemd-run --user --unit="$GUEST_UNIT" --collect "''${_UNIT_PROPS[@]}" "$(describe "virtiofsd for the read-only guest share")" \
          -- ${virtiofsd}/bin/virtiofsd \
            --socket-path="$GUEST_SOCK" \
            --shared-dir="$INSTANCE_GUEST" \
            --readonly \
            --sandbox=namespace \
            --uid-map ":0:$(id -u):1:" \
            --gid-map ":0:$(id -g):1:" \
            --translate-uid "map:1000:0:1" \
            --translate-gid "map:1000:0:1" \
            --socket-group="$(id -gn)"

        for i in $(seq 1 50); do
          [ -S "$GUEST_SOCK" ] && break
          sleep 0.1
        done
        [ -S "$GUEST_SOCK" ] || { echo "error: guest-share virtiofsd socket did not appear"; exit 1; }

        # --- Extra shares (virtiofsd each) ---
        # As agent home's, files shown as the agent's; --readonly unless the
        # guest declared the share writable, which holds against root in the
        # guest as it does for the guest share.
        for _i in "''${!_SHARE_NAMES[@]}"; do
          _RO_ARGS=()
          [ "''${_SHARE_RO[$_i]}" = 1 ] && _RO_ARGS=(--readonly)
          ${pkgs.systemd}/bin/systemd-run --user --unit="''${_SHARE_UNIT[$_i]}" --collect "''${_UNIT_PROPS[@]}" \
            "$(describe "virtiofsd for share ''${_SHARE_NAMES[$_i]} ($([ "''${_SHARE_RO[$_i]}" = 1 ] && echo read-only || echo read-write)) → ''${_SHARE_MP[$_i]}")" \
            -- ${virtiofsd}/bin/virtiofsd \
              --socket-path="''${_SHARE_SOCK[$_i]}" \
              --shared-dir="''${_SHARE_HOST[$_i]}" \
              "''${_RO_ARGS[@]}" \
              --sandbox=namespace \
              --uid-map ":0:$(id -u):1:" \
              --gid-map ":0:$(id -g):1:" \
              --translate-uid "map:1000:0:1" \
              --translate-gid "map:1000:0:1" \
              --socket-group="$(id -gn)"
        done
        for _i in "''${!_SHARE_NAMES[@]}"; do
          for i in $(seq 1 50); do
            [ -S "''${_SHARE_SOCK[$_i]}" ] && break
            sleep 0.1
          done
          [ -S "''${_SHARE_SOCK[$_i]}" ] || { echo "error: virtiofsd socket for share ''${_SHARE_NAMES[$_i]} did not appear"; exit 1; }
        done

        # $CRI_IMG is used as sed replacement text below. Escape characters
        # that are special on the replacement side (\, &) and the | delimiter
        # so a path with such characters can't corrupt the generated command.
        _CRI_IMG_ESC=$(printf '%s' "$CRI_IMG" | ${pkgs.gnused}/bin/sed -e 's/[\\&|]/\\&/g')
        ${lib.optionalString storeDiskBacked ''_STORE_IMG_ESC=$(printf '%s' "$STORE_IMG" | ${pkgs.gnused}/bin/sed -e 's/[\\&|]/\\&/g')''}

        # Build sed arguments for QEMU runner
        _SED_ARGS=(
          # Process and QEMU name: inject project basename
          -e "s|microvm@${hostname}|microvm@$VM_ID|g"
          -e "s|-name ${hostname}|-name $VM_ID|g"
          # Paths and sockets
          -e "s|/tmp/${hostname}-work|$WORK|g"
          -e "s|${hostname}-virtiofs-work.sock|$SOCK|g"
          -e "s|/tmp/${hostname}-home|$AGENT_DIR|g"
          -e "s|${hostname}-virtiofs-agent-home.sock|$AGENT_SOCK|g"
          -e "s|/tmp/${hostname}-instance|$INSTANCE_GUEST|g"
          -e "s|${hostname}-virtiofs-instance.sock|$GUEST_SOCK|g"
          ${lib.concatMapStrings (s: ''-e "s|${hostname}-virtiofs-share-${s.name}.sock|''${_SHARE_SOCK[${toString s.idx}]}|g"
          '') sharesList}
          # QEMU's QMP socket: microvm.socket is a relative "<hostname>.sock",
          # which would land in whatever directory the launcher runs from, and
          # two launches from one directory would take it from each other.
          -e "s|-qmp unix:${hostname}.sock,|-qmp unix:$QMP_SOCK,|g"
          # Tighter seccomp than microvm.nix's plain `-sandbox on`: no obsolete
          # syscalls, no affinity or scheduler changes. spawn stays allowed:
          # the sealed netdev's guestfwd forks socat per guest connection.
          # elevateprivileges stays allowed too: its set covers setsid, which
          # libslirp's child calls before exec, and the filter is inherited —
          # socat would be killed and every proxied connection reset (=deny
          # and =children alike). tests/host-surface.nix pins both.
          -e "s|-sandbox on |-sandbox on,obsolete=deny,resourcecontrol=deny |"
          # CRI storage volume image: microvm.nix emits the relative path
          # "cri-storage.img" in both the createVolumesScript and the QEMU
          # -drive; point both at the persistent image in agent home.
          -e "s|cri-storage.img|$_CRI_IMG_ESC|g"${lib.optionalString storeDiskBacked ''

          # Writable store volume size (VM_STORE_SIZE env var, MiB). Runs before
          # the image path is rewritten below, so it can anchor on the image name
          # and cannot be confused with the CRI volume's truncate line — sed
          # applies -e expressions in order.
          -e "s|truncate -s ${toString defaultStoreSize}M 'nix-store-overlay.img'|truncate -s ''${VM_STORE_SIZE}M 'nix-store-overlay.img'|g"
          # Writable store volume image: as for the CRI image, microvm.nix emits
          # the relative "nix-store-overlay.img" in both the createVolumesScript
          # and the QEMU -drive.
          -e "s|nix-store-overlay.img|$_STORE_IMG_ESC|g"''}
          # CRI storage volume size (CRI_STORAGE_SIZE env var, MiB). microvm.nix
          # emits `truncate -s <size>M` inside an `[ ! -e <image> ]` guard, so
          # this sizes a freshly created image only: an existing one keeps the
          # size it was made with, and growing it means resize2fs or deleting
          # the image (see README "Container runtime support").
          -e "s|truncate -s ${toString defaultCriSize}M|truncate -s ''${CRI_STORAGE_SIZE}M|g"
          # microvm.nix unconditionally sets cache=none (O_DIRECT) on volume
          # drives, which fails when agent home is on a filesystem without
          # O_DIRECT support (tmpfs, some network/virtiofs mounts). The CRI
          # store is a rebuildable cache, so writeback (host page cache) is the
          # portable choice and works on every backing filesystem.
          -e "s|,cache=none|,cache=writeback|g"
          # Runtime mem/vcpu override (VM_MEM / VM_VCPU env vars).
          # microvm.nix emits `-m <mem>M`, so the M must be part of the pattern:
          # without it the -m substitution silently misses while the memfd
          # `size=` below still changes, and QEMU refuses to start with
          # "total memory for NUMA nodes should equal RAM size".
          -e "s| -m ${toString defaultMem}M | -m ''${VM_MEM}M |g"
          -e "s| -smp ${toString defaultVcpu} | -smp $VM_VCPU |g"
          -e "s|size=${toString defaultMem}M|size=''${VM_MEM}M|g"
        )

        # Dropping the CRI disk is a deletion rather than a rewrite, and it runs
        # after the substitutions above, so both patterns have to tolerate the
        # image path already being absolute — hence `[^']*cri-storage\.img`
        # rather than an anchor on the relative name. Keyed on the image name
        # and not on the drive letter, which shifts with the volume order.
        if [ "$CRI_ATTACH" -eq 0 ]; then
          _SED_ARGS+=(
            # The `if [ ! -e … ]; then … fi` block that would create the image.
            -e "/^if \[ ! -e '[^']*cri-storage\.img' \]; then$/,/^fi$/d"
            # The drive and the virtio-blk device that exposes it.
            -e "s|-drive '[^']*cri-storage\.img[^']*' -device '[^']*' ||g"
          )
        fi

        case "$EGRESS_POLICY" in
          monitor|alert)
            _SED_ARGS+=(
              # Attach a capture object to the netdev. filter-dump sees every
              # frame the guest sends or receives; maxlen truncates each packet
              # so the capture records headers, DNS and TLS ClientHello (SNI)
              # without retaining whole payloads. 4096 because a post-quantum
              # hybrid-kex ClientHello runs ~1.8 KiB and SNI extraction needs it
              # complete — while TSO super-frames (up to 64 KiB of bulk data per
              # frame on virtio-net) still truncate to 4 KiB, which is where the
              # capture-size saving actually comes from. The anchor was verified
              # above.
              -e "s|-netdev 'user,id=usernet'|-netdev 'user,id=usernet' -object 'filter-dump,id=egress-dump,netdev=usernet,file=$_EGRESS_PCAP_ESC,maxlen=''${EGRESS_PCAP_MAXLEN:-4096}'|"
            )
            if [ "$EGRESS_POLICY" = "alert" ]; then
              EGRESS_UNIT="$_EGRESS_UNIT_NAME"
              ${pkgs.systemd}/bin/systemd-run --user --unit="$EGRESS_UNIT" --collect "''${_UNIT_PROPS[@]}" "$(describe "egress alert follower")" \
                -- ${egressReport}/bin/egress-report follow "$EGRESS_PCAP" \
                   --allowlist "$_EGRESS_ALLOWLIST_FILE" --alerts "$EGRESS_ALERTS"
            fi
            ;;
          shadow|enforce)
            _SED_ARGS+=(
              # Seal the netdev: restrict=on drops every flow except the one
              # guestfwd hole, which hands each guest connection to a socat
              # bridging into the host-side proxy ("cmd:" spawns one per
              # connection — a chardev target would multiplex them all over a
              # single stream and break concurrent requests). This also closes
              # the guest-to-host 10.0.2.2 path as a side effect.
              -e "s|-netdev 'user,id=usernet'|-netdev 'user,id=usernet,restrict=on,guestfwd=tcp:${egressGuestAddr}-cmd:${pkgs.socat}/bin/socat STDIO TCP:127.0.0.1:$_EGRESS_PORT'|"
            )
            ;;
        esac
        # The unsealed modes' netdev becomes passt's socket (see "Network").
        # After the capture's expression above, which sed applies first, so
        # the filter-dump object stays attached to the netdev by its id.
        if [ -n "$NET_UNIT" ]; then
          _SED_ARGS+=(
            -e "s|-netdev 'user,id=usernet'|-netdev 'stream,id=usernet,server=off,addr.type=unix,addr.path=$_NET_SOCK_ESC'|"
          )
        fi

        # --- Session contract (Phase 11): what this run can reach, printed
        # before boot so a surprise is visible while it is still cheap. Names
        # only for credentials — values never appear here.
        _CONTRACT_KEYS=""
        ${contractKeyChecks}
        # One row per concern: label, a status dot (green: contained, yellow:
        # worth knowing, red: the host is exposed), what it means, and a dim
        # hint at the knob that changes it.
        _dot() { case "$1" in ok) printf '%s● %s' "$_C_G" "$_C_0" ;; warn) printf '%s● %s' "$_C_Y" "$_C_0" ;; bad) printf '%s● %s' "$_C_R" "$_C_0" ;; *) printf '  ' ;; esac; }
        _row() { printf '  %s%-11s%s %s%s\n' "$_C_B" "$1" "$_C_0" "$(_dot "$2")" "$3"; }
        _cont() { printf '                %s\n' "$1"; }
        _hint() { printf '                %s%s%s\n' "$_C_D" "$1" "$_C_0"; }
        echo
        echo "$_C_B── session contract$_C_0 $_C_D· ${agentName}$_C_0 ${lib.concatStrings (lib.genList (_: "─") (57 - lib.stringLength agentName))}"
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
        # where it came from and how much of it there is are shown.
        if [ -n "$CONTEXT" ]; then
          _CONTEXT_FILES="$(find "$INSTANCE_GUEST/context" -type f | wc -l)"
          _CONTEXT_SIZE="$(du -sh "$INSTANCE_GUEST/context" | cut -f1)"
          _cont "context: $(_tilde "$CONTEXT") → /run/microvm/context ($_CONTEXT_FILES file$([ "$_CONTEXT_FILES" = 1 ] || echo s), $_CONTEXT_SIZE)"
        else
          _hint "MICROVM_CONTEXT=<file or dir> hands this launch data of its own"
        fi
        for _i in "''${!_SHARE_NAMES[@]}"; do
          if [ "''${_SHARE_RO[$_i]}" = 1 ]; then
            _row share ok "$(_tilde "''${_SHARE_HOST[$_i]}") → ''${_SHARE_MP[$_i]}, read-only to the guest"
          else
            _row share warn "$(_tilde "''${_SHARE_HOST[$_i]}") → ''${_SHARE_MP[$_i]}, read-write"
            _cont "the guest's writes land on the host"
          fi
          _hint "''${_SHARE_NAMES[$_i]}, from ''${_SHARE_VARS[$_i]}"
        done
        if [ "''${DIRENV_ALLOW:-0}" = "1" ]; then
          _row "dev shell" bad "loaded from the project — its Nix code is evaluated on the HOST"
        else
          _row "dev shell" ok "not loaded"
          _hint "DIRENV_ALLOW=1 loads the project's dev shell (evaluated on the host)"
        fi
        if [ "''${WORKSPACE_GUARD:-}" = "1" ]; then
          _row workspace ok "guard on — host-executed config is read-only in the guest"
          _hint ".git/hooks, .git/config, .mcp.json, .claude/{commands,agents}, .envrc${
            if guardRepoDepth == 0 then " — at the workspace root only"
            else " — in repos up to ${toString guardRepoDepth} level${lib.optionalString (guardRepoDepth > 1) "s"} down too"}"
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
            _hint "HOST_LOOPBACK=1 opens it, e.g. for a registry cache there"
          fi ;;
        esac
        if [ -n "$_EGRESS_RULES" ] && [ -f "$_EGRESS_RULES" ]; then
          cat "$_EGRESS_RULES"
        fi
        case "$EGRESS_POLICY" in
          shadow|enforce)
            if [ -n "$_CONTRACT_KEYS" ]; then
              _row "credentials" ok "''${_CONTRACT_KEYS# } — placeholders in the guest, real keys stay with the proxy"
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
            done < <(${pkgs.jq}/bin/jq -r --argjson builtin ${lib.escapeShellArg (builtins.toJSON (map (ep: ep.prefix) flavorEndpoints))} \
              '.endpoints[] | select(.prefix as $p | $builtin | index($p)) | [(.upstream | sub("^https://"; "")), .tunnel] | @tsv' "$_EGRESS_PROXY_CFG")
            if [ -n "''${API_BUDGET_REQUESTS:-}''${API_BUDGET_TOKENS:-}" ]; then
              _BUDGET_DESC=""
              [ -n "''${API_BUDGET_REQUESTS:-}" ] && _BUDGET_DESC="$API_BUDGET_REQUESTS requests"
              [ -n "''${API_BUDGET_TOKENS:-}" ] && _BUDGET_DESC="''${_BUDGET_DESC:+$_BUDGET_DESC, }$API_BUDGET_TOKENS tokens"
              _row "api budget" ok "$_BUDGET_DESC per model endpoint — refused (403) past it"
              ${lib.optionalString (egressMetered != [ ] && egressMetered != flavorEndpoints) ''
              if [ -n "''${API_BUDGET_TOKENS:-}" ]; then
                _cont "tokens counted on ${lib.concatMapStringsSep " " (ep: ep.prefix) egressMetered} only; the others by requests"
              fi''}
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
              _hint "$_var''${_git:+ · git: $_git}"
            done < <(${pkgs.jq}/bin/jq -r --arg home "$HOME" '.[] | [.name, .upstream,
                "\(.rules | length) rule\(if (.rules | length) == 1 then "" else "s" end)", (.rules | join(", ")),
                ((if .credential.env then .credential.env else (.credential.file | if startswith($home + "/") then "~" + ltrimstr($home) else . end) end)
                  + " (" + (if .header == "authorization" then .authScheme + (if .authUser then " " + .authUser else "" end) else .header end) + ")"),
                .tunnel, .var, (if .git then "\(.upstream)/, ssh://git@\(.host)/, git@\(.host): go through it" else "" end)] | join("\t")' <<< "$_EGRESS_USER_EPS")
            if [ "$EGRESS_POLICY" = shadow ] && [ "$_EGRESS_USER_EPS" != "[]" ]; then
              _cont "shadow forwards every request, a closed tunnel's too, but adds an endpoint's credential only where its rules allow"
            fi ;;
          *)
            if [ -n "$_CONTRACT_KEYS" ]; then
              _row "credentials" warn "''${_CONTRACT_KEYS# } — real keys inside the guest"
              _hint "EGRESS_POLICY=shadow|enforce keeps them with the host-side proxy"
            else
              _row "credentials" "" "no API keys"
            fi ;;
        esac
        if [ -n "$_CONTRACT_EXTRA" ]; then
          _row "extra env" warn "''${_CONTRACT_EXTRA# } (EXTRA_ENV, values not shown)"
        fi
        if [ "$CRI_ATTACH" -eq 1 ]; then
          if [ -n "''${ENABLE_CRI:-}" ]; then
            _row containers "" "$ENABLE_CRI — storage disk attached, ''${CRI_STORAGE_SIZE} MiB cap at creation"
          else
            _row containers "" "runtimes off; the existing storage disk stays attached"
          fi
        else
          _row containers "" "off"
        fi
        if [ -n "$REGISTRY_MIRRORS" ]; then
          case "$EGRESS_POLICY" in
            shadow|enforce) _cont "registry mirrors: ignored under the seal" ;;
            *)              _cont "registry mirrors: ''${REGISTRY_MIRRORS//,/, }" ;;
          esac
        fi
        _row resources "" "''${VM_MEM} MiB RAM · $VM_VCPU vCPUs${lib.optionalString storeDiskBacked " · writable store \${VM_STORE_SIZE} MiB, fresh each boot"}"
        if [ "$_TIMEOUT_S" -gt 0 ]; then
          _cont "wall-clock limit $VM_TIMEOUT: then the power button, and quit $VM_TIMEOUT_GRACE later"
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
        _hint "stop: ''${NAMESPACE:+MICROVM_NAMESPACE=$NAMESPACE }$_STOP_CMD $ID"
        echo "$_C_D────────────────────────────────────────────────────────────────────────────────$_C_0"
        # The contract is the last thing before the kernel's boot log scrolls
        # it away, so pause on it — but only with a terminal to read it and a
        # human to press the key. A pipe or NO_PAUSE=1 skips straight to boot;
        # a one-shot run (AGENTS_ARGS with -p) started at a terminal still waits.
        if [ -t 0 ] && [ "''${NO_PAUSE:-0}" != "1" ]; then
          read -r -p "press Enter to boot (NO_PAUSE=1 to skip this) … " _ || true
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
          _words () ( set -f; ${pkgs.jq}/bin/jq -cn '$ARGS.positional' --args $1 )
          _DENY_WORDS="''${EGRESS_DENY:-}"; _DENY_WORDS="''${_DENY_WORDS//,/ }"
          _ALLOW_SHA=""
          if [ -n "$_EGRESS_ALLOWLIST_FILE" ] && [ -f "$_EGRESS_ALLOWLIST_FILE" ]; then
            _ALLOW_SHA="$(sha256sum "$_EGRESS_ALLOWLIST_FILE" | cut -d' ' -f1)"
          fi
          # What the guest was handed as context: the host path and what the copy holds.
          _REC_CONTEXT_FILES=0; _REC_CONTEXT_BYTES=0
          if [ -n "$CONTEXT" ]; then
            _REC_CONTEXT_FILES="$(find "$INSTANCE_GUEST/context" -type f | wc -l)"
            _REC_CONTEXT_BYTES="$(find "$INSTANCE_GUEST/context" -type f -printf '%s\n' | ${pkgs.gawk}/bin/awk '{ s += $1 } END { print s + 0 }')"
          fi
          _RECORD_JSON="$(${pkgs.jq}/bin/jq -cn \
            --arg context "$CONTEXT" --argjson contextFiles "$_REC_CONTEXT_FILES" --argjson contextBytes "$_REC_CONTEXT_BYTES" \
            --arg id "$ID" --arg flavor ${lib.escapeShellArg agentName} --arg booted "$(date -u +%Y-%m-%dT%H:%M:%SZ)" \
            --arg work "$WORK" --arg workspaceMode "$WORKSPACE_MODE" --arg guard "''${WORKSPACE_GUARD:-}" \
            --arg agentHome "$AGENT_DIR" --arg agentHomeMode "$AGENT_HOME_MODE" \
            --argjson shares "$_SHARES_JSON" \
            --argjson timeout "$_TIMEOUT_S" --argjson grace "$_GRACE_S" \
            --arg mem "$VM_MEM" --arg vcpu "$VM_VCPU" \
            --arg policy "$EGRESS_POLICY" --arg builtin "$EGRESS_BUILTIN" \
            --argjson deny "$(_words "$_DENY_WORDS")" \
            --arg allowlist "$_EGRESS_ALLOWLIST_FILE" --arg allowlistSha256 "$_ALLOW_SHA" --arg auditLog "$EGRESS_AUDIT" \
            --arg usageFile "$EGRESS_USAGE" --arg budgetRequests "''${API_BUDGET_REQUESTS:-}" --arg budgetTokens "''${API_BUDGET_TOKENS:-}" \
            --argjson endpoints ${lib.escapeShellArg (builtins.toJSON (map (ep: { name = lib.removePrefix "/" ep.prefix; inherit (ep) prefix upstream allowedPaths; usage = ep.usage or null; inherit (ep) tunnel; builtin = true; }) flavorEndpoints))} \
            --arg builtinTunnel "''${EGRESS_BUILTIN_TUNNEL:-}" \
            --argjson userEndpoints "$(${pkgs.jq}/bin/jq -c 'map({name, prefix: ("/" + .name), upstream, allowedPaths: .rules, usage: null, tunnel, builtin: false, credential, git})' <<< "$_EGRESS_USER_EPS")" \
            --argjson keys "$(_words "$_CONTRACT_KEYS")" --argjson extraEnv "$(_words "$_CONTRACT_EXTRA")" \
            --arg direnv "''${DIRENV_ALLOW:-0}" \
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
              env: {apiKeys: $keys, extraEnv: $extraEnv, devShellFromHost: ($direnv == "1")},
              ended: null}')"
          # Evidence the launch cannot give is a launch that should not run.
          if ! _record_write "$_RECORD_JSON"; then
            echo "error: cannot write LAUNCH_RECORD=$LAUNCH_RECORD" >&2
            exit 1
          fi
        fi

        # --- Wall-clock limit (VM_TIMEOUT) ---
        # A watcher started with the VM, not a timer the launcher sleeps on: it
        # holds the limit even if the launcher itself is killed outright, as
        # long as QEMU runs. It stops as microvm-stop does — the power button,
        # then quit after the grace — and leaves timed-out in the instance dir
        # for the exit status. It closes its copies of the launch's locks, so
        # they say when the VM has gone, and it then ends at once: it never
        # keeps the scope, and with it the daemons, alive.
        _TIMEOUT_PID=""
        if [ "$_TIMEOUT_S" -gt 0 ]; then
          (
            trap - EXIT
            exec {_INSTANCE_LOCK_FD}>&-
            if [ -n "''${_EPHEMERAL_LOCK_FD:-}" ]; then exec {_EPHEMERAL_LOCK_FD}<&-; fi
            _started=$SECONDS
            # Ended by the launcher once QEMU has gone, and what it started
            # with it: the nap, and a stop under way. Those would otherwise
            # hold what the launcher's caller holds open (a lock, say) after
            # the launcher had returned. They are found in the job table, not
            # by a pid kept in a variable, which a signal could beat to it. A
            # stop is a session of its own, so that ending it ends what it
            # sleeps and connects with too: the process first, so that it
            # starts nothing more, then its group, which exists only once
            # setsid has run. A stop is waited for, not run in the
            # foreground: a trap does not run until a foreground command has,
            # and that one waits for the launcher's lock, which is released
            # only after the launcher has ended this watcher.
            # The trap then waits for the group to be empty, since a wait is
            # only for the stop's own process and what it started may take a
            # moment to end (bounded: it is polled for two seconds at most, in all,
            # and what is still there then is killed, since it holds the caller's
            # descriptors).
            # The launcher runs under set -e, which holds in a trap: each kill
            # may find nothing (a nap has no group of its own), and must not
            # end the trap before it has waited.
            # The same on a hangup, which reaches this watcher with the rest
            # of the terminal's process group, but not the stop, a session of
            # its own: without it the watcher would die at once and leave
            # the stop running, with the caller's descriptors. The launcher
            # then tells it to end as well; that is ignored once the trap has
            # begun, since a second run would find the jobs the first has
            # waited for gone, and exit before what is left of their groups.
            trap 'trap "" TERM HUP
                  _js="$(jobs -p)"
                  for _j in $_js; do kill "$_j" 2>/dev/null || true; kill -- "-$_j" 2>/dev/null || true; done
                  wait
                  _n=0
                  for _j in $_js; do
                    while kill -0 -- "-$_j" 2>/dev/null && [ "$_n" -lt 40 ]; do sleep 0.05; _n=$((_n + 1)); done
                    kill -0 -- "-$_j" 2>/dev/null && kill -KILL -- "-$_j" 2>/dev/null || true
                  done
                  exit 0' TERM HUP
            _stop_vm () { # microvm-stop's options
              ${pkgs.util-linux}/bin/setsid ${mkMicrovmTool pkgs "microvm-stop"}/bin/microvm-stop "$@" "$INSTANCE_DIR" >/dev/null 2>&1 &
              wait "$!"
            }
            while :; do
              [ -e "$INSTANCE_DIR/lock" ] || exit 0
              if ${pkgs.util-linux}/bin/flock -n "$INSTANCE_DIR/lock" true 2>/dev/null; then exit 0; fi
              if [ $(( SECONDS - _started )) -ge "$_TIMEOUT_S" ]; then
                : > "$INSTANCE_DIR/timed-out"
                echo "VM_TIMEOUT: $VM_TIMEOUT is up — pressing the VM's power button" >&2
                if ! _stop_vm --timeout "$_GRACE_S"; then
                  echo "VM_TIMEOUT: still running $VM_TIMEOUT_GRACE later — stopping QEMU" >&2
                  _stop_vm --force --timeout 30 || true
                fi
                exit 0
              fi
              sleep 1 &
              wait "$!" || true
            done
          ) </dev/null &
          _TIMEOUT_PID=$!
        fi

        # --- The terminal's size, for the guest's console ---
        # QEMU's virtconsole tells the guest no size (cols and rows are 0, and
        # stay 0), so the console keeps the one its login asked the terminal
        # for at boot: after a resize the agent still lays out for the old
        # width, which mangles the screen and breaks lines copied off it. A
        # watcher sends "rows cols" over a virtio-serial port of its own,
        # org.agentvm.winsize (modules/console.nix applies it), once now and
        # again on every SIGWINCH, which the terminal sends to this launch's
        # process group. Host to guest only: the guest's side of the port
        # goes to /dev/null, so nothing it writes there is read or can fill a
        # pipe. Only with a terminal on stdin and stdout, which is what the
        # console is; without one there is no size to send. Like the
        # VM_TIMEOUT watcher, it closes its copies of the launch's locks and
        # ends once they are free, so a launcher killed outright leaves it
        # running no longer than the VM.
        _WINSIZE_PID=""
        # The port goes in beside the console; should microvm.nix ever emit it
        # differently, the guest keeps its boot-time size, and says nothing
        # worse than that.
        if [ -t 0 ] && [ -t 1 ] && ! grep -qF -- "-device 'virtconsole,chardev=stdio'" ${runner}/bin/microvm-run; then
          echo "warning: the QEMU command line has no console to put the size channel beside; the guest keeps the terminal size it booted with" >&2
        elif [ -t 0 ] && [ -t 1 ]; then
          _WINSIZE="$INSTANCE_DIR/winsize"
          mkfifo -m 600 "$_WINSIZE.in"
          ln -s /dev/null "$_WINSIZE.out"
          _SED_ARGS+=(
            -e "s|-device 'virtconsole,chardev=stdio'|& -chardev 'pipe,id=winsize,path=$_WINSIZE' -device 'virtserialport,chardev=winsize,name=org.agentvm.winsize'|"
          )
          exec {_TTY_FD}<&0
          (
            trap - EXIT
            exec {_INSTANCE_LOCK_FD}>&-
            if [ -n "''${_EPHEMERAL_LOCK_FD:-}" ]; then exec {_EPHEMERAL_LOCK_FD}<&-; fi
            # Read-write, so the open never waits for QEMU to open the other
            # end; what is written before it does waits in the pipe.
            exec {_WINSIZE_FD}<>"$_WINSIZE.in"
            _sent=""
            _send_size() {
              local size
              size="$(${pkgs.coreutils}/bin/stty size <&"$_TTY_FD" 2>/dev/null)" || return 0
              # A terminal that has no size yet says "0 0": nothing to send.
              case "$size" in *[!0-9\ ]*|"0 "*|*" 0"|"") return 0 ;; esac
              [ "$size" != "$_sent" ] || return 0
              _sent="$size"
              printf '%s\n' "$size" >&"$_WINSIZE_FD" 2>/dev/null || true
            }
            trap _send_size WINCH
            # Ended by the launcher once QEMU has gone, and the nap with it:
            # it inherited whatever the launcher's caller holds open (a lock,
            # say), which it would keep for up to a second after the launcher
            # had returned. The same on a hangup.
            trap 'for _j in $(jobs -p); do kill "$_j" 2>/dev/null || true; done; wait; exit 0' TERM HUP
            _send_size
            while :; do
              [ -e "$INSTANCE_DIR/lock" ] || exit 0
              if ${pkgs.util-linux}/bin/flock -n "$INSTANCE_DIR/lock" true 2>/dev/null; then exit 0; fi
              # A wait, not a plain sleep, so a SIGWINCH is handled at once;
              # the sleep keeps neither the pipe nor the terminal open.
              sleep 1 {_WINSIZE_FD}>&- {_TTY_FD}<&- &
              # A SIGWINCH ends the wait with the sleep still running; it is
              # still in the job table, so the trap above ends it with the rest.
              wait "$!" || true
            done
          ) </dev/null &
          _WINSIZE_PID=$!
          exec {_TTY_FD}<&-
        fi

        # Held by QEMU alone (taken after the watcher above has forked, and
        # nothing else starts from here on), so the cleanup trap can tell when
        # QEMU has gone without letting go of the instance lock early.
        exec {_QEMU_LOCK_FD}>"$INSTANCE_DIR/qemu.lock"
        ${pkgs.util-linux}/bin/flock -n "$_QEMU_LOCK_FD"

        # Run QEMU with corrected paths
        _VM_RC=0
        bash <(${pkgs.gnused}/bin/sed "''${_SED_ARGS[@]}" ${runner}/bin/microvm-run) || _VM_RC=$?
        exec {_QEMU_LOCK_FD}>&-
        _QEMU_LOCK_FD=""
        _term_reset
        _end_watchers
        # 124, as timeout(1) exits, so a caller can tell a run cut short
        # from one that ended on its own. Only the VM_TIMEOUT watcher leaves
        # timed-out.
        if [ -e "$INSTANCE_DIR/timed-out" ]; then
          echo "VM_TIMEOUT: the VM was stopped after $VM_TIMEOUT" >&2
          _VM_RC=124
        fi

        case "$EGRESS_POLICY" in
          monitor|alert)
            if [ -n "$EGRESS_UNIT" ]; then
              ${pkgs.systemd}/bin/systemctl --user stop "$EGRESS_UNIT" 2>/dev/null || true
              EGRESS_UNIT=""
            fi
            _EGRESS_REPORT="$EGRESS_DIR/session-$_EGRESS_STAMP.report.txt"
            _EGRESS_RC=0
            ${egressReport}/bin/egress-report summarize "$EGRESS_PCAP" \
              ''${_EGRESS_ALLOWLIST_FILE:+--allowlist} ''${_EGRESS_ALLOWLIST_FILE:+"$_EGRESS_ALLOWLIST_FILE"} \
              > "$_EGRESS_REPORT" 2>&1 || _EGRESS_RC=$?
            ln -sfn "$(basename "$_EGRESS_REPORT")" "$EGRESS_DIR/latest.report.txt"
            echo
            cat "$_EGRESS_REPORT"
            echo "egress report saved: $_EGRESS_REPORT"
            if [ "$_EGRESS_RC" -eq 2 ]; then
              echo "egress alert: destinations outside the allowlist — see the violations section above"
            elif [ "$_EGRESS_RC" -ne 0 ]; then
              echo "warning: egress report failed (exit $_EGRESS_RC) — see $_EGRESS_REPORT" >&2
            fi
            if [ -n "''${EGRESS_KEEP_PCAP:-}" ]; then
              echo "egress capture kept: $EGRESS_PCAP"
            fi
            # cleanup() removes the capture (unless EGRESS_KEEP_PCAP is set):
            # the summary is the artifact that persists, not the raw traffic.
            ;;
          shadow|enforce)
            if [ -n "$EGRESS_UNIT" ]; then
              ${pkgs.systemd}/bin/systemctl --user stop "$EGRESS_UNIT" 2>/dev/null || true
              EGRESS_UNIT=""
            fi
            _allow=$(grep -c '"decision":"allow"' "$EGRESS_AUDIT" 2>/dev/null) || _allow=0
            _deny=$(grep -c '"decision":"deny"' "$EGRESS_AUDIT" 2>/dev/null) || _deny=0
            _would=$(grep -c '"decision":"would_deny"' "$EGRESS_AUDIT" 2>/dev/null) || _would=0
            _over=$(grep -c '"decision":"over_budget"' "$EGRESS_AUDIT" 2>/dev/null) || _over=0
            # microvm-policy v0.8.0+: the host's own addresses, refused in both modes.
            _hostlocal=$(grep -c '"decision":"host_local"' "$EGRESS_AUDIT" 2>/dev/null) || _hostlocal=0
            _over_s=""
            if [ "$_over" -gt 0 ]; then _over_s=", $_over over budget"; fi
            if [ "$_hostlocal" -gt 0 ]; then _over_s="$_over_s, $_hostlocal to the host's own addresses (refused)"; fi
            # Of the denied (would-deny in shadow), those to a closed tunnel's
            # host: Claude Code's direct calls to api.anthropic.com, expected.
            _closed=$(${pkgs.jq}/bin/jq -s --argjson h "$_EGRESS_CLOSED_HOSTS" \
              '[.[] | select((.decision == "deny" or .decision == "would_deny") and .kind != "api" and ((.host // "") as $x | $h | index($x)))] | length' \
              "$EGRESS_AUDIT" 2>/dev/null) || _closed=0
            _closed_s=""
            if [ "$_closed" -gt 0 ] && [ "$EGRESS_POLICY" = shadow ]; then
              _closed_s=" ($_closed to a closed endpoint tunnel, which enforce would refuse)"
            elif [ "$_closed" -gt 0 ]; then
              _closed_s=" ($_closed to a closed endpoint tunnel, expected)"
            fi
            echo
            echo "egress ($EGRESS_POLICY): $_allow allowed, $_deny denied, $_would would-deny$_closed_s$_over_s"
            # What the model API cost, per endpoint that saw any traffic.
            if [ -f "$EGRESS_USAGE" ]; then
              ${pkgs.jq}/bin/jq -r '.endpoints[] | select(.requests > 0 or .refused > 0)
                | "api \(.prefix): \(.requests) requests"
                  + (if .tokens then ", \(.tokens | add) tokens" else "" end)
                  + (if .refused > 0 then ", \(.refused) refused" else "" end)
                  + (if (.unknownUsage // 0) > 0 then ", \(.unknownUsage) of unknown cost" else "" end)
                  + (if .exhausted then " — budget spent" else "" end)' "$EGRESS_USAGE" 2>/dev/null || true
            fi
            if [ "$_over" -gt 0 ]; then
              echo "  $_over request(s) refused under the API budget (API_BUDGET_REQUESTS / API_BUDGET_TOKENS): $EGRESS_USAGE"
            fi
            if [ "$_would" -gt 0 ]; then
              echo "  shadow found traffic enforce would block — the hosts are in the audit log:"
              echo "  grep would_deny '$EGRESS_AUDIT'"
            fi
            if [ "$_deny" -gt 0 ]; then
              echo "  denied hosts and the way to allow them: grep '\"decision\":\"deny\"' '$EGRESS_AUDIT'"
            fi
            echo "egress audit log saved: $EGRESS_AUDIT"
            # For a launch that keeps a record, the run judged: did anything
            # but the model API leave, or try to? Evidence only — the exit
            # status stays the VM's; whoever reads the record decides. Not
            # for every session: the built-in allowlists exist to be used.
            # Kept as a file beside the log it judges, and read from there into
            # the record: its details grow with every distinct destination
            # tried, past what one command-line argument may hold.
            if [ -n "$_RECORD" ]; then
              _VERDICT_FILE="$EGRESS_DIR/session-$_EGRESS_STAMP.verdict.txt"
              _VERDICT_RC=0
              ${egressReport}/bin/egress-report verdict "$EGRESS_AUDIT" > "$_VERDICT_FILE" 2>&1 || _VERDICT_RC=$?
              case "$_VERDICT_RC" in
                0) _VERDICT_OUTCOME=clean ;;
                2) _VERDICT_OUTCOME=not-clean ;;
                65) _VERDICT_OUTCOME=invalid ;;
                66) _VERDICT_OUTCOME=missing ;;
                *) _VERDICT_OUTCOME=error ;;
              esac
              if [ -f "$_VERDICT_FILE" ] && [ -r "$_VERDICT_FILE" ]; then
                ln -sfn "$(basename "$_VERDICT_FILE")" "$EGRESS_DIR/latest.verdict.txt"
                head -n 1 "$_VERDICT_FILE"
              else
                _VERDICT_FILE=""
              fi
            fi
            ;;
        esac
        # The record, completed: how the launch ended. A record whose `ended`
        # is still null is one whose launcher never got here — killed.
        # Failing to, the launch says so and does not exit 0 — but a VM status
        # that is already non-zero (124, say) is the one it keeps.
        if [ -n "$_RECORD" ]; then
          _ENDED_JSON="$(${pkgs.jq}/bin/jq -c \
            --arg at "$(date -u +%Y-%m-%dT%H:%M:%SZ)" --argjson status "$_VM_RC" \
            --argjson timedOut "$([ -e "$INSTANCE_DIR/timed-out" ] && echo true || echo false)" \
            --argjson allowed "''${_allow:-null}" --argjson denied "''${_deny:-null}" --argjson wouldDeny "''${_would:-null}" \
            --argjson overBudget "''${_over:-null}" --argjson hostLocal "''${_hostlocal:-null}" \
            --rawfile apiUsage "$(if [ -n "$EGRESS_USAGE" ] && [ -f "$EGRESS_USAGE" ]; then echo "$EGRESS_USAGE"; else echo /dev/null; fi)" \
            --arg verdictOutcome "''${_VERDICT_OUTCOME:-}" --rawfile verdict "''${_VERDICT_FILE:-/dev/null}" \
            '.ended = {at: $at, exitStatus: $status, timedOut: $timedOut,
                       egressDecisions: (if $allowed == null then null else {allow: $allowed, deny: $denied, wouldDeny: $wouldDeny, overBudget: $overBudget, hostLocal: $hostLocal} end),
                       apiUsage: (($apiUsage | fromjson? | .endpoints) // null),
                       egressVerdict: (if $verdictOutcome == "" then null
                                       else ($verdict | split("\n")) as $l
                                            | {outcome: $verdictOutcome, summary: $l[0], details: ($l[1:] | map(select(. != "") | sub("^ +"; "")))} end)}' \
            <<< "$_RECORD_JSON")" || _ENDED_JSON=""
          if ! _record_write "$_ENDED_JSON"; then
            echo "warning: could not complete LAUNCH_RECORD=$LAUNCH_RECORD; it still says ended: null" >&2
            [ "$_VM_RC" -ne 0 ] || _VM_RC=1
          fi
        fi
        exit "$_VM_RC"
      '';
        # microvm-stop beside microvm-run, so a launch can name it in its
        # contract and result/bin/ has both.
        in pkgs.symlinkJoin {
          name = "microvm-run";
          paths = [ launcher ] ++ microvmTools pkgs;
          meta.mainProgram = "microvm-run";
          # The script itself, for tests that read its text at eval time.
          passthru = { inherit launcher; };
        };

      # The guest every flavor is built from, before its agent module.
      guestModules = [
        microvm.nixosModules.microvm
        ./modules/base.nix
        ./modules/cri.nix
        microvm-policy.nixosModules.default
        # Its other defaults match this repo's layout; its state file is
        # the launcher's env file, on the read-only instance share.
        ({ config, ... }: {
          microvmPolicy.stateFile = "${config.claude-vm.instance.dir}/env";
          microvmPolicy.stateAfter = [ config.claude-vm.instance.mountUnit ];
        })
        { claude-vm.cri.enable = true; }
        # A WORK_DIR is often a directory of checkouts, not one repo, and every
        # one of them has a .git/config the host runs git against: with
        # WORKSPACE_GUARD=1 the binds cover repositories two levels down too.
        { microvmPolicy.workspaceGuard.repoDepth = lib.mkDefault 2; }
      ];

      flavorOf = flavor:
        vmFlavors.${flavor} or (throw "claude-microvm: unknown flavor '${flavor}' (one of: ${lib.concatStringsSep ", " (lib.attrNames vmFlavors)})");

      # One flavor's guest; `modules` come last, so they can extend or
      # override anything before them. Public as lib.mkNixosConfig.
      mkNixosConfig = { system, flavor ? "claude", modules ? [ ] }:
        nixpkgs.lib.nixosSystem {
          inherit system;
          modules = guestModules ++ [ (flavorOf flavor).agentModule ] ++ modules;
        };

      # One flavor's launcher (microvm-run, with microvm-stop beside it) for
      # a guest from mkNixosConfig; the guest is on it as `nixosConfig`.
      # Public as lib.mkRunner. The launcher reads its defaults (memory,
      # vCPUs, disk sizes) from the guest, so a module that sets
      # claude-vm.agent.mem changes the launcher's VM_MEM default too.
      mkRunner = { system, flavor ? "claude", modules ? [ ], nixosConfig ? mkNixosConfig { inherit system flavor modules; } }:
        let
          pkgs = nixpkgs.legacyPackages.${system};
          policyPkgs = microvm-policy.packages.${system};
          fl = flavorOf flavor;
          nixosCfg = nixosConfig.config;
          runner = nixosCfg.microvm.runner.qemu;
        in
        # The launcher's sed surgery and the guest's share sources both key
        # on "<agent name>-vm"; a module that renamed the agent would leave
        # QEMU pointing at sockets nothing serves.
        assert lib.assertMsg (nixosCfg.claude-vm.agent.name == flavor)
          "claude-microvm mkRunner: claude-vm.agent.name is '${nixosCfg.claude-vm.agent.name}', but the flavor is '${flavor}'; the agent name must stay the flavor's";
        mkRunnerScript {
          inherit pkgs runner;
          egressReport = policyPkgs.egress-report;
          egressProxy = policyPkgs.egress-proxy;
          flavorEndpoints = egressEndpoints.${flavor};
          inherit (fl) dataDirName apiKeyVars settingsFile;
          agentName = flavor;
          defaultMem = nixosCfg.claude-vm.agent.mem;
          defaultVcpu = nixosCfg.claude-vm.agent.vcpu;
          defaultCriSize = nixosCfg.claude-vm.cri.storageSize;
          storeDiskBacked = nixosCfg.claude-vm.store.diskBacked;
          defaultStoreSize = nixosCfg.claude-vm.store.size;
          shares = nixosCfg.claude-vm.shares;
          # The session contract states what the guest guard covers.
          guardRepoDepth = nixosCfg.microvmPolicy.workspaceGuard.repoDepth;
          # The session allowlist is assembled from these at launch, each line
          # tagged with its label so the session contract can show its source.
          egressAllowlistSources =
            [ { label = "built-in · common.txt (microvm-policy)"; file = "${microvm-policy}/allowlists/common.txt"; } ]
            ++ map (f: { label = "built-in · ${baseNameOf f}"; file = f; }) fl.egressAllowlists;
        } // { inherit nixosConfig; };
    in
    {
      # For flakes that build their own VM on this one: a flavor's guest
      # plus their modules, and its launcher. The interface is these two
      # functions, the flavor names, and the claude-vm.* / microvmPolicy.*
      # options their modules may set — see README "Building on
      # claude-microvm".
      lib = {
        inherit mkNixosConfig mkRunner;
        flavors = lib.attrNames vmFlavors;
      };

      nixosConfigurations = builtins.listToAttrs (lib.flatten (map (system:
        lib.mapAttrsToList (name: flavor: {
          name = "${name}${flavor.suffix}-${system}";
          value = mkNixosConfig { inherit system; flavor = name; };
        }) vmFlavors
      ) linuxSystems));

      devShells = forSystems (system: let pkgs = nixpkgs.legacyPackages.${system}; in {
        default = let
        gsemver = let
          version = "0.10.0";
          sources = {
            "x86_64-linux" = {
              url = "https://github.com/arnaud-deprez/gsemver/releases/download/v${version}/gsemver_${version}_linux_amd64.tar.gz";
              hash = "sha256-F1oyytHMSEBZTNWVyxKM6Zua2sJeQjQ3pyyPDxYDk78=";
            };
            "aarch64-linux" = {
              url = "https://github.com/arnaud-deprez/gsemver/releases/download/v${version}/gsemver_${version}_linux_arm64.tar.gz";
              hash = "sha256-PRIp6ti87aoLoKdLWnDSJLUw+uM95olpUB2ILSmtMII=";
            };
            "x86_64-darwin" = {
              url = "https://github.com/arnaud-deprez/gsemver/releases/download/v${version}/gsemver_${version}_darwin_amd64.tar.gz";
              hash = "sha256-BBKey/Gk1gDQ3uKWuBLuPqEYdjBxxVYsBytBFOOygz4=";
            };
            "aarch64-darwin" = {
              url = "https://github.com/arnaud-deprez/gsemver/releases/download/v${version}/gsemver_${version}_darwin_arm64.tar.gz";
              hash = "sha256-kH11CbkodKKWu9Nh3piGrdTAzSOV/o4Q24uzhasQUQU=";
            };
          };
          src = sources.${pkgs.stdenv.hostPlatform.system};
        in pkgs.stdenv.mkDerivation {
          pname = "gsemver";
          inherit version;
          src = pkgs.fetchurl { inherit (src) url hash; };
          sourceRoot = ".";
          dontConfigure = true;
          dontBuild = true;
          installPhase = ''
            install -Dm755 gsemver $out/bin/gsemver
          '';
        };
      in pkgs.mkShell {
        buildInputs = [ gsemver ];
      };
      });

      packages = forSystems (system: let
        pkgs = nixpkgs.legacyPackages.${system};
        policyPkgs = microvm-policy.packages.${system};
      in
        { default = self.packages.${system}.claude;
          # Re-exported from microvm-policy so `nix run .#egress-report`
          # keeps working against this flake.
          inherit (policyPkgs) egress-report egress-proxy;
          # Also in every flavor's package, beside microvm-run; on its own for
          # whatever drives launches from outside (`nix run .#microvm-stop`).
          microvm-stop = mkMicrovmTool pkgs "microvm-stop";
        } //
        builtins.mapAttrs (name: flavor: mkRunner {
          inherit system;
          flavor = name;
          nixosConfig = self.nixosConfigurations."${name}${flavor.suffix}-${system}";
        }) vmFlavors
      );

      # Picked up by the `nix flake check --impure` already in CI, so these run
      # without any workflow change. nixosTest boots a VM and drives it as root,
      # which is the only way to exercise guest hardening: inside a live
      # claude-vm the agent user is denied sudo, and the host-side launch path
      # is not reachable from in there at all.
      checks = forSystems (system: let pkgs = nixpkgs.legacyPackages.${system}; in {
        module-hardening = import ./tests/module-hardening.nix { inherit pkgs; };
        launch-record = import ./tests/launch-record.nix {
          inherit pkgs lib;
          runner = self.packages.${system}.claude;
        };
        vm-timeout = import ./tests/vm-timeout.nix {
          inherit pkgs lib;
          runner = self.packages.${system}.claude;
        };
        launcher-winsize = import ./tests/launcher-winsize.nix {
          inherit pkgs lib;
          runner = self.packages.${system}.claude;
        };
        extra-shares = import ./tests/extra-shares.nix {
          inherit pkgs lib;
          inherit (self.lib) mkRunner mkNixosConfig;
        };
        downstream-api = import ./tests/downstream-api.nix {
          inherit pkgs lib;
          inherit (self.lib) flavors mkRunner;
          package = self.packages.${system}.claude;
        };
      } // lib.optionalAttrs (system == "x86_64-linux") {
        # Each gives its VM a second ISA UART for the console, which only x86 has.
        single-console = import ./tests/single-console.nix { inherit pkgs; };
        console-size = import ./tests/console-size.nix { inherit pkgs; };
      } // {
        store-overlay-disk = import ./tests/store-overlay-disk.nix {
          inherit pkgs lib;
          config = self.nixosConfigurations."claude-${system}".config;
        };
        share-recovery = import ./tests/share-recovery.nix {
          inherit pkgs lib;
          config = self.nixosConfigurations."claude-${system}".config;
        };
        env-file-data-only = import ./tests/env-file-data-only.nix {
          inherit pkgs lib;
          config = self.nixosConfigurations."claude-${system}".config;
        };
        microvm-stop = import ./tests/microvm-stop.nix {
          inherit pkgs lib;
          microvmStop = self.packages.${system}.microvm-stop;
        };
        net-backend = import ./tests/net-backend.nix {
          inherit pkgs lib passtArgs passtNoHostLoopback;
          runner = self.packages.${system}.claude;
        };
        passt-host-loopback = import ./tests/passt-host-loopback.nix {
          inherit pkgs lib passtArgs passtNoHostLoopback;
          qemu = self.nixosConfigurations."claude-${system}".config.microvm.qemu.package;
          egressReport = self.packages.${system}.egress-report;
        };
        launch-scope = import ./tests/launch-scope.nix {
          inherit pkgs lib;
          runner = self.packages.${system}.claude;
        };
        instance-share = import ./tests/instance-share.nix {
          inherit pkgs lib;
          runner = self.packages.${system}.claude;
          config = self.nixosConfigurations."claude-${system}".config;
        };
        agent-home-ephemeral = import ./tests/agent-home-ephemeral.nix {
          inherit pkgs lib;
          runner = self.packages.${system}.claude;
        };
        seed-idempotence = import ./tests/seed-idempotence.nix {
          inherit pkgs lib;
          config = self.nixosConfigurations."claude-${system}".config;
        };
        login-ordering = import ./tests/login-ordering.nix {
          inherit pkgs lib;
          config = self.nixosConfigurations."claude-${system}".config;
        };
        agent-console = import ./tests/agent-console.nix {
          inherit pkgs lib;
          config = self.nixosConfigurations."claude-${system}".config;
        };
        devshell-detection = import ./tests/devshell-detection.nix {
          inherit pkgs lib;
          runner = self.packages.${system}.claude;
        };
        settings-seed = import ./tests/settings-seed.nix {
          inherit pkgs lib;
          runner = self.packages.${system}.claude;
        };
        host-surface = import ./tests/host-surface.nix {
          inherit pkgs lib;
          runners = builtins.mapAttrs (name: flavor:
            self.nixosConfigurations."${name}${flavor.suffix}-${system}".config.microvm.runner.qemu) vmFlavors;
          launcher = self.packages.${system}.claude;
        };
        work-cache = import ./tests/work-cache.nix {
          inherit pkgs lib;
          runner = self.packages.${system}.claude;
        };
        registry-mirrors = import ./tests/registry-mirrors.nix {
          inherit pkgs lib;
          runner = self.packages.${system}.claude;
          config = self.nixosConfigurations."claude-${system}".config;
        };
        # The proxy's own tests (Go units, egress-report, egress-integration)
        # run in microvm-policy's CI. This one stays: it tests the launcher's
        # config generation against the proxy it actually ships with.
        egress-config = import ./tests/egress-config.nix {
          inherit pkgs lib;
          runner = self.packages.${system}.claude;
          egressProxy = self.packages.${system}.egress-proxy;
        };
        egress-builtin = import ./tests/egress-builtin.nix {
          inherit pkgs lib;
          runner = self.packages.${system}.claude;
          egressProxy = self.packages.${system}.egress-proxy;
        };
      });
    };
}
