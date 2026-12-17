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
      url = "github:nix-gizmos/microvm-policy/v0.10.0";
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

      # The canary for the guest's boot-time host-loopback check (#62): in the
      # unsealed modes without HOST_LOOPBACK=1, the launcher runs it as a unit
      # of the launch on a free port of the host's 127.0.0.1 (and of ::1, with
      # a second argument of 6), and hands the guest the addresses it would
      # reach it by if the gateway still led to the host's loopback:
      # HOST_LOOPBACK_PROBE=10.0.2.2:<port>,[fec0::2]:<port>. microvm-policy's
      # host-loopback-probe tries them at boot, and one that connects keeps
      # the agent from starting (modules/base.nix). It accepts and closes.
      #
      # It must outlive the guest's check: with no listener, a gateway mapped
      # to the host's loopback would refuse the probe, and a refusal passes.
      # So once both listeners answer, it is armed, and says so by creating
      # the fifth argument, a file: the launcher waits for that, not for the
      # listeners, so a launch only goes on with a canary that is armed. If
      # a listener ends after that, it stops the launch's slice, the third
      # argument, which takes passt with it, and with passt the guest's only
      # path to the host, and leaves the fourth, a file, for the launcher to
      # say why. One that does not come up (a port it could not bind, or a
      # listener that ends before it is armed) only ends it, with 1 and no
      # fifth file: the launcher tries another port. Armed, it looks at its
      # listeners every half second rather than waiting for one to end: a
      # wait -n can miss one that ended before it began. Stopped itself
      # (TERM, with KillMode=mixed so that only it gets the signal), it ends
      # its listeners and nothing else. Killed outright (SIGKILL, the OOM
      # killer) it can do nothing: that takes the host, not the guest, and
      # the check is a tripwire for a regression, not the guarantee, which is
      # --no-map-gw with the pinned passt (tests/passt-host-loopback.nix).
      mkLoopbackCanary = pkgs: pkgs.writeShellScript "host-loopback-canary" ''
        set -u
        port=$1 v6=''${2:-4} slice=''${3:-} ended=''${4:-} armedfile=''${5:-}
        # Its listeners gone before it is: ended, then waited for.
        trap 'kill $(jobs -p) 2>/dev/null; wait; exit 0' TERM INT
        pids=()
        ${pkgs.socat}/bin/socat TCP4-LISTEN:"$port",bind=127.0.0.1,reuseaddr,fork /dev/null &
        pids+=($!)
        if [ "$v6" = 6 ]; then
          ${pkgs.socat}/bin/socat TCP6-LISTEN:"$port",bind='[::1]',ipv6only=1,reuseaddr,fork /dev/null &
          pids+=($!)
        fi
        alive () { local p; for p in "''${pids[@]}"; do kill -0 "$p" 2>/dev/null || return 1; done; }
        answers () {
          (exec 3<>"/dev/tcp/127.0.0.1/$port") 2>/dev/null \
            && { [ "$v6" != 6 ] || (exec 3<>"/dev/tcp/::1/$port") 2>/dev/null; }
        }
        armed="" n=0
        while [ "$n" -lt 50 ] && alive; do
          if answers && alive; then armed=1; break; fi
          ${pkgs.coreutils}/bin/sleep 0.1
          n=$((n + 1))
        done
        if [ -z "$armed" ]; then
          kill $(jobs -p) 2>/dev/null
          wait
          echo "host-loopback-canary: no listener on port $port" >&2
          exit 1
        fi
        # Armed from here: whatever ends a listener now stops the slice.
        if [ -n "$armedfile" ]; then : > "$armedfile"; fi
        while alive; do
          ${pkgs.coreutils}/bin/sleep 0.5 &
          wait "$!" || true
        done
        trap "" TERM INT
        echo "host-loopback-canary: a listener on port $port ended''${slice:+ — stopping the launch ($slice)}" >&2
        if [ -n "$ended" ]; then : > "$ended" 2>/dev/null || true; fi
        if [ -n "$slice" ]; then
          ${pkgs.systemd}/bin/systemctl --user stop --no-block "$slice" 2>/dev/null || true
        fi
        kill $(jobs -p) 2>/dev/null
        wait
        exit 1
      '';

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
      #   microvm-list  lists launches, running and left over
      mkMicrovmTool = pkgs: name: pkgs.writeShellApplication {
        inherit name;
        runtimeInputs = with pkgs; [ coreutils gnugrep jq procps socat util-linux ];
        text = ''
          ns_pattern=${lib.escapeShellArg namespacePattern}
          ns_reserved=${lib.escapeShellArg namespaceReserved}
        '' + builtins.readFile ./scripts/microvm-instances.sh
          + builtins.readFile ./scripts/${name}.sh;
      };
      microvmTools = pkgs: map (mkMicrovmTool pkgs) [ "microvm-stop" "microvm-list" ];

      # The README's settings table (lib/settings.nix), with the defaults of the
      # claude flavor's VM, which the README describes.
      settingsTable = system: let c = self.nixosConfigurations."claude-${system}".config.claude-vm; in
        (import ./lib/settings.nix {
          inherit lib;
          defaultMem = c.agent.mem; defaultVcpu = c.agent.vcpu;
          defaultCriSize = c.cri.storageSize; defaultStoreSize = c.store.size;
        }).table;
      # Prints the table, or with --write [README] puts it between the
      # README's settings-table markers.
      mkSettingsDoc = pkgs: system: pkgs.writeShellApplication {
        name = "settings-doc";
        runtimeInputs = [ pkgs.gawk pkgs.coreutils ];
        text = ''
          table=${pkgs.writeText "settings-table.md" (settingsTable system)}
          if [ "''${1:-}" != --write ]; then cat "$table"; exit 0; fi
          readme=''${2:-README.md}
          if ! grep -q '^<!-- BEGIN settings-table' "$readme" || ! grep -q '^<!-- END settings-table' "$readme"; then
            echo "settings-doc: no settings-table markers in $readme" >&2; exit 1
          fi
          awk -v table="$table" '
            /^<!-- BEGIN settings-table/ { print; while ((getline l < table) > 0) print l; skip = 1; next }
            /^<!-- END settings-table/ { skip = 0 }
            !skip' "$readme" > "$readme.new"
          mv "$readme.new" "$readme"
          echo "settings-doc: $readme updated"
        '';
      };

      # The launcher is shell under scripts/launcher/, with what Nix knows put
      # in at placeholders written @av:name@ — a form shell never has, where a
      # bare @name@ could be mistaken for "$@" or "${a[@]}". fillPlaceholders
      # concatenates the files and replaces each @av:name@ with values.name.
      # Every placeholder must have a value and every value a placeholder: a
      # rename on either side fails evaluation instead of leaving an "@av:" in
      # the launcher or a value that goes nowhere. `extra` is more text whose
      # placeholders count as uses (the parts, filled from the same values).
      fillPlaceholdersWith = { extra ? "" }: what: files: values:
        let
          text = lib.concatMapStrings builtins.readFile files;
          names = lib.attrNames values;
          has = s: t: builtins.replaceStrings [ s ] [ "" ] t != t;
          unused = lib.filter (n: !has "@av:${n}@" (text + extra)) names;
          # Checked on the files, not on the result: a value may itself
          # hold "@av:" (a share's mount point, say), which is data.
          unresolved = builtins.replaceStrings (map (n: "@av:${n}@") names) (map (_: "") names) text;
          unfilled = lib.unique (map lib.head (lib.filter lib.isList (builtins.split "@av:([^@]*)@" unresolved)));
          filled = builtins.replaceStrings (map (n: "@av:${n}@") names) (map (n: values.${n}) names) text;
        in
        assert lib.assertMsg (unused == [ ])
          "${what}: values without a placeholder: ${lib.concatStringsSep ", " unused}";
        assert lib.assertMsg (!has "@av:" unresolved)
          "${what}: placeholders without a value: ${lib.concatStringsSep ", " unfilled}";
        filled;
      fillPlaceholders = fillPlaceholdersWith { };

      mkRunnerScript = { pkgs, runner, dataDirName, apiKeyVars, agentName, settingsFile, defaultMem, defaultVcpu, defaultCriSize, storeDiskBacked, defaultStoreSize, egressReport, egressAllowlistSources, egressProxy, flavorEndpoints, shares ? { }, guardRepoDepth }:
        let
          virtiofsd = pkgs.virtiofsd;
          hostname = "${agentName}-vm";
          apiKeyForwarding = lib.concatStringsSep "\n" (map (var:
            ''[ -n "''${${var}:-}" ] && printf '%s=%q\n' ${var} "''${${var}}" >> "$INSTANCE_ENV"''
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
          settingsLib = import ./lib/settings.nix { inherit lib defaultMem defaultVcpu defaultCriSize defaultStoreSize; };
          # The built-in profiles, as this flavor has them (lib/profiles.nix):
          # files in the config files' format, read by PROFILE=<name>.
          profilesLib = import ./lib/profiles.nix { inherit lib; metered = egressMetered != [ ]; };
          profiles = pkgs.runCommand "${agentName}-vm-profiles" { } (''
            mkdir $out
          '' + lib.concatStrings (lib.mapAttrsToList (n: t: ''
            cp ${pkgs.writeText "${n}.conf" t} $out/${n}.conf
          '') profilesLib.files));
          shareArray = f: "(${lib.concatMapStringsSep " " (s: lib.escapeShellArg (f s)) sharesList})";
          egressGuestEnv = lib.concatMapStringsSep "\n" (ep: ''
            echo "${ep.baseUrlVar}=http://${egressGuestAddr}${ep.prefix}" >> "$INSTANCE_ENV"
            if [ -n "''${${ep.keyVar}:-}" ]; then
              # Clients insist on a key being present; the proxy strips and
              # replaces whatever travels, so a placeholder satisfies them
              # and the real key never enters the guest.
              echo "${ep.keyVar}=egress-proxy-placeholder" >> "$INSTANCE_ENV"
            fi'') flavorEndpoints;
          # The script is scripts/launcher/*.sh, in order; what Nix knows goes
          # into its @av:name@ placeholders (fillPlaceholders, above). The
          # optional/ blocks are the parts only some flavors or guests have.
          optional = file: values:
            lib.removeSuffix "\n" (fillPlaceholders file [ ./scripts/launcher/optional/${file} ] values);
          # parts/ are pieces of the main files, in files of their own so a
          # test can source one as the launcher runs it (passthru.parts):
          # filled from the same values, and put in at @av:part-<name>@.
          partFiles = {
            egress-endpoints = ./scripts/launcher/parts/egress-endpoints.sh;
            egress-allowlist = ./scripts/launcher/parts/egress-allowlist.sh;
            egress-proxy-config = ./scripts/launcher/parts/egress-proxy-config.sh;
            configure = ./scripts/launcher/parts/configure.sh;
          };
          parts = lib.mapAttrs (n: f: lib.removeSuffix "\n"
            (fillPlaceholdersWith { extra = mainText + partsText; } "scripts/launcher/parts/${n}.sh" [ f ] launcherValues)) partFiles;
          partsText = lib.concatMapStrings builtins.readFile (lib.attrValues partFiles);
          mainFiles = [
            ./scripts/launcher/05-config.sh
            ./scripts/launcher/10-scope.sh
            ./scripts/launcher/20-egress-checks.sh
            ./scripts/launcher/30-instance.sh
            ./scripts/launcher/40-daemons.sh
            ./scripts/launcher/50-env-file.sh
            ./scripts/launcher/60-qemu.sh
            ./scripts/launcher/70-contract.sh
            ./scripts/launcher/80-run.sh
          ];
          mainText = lib.concatMapStrings builtins.readFile mainFiles;
          launcher = pkgs.writeShellScriptBin "microvm-run" (fillPlaceholdersWith
            { extra = partsText; }
            "scripts/launcher" mainFiles
            (launcherValues // lib.mapAttrs' (n: v: lib.nameValuePair "part-${n}" v) parts));
          launcherValues = {
            # Tools, by package name.
            coreutils = "${pkgs.coreutils}";
            diffutils = "${pkgs.diffutils}";
            gawk = "${pkgs.gawk}";
            bash = "${pkgs.bash}";
            gum = "${pkgs.gum}";
            gnugrep = "${pkgs.gnugrep}";
            gnused = "${pkgs.gnused}";
            jq = "${pkgs.jq}";
            passt = "${pkgs.passt}";
            socat = "${pkgs.socat}";
            sqlite = "${pkgs.sqlite}";
            systemd = "${pkgs.systemd}";
            util-linux = "${pkgs.util-linux}";
            virtiofsd = "${virtiofsd}";
            runner = "${runner}";
            egressProxy = "${egressProxy}";
            egressReport = "${egressReport}";
            loopbackCanary = "${mkLoopbackCanary pkgs}";
            microvmStop = "${mkMicrovmTool pkgs "microvm-stop"}";
            egressEndpointsJq = "${./scripts/egress-endpoints.jq}";
            egressRulesAwk = "${./scripts/egress-rules.awk}";

            # The flavor and its guest.
            inherit agentName hostname dataDirName namespaceReserved egressGuestAddr;
            agentNameArg = lib.escapeShellArg agentName;
            sliceDescriptionArg = lib.escapeShellArg "${agentName} microvm";
            namespacePatternArg = lib.escapeShellArg namespacePattern;
            defaultMem = toString defaultMem;
            defaultVcpu = toString defaultVcpu;
            defaultCriSize = toString defaultCriSize;
            settingsChecks = settingsLib.checks {
              skip = lib.optional (!storeDiskBacked) "VM_STORE_SIZE";
            };
            profilesDir = "${profiles}";
            profileNames = lib.concatStringsSep " " profilesLib.names;
            # The config files' view of the same settings (05-config.sh).
            configTables = settingsLib.config {
              skip = lib.optional (!storeDiskBacked) "VM_STORE_SIZE";
              shareVars = map (s: s.var) sharesList;
            };
            settingsSeed = if settingsFile != null then optional "settings-seed.sh" {
              inherit settingsFile;
              flock = "${pkgs.util-linux}/bin/flock";
              settingsJsonCheck = lib.optionalString (lib.hasSuffix ".json" settingsFile)
                (optional "settings-json-check.sh" { jq = "${pkgs.jq}"; });
            } else ''
              if [ -n "''${AGENT_SETTINGS:-}" ]; then
                echo "warning: AGENT_SETTINGS is not supported for the ${agentName} flavor — ignored" >&2
              fi'';
            storeOverlayVolume = lib.optionalString storeDiskBacked (optional "store-overlay-volume.sh" { });
            storeImgEsc = lib.optionalString storeDiskBacked ''_STORE_IMG_ESC="$(_sed_rep "$STORE_IMG")"'';
            storeSedArgs = lib.optionalString storeDiskBacked
              (optional "store-sed-args.sh" { defaultStoreSize = toString defaultStoreSize; });
            storeResources = lib.optionalString storeDiskBacked " · writable store \${VM_STORE_SIZE} MiB, fresh each boot";
            claudeTunnelClosed = lib.optionalString (agentName == "claude") (optional "claude-tunnel-closed.sh" { });
            apiKeyForwarding = apiKeyForwarding;
            contractKeyChecks = contractKeyChecks;
            contractRule = lib.concatStrings (lib.genList (_: "─") (57 - lib.stringLength agentName));
            guardDepthHint =
              if guardRepoDepth == 0 then " — at the workspace root only"
              else " — in repos up to ${toString guardRepoDepth} level${lib.optionalString (guardRepoDepth > 1) "s"} down too";

            # claude-vm.shares, as bash arrays in one order.
            shareNames = shareArray (s: s.name);
            shareVars = shareArray (s: s.var);
            shareReadOnly = shareArray (s: if s.readOnly then "1" else "0");
            shareMountPoints = shareArray (s: s.mountPoint);
            writableShareVars = lib.concatMapStringsSep " " (s: s.var) (lib.filter (s: !s.readOnly) sharesList);
            allShareVars = lib.concatMapStringsSep " " (s: s.var) sharesList;
            shareSockSedArgs = lib.concatMapStrings (s: ''-e "s|${hostname}-virtiofs-share-${s.name}.sock|$(_sed_rep "''${_SHARE_SOCK[${toString s.idx}]}")|g"
            '') sharesList;

            # Egress: the proxy's endpoints, the guest's view of them, the
            # session allowlist's sources.
            inherit egressEndpointJson egressProxySetenv egressGuestEnv;
            egressGuestAddrArg = lib.escapeShellArg egressGuestAddr;
            egressGuestHost = lib.head (lib.splitString ":" egressGuestAddr);
            egressEndpointHostsArg = lib.escapeShellArg egressEndpointHosts;
            endpointPrefixesJson = lib.escapeShellArg (builtins.toJSON (map (ep: ep.prefix) flavorEndpoints));
            builtinEndpointsJson = lib.escapeShellArg (builtins.toJSON (map (ep: { name = lib.removePrefix "/" ep.prefix; inherit (ep) prefix upstream allowedPaths; usage = ep.usage or null; inherit (ep) tunnel; builtin = true; }) flavorEndpoints));
            reservedEndpointNamesJson = lib.escapeShellArg (builtins.toJSON (map (ep: lib.removePrefix "/" ep.prefix) egressEndpoints.pi));
            allowlistSources = lib.concatMapStrings (s: ''
              ${pkgs.gawk}/bin/awk -v l=${lib.escapeShellArg s.label} '{ print l "\t" $0 }' ${s.file}
            '') egressAllowlistSources;
            budgetTokensUncountable = if egressMetered == [ ] then optional "budget-tokens-uncountable.sh" { inherit agentName; } else "";
            meteredOnlyNote = lib.optionalString (egressMetered != [ ] && egressMetered != flavorEndpoints) ''
              if [ -n "''${API_BUDGET_TOKENS:-}" ]; then
                _cont "tokens counted on ${lib.concatMapStringsSep " " (ep: ep.prefix) egressMetered} only; the others by requests"
              fi'';
            passtArgs = lib.escapeShellArgs passtArgs;
            passtNoHostLoopback = lib.escapeShellArgs passtNoHostLoopback;
            # The configure step's menu (parts/configure.sh): the settings it
            # offers, their help, types and choices.
            configureTables = settingsLib.ui {
              skip = lib.optional (egressMetered == [ ]) "API_BUDGET_TOKENS";
              profileNames = profilesLib.names;
            };
          };
        # microvm-stop and microvm-list beside microvm-run, so a launch can name
        # them in its contract and result/bin/ has all three.
        in pkgs.symlinkJoin {
          name = "microvm-run";
          paths = [ launcher ] ++ microvmTools pkgs;
          meta.mainProgram = "microvm-run";
          # The script itself, for tests that read its text at eval time;
          # the built-in profiles' files; and its parts as files, for tests
          # that source one: parts/, the generated settings checks, and
          # settings-seed for a flavor that seeds a settings file.
          passthru = {
            inherit launcher profiles;
            parts = lib.mapAttrs (n: t: pkgs.writeText "microvm-run-${n}.sh" (t + "\n"))
              (parts // { settings-checks = launcherValues.settingsChecks; }
                // lib.optionalAttrs (settingsFile != null) { settings-seed = launcherValues.settingsSeed; });
          };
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

      # One flavor's launcher (microvm-run, with microvm-stop and microvm-list beside it) for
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
          # nix run .#settings-doc -- --write: the README's settings table,
          # from lib/settings.nix.
          settings-doc = mkSettingsDoc pkgs system;
          # Also in every flavor's package, beside microvm-run; on their own
          # for whatever drives launches from outside (`nix run .#microvm-list`).
          microvm-stop = mkMicrovmTool pkgs "microvm-stop";
          microvm-list = mkMicrovmTool pkgs "microvm-list";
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
        settings-checks = import ./tests/settings-checks.nix {
          inherit pkgs;
          runner = self.packages.${system}.claude;
        };
        # Configure at the pause (scripts/launcher/parts/configure.sh), with
        # gum answered by a script.
        configure = import ./tests/configure.nix {
          inherit pkgs;
          runner = self.packages.${system}.claude;
        };
        # The config files and the project file's trust, through
        # --show-config (scripts/launcher/05-config.sh).
        config-files = import ./tests/config-files.nix {
          inherit pkgs;
          runner = self.packages.${system}.claude;
        };
        settings-env = import ./tests/settings-env.nix {
          inherit pkgs lib;
          runners = map (f: self.packages.${system}.${f}) [ "claude" "gemini" "codex" "pi" ];
          inherit ((import ./lib/settings.nix { inherit lib; })) settings;
        };
        # The README's settings table is lib/settings.nix's, word for word.
        settings-doc = pkgs.runCommand "settings-doc" { } ''
          awk '/^<!-- BEGIN settings-table/ { f = 1; next } /^<!-- END settings-table/ { f = 0 } f' ${./README.md} > readme-table.md
          if ! diff -u readme-table.md ${pkgs.writeText "settings-table.md" (settingsTable system)}; then
            echo "FAIL: README.md's settings table is not lib/settings.nix's; run: nix run .#settings-doc -- --write" >&2
            exit 1
          fi
          touch $out
        '';
        launch-record = import ./tests/launch-record.nix {
          inherit pkgs lib;
          runner = self.packages.${system}.claude;
        };
        vm-timeout = import ./tests/vm-timeout.nix {
          inherit pkgs lib;
          runner = self.packages.${system}.claude;
        };
        # shellcheck over every flavor's built launcher, where the placeholders
        # are filled. From -S warning; excluded until they are worked down
        # (count per flavor):
        #   SC2088 (1)  _tilde prints "~/…" for display: the tilde is meant literal
        #   SC2154 (2)  _j, _js: assigned inside the stop watcher's single-quoted trap
        #   SC2194 (1)  case " @av:namespaceReserved@ ": a constant filled in at build
        #   SC2261 (2)  >&"$_WINSIZE_FD" 2>/dev/null: an fd from exec {…}, not a file
        launcher-shellcheck = pkgs.runCommand "launcher-shellcheck" { nativeBuildInputs = [ pkgs.shellcheck ]; } ''
          ${lib.concatMapStrings (flavor: ''
            echo "launcher-shellcheck: ${flavor}"
            shellcheck -S warning -e SC2088,SC2154,SC2194,SC2261 ${self.packages.${system}.${flavor}.launcher}/bin/microvm-run
          '') (lib.attrNames vmFlavors)}
          touch $out
        '';
        # Every built-in profile on every flavor: it parses, its values pass
        # the settings checks (a token budget only where tokens are counted),
        # and every NAME=value line of it is in effect: --show-config has a
        # row for that setting with that value, from that line of it.
        profiles = pkgs.runCommand "profiles" { } ''
          mkdir "$TMPDIR/home"
          ${lib.concatMapStrings (flavor: let r = self.packages.${system}.${flavor}; in ''
            for p in ${r.profiles}/*.conf; do
              n="$(basename "$p" .conf)"
              mkdir "$TMPDIR/${flavor}-$n"
              if ! (cd "$TMPDIR/${flavor}-$n" && env -i PATH="$PATH" HOME="$TMPDIR/home" PROFILE="$n" ${r}/bin/microvm-run --show-config > out 2> err); then
                echo "FAIL: ${flavor}, profile $n: $(cat "$TMPDIR/${flavor}-$n/err")" >&2; exit 1
              fi
              grep -q " profile $n:" "$TMPDIR/${flavor}-$n/out" || { echo "FAIL: ${flavor}, profile $n: no setting from it" >&2; exit 1; }
              grep -n '^[A-Z]' "$p" | while IFS=: read -r ln line; do
                k="''${line%%=*}" v="''${line#*=}"
                awk -v k="$k" -v o="profile $n:$ln" -v v="$v" '$1 == k && $2 " " $3 == o && $NF == v { f = 1 } END { exit !f }' "$TMPDIR/${flavor}-$n/out" \
                  || { echo "FAIL: ${flavor}, profile $n: $k=$v (line $ln) is not in effect: $(grep "^  $k " "$TMPDIR/${flavor}-$n/out")" >&2; exit 1; }
              done || exit 1
              echo "ok: ${flavor}, profile $n"
            done
          '') (lib.attrNames vmFlavors)}
          touch $out
        '';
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
        microvm-list = import ./tests/microvm-list.nix {
          inherit pkgs lib;
          microvmList = self.packages.${system}.microvm-list;
        };
        net-backend = import ./tests/net-backend.nix {
          inherit pkgs lib passtArgs passtNoHostLoopback;
          runner = self.packages.${system}.claude;
        };
        loopback-canary = import ./tests/loopback-canary.nix {
          inherit pkgs;
          canary = mkLoopbackCanary pkgs;
        };
        passt-host-loopback = import ./tests/passt-host-loopback.nix {
          inherit pkgs lib passtArgs passtNoHostLoopback;
          qemu = self.nixosConfigurations."claude-${system}".config.microvm.qemu.package;
          egressReport = self.packages.${system}.egress-report;
          hostLoopbackCanary = mkLoopbackCanary pkgs;
          hostLoopbackProbe = microvm-policy.packages.${system}.host-loopback-probe;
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
