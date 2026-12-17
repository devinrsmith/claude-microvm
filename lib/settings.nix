# The launcher's settings, described once (#61, part 1). Every setting the
# launcher reads from its environment has one entry here, under the name it
# has always had; nothing is renamed. Generated from it:
#
#   - checks: the launcher's value checks (type, allowed values, the egress
#     modes a setting is read in), one message form for all of them;
#   - table: the README's settings table, between its markers; the
#     settings-doc check fails when the two differ, and
#     `nix run .#settings-doc -- --write` rewrites it.
#
# Fields:
#
#   name     the variable; SHARE_<NAME> stands for a family of them
#   type     enum (values), flag (0 or 1), int (min, max, orZero, unit),
#            duration (seconds, or with s/m/h), list (comma-separated, each
#            one of values), path, file, string, secret, profile (a
#            built-in profile's name, or a file's path)
#   default  what an unset or empty variable becomes, assigned by the checks
#            (null: left unset, the launcher reads it as it is); docDefault
#            is the README's text for it when that says more
#   modes    { "in" = [ policies ]; outside = "error" | "warn"; why; }: the
#            EGRESS_POLICY values that read it; set outside them, an error or
#            a warning that it is ignored
#   sources  where a value may come from (scripts/launcher/05-config.sh):
#              any              every layer, the project file too, behind
#                               its trust check
#              project-path     the project file only with a path inside
#                               the project (it hands the guest a host path;
#                               a file's content is part of what is trusted)
#              project-literal  the project file only with literal values
#                               (EXTRA_ENV: a bare name forwards a host
#                               variable)
#              not-project      never the project file: it reaches host data,
#                               runs host code or holds a secret
#   append   true for a comma-separated value: in a config file, the key may
#            be repeated, one entry per line, and the lines are joined
#            (type list implies it)
#   snapshotDir  true for a path that may be a directory of files that are
#            policy (CA certificates): trusting the project file covers its
#            files, and the launch uses the trusted copies
#   inProfile  false for a setting that says where a launch runs, not how
#            (the workspace, the agent home, a share, the record): a profile
#            may not set it, since the launcher has used it by the time it
#            reads the profile
#   guest    true for a variable the guest reads, set through EXTRA_ENV; a
#            config file refuses it under its own name
#   check    "schema" (the default: the generated check is the whole check)
#            or "launcher" (the launcher checks it by hand, being a path, a
#            file or a format of its own; only modes are generated for it)
#   hint     lines printed under the error, for a value refused
#   configure  true for a setting the configure step at the pause offers
#            (part 5): the ones a launch is usually adjusted by
#   help     one line, for --show-config and the configure step (parts 2, 5)
#   doc      the README's description cell
{ lib, defaultMem ? 8192, defaultVcpu ? 4, defaultCriSize ? 30720, defaultStoreSize ? 10240 }:

let
  sealed = [ "shadow" "enforce" ];
  observed = [ "alert" "shadow" "enforce" ];
  unsealed = [ "open" "monitor" "alert" ];

  settings = [
    { name = "WORK_DIR"; type = "path"; inProfile = false; check = "launcher"; sources = "not-project";
      docDefault = "Current directory";
      help = "The host directory mounted at /work.";
      doc = "Host directory to mount at `/work`"; }
    { name = "AGENT_HOME"; type = "path"; inProfile = false; check = "launcher"; sources = "not-project";
      docDefault = "`$XDG_DATA_HOME/<agent>-microvm/<basename>-<hash>`; `…/by-name/<name>/home` under `MICROVM_NAME`";
      help = "The host directory for the agent's state, mounted at /home/agent.";
      doc = "Host directory for agent state (mounted at `/home/agent`)"; }
    { name = "AGENT_HOME_MODE"; configure = true; type = "enum"; values = [ "persistent" "ephemeral" ]; default = "persistent"; sources = "any";
      help = "persistent keeps one agent home per project; ephemeral starts a fresh one and removes it at the end.";
      doc = "`persistent` (one agent home per project, kept) or `ephemeral` (a fresh one for the launch, removed with its CRI and store images when it ends; egress logs kept) — see [Home directory persistence](#home-directory-persistence)"; }
    { name = "SHARE_<NAME>"; type = "path"; inProfile = false; check = "launcher"; sources = "project-path";
      docDefault = "—";
      help = "The host directory for a share the guest declares.";
      doc = "Host directory for each share the guest declares in `claude-vm.shares` (flakes built with `lib.mkRunner`), the name upper-cased with `-` as `_`; required for every declared share — see [Extra shares](#extra-shares)"; }
    { name = "MICROVM_NAME"; type = "string"; check = "launcher"; sources = "any";
      docDefault = "the first 12 characters of the project directory's name";
      help = "What the launch is called; launches with the same name share an agent home.";
      doc = "What the launch is called: QEMU's name and process title (`microvm@<name>-<agent>-vm`), `instance.json`, unit descriptions, the session contract, and the default agent home (`<agent>-microvm/by-name/<name>/home`, shared by every launch with that name). Letters, digits, `_`, `.` and `-`, starting with a letter or digit, used whole — see [Naming a launch](#naming-a-launch)"; }
    { name = "MICROVM_NAMESPACE"; type = "string"; check = "launcher"; sources = "any";
      docDefault = "(`claude_microvm` / `claude-microvm`)";
      help = "The prefix of the launch's systemd units and runtime directory.";
      doc = "Prefix for the launch's systemd units and runtime directory, e.g. `custom-namespace` → `custom-namespace-<id>.*` in `custom.slice`, `$XDG_RUNTIME_DIR/microvm-custom-namespace/vms/<id>/`. Lowercase words joined by single dashes; only the socket paths under it bound its length — see [Namespaces](#namespaces)"; }
    { name = "MICROVM_START_DIR"; type = "string"; check = "launcher"; sources = "any";
      docDefault = "`/work`";
      help = "The guest directory the agent starts in.";
      doc = "Guest directory the agent starts in, e.g. `/work/tasks/fix-parser`. Absolute, with no `.`, `..` or empty components; one under `/work` must exist in `WORK_DIR` — see [Start directory](#start-directory)"; }
    { name = "MICROVM_CONTEXT"; type = "path"; check = "launcher"; sources = "project-path";
      docDefault = "(none)";
      help = "A host file or directory copied, read-only, to /run/microvm/context for this launch alone.";
      doc = "Host file or directory copied, at launch, to `/run/microvm/context/` for this launch alone (read-only; `MICROVM_CONTEXT_DIR` in the guest names it). Regular files and directories only; not the launcher's own state, and under a directory the guest can write it must stay there once resolved — see [Per-launch context](#per-launch-context)"; }
    { name = "MICROVM_CONTEXT_MAX"; type = "int"; min = 1; unit = "MiB"; default = "32"; sources = "any";
      help = "The most a MICROVM_CONTEXT may take, in MiB.";
      doc = "Most a `MICROVM_CONTEXT` may take, in MiB, as it lies on disk; a larger one is refused with the size found — see [Per-launch context](#per-launch-context)"; }
    { name = "WORK_CACHE"; type = "enum"; values = [ "auto" "always" "never" "metadata" ]; default = "auto"; sources = "any";
      help = "virtiofsd's cache policy for /work.";
      doc = "virtiofsd cache policy for `/work`: `auto`, `always`, `never` or `metadata` — see [Work share caching](#work-share-caching)"; }
    { name = "AGENT_SETTINGS"; type = "file"; check = "launcher"; sources = "project-path";
      docDefault = "(none)";
      help = "A settings file seeded into the agent home before boot.";
      doc = "Host path to a settings file seeded into the agent home before boot (flavor-specific destination, e.g. `.claude/settings.json`) — see [Pre-seeding agent settings](#pre-seeding-agent-settings)"; }
    { name = "VM_MEM"; configure = true; type = "int"; min = 256; unit = "MiB"; default = toString defaultMem; sources = "any";
      help = "The VM's memory, in MiB.";
      doc = "VM memory in MB"; }
    { name = "VM_VCPU"; configure = true; type = "int"; min = 1; max = 1024; default = toString defaultVcpu; sources = "any";
      help = "The VM's vCPU count.";
      doc = "VM vCPU count"; }
    { name = "VM_TIMEOUT"; configure = true; type = "duration"; default = "0"; sources = "any";
      docDefault = "`0` (none)";
      help = "A wall-clock limit on the VM (seconds, or with s/m/h); 0 is none.";
      doc = "Wall-clock limit on the VM, in seconds or with an `s`/`m`/`h` suffix: then the power button, `quit` after `VM_TIMEOUT_GRACE`, and exit status 124 — see [Wall-clock limit](#wall-clock-limit)"; }
    { name = "VM_TIMEOUT_GRACE"; type = "duration"; default = "60"; sources = "any";
      help = "How long the guest gets to shut down once VM_TIMEOUT is up.";
      doc = "How long the guest gets to shut down once `VM_TIMEOUT` is up, before QEMU is stopped"; }
    { name = "LAUNCH_RECORD"; type = "path"; inProfile = false; check = "launcher"; sources = "not-project";
      docDefault = "(none)";
      help = "A file on the host for a JSON record of the launch.";
      doc = "File to write a JSON record of what the launch ran with, before boot, and how it ended, at exit — see [Launch record](#launch-record)"; }
    { name = "WORKSPACE_GUARD"; configure = true; type = "flag"; sources = "any";
      docDefault = "(off)";
      help = "1 makes host-executed workspace config (.git/hooks, .mcp.json, …) read-only in the guest.";
      doc = "Set to `1` to make host-executed workspace config paths (`.git/hooks`, `.githooks`, `.mcp.json`, `.claude/settings.json`, …) read-only inside the guest"; }
    { name = "WORKSPACE_MODE"; configure = true; type = "enum"; values = [ "passthrough" "ephemeral" ]; default = "passthrough"; sources = "any";
      help = "passthrough writes to the host at once; ephemeral keeps writes in the VM until poweroff.";
      doc = "`passthrough` (edits appear on the host instantly) or `ephemeral` (guest-side overlay: writes stay in the VM, `vm-work-diff` lists them, all is discarded at poweroff) — see [Ephemeral workspace](#ephemeral-workspace)"; }
    { name = "EPHEMERAL_IGNORE"; type = "flag"; guest = true; sources = "any";
      docDefault = "(unset)";
      help = "In the guest (EXTRA_ENV): start the agent although the ephemeral overlay did not mount.";
      doc = "Set inside the guest, through `EXTRA_ENV=EPHEMERAL_IGNORE=1`: start the agent under `WORKSPACE_MODE=ephemeral` although `/work` is not the overlay, so its writes reach the host. For diagnosis; `WORKSPACE_MODE=passthrough` is the deliberate way. See [Ephemeral workspace](#ephemeral-workspace)"; }
    { name = "NO_PAUSE"; type = "flag"; sources = "any";
      docDefault = "(pause)";
      help = "1 boots without waiting for Enter on the session contract.";
      doc = "Set to `1` to boot immediately instead of waiting for Enter on the session contract (the contract still prints; `c` there configures — see [Configure at the pause](#configure-at-the-pause)). **The wait is the default since v0.16.0**: set this for any automation that runs the launcher on a terminal (tmux, `expect`, `script`, IDE tasks). Already skipped when stdin is not a terminal (pipes, cron); a one-shot `AGENTS_ARGS=-p …` run from a terminal still waits"; }
    { name = "ENABLE_CRI"; type = "list"; values = [ "containerd" "crun" "crio" "docker" "podman" ]; sources = "any";
      docDefault = "(disabled)";
      help = "The container runtimes to start, comma-separated.";
      doc = "Comma-separated list of container runtimes to activate: `containerd`, `crun`, `crio`, `docker`, `podman`"; }
    { name = "CRI_STORAGE_SIZE"; type = "int"; min = 1024; orZero = true; unit = "MiB"; default = toString defaultCriSize; sources = "any";
      docDefault = "`${toString defaultCriSize}` (${toString (defaultCriSize / 1024)} GiB)";
      help = "The cap on the container storage disk, in MiB; 0 runs without it.";
      doc = "Cap on the CRI storage disk in MiB, applied when the image is first created. Sparse, so it is a ceiling rather than an allocation. `0` runs without the disk entirely. The disk is only *created* when `ENABLE_CRI` is set — see [Container runtime support](#container-runtime-support)"; }
    { name = "REGISTRY_MIRRORS"; type = "string"; append = true; check = "launcher"; sources = "any";
      modes = { "in" = unsealed; outside = "warn"; why = "the seal blocks direct connections, so pulls go through the egress proxy"; };
      docDefault = "(none)";
      help = "Registry mirrors for the container runtimes, <registry>=<url>, comma-separated.";
      doc = "Registry mirrors for the container runtimes, comma-separated `<registry>=http[s]://<host>[:<port>]`, e.g. `docker.io=http://10.0.2.2:5101`. A mirror on the host's loopback needs `HOST_LOOPBACK=1`. Each runtime tries the mirror first and falls back to the registry. Ignored under `shadow`/`enforce` — see [Registry mirrors](#registry-mirrors)"; }
    { name = "VM_STORE_SIZE"; type = "int"; min = 1024; unit = "MiB"; default = toString defaultStoreSize; sources = "any";
      docDefault = "`${toString defaultStoreSize}` (${toString (defaultStoreSize / 1024)} GiB)";
      hint = [
        "Unlike CRI_STORAGE_SIZE, 0 is not accepted: the writable store is mounted"
        "in the initrd and /nix/store's overlay requires it, so a missing disk is a"
        "failed boot, not a fallback to RAM. Build with claude-vm.store.diskBacked"
        "= false for the RAM-backed store (see README)."
      ];
      help = "The cap on the writable Nix store disk, in MiB, recreated every launch.";
      doc = "Cap on the writable Nix store disk in MiB. Sparse, and recreated on every launch, so it applies to every run. Minimum 1024; `0` is rejected — see [Leaving nothing on the host](#leaving-nothing-on-the-host)"; }
    { name = "ANTHROPIC_API_KEY"; type = "secret"; sources = "not-project";
      docDefault = "—";
      help = "The API key for Claude Code.";
      doc = "API key for Claude Code (claude flavor)"; }
    { name = "GEMINI_API_KEY"; type = "secret"; sources = "not-project";
      docDefault = "—";
      help = "The API key for Gemini CLI.";
      doc = "API key for Gemini CLI (gemini flavor)"; }
    { name = "OPENAI_API_KEY"; type = "secret"; sources = "not-project";
      docDefault = "—";
      help = "The API key for Codex CLI and Pi.";
      doc = "API key for Codex CLI (codex flavor) and Pi (pi flavor)"; }
    { name = "EXTRA_CA_CERTS"; type = "path"; check = "launcher"; sources = "project-path"; snapshotDir = true;
      docDefault = "(system CAs only)";
      help = "A PEM file or directory of CA certificates the guest trusts.";
      doc = "Path to a PEM file or directory of PEM files containing custom CA certificates to trust inside the VM"; }
    { name = "EGRESS_POLICY"; configure = true; type = "enum"; values = [ "open" "monitor" "alert" "shadow" "enforce" ]; default = "open"; sources = "any";
      help = "open, monitor, alert (observe), shadow or enforce (sealed, through the proxy).";
      doc = "`open` (unrestricted), `monitor` / `alert` (observe-only: record all guest traffic, `alert` adds live off-allowlist alerts), `shadow` / `enforce` (sealed netdev, all traffic through the host-side proxy; `shadow` audits what `enforce` would deny, `enforce` denies it and keeps API keys out of the guest). See [Egress policy](#egress-policy)"; }
    { name = "EGRESS_SEAL_IGNORE"; type = "flag"; guest = true; sources = "any";
      docDefault = "(unset)";
      help = "In the guest (EXTRA_ENV): start the agent although the sealed netdev's self-test failed.";
      doc = "Set inside the guest, through `EXTRA_ENV=EGRESS_SEAL_IGNORE=1`: start the agent under `shadow`/`enforce` although the boot-time self-test found the seal not holding, so the guest may reach the network past the proxy. For diagnosis; `EGRESS_POLICY=open` is the deliberate way. See [Egress policy](#egress-policy)"; }
    { name = "HOST_LOOPBACK"; type = "flag"; default = "0"; sources = "not-project";
      modes = { "in" = unsealed; outside = "warn"; why = "the seal leaves no direct path to the host"; };
      help = "1 lets the guest reach the host's loopback in the unsealed modes.";
      doc = "`1` lets the guest reach the host's loopback in `open`/`monitor`/`alert`: its gateway, `10.0.2.2` (`fec0::2`), then leads to the host's `127.0.0.1` (`::1`) — for a registry cache or a model server listening there. Without it, each launch checks at boot that the guest cannot reach the host's loopback, and does not start the agent if it can. Ignored under `shadow`/`enforce` — see [Egress policy](#egress-policy)"; }
    { name = "HOST_LOOPBACK_PROBE_IGNORE"; type = "flag"; guest = true; sources = "any";
      docDefault = "(unset)";
      help = "In the guest (EXTRA_ENV): start the agent although the boot check reached the host's loopback.";
      doc = "Set inside the guest, through `EXTRA_ENV=HOST_LOOPBACK_PROBE_IGNORE=1`: start the agent although the boot-time check reached the host's loopback (which `HOST_LOOPBACK=0` should have kept out of reach). For diagnosis; `HOST_LOOPBACK=1` is the deliberate way. See [Egress policy](#egress-policy)"; }
    { name = "EGRESS_ALLOW"; type = "string"; append = true; check = "launcher"; sources = "any";
      modes = { "in" = observed; outside = "warn"; };
      docDefault = "(none)";
      help = "Extra allowlist domains, comma-separated.";
      doc = "Extra allowlist domains for `alert`/`shadow`/`enforce`, comma-separated. An entry matches itself and every subdomain; `host:port` grants a non-443 port"; }
    { name = "EGRESS_ALLOWLIST"; type = "file"; check = "launcher"; sources = "project-path";
      modes = { "in" = observed; outside = "warn"; };
      docDefault = "(none)";
      help = "An additional allowlist file.";
      doc = "Path to an additional allowlist file (org or project policy), appended to the baked-in default for `alert`/`shadow`/`enforce`"; }
    { name = "EGRESS_BUILTIN"; configure = true; type = "flag"; default = "1"; sources = "any";
      modes = { "in" = observed; outside = "warn"; };
      help = "0 leaves the built-in allowlists out.";
      doc = "`0` leaves the baked-in allowlists out for `alert`/`shadow`/`enforce`: only `EGRESS_ALLOWLIST` and `EGRESS_ALLOW` apply, and the agent's model endpoints, which are no allowlist entry. See [Egress policy](#egress-policy)"; }
    { name = "EGRESS_DENY"; type = "string"; append = true; check = "launcher"; sources = "any";
      modes = { "in" = observed; outside = "warn"; };
      docDefault = "(none)";
      help = "Allowlist domains to remove, comma-separated.";
      doc = "Allowlist domains to remove for `alert`/`shadow`/`enforce`, comma-separated: drops each entry that is a listed domain or below one, after all additions. Cannot narrow a broader entry (warns instead)"; }
    { name = "API_BUDGET_REQUESTS"; configure = true; type = "int"; min = 1; maxDigits = 18; sources = "any";
      modes = { "in" = sealed; outside = "error"; why = "the egress proxy is what enforces it"; };
      docDefault = "(none)";
      help = "The requests the session may send to each model endpoint.";
      doc = "Requests the session may send to each model endpoint in `shadow`/`enforce`; past it the proxy refuses them (403). See [API budget](#api-budget)"; }
    { name = "API_BUDGET_TOKENS"; configure = true; type = "int"; min = 1; maxDigits = 18; sources = "any";
      modes = { "in" = sealed; outside = "error"; why = "the egress proxy is what enforces it"; };
      docDefault = "(none)";
      help = "The tokens the session may spend on each model endpoint (Anthropic's API only).";
      doc = "Tokens (input, cache and output together) the session may spend on each model endpoint in `shadow`/`enforce` — Anthropic's API only; refused on gemini and codex. See [API budget](#api-budget)"; }
    { name = "EGRESS_ENDPOINTS"; type = "file"; check = "launcher"; sources = "not-project";
      modes = { "in" = sealed; outside = "error"; why = "the egress proxy is what holds the credentials and applies the rules"; };
      docDefault = "(none)";
      help = "A JSON file of credentialed endpoints the proxy serves.";
      doc = "JSON file of user-defined credentialed endpoints for `shadow`/`enforce` — a forge, a registry, an internal API: the credential stays with the proxy on the host, the guest gets `EGRESS_ENDPOINT_<NAME>_URL`, and `git: true` routes the forge's git URLs there. Refused in the other modes. See [User-defined endpoints](#user-defined-endpoints-egress_endpoints)"; }
    { name = "EGRESS_BUILTIN_TUNNEL"; type = "enum"; values = [ "open" "closed" ]; sources = "any";
      modes = { "in" = sealed; outside = "warn"; };
      docDefault = "(per endpoint)";
      help = "open or closed: the CONNECT tunnel to the built-in model endpoints' hosts.";
      doc = "`open` or `closed`: the `CONNECT` tunnel to the built-in model endpoints' hosts in `shadow`/`enforce`. Closed, a token of the guest's own reaches only the endpoint's paths and budget in `enforce` (`shadow` records the tunnel and lets it through). Unset, Claude's (`api.anthropic.com`) is closed and Gemini's and Codex's are open; `open` restores the tunnel, e.g. for claude.ai connectors. See [Sealed modes](#sealed-modes-shadow-and-enforce)"; }
    { name = "EGRESS_KEEP_PCAP"; type = "flag"; sources = "any";
      modes = { "in" = [ "monitor" "alert" ]; outside = "warn"; };
      docDefault = "(unset)";
      help = "1 keeps the raw capture after the report is written.";
      doc = "Set to `1` to keep the raw capture after the summary is written; by default it is deleted and only the report persists"; }
    { name = "EGRESS_PCAP_MAX"; type = "int"; min = 1; maxDigits = 7; unit = "MiB"; default = "1024"; sources = "any";
      modes = { "in" = [ "monitor" "alert" ]; outside = "warn"; };
      help = "The capture's cap, in MiB: past it, the capture stops and the report says so.";
      doc = "The size, in MiB, at which the capture in `monitor`/`alert` is stopped (the VM goes on), with the report saying that traffic after it is not in it. A threshold looked at every five seconds, not a quota: the capture can pass it by what the guest sends in that time"; }
    { name = "EGRESS_PCAP_MAXLEN"; type = "int"; min = 1; maxDigits = 9; sources = "any";
      modes = { "in" = [ "monitor" "alert" ]; outside = "warn"; };
      docDefault = "`4096`";
      help = "The bytes captured per packet.";
      doc = "Captured bytes per packet in `monitor`/`alert`"; }
    { name = "EXTRA_ENV"; type = "string"; append = true; check = "launcher"; sources = "project-literal";
      docDefault = "(none)";
      help = "Variables for the guest, comma-separated: FOO=bar, or a bare FOO for the host's.";
      doc = "Extra environment variables to forward into the VM, comma-separated. `FOO=bar` assigns a literal value; a bare `FOO` forwards `$FOO` from the host environment (keeps secrets off the command line)."; }
    { name = "PROFILE"; configure = true; type = "profile"; check = "launcher"; sources = "any";
      docDefault = "(none)";
      help = "A built-in profile (develop, audit) or a profile file: settings that fill what no other layer sets.";
      doc = "A profile: `develop` or `audit`, built in, or the path of a profile file. Its settings fill those no other layer sets; `.agent-vm.conf` may name a built-in one only — see [Profiles](#profiles)"; }
    { name = "AGENTS_ARGS"; type = "string"; check = "launcher"; sources = "any";
      docDefault = "(none)";
      help = "Extra arguments for the agent's command, re-parsed by the shell.";
      doc = "Extra arguments appended to the agent launch command. Use for one-shot prompts (e.g. `'-p \"summarize this repo\"'`) or to enable dangerous flags (e.g. `--dangerously-skip-permissions`). Re-parsed via `eval`, so quoting works."; }
  ];

  # --- The checks -----------------------------------------------------------

  q = lib.escapeShellArg;
  orList = vs: if lib.length vs < 2 then lib.concatStrings vs
    else "${lib.concatStringsSep ", " (lib.init vs)} or ${lib.last vs}";
  # What the error says the value must be.
  wants = s:
    if s.type == "enum" then orList s.values
    else if s.type == "flag" then "0 or 1"
    else if s.type == "duration" then "seconds, or a number with s, m or h"
    else if s.type == "list" then "a comma-separated list of ${orList s.values}"
    else if s.type == "int" then
      let unit = lib.optionalString (s ? unit) " (${s.unit})"; in
      if (s.min or 0) <= 1 && !(s ? max) then "a positive integer${unit}"
      else if s.orZero or false then "0, or an integer of at least ${toString s.min}${unit}"
      else if s ? max then "an integer from ${toString (s.min or 0)} to ${toString s.max}${unit}"
      else "an integer of at least ${toString s.min}${unit}"
    else throw "settings: ${s.name}: no check for type ${s.type}";
  # A bash test that holds for a good value of "$_sv" (never empty here).
  test = s:
    if s.type == "enum" || s.type == "flag" then
      "case \"$_sv\" in ${lib.concatStringsSep "|" (map q (if s.type == "flag" then [ "0" "1" ] else s.values))}) true ;; *) false ;; esac"
    else if s.type == "duration" then ''[[ "$_sv" =~ ^[0-9]{1,9}[smh]?$ ]]''
    else if s.type == "list" then
      "_settings_list \"$_sv\" ${lib.concatStringsSep " " (map q s.values)}"
    else if s.type == "int" then
      let digits = toString (s.maxDigits or 9);
          lower = if s.orZero or false then ''{ [ "$((10#$_sv))" -eq 0 ] || [ "$((10#$_sv))" -ge ${toString s.min} ]; }''
                  else ''[ "$((10#$_sv))" -ge ${toString (s.min or 0)} ]'';
          upper = lib.optionalString (s ? max) (" " + ''&& [ "$((10#$_sv))" -le ${toString s.max} ]'');
      in ''[[ "$_sv" =~ ^[0-9]{1,${digits}}$ ]] && ${lower}${upper}''
    else throw "settings: ${s.name}: no check for type ${s.type}";

  checked = s: (s.check or "schema") == "schema" && !(lib.elem s.type [ "secret" "string" "path" "file" "profile" ]) && !(s.guest or false);

  # The settings this launcher reads: skip names it does not have
  # (VM_STORE_SIZE without a disk-backed store).
  checks = { skip ? [ ] }:
    let
      mine = lib.filter (s: !(lib.elem s.name skip) && !(lib.hasInfix "<" s.name)) settings;
      one = s: ''
        # ${s.name}
        ${lib.optionalString (s ? modes) ''_settings_set_${s.name}="''${${s.name}:-}"''}
        ${lib.optionalString (s ? default) ''${s.name}="''${${s.name}:-${s.default}}"''}
        ${lib.optionalString (checked s) ''
        _sv="''${${s.name}:-}"
        if [ -n "$_sv" ] && ! { ${test s}; }; then
          echo "error: ${s.name} must be ${wants s} (got '$(printf '%s' "$_sv")')" >&2
          ${lib.concatMapStrings (l: "echo ${q "       ${l}"} >&2\n") (s.hint or [ ])}
          exit 1
        fi''}
      '';
      mode = s:
        let m = s.modes; pol = lib.concatStringsSep "|" m."in";
            why = lib.optionalString (m ? why) ": ${m.why}";
            isDefault = lib.optionalString (s ? default) (" " + ''&& [ "$_settings_set_${s.name}" != ${q s.default} ]'');
        in ''
          if [ -n "$_settings_set_${s.name}" ]${isDefault}; then
            case "$EGRESS_POLICY" in
              ${lib.concatStringsSep "|" m."in"}) ;;
              *)
                ${if m.outside == "error" then ''
                echo "error: ${s.name} needs EGRESS_POLICY=${pol}${why}" >&2
                exit 1'' else ''
                echo "warning: ${s.name}=$_settings_set_${s.name} is ignored under EGRESS_POLICY=$EGRESS_POLICY — ${if m ? why then m.why else "only EGRESS_POLICY=${pol} reads it"}" >&2''} ;;
            esac
          fi
        '';
    in ''
      # --- Settings: generated from lib/settings.nix ---
      # Each value's type and allowed values; then, with EGRESS_POLICY known,
      # the settings read only in some egress modes.
      _settings_list () {
        local _l="$1" _e _ok; shift
        IFS=, read -ra _l <<< "$_l"
        for _e in "''${_l[@]}"; do
          _e="''${_e//[[:space:]]/}"
          [ -z "$_e" ] && continue
          _ok=0
          for _w in "$@"; do [ "$_e" = "$_w" ] && _ok=1; done
          [ "$_ok" = 1 ] || return 1
        done
      }
      ${lib.concatMapStrings one mine}
      ${lib.concatMapStrings mode (lib.filter (s: s ? modes) mine)}
      unset _sv
      # --- end of the generated settings checks ---
    '';

  # --- The config files' tables -------------------------------------------

  # What the launcher's config loader (scripts/launcher/05-config.sh) knows
  # of each setting, as bash: the names in schema order (a share's variable
  # in place of SHARE_<NAME>), where each may come from, and its kind:
  # secret, append (comma-joined lines), path, file, guest, or plain.
  # And the settings whose value may be a directory of files that are
  # policy (snapshotDir): trusting the project file covers those files.
  config = { skip ? [ ], shareVars ? [ ] }:
    let
      mine = lib.filter (s: !(lib.elem s.name skip)) settings;
      all = lib.concatMap (s: if s.name == "SHARE_<NAME>" then map (v: s // { name = v; }) shareVars else [ s ]) mine;
      kind = s:
        if s.guest or false then "guest"
        else if s.type == "secret" then "secret"
        else if s.type == "list" || (s.append or false) then "append"
        else if lib.elem s.type [ "path" "file" "profile" ] then s.type
        else "plain";
    in ''
      _CFG_NAMES=(${lib.concatMapStringsSep " " (s: s.name) all})
      declare -A _CFG_SRC=(${lib.concatMapStringsSep " " (s: "[${s.name}]=${s.sources}") all})
      declare -A _CFG_KIND=(${lib.concatMapStringsSep " " (s: "[${s.name}]=${kind s}") all})
      _CFG_SNAPDIRS=${q (lib.concatMapStringsSep " " (s: s.name) (lib.filter (s: s.snapshotDir or false) all))}
      _CFG_NOPROFILE=${q (lib.concatMapStringsSep " " (s: s.name) (lib.filter (s: !(s.inProfile or true)) all))}
      _CFG_RESERVED=${q (lib.concatStringsSep " " reservedGuestKeys)}'';

  # The configure step's tables (scripts/launcher/parts/configure.sh): the
  # settings it offers, in schema order, with their help, their type, and
  # the values to choose from for an enum, a flag or a profile.
  ui = { skip ? [ ], profileNames ? [ ] }:
    let
      mine = lib.filter (s: (s.configure or false) && !(lib.elem s.name skip)) settings;
      choices = s:
        if s.type == "enum" then s.values
        else if s.type == "flag" then [ "0" "1" ]
        else if s.type == "profile" then profileNames
        else [ ];
    in ''
      _UI_NAMES=(${lib.concatMapStringsSep " " (s: s.name) mine})
      declare -A _UI_HELP=(${lib.concatMapStringsSep " " (s: "[${s.name}]=${q s.help}") mine})
      declare -A _UI_TYPE=(${lib.concatMapStringsSep " " (s: "[${s.name}]=${s.type}") mine})
      declare -A _UI_CHOICES=(${lib.concatMapStringsSep " " (s: "[${s.name}]=${q (lib.concatStringsSep " " (choices s))}") mine})'';

  # The guest's policy state: the launcher writes these keys into the env
  # file the guest reads, and EXTRA_ENV, written after them, would override
  # them unseen (the session contract shows what the launcher set). So an
  # EXTRA_ENV entry that names one is refused.
  reservedGuestKeys = [ "EGRESS_POLICY" "EGRESS_PROXY_ADDR" "EGRESS_SEAL_PROBE" "HOST_LOOPBACK_PROBE" "WORKSPACE_MODE" "WORKSPACE_GUARD" ];

  # --- The README table -----------------------------------------------------

  # sourceText says, for each value of sources, what a project's own config
  # file (.agent-vm.conf) may set.
  cell = s: lib.replaceStrings [ "|" "\n" ] [ "\\|" " " ] s;
  sourceText = {
    any = "yes";
    project-path = "a path inside the project";
    project-literal = "literal values only";
    not-project = "no";
  };
  defaultText = s:
    if s ? docDefault then s.docDefault
    else if s ? default then "`${s.default}`"
    else "(none)";
  table = lib.concatStrings ([
    "| Variable | Description | Default | In `.agent-vm.conf` |\n"
    "|----------|-------------|---------|---------------------|\n"
  ] ++ map (s: "| `${s.name}` | ${cell s.doc} | ${cell (defaultText s)} | ${if s.guest or false then "through `EXTRA_ENV`" else sourceText.${s.sources}} |\n") settings);

in
assert lib.all (s: lib.hasAttr s.sources sourceText) settings;
assert lib.all (s: !(s ? modes) || lib.elem s.modes.outside [ "error" "warn" ]) settings;
{ inherit settings checks config ui reservedGuestKeys table; }
