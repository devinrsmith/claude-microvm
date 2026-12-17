# Every variable the launcher reads with a fallback (${NAME:-…}, ${NAME-…},
# ${NAME:+…}) is a setting of lib/settings.nix, a host convention it honours,
# or one of its own: a knob added without a schema entry fails here, and so
# would go undocumented and unchecked. Runs over the given runners' launchers.
{ pkgs, lib, runners, settings }:

let
  names = pkgs.writeText "settings-names" (lib.concatMapStrings (s: s.name + "\n") settings);
  # Not settings: what any program may read from its host, and the
  # launcher's own variables that it also reads with a fallback.
  allowed = pkgs.writeText "allowed-names" (lib.concatMapStrings (n: n + "\n") [
    "NO_COLOR" "XDG_DATA_HOME" "XDG_RUNTIME_DIR" "XDG_CONFIG_HOME" "XDG_STATE_HOME" "NAMESPACE"
    # Removed settings, read only to refuse a launch that still sets them.
    "DIRENV_ALLOW" "DIRENV_REEVAL"
  ]);
in
pkgs.runCommand "settings-env" { } ''
  fail=0
  for r in ${lib.concatMapStringsSep " " (r: "${r}/bin/microvm-run") runners}; do
    grep -oE '\$\{[A-Z][A-Z0-9_]*(:-|-|:\+|\+)' "$r" | sed -E 's/^\$\{//; s/(:-|-|:\+|\+)$//' | sort -u > reads
    [ -s reads ] || { echo "FAIL: $r: no variable read with a fallback — did the launcher's form change?" >&2; fail=1; }
    while read -r n; do
      case "$n" in SHARE_*) continue ;; esac
      grep -qx "$n" ${names} ${allowed} && continue
      echo "FAIL: $r reads $n, which is not in lib/settings.nix" >&2
      fail=1
    done < reads
    echo "ok: $(wc -l < reads) variables read with a fallback in $r"
  done
  [ "$fail" = 0 ] && touch $out
''
