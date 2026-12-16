# The built-in profiles (#61, part 4): named bundles of settings for a use
# case. Each renders to a file in the config files' own format, its guide as
# the comment at the top, so `cat` shows what a profile is and does, and a
# copy is the start of a profile of one's own.
#
# A profile fills only the settings no other layer sets: its own lines are
# the defaults of a launch that names it (PROFILE=<name>, in any layer).
#
# Fields:
#
#   guide     comment lines: what it is for, what it allows, the usual
#             adjustments
#   settings  [ name value ] pairs, in order; a value of null leaves the line
#             out (a setting this flavor has no use for)
#   example   more comment lines, after the settings
#
# metered: whether this flavor's model endpoints count tokens (false on
# gemini and codex, which refuse API_BUDGET_TOKENS).
{ lib, metered }:

let
  tokens = n: if metered then toString n else null;

  profiles = {
    develop = {
      guide = [
        "Profile \"develop\": everyday work in a project, with the agent on a"
        "short leash."
        ""
        "What it allows: the model API, through the egress proxy, and the hosts"
        "on the built-in allowlists (package registries, forges, docs). Anything"
        "else is refused, and the audit log names it (EGRESS_POLICY=enforce)."
        "The session's model API use is capped. The workspace is the host's,"
        "written through, as without a profile."
        ""
        "Usual adjustments, one line each in your user file or .agent-vm.conf:"
        "  EGRESS_ALLOW=<host>       a host the allowlists miss"
        "  API_BUDGET_REQUESTS=<n>   a different cap"
        "  EGRESS_POLICY=shadow      to see what enforce would refuse, refusing"
        "                            nothing"
        "  EGRESS_ENDPOINTS=<file>   a forge token the proxy holds, to push to"
        "                            one repository (see the end of this file)"
      ];
      settings = [
        [ "EGRESS_POLICY" "enforce" ]
        [ "EGRESS_BUILTIN" "1" ]
        [ "API_BUDGET_REQUESTS" "3000" ]
        [ "API_BUDGET_TOKENS" (tokens 50000000) ]
      ];
      example = [
        "Pushing to one repository: the proxy holds the token, the guest never"
        "sees it, and the rules admit this one repository (README: User-defined"
        "endpoints). In ~/.config/agent-vm/endpoints.json:"
        ""
        "  [ { \"name\": \"forge\","
        "      \"upstream\": \"https://forgejo.example\","
        "      \"credential\": { \"env\": \"FORGE_TOKEN\" },"
        "      \"auth\": { \"scheme\": \"basic\", \"user\": \"agent-bot\" },"
        "      \"rules\": [ \"GET /team/app.git/info/refs\","
        "                 \"POST /team/app.git/git-upload-pack$\","
        "                 \"POST /team/app.git/git-receive-pack$\" ],"
        "      \"git\": true } ]"
        ""
        "and in your user file, not .agent-vm.conf, which may not name host"
        "credentials:"
        ""
        "  EGRESS_ENDPOINTS=~/.config/agent-vm/endpoints.json"
      ];
    };

    audit = {
      guide = [
        "Profile \"audit\": an agent that reads a repository and reports on it,"
        "and changes nothing: what microvm-audit configures."
        ""
        "What it allows: the model API only. No allowlist (EGRESS_BUILTIN=0),"
        "so no registry, no forge and no push. The workspace is ephemeral: the"
        "agent's writes stay in the VM and are gone at poweroff, and the files"
        "the host would run (.git/hooks, .mcp.json, …) are read-only. The agent"
        "home is a fresh one, removed at the end. No container storage. A time"
        "limit and a budget."
        ""
        "Usual adjustments:"
        "  VM_TIMEOUT=<duration>     longer or shorter than 3h"
        "  API_BUDGET_REQUESTS=<n>   a different cap"
        "  EGRESS_ALLOW=<host>       a host the audit must reach (documentation,"
        "                            say); keep the list short"
        "A report that must outlive the VM goes to a writable share the flavor"
        "declares (microvm-audit's audit-out)."
      ];
      settings = [
        [ "EGRESS_POLICY" "enforce" ]
        [ "EGRESS_BUILTIN" "0" ]
        [ "WORKSPACE_MODE" "ephemeral" ]
        [ "WORKSPACE_GUARD" "1" ]
        [ "AGENT_HOME_MODE" "ephemeral" ]
        [ "CRI_STORAGE_SIZE" "0" ]
        [ "VM_TIMEOUT" "3h" ]
        [ "API_BUDGET_REQUESTS" "5000" ]
        [ "API_BUDGET_TOKENS" (tokens 30000000) ]
      ];
      example = [ ];
    };
  };

  comment = l: if l == "" then "#" else "# ${l}";

  render = name: p: lib.concatStringsSep "\n" (
    map comment p.guide
    ++ [ "" ]
    ++ map (s: "${lib.elemAt s 0}=${lib.elemAt s 1}") (lib.filter (s: lib.elemAt s 1 != null) p.settings)
    ++ lib.optionals (p.example != [ ]) ([ "" ] ++ map comment p.example)
  ) + "\n";
in
{
  names = lib.attrNames profiles;
  # name -> the file's text
  files = lib.mapAttrs render profiles;
  # name -> the settings it sets, for checks
  settings = lib.mapAttrs (_: p: map (s: lib.elemAt s 0) (lib.filter (s: lib.elemAt s 1 != null) p.settings)) profiles;
}
