# The per-launch instance dir and its read-only guest share
# (options.claude-vm.instance in modules/base.nix). What a launch hands its
# guest — the env file, EXTRA_CA_CERTS, the nix DB snapshot — and what it keeps
# for itself — its sockets, lock and metadata — live in one directory of its
# own under the runtime dir, of which only guest/ is exported, read-only; it
# goes when the launch does. Agent home, where the guest's files used to be, is
# shared by every launch on a project and writable from each guest.
#
#   - the evaluated guest mounts the share read-only at instance.dir, and
#     everything that reads these files — its own services, the agent's shell,
#     microvm-policy — reads them there, after the mount, and nowhere else;
#   - the built launcher, run for real with systemd-run, systemctl and QEMU
#     stubbed: the instance dir is $XDG_RUNTIME_DIR/claude-microvm/vms/<id>,
#     sticky and owner-only; the guest's files land in its guest/ — the only
#     part exported, by a --readonly virtiofsd QEMU is pointed at — and not in
#     agent home; every socket, QMP's included, is inside it and nothing is
#     written to the working directory; its lock is held and instance.json
#     describes it; two concurrent launches on one agent home keep their own;
#     and it is gone after a normal exit, a failed VM, and a refusal before the
#     VM starts. A missing runtime dir, or one too long for a socket path, is
#     refused before any daemon starts;
#   - MICROVM_CONTEXT, a file or directory, is copied to guest/context/ as it
#     was at launch, read-only, with MICROVM_CONTEXT_DIR in the env file; two
#     concurrent launches each get their own; anything but regular files and
#     directories is refused before any daemon starts, and so is one that is,
#     holds or lies in the launcher's own state.
#
# What this cannot show is virtiofsd's --readonly holding against a guest: that
# needs a guest kernel on the other end of the socket. The flag is checked on
# the daemon the launcher actually starts.
{ pkgs, lib, runner, config }:

let
  inherit (config.claude-vm) instance;
  envFile = "${instance.dir}/env";
  services = config.systemd.services;

  share = lib.findFirst (s: s.tag == "instance") null config.microvm.shares;
  mountOpts = config.fileSystems.${instance.dir}.options or [ ];
  # The last of these decides; `defaults` means rw.
  lastRw = lib.last ([ "rw" ] ++ lib.filter (o: lib.elem o [ "ro" "rw" "defaults" ]) mountOpts);

  oldPaths = [ "/home/agent/.microvm-env" "/home/agent/.microvm-ca-certs" "/home/agent/.microvm-nix-db.sqlite" "~/.microvm-env" ];
  texts = lib.mapAttrsToList (n: s: { name = "unit ${n}"; text = (s.script or "") + (s.preStart or ""); }) services
    ++ [ { name = "the agent's shell"; text = config.programs.bash.interactiveShellInit; } ];
  stale = lib.filter (t: lib.any (p: lib.hasInfix p t.text) oldPaths) texts;
  readers = lib.filterAttrs (_: s: lib.hasInfix instance.dir (s.script or "")) services;
  # Ordered after the mount either way systemd allows: After= on its unit, or
  # RequiresMountsFor= on a path under it (microvm-policy's egress-proxy-env).
  ordered = s: lib.elem instance.mountUnit (s.after or [ ])
    || lib.any (p: p == instance.dir || lib.hasPrefix "${instance.dir}/" p)
         (lib.toList (s.unitConfig.RequiresMountsFor or [ ]));
  unordered = lib.filterAttrs (_: s: !ordered s) readers;

  # The agent's shell from where it picks its start directory up to where it
  # starts the agent: run below with sudo and sleep stubbed, to see where it
  # would start and what it refuses. Whatever follows is left out: the
  # console's guard, with the agent's start and the poweroff.
  shellInit = config.programs.bash.interactiveShellInit;
  startMarker = "# Where the agent starts: MICROVM_START_DIR";
  endMarker = "# The agent runs once per VM";
  startRegion = pkgs.writeText "start-dir-region.sh"
    ("#" + lib.head (lib.splitString endMarker (lib.last (lib.splitString startMarker shellInit))));
  # Where the env file is sourced, and where the start directory is entered:
  # the one has to come first, since the variable arrives in it.
  sourceAt = lib.stringLength (lib.head (lib.splitString "source ${envFile}" shellInit));
  startAt = lib.stringLength (lib.head (lib.splitString startMarker shellInit));

  structural = [
    {
      name = "the agent's shell reads MICROVM_START_DIR after sourcing ${envFile}";
      ok = lib.hasInfix startMarker shellInit && lib.hasInfix ''cd "$MICROVM_START_DIR"'' shellInit && sourceAt < startAt;
    }
    {
      name = "the guest has an instance share at ${instance.dir}, virtiofs, readOnly";
      ok = share != null && share.proto == "virtiofs" && share.mountPoint == instance.dir && share.readOnly;
    }
    {
      name = "it is mounted ro (after `defaults`, which would make it rw)";
      ok = lastRw == "ro";
    }
    {
      name = "the agent's shell sources ${envFile}";
      ok = lib.hasInfix "source ${envFile}" config.programs.bash.interactiveShellInit;
    }
    {
      # The launcher writes this path into the env file and its contract.
      name = "instance.contextDir is /run/microvm/context, where the launcher puts MICROVM_CONTEXT";
      ok = instance.contextDir == "/run/microvm/context" && instance.dir == "/run/microvm";
    }
    {
      name = "the CA and nix DB imports read the share";
      ok = lib.hasInfix "${instance.dir}/ca-certs" services.microvm-ca-certs.script
        && lib.hasInfix "${instance.dir}/nix-db.sqlite" services.microvm-import-nix-db.script;
    }
    {
      name = "microvm-policy's state file is ${envFile}, after ${instance.mountUnit}";
      ok = config.microvmPolicy.stateFile == envFile && config.microvmPolicy.stateAfter == [ instance.mountUnit ];
    }
    {
      name = "nothing reads the old agent-home copies${lib.optionalString (stale != [ ]) " (still: ${lib.concatMapStringsSep ", " (t: t.name) stale})"}";
      ok = stale == [ ];
    }
    {
      name = "every unit that reads the share is ordered after its mount (${lib.concatStringsSep ", " (lib.attrNames readers)})${lib.optionalString (unordered != { }) " — not: ${lib.concatStringsSep ", " (lib.attrNames unordered)}"}";
      ok = readers != { } && unordered == { };
    }
    {
      # EGRESS_ENDPOINTS with git: true. Copied off the share, which only the
      # agent may read: git dies on an include it cannot read.
      name = "the share's gitconfig is installed to /run/microvm-gitconfig before logins, and /etc/gitconfig includes it";
      ok = lib.hasInfix "${instance.dir}/gitconfig /run/microvm-gitconfig" services.microvm-endpoints-git.script
        && lib.elem "systemd-user-sessions.service" services.microvm-endpoints-git.before
        && lib.hasInfix "path = \"/run/microvm-gitconfig\"" (config.environment.etc.gitconfig.text or "");
    }
  ];

  # The built launcher with systemd and QEMU stubbed, and the shell that drives
  # it: tests/lib/stubbed-launcher.nix.
  harness = import ./lib/stubbed-launcher.nix { inherit pkgs runner; };
  inherit (harness) launcher;
in
pkgs.runCommand "instance-share" { nativeBuildInputs = [ pkgs.socat pkgs.sqlite pkgs.jq ]; } ''
  fail=0
  ok ()  { echo "ok: $1"; }
  bad () { echo "FAIL: $1" >&2; fail=1; }

  ${lib.concatMapStrings (c: if c.ok then ''ok ${lib.escapeShellArg c.name}
  '' else ''bad ${lib.escapeShellArg c.name}
  '') structural}

  ${harness.preamble}

  export AGENT_HOME=$TMPDIR/agent XDG_RUNTIME_DIR=$TMPDIR/rt HOME=$TMPDIR/home WORK_DIR=$TMPDIR/w NO_PAUSE=1
  mkdir -p $AGENT_HOME $XDG_RUNTIME_DIR $HOME $WORK_DIR $TMPDIR/cwd
  ROOT=$XDG_RUNTIME_DIR/claude-microvm
  export HOST_DB=$TMPDIR/host-db.sqlite
  sqlite3 $HOST_DB "CREATE TABLE ValidPaths (path TEXT); INSERT INTO ValidPaths VALUES ('/nix/store/fixture');"
  printf -- '-----BEGIN CERTIFICATE-----\nfixture\n-----END CERTIFICATE-----\n' > $TMPDIR/fixture.pem

  sockets_left () { find $XDG_RUNTIME_DIR -name '*.sock*' | wc -l; }
  # No launch dirs, sockets or old-style dirs left. The root and vms/ stay,
  # empty: removing them on exit would race a launch starting meanwhile.
  gone () { [ "$(ls -A $ROOT 2>/dev/null)" = vms ] && [ -z "$(ls -A $ROOT/vms)" ] \
              && [ ! -e $AGENT_HOME-instance ] && [ "$(sockets_left)" = 0 ]; }
  left () { ls -R $ROOT $AGENT_HOME-instance 2>/dev/null | head -20; }

  # --- one launch ---------------------------------------------------------------
  # Left by an earlier launcher; the env file had API keys in it.
  echo 'ANTHROPIC_API_KEY=stale-key' > $AGENT_HOME/.microvm-env
  mkdir $AGENT_HOME/.microvm-ca-certs; touch $AGENT_HOME/.microvm-nix-db.sqlite

  launch one EXTRA_ENV=WHO=one EXTRA_CA_CERTS=$TMPDIR/fixture.pem ANTHROPIC_API_KEY=sk-test
  # G is what the guest virtiofsd exports; D, the instance dir around it.
  L=$TMPDIR/one; G=$(cat $L/exported 2>/dev/null); D=$(dirname "$G")
  if [ "$(cat $L/rc)" = 0 ] && [ -e $L/started ]; then ok "a launch runs to the VM and exits cleanly"
  else bad "the launch did not reach the VM (rc $(cat $L/rc))"; cat $L/out >&2; fi
  if [ "$G" = "$ROOT/vms/$(jq -r .id $L/instance.json 2>/dev/null)/guest" ]; then
    ok "the instance dir is \$XDG_RUNTIME_DIR/claude-microvm/vms/<id>, and only its guest/ is exported"
  else bad "exported '$G', not $ROOT/vms/<id>/guest"; fi
  [ "$(cat $L/instance-mode)" = 1700 ] && ok "the instance dir is owner-only and sticky" || bad "instance dir is $(cat $L/instance-mode)"
  [ "$(stat -c %a $L/boot)" = 1500 ] && ok "guest/ is owner-only, read-only and sticky" || bad "guest/ is $(stat -c %a $L/boot)"
  grep -qx 'WHO=one' $L/boot/env && grep -qx 'ANTHROPIC_API_KEY=sk-test' $L/boot/env \
    && ok "the guest finds this launch's env on the share" || { bad "env not on the share"; cat $L/boot/env >&2; }
  [ "$(stat -c %a $L/boot/env)" = 1400 ] && ok "the env file is 0400, and sticky" || bad "env file is $(stat -c %a $L/boot/env)"
  # Finished files are read-only against accidental edits, and instance.json
  # is put in place whole.
  ro=$(cd $L/boot && find . -mindepth 1 \( -type d ! -perm 1500 -o -type f ! -perm 1400 \) -printf '%p %m\n')
  if [ -z "$ro" ] && [ "$(cat $L/modes)" = $'instance.json 1400\nlock 1400' ] && ! grep -q '\.new$' $L/instance-ls; then
    ok "everything in guest/, instance.json and lock are read-only (files 0400, dirs 0500); no half-written instance.json"
  else bad "not read-only: [$ro] [$(cat $L/modes)] [$(cat $L/instance-ls)]"; fi
  [ -f $L/boot/ca-certs/fixture.pem ] && ok "EXTRA_CA_CERTS lands on the share" || bad "no ca-certs on the share"
  [ "$(sqlite3 $L/boot/nix-db.sqlite 'SELECT path FROM ValidPaths')" = /nix/store/fixture ] \
    && ok "the nix DB snapshot lands on the share" || bad "no nix DB snapshot on the share"
  if [ ! -e $AGENT_HOME/.microvm-env ] && [ ! -e $AGENT_HOME/.microvm-ca-certs ] && [ ! -e $AGENT_HOME/.microvm-nix-db.sqlite ] && [ ! -e $AGENT_HOME-instance ]; then
    ok "agent home keeps none of them, and the stale copies (API key included) are gone"
  else bad "agent home still has: $(ls -A $AGENT_HOME)"; fi

  A=$(ls $L/*-guest.args 2>/dev/null)
  if [ -n "$A" ] && grep -qx -- '--readonly' $A && grep -qx -- "--shared-dir=$G" $A; then
    ok "guest/ is served by its own virtiofsd, --readonly"
  else bad "no --readonly virtiofsd serving $G"; cat $A >&2 2>/dev/null || true; fi
  grep -qx -- '--translate-uid' $A && grep -qx -- 'map:1000:0:1' $A \
    && ok "...which shows the files as the agent's" || bad "guest-share virtiofsd does not translate uids"
  H=$(ls $L/*-agent-home.args)
  grep -qx -- "--shared-dir=$AGENT_HOME" $H && ! grep -q -- "^--shared-dir=$D" $H \
    && ok "agent home's virtiofsd does not export the instance dir" || bad "agent-home virtiofsd args unexpected"
  S=$(sed -n 's/^--socket-path=//p' $A)
  if grep -qF "path=$S" $L/qemu.sh && ! grep -q 'virtiofs-instance\.sock' <(sed "s|$S||g" $L/qemu.sh); then
    ok "QEMU's guest-share device is pointed at that daemon's socket"
  else bad "QEMU is not pointed at $S"; grep -o 'chardev [^ ]*' $L/qemu.sh >&2 || true; fi

  outside=$(sed -n 's/^--socket-path=//p' $L/*.args | grep -v "^$D/" || true)
  [ "$(sed -n 's/^--socket-path=//p' $L/*.args | wc -l)" = 4 ] && [ -z "$outside" ] \
    && ok "all four daemon sockets (three virtiofsd, passt) are in the instance dir" || bad "daemon sockets outside it: $outside"
  if grep -qF -- "-qmp 'unix:$D/qmp.sock'," $L/qemu.sh && ! grep -qE '(^|[ :])claude-vm\.sock' $L/qemu.sh; then
    ok "QEMU's QMP socket is the instance dir's qmp.sock, not a relative claude-vm.sock"
  else bad "QMP socket not rewritten: $(grep -o -- '-qmp [^ ]*' $L/qemu.sh)"; fi
  [ -z "$(ls -A $TMPDIR/cwd)" ] && ok "nothing is written to the working directory" || bad "written to the working directory: $(ls -A $TMPDIR/cwd)"
  [ "$(cat $L/lock)" = held ] && ok "the launch holds its instance dir's lock while it runs" || bad "the lock was free during the launch"
  J=$L/instance.json
  if [ "$(jq -r .version $J)" = 1 ] && [ "$(jq -r '.pid | type' $J)" = number ] && [ "$(jq -r .flavor $J)" = claude ] \
     && [ "$(jq -r .work $J)" = $WORK_DIR ] && [ "$(jq -r .agentHome $J)" = $AGENT_HOME ] && [ "$(jq -r .guest $J)" = "$G" ] \
     && [ "$(jq -r .guestMount $J)" = /run/microvm ] && [ "$(jq -r .sockets.qmp $J)" = "$D/qmp.sock" ] \
     && [ "$(jq -r .sockets.guest $J)" = "$S" ]; then
    ok "instance.json describes the launch: pid, flavor, work, agent home, guest dir and mount, sockets"
  else bad "instance.json is off:"; cat $J >&2; fi
  # The units it names are the ones the launcher started (the stub records each
  # under its unit name), and no egress unit runs under the default policy.
  started=$(cd $L && ls *.opts | sed 's/\.opts$//' | sort)
  named=$(jq -r '.units | to_entries[] | select(.value != null) | .value' $J | sort)
  if [ "$started" = "$named" ] && [ "$(jq -r .units.egress $J)" = null ] && [ "$(jq -r .egressPolicy $J)" = open ] \
     && [ "$(jq -r .units.guest $J)" = "$(basename $A .args)" ]; then
    ok "instance.json names exactly the units the launch started; egress is null under EGRESS_POLICY=open"
  else bad "instance.json units: named [$named], started [$started]"; fi

  # The launch's units: one stem, claude_microvm-<id>, in a slice of their own
  # nested in claude_microvm.slice. The launcher re-ran itself in the scope,
  # and every daemon is in the slice, bound to the scope, tagged with the
  # launch's ID, and described.
  SC=$(jq -r .units.scope $J); LID=$(jq -r .id $J); SL=claude_microvm-$LID.slice
  if [ "$SC" = "claude_microvm-$LID.scope" ] && [ "$(jq -r .slice $J)" = $SL ] && [ "$D" = "$ROOT/vms/$LID" ] \
     && grep -qx -- --scope $L/$SC.opts && grep -qx -- --slice=$SL $L/$SC.opts \
     && grep -qx -- "--description=claude microvm $LID: the VM, for $WORK_DIR" $L/$SC.opts; then
    ok "the launcher runs in its own scope, $SC, in its own slice, $SL, under the instance dir's ID"
  else bad "no launch scope: scope '$SC', slice '$(jq -r .slice $J)', id '$LID', dir $D"; cat $L/$SC.opts >&2 2>/dev/null || true; fi
  names=$(jq -r '[.units.work, .units.agentHome, .units.guest] | join(" ")' $J)
  [ "$names" = "claude_microvm-$LID-work claude_microvm-$LID-agent-home claude_microvm-$LID-guest" ] \
    && ok "the daemons are named claude_microvm-<id>-{work,agent-home,guest}" || bad "daemon names: $names"
  props_ok=1
  for u in $(jq -r '.units | to_entries[] | select(.key != "scope" and .value != null) | .value' $J); do
    for want in --slice=$SL "BindsTo=$SC" "After=$SC" "LogExtraFields=MICROVM_ID=$LID"; do
      grep -qx -- "$want" $L/$u.opts || { props_ok=0; echo "  $u lacks $want" >&2; }
    done
    grep -qE -- "^--description=claude microvm $LID: .+, for $WORK_DIR$" $L/$u.opts || { props_ok=0; echo "  $u lacks a description" >&2; }
  done
  [ $props_ok = 1 ] && ok "every daemon is in the launch's slice, bound to its scope (BindsTo= + After=), tagged MICROVM_ID, and described" \
    || bad "daemons are not all in the launch's slice and bound to its scope"

  # The session contract lists the guest share beside the other two, as it
  # actually is for this launch, and gives the launch's handle and how to stop it.
  if grep -qF "guest share ● this launch only → /run/microvm, read-only to the guest" $L/out \
     && grep -qF "env, CA certs, nix DB snapshot; removed when the launch ends" $L/out; then
    ok "the contract lists the guest share, read-only and per-launch, with what this launch put in it"
  else bad "contract has no guest-share row, or the wrong contents:"; sed -n '/session contract/,$p' $L/out >&2; fi
  if grep -qF "$LID · $XDG_RUNTIME_DIR/claude-microvm/vms/$LID/" $L/out \
     && grep -qxF "                stop: ${launcher}/bin/microvm-stop $LID" $L/out; then
    ok "the contract gives the launch ID, where its files are, and microvm-stop, from beside the launcher, to stop it"
  else bad "contract has no launch row naming $LID and microvm-stop"; sed -n '/session contract/,$p' $L/out >&2; fi

  # Where no scope can be had, the launch still runs — unbound, and saying so.
  launch unscoped STUB_NO_SCOPE=1
  U=$TMPDIR/unscoped; UJ=$U/instance.json; USL=claude_microvm-$(jq -r .id $UJ 2>/dev/null).slice
  if [ "$(cat $U/rc)" = 0 ] && [ -e $U/started ] && grep -q 'cannot run this launch in a systemd --user scope' $U/out \
     && [ "$(jq -r .units.scope $UJ)" = null ] && [ -z "$(find $U -name '*.scope.opts')" ]; then
    ok "without a scope to be had, the launch still runs, warns, and records no scope"
  else bad "unscoped launch: rc $(cat $U/rc)"; cat $U/out >&2; fi
  # Stopping its slice would stop only its daemons and leave the VM running on
  # shares that have gone, so its contract says microvm-stop, never that.
  if grep -qxF "                stop: ${launcher}/bin/microvm-stop $(jq -r .id $UJ)" $U/out && ! grep -q 'systemctl --user stop' $U/out; then
    ok "...and its contract says to stop it with microvm-stop, not by stopping its slice"
  else bad "unscoped launch's stop hint:"; grep -A1 '^  launch' $U/out >&2; fi
  if ! grep -q '^BindsTo=\|^After=' $U/*.opts && grep -qx -- --slice=$USL $(ls $U/*-guest.opts); then
    ok "...and its daemons start unbound (BindsTo= a missing scope would stop them starting), still in their slice"
  else bad "unscoped launch's daemons are bound to a scope that does not exist, or not in $USL"; fi
  gone || bad "unscoped launch left: $(left)"

  gone && ok "on exit the instance dir goes and no sockets are left; the shared root and vms/ stay, empty" || bad "left behind: $(left)"
  grep -qx "$(basename $A .args)" $L/stopped && ok "on exit the guest-share virtiofsd is stopped" || bad "guest-share virtiofsd not stopped"

  # --- two at once, one agent home ------------------------------------------------
  HOLD=$TMPDIR/release
  launch first EXTRA_ENV=WHO=first HOLD=$HOLD &
  for _ in $(seq 1 300); do [ -e $TMPDIR/first/started ] && break; sleep 0.1; done
  launch second EXTRA_ENV=WHO=second HOLD=$HOLD &
  for _ in $(seq 1 300); do [ -e $TMPDIR/second/started ] && break; sleep 0.1; done
  if [ -e $TMPDIR/first/started ] && [ -e $TMPDIR/second/started ]; then
    [ "$(ls $ROOT/vms | wc -l)" = 2 ] && ok "two concurrent launches have two instance dirs" \
      || bad "concurrent launches share instance dirs: $(ls $ROOT/vms)"
  else bad "the two launches did not overlap"; cat $TMPDIR/first/out $TMPDIR/second/out >&2; fi
  touch $HOLD; wait
  grep -qx 'WHO=first' $TMPDIR/first/exit/env && ! grep -q 'WHO=second' $TMPDIR/first/exit/env \
    && ok "the second launch leaves the first one's env alone" || { bad "the first launch's env changed under it"; cat $TMPDIR/first/exit/env >&2; }
  grep -qx 'WHO=second' $TMPDIR/second/boot/env && ok "the second launch boots with its own env" || bad "second launch has the wrong env"
  # No EXTRA_CA_CERTS here, so the contract must not claim any.
  grep -qF "env, nix DB snapshot; removed when the launch ends" $TMPDIR/second/out \
    && ok "...and its contract lists only what its guest share holds (no CA certs)" \
    || { bad "second launch's guest-share row is wrong:"; grep -A1 'guest share' $TMPDIR/second/out >&2; }
  q1=$(grep -o -- "-qmp 'unix:[^']*" $TMPDIR/first/qemu.sh); q2=$(grep -o -- "-qmp 'unix:[^']*" $TMPDIR/second/qemu.sh)
  [ -n "$q1" ] && [ "$q1" != "$q2" ] && ok "...and its own QMP socket" || bad "concurrent launches share a QMP socket: $q1"
  gone && ok "after both exit, nothing is left" || bad "left after both: $(left)"

  # --- the longest default paths ---------------------------------------------------
  # A 12-character project name, the most WORK_BASENAME keeps, under a runtime
  # dir as long as /run/user/<7-digit uid>. With a UUID for the launch ID and
  # virtiofs-* socket names, a 4-digit uid was already past the limit.
  RT=$TMPDIR/r; while [ "''${#RT}" -lt 17 ]; do RT="$RT"x; done
  mkdir -p $RT $TMPDIR/longprojectname
  launch longest XDG_RUNTIME_DIR=$RT WORK_DIR=$TMPDIR/longprojectname
  LJ=$TMPDIR/longest/instance.json
  # `|| true`: a refused launch writes no instance.json, and the build shell
  # runs with -e and pipefail — that must be a FAIL below, not a crash here.
  longest=$({ jq -r '.sockets[]' $LJ 2>/dev/null || true; } | awk '{ if (length($0) > m) m = length($0) } END { print m + 0 }')
  if [ "$(cat $TMPDIR/longest/rc)" = 0 ] && [ -e $TMPDIR/longest/started ] && [ "$longest" -le 107 ] \
     && [ "$(jq -r .vmId $LJ)" = longprojectn-claude-vm ]; then
    ok "a 12-character project under a 7-digit uid's runtime dir launches: longest socket path $longest bytes, of 107"
  else bad "longest default paths: rc $(cat $TMPDIR/longest/rc), longest socket $longest"; cat $TMPDIR/longest/out >&2; fi
  [[ "$(jq -r .id $LJ)" =~ ^[0-9a-f]{12}$ ]] && ok "the launch ID is 12 hex digits" || bad "launch ID is '$(jq -r .id $LJ)'"
  [ -z "$(ls -A $RT/claude-microvm/vms 2>/dev/null)" ] || bad "longest-path launch left: $(ls -R $RT)"

  # The same, under the longest namespace that fits. A namespace has no length
  # limit of its own; with its microvm- prefix it replaces claude-microvm/ in
  # every socket path, so the 107-byte limit on those is what bounds it:
  # $RT/microvm-<ns>/vms/<id>/agent-home.sock is 42 bytes plus $RT and the namespace.
  NS=$(printf 'n%.0s' $(seq 1 $((107 - 42 - ''${#RT}))))
  launch longestns XDG_RUNTIME_DIR=$RT WORK_DIR=$TMPDIR/longprojectname MICROVM_NAMESPACE=$NS
  LJ=$TMPDIR/longestns/instance.json
  longest=$({ jq -r '.sockets[]' $LJ 2>/dev/null || true; } | awk '{ if (length($0) > m) m = length($0) } END { print m + 0 }')
  if [ "$(cat $TMPDIR/longestns/rc)" = 0 ] && [ -e $TMPDIR/longestns/started ] && [ "$longest" -le 107 ] \
     && [ "$(jq -r .namespace $LJ)" = $NS ] && [ "$(jq -r .sockets.qmp $LJ)" = "$RT/microvm-$NS/vms/$(jq -r .id $LJ)/qmp.sock" ]; then
    ok "...and under the longest MICROVM_NAMESPACE that fits (''${#NS} characters), in microvm-<ns>/vms/<id>: longest socket path $longest bytes, of 107"
  else bad "longest namespaced paths: rc $(cat $TMPDIR/longestns/rc), longest socket $longest"; cat $TMPDIR/longestns/out >&2; fi
  [ -z "$(ls -A $RT/microvm-$NS/vms 2>/dev/null)" ] || bad "longest namespaced launch left: $(ls -R $RT)"
  # One character more and a socket path is past the limit: refused, naming
  # the namespace, before any daemon starts.
  NS="''${NS}n"
  launch toolongns XDG_RUNTIME_DIR=$RT WORK_DIR=$TMPDIR/longprojectname MICROVM_NAMESPACE=$NS
  if [ "$(cat $TMPDIR/toolongns/rc)" != 0 ] && grep -q 'socket path too long (108 bytes' $TMPDIR/toolongns/out \
     && grep -qF "MICROVM_NAMESPACE=$NS" $TMPDIR/toolongns/out \
     && [ -z "$(find $TMPDIR/toolongns -name '*.args')" ] && [ -z "$(ls -A $RT/microvm-$NS/vms 2>/dev/null)" ]; then
    ok "...and one character longer is refused, naming the namespace, before any daemon starts, leaving nothing"
  else bad "too-long namespace: rc $(cat $TMPDIR/toolongns/rc)"; cat $TMPDIR/toolongns/out >&2; fi
  # The default namespace's own names fit the pattern, but a launch under
  # them would be half in the default one: refused, before anything starts.
  for ns in claude_microvm claude-microvm; do
    launch reserved-$ns XDG_RUNTIME_DIR=$RT WORK_DIR=$TMPDIR/longprojectname MICROVM_NAMESPACE=$ns
    if [ "$(cat $TMPDIR/reserved-$ns/rc)" != 0 ] && grep -q 'is a name the default namespace uses' $TMPDIR/reserved-$ns/out \
       && [ -z "$(find $TMPDIR/reserved-$ns -name '*.args')" ]; then
      ok "MICROVM_NAMESPACE=$ns, a name the default namespace uses, is refused before anything starts"
    else bad "reserved namespace $ns: rc $(cat $TMPDIR/reserved-$ns/rc)"; cat $TMPDIR/reserved-$ns/out >&2; fi
  done

  # No guest may reach any launch's env file and API keys through the work
  # share, whichever namespace the guest is in: not its own namespace's root,
  # nor the default's, nor another namespace's, one that has not launched yet
  # included. Is, contains or inside, each refused before anything starts; a
  # directory beside the roots is not a root.
  GRT=$TMPDIR/guard-rt
  mkdir -p $GRT/claude-microvm/vms $GRT/microvm-guardns/vms $GRT/microvm-other/vms $GRT/microvm-future $GRT/unrelated $GRT/microvm
  guard_refused () { # name message, then env
    n=$1 msg=$2; shift 2
    launch "$n" XDG_RUNTIME_DIR=$GRT MICROVM_NAMESPACE=guardns "$@"
    if [ "$(cat $TMPDIR/$n/rc)" != 0 ] && grep -qF -- "$msg" $TMPDIR/$n/out && [ -z "$(find $TMPDIR/$n -name '*.args')" ]; then
      ok "refused before anything starts: $*"
    else bad "not refused as expected: $* (rc $(cat $TMPDIR/$n/rc))"; cat $TMPDIR/$n/out >&2; fi
  }
  guard_refused guard-ns-is "WORK_DIR=$GRT/microvm-guardns is inside $GRT/microvm-guardns," WORK_DIR=$GRT/microvm-guardns
  guard_refused guard-ns-in "is inside $GRT/microvm-guardns," WORK_DIR=$GRT/microvm-guardns/vms
  guard_refused guard-ns-over "contains $GRT/" WORK_DIR=$GRT
  guard_refused guard-default-in "is inside $GRT/claude-microvm," WORK_DIR=$GRT/claude-microvm/vms
  # Another namespace's root, from a namespaced launch and from the default
  # namespace (MICROVM_NAMESPACE= is the default), and one nobody has launched in.
  guard_refused guard-other-ns "is inside $GRT/microvm-other," WORK_DIR=$GRT/microvm-other/vms
  guard_refused guard-future-ns "is inside $GRT/microvm-future," WORK_DIR=$GRT/microvm-future
  guard_refused guard-default-to-ns "is inside $GRT/microvm-guardns," MICROVM_NAMESPACE= WORK_DIR=$GRT/microvm-guardns/vms
  guard_refused guard-default-over "contains $GRT/" MICROVM_NAMESPACE= WORK_DIR=$GRT
  for d in unrelated microvm; do
    launch guard-ok-$d XDG_RUNTIME_DIR=$GRT MICROVM_NAMESPACE=guardns WORK_DIR=$GRT/$d
    if [ "$(cat $TMPDIR/guard-ok-$d/rc)" = 0 ] && [ -e $TMPDIR/guard-ok-$d/started ]; then
      ok "a WORK_DIR beside the runtime roots ($d) is not refused"
    else bad "WORK_DIR=$GRT/$d refused: rc $(cat $TMPDIR/guard-ok-$d/rc)"; cat $TMPDIR/guard-ok-$d/out >&2; fi
  done

  # --- the launch's name ------------------------------------------------------------
  # Unset, it is WORK_DIR's basename, as the QEMU name always was.
  [ "$(jq -r .name $TMPDIR/one/instance.json)" = w ] && [ "$(jq -r .vmId $TMPDIR/one/instance.json)" = w-claude-vm ] \
    && ok "without MICROVM_NAME, the name is the work dir's basename" \
    || bad "default name: $(jq -c '{name, vmId}' $TMPDIR/one/instance.json)"
  # MICROVM_NAME replaces it everywhere it is shown, and keys the default agent
  # home; with AGENT_HOME unset here, that is where the agent's state goes.
  launch named MICROVM_NAME=my-proj.v2 AGENT_HOME= XDG_DATA_HOME=$TMPDIR/data
  L=$TMPDIR/named; NJ=$L/instance.json; NID=$(jq -r .id $NJ 2>/dev/null || true)
  HASH=$(echo -n "$(realpath $WORK_DIR)" | sha256sum | cut -c1-12)
  if [ "$(cat $L/rc)" = 0 ] && [ -e $L/started ] && [ "$(jq -r .name $NJ)" = my-proj.v2 ] \
     && [ "$(jq -r .vmId $NJ)" = my-proj.v2-claude-vm ] \
     && grep -qF -- "-name my-proj.v2-claude-vm" $L/qemu.sh && grep -qF "microvm@my-proj.v2-claude-vm" $L/qemu.sh; then
    ok "MICROVM_NAME: instance.json's name and vmId, QEMU's -name and the process title"
  else bad "named launch: rc $(cat $L/rc): $(jq -c '{name, vmId}' $NJ 2>/dev/null)"; cat $L/out >&2; fi
  [ "$(jq -r .agentHome $NJ)" = "$TMPDIR/data/claude-microvm/by-name/my-proj.v2/home" ] \
    && ok "...the default agent home, by-name/<name>/home, with no hash" || bad "named agent home: $(jq -r .agentHome $NJ)"
  # The name is the agent home's key: another project under the same name gets
  # the same one. Without a name, the default is still per project.
  mkdir -p $TMPDIR/elsewhere
  launch named2 MICROVM_NAME=my-proj.v2 AGENT_HOME= XDG_DATA_HOME=$TMPDIR/data WORK_DIR=$TMPDIR/elsewhere
  [ "$(jq -r .agentHome $TMPDIR/named2/instance.json)" = "$TMPDIR/data/claude-microvm/by-name/my-proj.v2/home" ] \
    && ok "...shared by a launch with the same name on another project" \
    || bad "same name, other project: $(jq -r .agentHome $TMPDIR/named2/instance.json)"
  # The agent home's siblings are -egress, -cri and -store. Names that differ
  # by such a suffix must not let one launch's home be another's sibling:
  # review-egress would otherwise be given review's egress logs as its home,
  # review-cri its container storage disk, review-store its Nix store image.
  _all=""
  for n in review review-egress review-cri review-store; do
    launch sib-$n MICROVM_NAME=$n AGENT_HOME= XDG_DATA_HOME=$TMPDIR/data
    h=$(jq -r .agentHome $TMPDIR/sib-$n/instance.json 2>/dev/null || true)
    _all="$_all $h $h-egress $h-cri $h-store"
  done
  if [ "$(printf '%s\n' $_all | wc -l)" = 16 ] && [ "$(printf '%s\n' $_all | sort -u | wc -l)" = 16 ]; then
    ok "names that differ by -egress, -cri or -store keep apart: no launch's home is another's sibling"
  else bad "agent homes and their siblings overlap: $_all"; fi
  launch unnamed AGENT_HOME= XDG_DATA_HOME=$TMPDIR/data
  [ "$(jq -r .agentHome $TMPDIR/unnamed/instance.json)" = "$TMPDIR/data/claude-microvm/w-$HASH" ] \
    && ok "without MICROVM_NAME, the default agent home is still <basename>-<hash of the work dir>" \
    || bad "unnamed agent home: $(jq -r .agentHome $TMPDIR/unnamed/instance.json)"
  # What is kept for a project is the user's alone (#72): left 0755 and 0644
  # by an older launcher, tightened on the next launch; new ones made so; and
  # the runner, which makes the disk images, under umask 077.
  D=$TMPDIR/data/claude-microvm; H=$D/w-$HASH
  chmod 755 $D $H; mkdir -p $H-cri; chmod 755 $H-cri; touch $H-cri/cri-storage.img; chmod 644 $H-cri/cri-storage.img
  launch modes AGENT_HOME= XDG_DATA_HOME=$TMPDIR/data
  m="$(stat -c "%a" $D $H $H-cri $H-cri/cri-storage.img | tr "\n" " ")"
  [ "$(cat $TMPDIR/modes/rc)" = 0 ] && [ "$m" = "700 700 700 600 " ] \
    && ok "the data dir, an agent home, its -cri dir and image are tightened to 700 and 600" || bad "modes after a launch: $m"
  launch modes2 MICROVM_NAME=fresh AGENT_HOME= XDG_DATA_HOME=$TMPDIR/data
  [ "$(stat -c %a $D/by-name/fresh/home)" = 700 ] && ok "...and a new agent home is made 700" || bad "new home: $(stat -c %a $D/by-name/fresh/home)"
  [ "$(cat $TMPDIR/modes/umask)" = 0077 ] && ok "the runner, which makes the disk images, runs under umask 077" || bad "runner umask: $(cat $TMPDIR/modes/umask)"
  SC=$(jq -r .units.scope $NJ)
  grep -qx -- "--description=claude microvm $NID: the VM, for my-proj.v2 ($WORK_DIR)" $L/$SC.opts \
    && grep -qx -- "--description=claude microvm $NID: virtiofsd for /work, for my-proj.v2 ($WORK_DIR)" $L/$(jq -r .units.work $NJ).opts \
    && ok "...the units' descriptions, with the project beside it" \
    || { bad "named descriptions:"; grep -h -- --description $L/*.opts >&2 || true; }
  grep -qF "my-proj.v2 · $NID · " $L/out && ok "...and the contract's launch row" \
    || { bad "named contract row:"; grep launch $L/out >&2 || true; }
  refused=0
  for n in 'a,b' -lead .lead 'a b' 'a|b'; do
    launch badname "MICROVM_NAME=$n"
    if [ "$(cat $TMPDIR/badname/rc)" = 0 ] || [ -e $TMPDIR/badname/started ] || ! grep -q 'is not a name' $TMPDIR/badname/out; then
      bad "MICROVM_NAME='$n' was not refused"; cat $TMPDIR/badname/out >&2
    else refused=$((refused + 1)); fi
    rm -rf $TMPDIR/badname
  done
  [ $refused = 5 ] && ok "a MICROVM_NAME with a comma, a space, a | or a leading - or . is refused before the VM starts"
  # Only the name taken from the directory is cut to 12 characters; a given
  # one is used whole, however long.
  LONG=$(printf 'n%.0s' $(seq 1 100))
  launch longname MICROVM_NAME=$LONG
  L=$TMPDIR/longname
  if [ "$(cat $L/rc)" = 0 ] && [ -e $L/started ] && [ "$(jq -r .name $L/instance.json)" = $LONG ] \
     && grep -qF -- "-name $LONG-claude-vm" $L/qemu.sh; then
    ok "a 100-character MICROVM_NAME is used whole, with no cut"
  else bad "long name: rc $(cat $L/rc): $(jq -r .name $L/instance.json 2>/dev/null)"; cat $L/out >&2; fi

  # --- MICROVM_CONTEXT ----------------------------------------------------------------
  # Data the host hands one launch, copied onto its guest share as context/: a
  # directory's contents as they are, hidden files and subdirectories
  # included; a file under its own name.
  C=$TMPDIR/ctx; mkdir -p $C/data/deep
  echo 'review the parser' > $C/prompt.md
  echo '{"task": 7}' > $C/data/task.json
  echo nested > $C/data/deep/n.txt
  echo hidden > $C/.hidden
  launch ctxdir MICROVM_CONTEXT=$C
  L=$TMPDIR/ctxdir
  if [ "$(cat $L/rc)" = 0 ] && [ -e $L/started ] && diff -r $C $L/boot/context >&2; then
    ok "MICROVM_CONTEXT=<dir>: its contents, hidden files and subdirectories included, are the guest share's context/"
  else bad "context dir: rc $(cat $L/rc)"; cat $L/out >&2; ls -laR $L/boot >&2 || true; fi
  ro=$(cd $L/boot/context && find . \( -type d ! -perm 1500 -o -type f ! -perm 1400 \) -printf '%p %m\n')
  [ -z "$ro" ] && ok "...read-only like the rest of guest/ (files 0400, dirs 0500)" || bad "context not read-only: $ro"
  grep -qx 'MICROVM_CONTEXT_DIR=/run/microvm/context' $L/boot/env \
    && ok "...and the env file says where: MICROVM_CONTEXT_DIR=${instance.contextDir}" || { bad "no MICROVM_CONTEXT_DIR in env"; cat $L/boot/env >&2; }
  [ "$(jq -r .context $L/instance.json)" = $C ] && ok "...and instance.json records the host path" \
    || bad "instance.json context: $(jq -r .context $L/instance.json)"
  grep -qF "env, nix DB snapshot, context; removed when the launch ends" $L/out \
     && grep -qF "context: $C → /run/microvm/context (4 files, " $L/out \
    && ok "...and the contract lists it, from where, and how much" || { bad "contract context row:"; grep -A3 'guest share' $L/out >&2; }
  gone && ok "...and it goes with the instance dir" || bad "context launch left: $(left)"

  launch ctxfile MICROVM_CONTEXT=$C/data/task.json
  L=$TMPDIR/ctxfile
  if [ "$(cat $L/rc)" = 0 ] && [ "$(ls -A $L/boot/context)" = task.json ] && cmp -s $C/data/task.json $L/boot/context/task.json; then
    ok "MICROVM_CONTEXT=<file> lands as context/<its name>"
  else bad "context file: rc $(cat $L/rc), context/ has: $(ls -A $L/boot/context 2>&1)"; cat $L/out >&2; fi
  # A relative path is the launcher's working directory's.
  launch ctxrel MICROVM_CONTEXT=../ctx/prompt.md
  [ "$(cat $TMPDIR/ctxrel/rc)" = 0 ] && [ "$(jq -r .context $TMPDIR/ctxrel/instance.json)" = $C/prompt.md ] \
    && [ -f $TMPDIR/ctxrel/boot/context/prompt.md ] \
    && ok "...a relative path is taken from where the launcher runs" || { bad "relative context: rc $(cat $TMPDIR/ctxrel/rc)"; cat $TMPDIR/ctxrel/out >&2; }

  # Without one, there is no context/, no MICROVM_CONTEXT_DIR, and instance.json says null.
  if [ ! -e $TMPDIR/one/boot/context ] && ! grep -q MICROVM_CONTEXT_DIR $TMPDIR/one/boot/env \
     && [ "$(jq -r .context $TMPDIR/one/instance.json)" = null ] && grep -qF 'MICROVM_CONTEXT=<file or dir>' $TMPDIR/one/out; then
    ok "without MICROVM_CONTEXT: no context/, no MICROVM_CONTEXT_DIR, context null, and the contract says how"
  else bad "a launch without context has some"; fi

  # What the context is for: launches alike in everything else — one project,
  # one agent home, at once — each with its own. And copied, not linked: the
  # host changing its copy mid-launch changes nothing in the guest.
  HOLD=$TMPDIR/ctx-release
  cp -r $C $TMPDIR/ctx-live
  mkdir $TMPDIR/ctx-other; echo 'write the docs' > $TMPDIR/ctx-other/prompt.md
  launch ctxlive MICROVM_CONTEXT=$TMPDIR/ctx-live HOLD=$HOLD &
  for _ in $(seq 1 300); do [ -e $TMPDIR/ctxlive/started ] && break; sleep 0.1; done
  launch ctxother MICROVM_CONTEXT=$TMPDIR/ctx-other HOLD=$HOLD &
  for _ in $(seq 1 300); do [ -e $TMPDIR/ctxother/started ] && break; sleep 0.1; done
  echo 'something else' > $TMPDIR/ctx-live/prompt.md; touch $TMPDIR/ctx-live/added
  touch $HOLD; wait
  if [ -e $TMPDIR/ctxlive/started ] && [ -e $TMPDIR/ctxother/started ] \
     && [ "$(cat $TMPDIR/ctxlive/exit/context/prompt.md)" = 'review the parser' ] \
     && [ "$(cat $TMPDIR/ctxother/exit/context/prompt.md)" = 'write the docs' ] && [ ! -e $TMPDIR/ctxother/exit/context/data ]; then
    ok "two concurrent launches on one project and agent home each read their own context"
  else bad "concurrent contexts crossed, or the launches did not overlap"; cat $TMPDIR/ctxlive/out $TMPDIR/ctxother/out >&2; fi
  [ ! -e $TMPDIR/ctxlive/exit/context/added ] \
    && ok "...a snapshot: what the host changes after launch does not reach the guest" || bad "the context followed the host's changes"
  gone || bad "concurrent context launches left: $(left)"

  # What cannot be data is refused before anything starts.
  mkdir -p $TMPDIR/ctx-link $TMPDIR/ctx-fifo
  ln -s /etc/passwd $TMPDIR/ctx-link/passwd
  mkfifo $TMPDIR/ctx-fifo/pipe
  refused=0
  for case in "$TMPDIR/absent:does not exist" "$TMPDIR/ctx-link:passwd" "$TMPDIR/ctx-fifo:pipe" "$TMPDIR/ctx-fifo/pipe:not a regular file"; do
    p=''${case%%:*}; want=''${case#*:}
    launch ctxbad MICROVM_CONTEXT=$p
    if [ "$(cat $TMPDIR/ctxbad/rc)" != 0 ] && grep -qF "$want" $TMPDIR/ctxbad/out && grep -q '^error: MICROVM_CONTEXT=' $TMPDIR/ctxbad/out \
       && [ -z "$(find $TMPDIR/ctxbad -name '*.args')" ] && gone; then
      refused=$((refused + 1))
    else bad "MICROVM_CONTEXT=$p was not refused before any daemon"; cat $TMPDIR/ctxbad/out >&2; fi
    chmod -R u+w $TMPDIR/ctxbad; rm -rf $TMPDIR/ctxbad
  done
  [ $refused = 4 ] && ok "a missing context, or one holding a symlink or a FIFO, or a FIFO itself, is refused before any daemon starts"

  # --- MICROVM_START_DIR ---------------------------------------------------------------
  # The guest directory the agent starts in. The launcher checks it and hands
  # it on in the env file; the guest's shell enters it (checked further down).
  mkdir -p "$WORK_DIR/tasks/fix one"
  launch startdir "MICROVM_START_DIR=/work/tasks/fix one"
  L=$TMPDIR/startdir
  if [ "$(cat $L/rc)" = 0 ] && [ -e $L/started ] \
     && [ "$(set -a; . $L/boot/env; printf %s "$MICROVM_START_DIR")" = "/work/tasks/fix one" ]; then
    ok "MICROVM_START_DIR under /work reaches the env file, and survives being sourced (a space and all)"
  else bad "start dir: rc $(cat $L/rc)"; cat $L/out >&2; cat $L/boot/env >&2 2>/dev/null || true; fi
  [ "$(jq -r .startDir $L/instance.json)" = "/work/tasks/fix one" ] && grep -qF "the agent starts in /work/tasks/fix one" $L/out \
    && ok "...and instance.json and the contract say where" || bad "start dir: instance.json $(jq -r .startDir $L/instance.json), contract: $(grep -c 'agent starts in' $L/out)"
  # Elsewhere than /work it cannot be checked on the host; the guest does.
  launch startelse MICROVM_START_DIR=/home/agent/notes
  [ "$(cat $TMPDIR/startelse/rc)" = 0 ] && grep -qx 'MICROVM_START_DIR=/home/agent/notes' $TMPDIR/startelse/boot/env \
    && ok "...one outside /work is passed on for the guest to check" || { bad "start dir outside /work: rc $(cat $TMPDIR/startelse/rc)"; cat $TMPDIR/startelse/out >&2; }
  if ! grep -q MICROVM_START_DIR $TMPDIR/one/boot/env && [ "$(jq -r .startDir $TMPDIR/one/instance.json)" = null ] \
     && ! grep -q 'agent starts in' $TMPDIR/one/out; then
    ok "without MICROVM_START_DIR: nothing in the env file, startDir null, nothing in the contract"
  else bad "a launch without a start dir has one"; fi
  refused=0
  for p in /work/missing work relative/x /work/ /work//tasks /work/./tasks /work/tasks/.. /work/../etc; do
    launch startbad "MICROVM_START_DIR=$p"
    if [ "$(cat $TMPDIR/startbad/rc)" != 0 ] && grep -q '^error: MICROVM_START_DIR=' $TMPDIR/startbad/out \
       && [ -z "$(find $TMPDIR/startbad -name '*.args')" ] && gone; then
      refused=$((refused + 1))
    else bad "MICROVM_START_DIR=$p was not refused before any daemon"; cat $TMPDIR/startbad/out >&2; fi
    chmod -R u+w $TMPDIR/startbad; rm -rf $TMPDIR/startbad
  done
  [ $refused = 8 ] && ok "a start dir that is missing under /work, relative, or not plain (//, ., .., a trailing /) is refused before any daemon starts"

  # The guest's side: its shell, from the env file to the agent's start, with
  # sudo and sleep stubbed. WORKSPACE_MODE and the egress seal file are unset
  # and absent here, so the checks between pass.
  mkdir -p $TMPDIR/guest/bin $TMPDIR/guest/there
  printf '#!${pkgs.bash}/bin/bash\necho "sudo $*" >> %s\n' $TMPDIR/guest/log > $TMPDIR/guest/bin/sudo
  printf '#!${pkgs.bash}/bin/bash\necho "sleep $*" >> %s\n' $TMPDIR/guest/log > $TMPDIR/guest/bin/sleep
  chmod +x $TMPDIR/guest/bin/*
  # The build has no /work, so the region's /work is a stand-in directory:
  # a guest that fell back to it would then be seen doing so.
  mkdir -p $TMPDIR/guest/work
  sed "s|/work|$TMPDIR/guest/work|g" ${startRegion} > $TMPDIR/guest/region.sh
  guest_start () { # MICROVM_START_DIR, or nothing; prints where the agent would start
    ( cd $TMPDIR/guest && rm -f log && PATH=$TMPDIR/guest/bin:$PATH MICROVM_START_DIR="$1" \
        ${pkgs.bash}/bin/bash -c ". $TMPDIR/guest/region.sh; echo \"agent starts in \$PWD\"" 2>&1 )
  }
  got=$(guest_start $TMPDIR/guest/there)
  [ "$got" = "agent starts in $TMPDIR/guest/there" ] && [ ! -e $TMPDIR/guest/log ] \
    && ok "the guest starts the agent in MICROVM_START_DIR" || bad "guest start dir: $got"
  got=$(guest_start $TMPDIR/guest/absent)
  if grep -q 'refusing to start' <<< "$got" && ! grep -q 'agent starts in' <<< "$got" \
     && [ "$(cat $TMPDIR/guest/log 2>/dev/null)" = $'sudo poweroff\nsleep infinity' ]; then
    ok "...and one it cannot enter powers the VM off without starting the agent anywhere else"
  else bad "guest with a missing start dir: $got / $(cat $TMPDIR/guest/log 2>/dev/null)"; fi
  got=$(guest_start "")
  [ ! -e $TMPDIR/guest/log ] && [ "$got" = "agent starts in $TMPDIR/guest/work" ] \
    && ok "...and without one it goes on to the agent, from /work" || bad "guest without a start dir: $got"

  # The launcher's own state is not data to hand a guest: every launch's env file
  # (API keys) is in the runtime root, every agent home in the data dir, either
  # way round, as for an extra share.
  XDG_DATA_HOME_D=$HOME/.local/share/claude-microvm
  mkdir -p $XDG_DATA_HOME_D/sub $ROOT/vms
  refused=0
  for case in "$ROOT:is inside $XDG_RUNTIME_DIR/claude-microvm" "$ROOT/vms:is inside $XDG_RUNTIME_DIR/claude-microvm" \
              "$XDG_RUNTIME_DIR:contains $XDG_RUNTIME_DIR/claude-microvm" "$HOME/.local/share:contains $XDG_DATA_HOME_D" \
              "$XDG_DATA_HOME_D:contains $XDG_DATA_HOME_D" "$XDG_DATA_HOME_D/sub:is inside $XDG_DATA_HOME_D" \
              "$AGENT_HOME:is inside $AGENT_HOME"; do
    p=''${case%%:*}; want=''${case#*:}
    launch ctxstate MICROVM_CONTEXT=$p
    if [ "$(cat $TMPDIR/ctxstate/rc)" != 0 ] && grep -qF "$want, this launcher's state" $TMPDIR/ctxstate/out \
       && [ -z "$(find $TMPDIR/ctxstate -name '*.args')" ]; then
      refused=$((refused + 1))
    else bad "MICROVM_CONTEXT=$p was not refused as the launcher's state ($want)"; cat $TMPDIR/ctxstate/out >&2; fi
    chmod -R u+w $TMPDIR/ctxstate; rm -rf $TMPDIR/ctxstate
  done
  [ $refused = 7 ] && ok "a context that is, holds or lies in the launcher's state (runtime root, data dir, agent home) is refused before any daemon starts"

  # How much of the runtime tmpfs one launch may take is a choice, not an accident.
  mkdir -p $TMPDIR/ctx-big; head -c 2097152 /dev/zero > $TMPDIR/ctx-big/data
  launch ctxbig MICROVM_CONTEXT=$TMPDIR/ctx-big MICROVM_CONTEXT_MAX=1
  # The size reported is du's, which depends on the filesystem: work out the
  # figure the way the launcher does, rather than assume 2 MiB.
  _mib=$(( ($(du -sk -- $TMPDIR/ctx-big | cut -f1) + 1023) / 1024 ))
  if [ "$(cat $TMPDIR/ctxbig/rc)" != 0 ] && grep -qF "takes $_mib MiB; the limit is 1 MiB (MICROVM_CONTEXT_MAX)" $TMPDIR/ctxbig/out \
     && [ -z "$(find $TMPDIR/ctxbig -name '*.args')" ] && gone; then
    ok "a context over MICROVM_CONTEXT_MAX is refused with the size found, before any daemon"
  else bad "an oversize context was not refused"; cat $TMPDIR/ctxbig/out >&2; fi
  launch ctxbig2 MICROVM_CONTEXT=$TMPDIR/ctx-big MICROVM_CONTEXT_MAX=4
  [ "$(cat $TMPDIR/ctxbig2/rc)" = 0 ] && [ "$(stat -c %s $TMPDIR/ctxbig2/boot/context/data)" = 2097152 ] \
    && ok "...and one under it is taken" || { bad "a context under the limit was refused"; cat $TMPDIR/ctxbig2/out >&2; }
  # The default is 32 MiB.
  mkdir -p $TMPDIR/ctx-huge; head -c 35651584 /dev/zero > $TMPDIR/ctx-huge/data
  launch ctxhuge MICROVM_CONTEXT=$TMPDIR/ctx-huge
  _mib=$(( ($(du -sk -- $TMPDIR/ctx-huge | cut -f1) + 1023) / 1024 ))
  grep -qF "takes $_mib MiB; the limit is 32 MiB (MICROVM_CONTEXT_MAX)" $TMPDIR/ctxhuge/out && [ "$(cat $TMPDIR/ctxhuge/rc)" != 0 ] \
    && ok "...by default 32 MiB" || { bad "no default limit of 32 MiB"; cat $TMPDIR/ctxhuge/out >&2; }
  rm -rf $TMPDIR/ctx-huge

  # What is judged is the copy, not only the source at the start: a launch can wait
  # (a prompt, the nix DB backup) between the two. A cp shim on PATH changes the
  # source just before the real cp runs, as an edit at that moment would.
  mkdir -p $TMPDIR/shim
  cat > $TMPDIR/shim/cp <<'EOF'
  #!${pkgs.bash}/bin/bash
  [ -z "''${SWAP_ENTRY:-}" ] || { rm -f "$SWAP_ENTRY"; ln -s /etc/passwd "$SWAP_ENTRY"; }
  # ...or for a FIFO, which a cp that opens it waits on for a writer: a timeout
  # makes that a failure, not a stall.
  [ -z "''${SWAP_FIFO:-}" ] || { rm -f "$SWAP_FIFO"; ${pkgs.coreutils}/bin/mkfifo "$SWAP_FIFO"; }
  ${pkgs.coreutils}/bin/timeout 20 ${pkgs.coreutils}/bin/cp "$@"
  rc=$?
  # ...or leaves what it copied without the owner's read bit, as a copy of a file
  # of another user's with mode 0004 does.
  for d; do :; done
  if [ -n "''${CRIPPLE_COPY:-}" ] && [ "''${d%/guest/context/}" != "$d" ]; then
    find "$d" -type f -exec chmod 004 {} +
    find "$d" -depth -mindepth 1 -type d -exec chmod 001 {} +
  fi
  exit $rc
  EOF
  chmod +x $TMPDIR/shim/cp
  mkdir -p $TMPDIR/ctx-race; echo 'review the parser' > $TMPDIR/ctx-race/prompt.md
  for case in "dir:$TMPDIR/ctx-race:$TMPDIR/ctx-race/prompt.md" "file:$TMPDIR/ctx-race/prompt.md:$TMPDIR/ctx-race/prompt.md"; do
    IFS=: read -r kind p entry <<< "$case"
    launch ctxrace MICROVM_CONTEXT=$p SWAP_ENTRY=$entry PATH=$TMPDIR/shim:$PATH
    # (The work and agent-home daemons are already up by the copy; the guest share's is not.)
    if [ "$(cat $TMPDIR/ctxrace/rc)" != 0 ] && grep -qF 'changed while the launch was starting' $TMPDIR/ctxrace/out \
       && [ ! -e $TMPDIR/ctxrace/started ] && [ -z "$(find $TMPDIR/ctxrace -name '*-guest.args')" ] && gone \
       && ! grep -rqF 'root:' $TMPDIR/ctxrace/boot 2>/dev/null; then
      ok "a $kind context whose entry became a symlink after the check is refused from the copy, before the guest share is served"
    else bad "a $kind context swapped for a symlink was not refused: rc $(cat $TMPDIR/ctxrace/rc)"; cat $TMPDIR/ctxrace/out >&2; fi
    chmod -R u+w $TMPDIR/ctxrace; rm -rf $TMPDIR/ctxrace
    chmod -R u+w $TMPDIR/ctx-race; rm -f $TMPDIR/ctx-race/prompt.md
    echo 'review the parser' > $TMPDIR/ctx-race/prompt.md   # (the swap replaced it)
  done
  mkdir -p $TMPDIR/ctx-modes/sub; echo one > $TMPDIR/ctx-modes/a.txt; echo two > $TMPDIR/ctx-modes/sub/b.txt
  launch ctxmodes MICROVM_CONTEXT=$TMPDIR/ctx-modes CRIPPLE_COPY=1 PATH=$TMPDIR/shim:$PATH
  if [ "$(cat $TMPDIR/ctxmodes/rc)" = 0 ] && [ "$(cat $TMPDIR/ctxmodes/boot/context/sub/b.txt 2>/dev/null)" = two ] \
     && [ "$(stat -c %a $TMPDIR/ctxmodes/boot/context/a.txt)" = 1400 ] && [ "$(stat -c %a $TMPDIR/ctxmodes/boot/context/sub)" = 1500 ]; then
    ok "a copy that came out without the owner's read bit is readable, and read-only, on the share"
  else bad "an unreadable copy reached the share"; cat $TMPDIR/ctxmodes/out >&2; ls -lR $TMPDIR/ctxmodes/boot/context >&2; fi
  for v in 0 abc -1; do
    launch ctxmax MICROVM_CONTEXT=$TMPDIR/ctx-big MICROVM_CONTEXT_MAX=$v
    if [ "$(cat $TMPDIR/ctxmax/rc)" != 0 ] && grep -qF 'MICROVM_CONTEXT_MAX must be a positive integer (MiB)' $TMPDIR/ctxmax/out; then :
    else bad "MICROVM_CONTEXT_MAX=$v was not refused"; cat $TMPDIR/ctxmax/out >&2; fi
  done

  # --- the review of the copy ---
  # A limit of 010 is ten, not octal eight: a 9 MiB context is under it.
  mkdir -p $TMPDIR/ctx-nine; head -c 9437184 /dev/zero > $TMPDIR/ctx-nine/data
  launch ctxoct MICROVM_CONTEXT=$TMPDIR/ctx-nine MICROVM_CONTEXT_MAX=010
  [ "$(cat $TMPDIR/ctxoct/rc)" = 0 ] && [ "$(stat -c %s $TMPDIR/ctxoct/boot/context/data)" = 9437184 ] \
    && ok "MICROVM_CONTEXT_MAX=010 is ten MiB, not octal eight" || { bad "MICROVM_CONTEXT_MAX=010 refused a 9 MiB context"; cat $TMPDIR/ctxoct/out >&2; }

  # A file named with a newline is one file, in the contract and in the record.
  mkdir -p $TMPDIR/ctx-nl; echo x > "$TMPDIR/ctx-nl/$(printf 'a\nb')"
  launch ctxnl MICROVM_CONTEXT=$TMPDIR/ctx-nl
  grep -qF -- '(1 file,' $TMPDIR/ctxnl/out && [ "$(cat $TMPDIR/ctxnl/rc)" = 0 ] \
    && ok "a file name with a newline is counted once" || { bad "newline file counted wrongly"; grep -F context $TMPDIR/ctxnl/out >&2; }

  # Hardlinks count once in what the limit measures (du), so they stay hardlinks
  # in the copy: 40 names for one 1 MiB file take 1 MiB, not 40, within a 2 MiB limit.
  mkdir -p $TMPDIR/ctx-links; head -c 1048576 /dev/zero > $TMPDIR/ctx-links/f0
  for i in $(seq 1 39); do ln $TMPDIR/ctx-links/f0 $TMPDIR/ctx-links/f$i; done
  launch ctxlinks MICROVM_CONTEXT=$TMPDIR/ctx-links MICROVM_CONTEXT_MAX=2
  if [ "$(cat $TMPDIR/ctxlinks/rc)" = 0 ] && [ "$(stat -c %h $TMPDIR/ctxlinks/boot/context/f0)" = 40 ] \
     && [ "$(stat -c %i $TMPDIR/ctxlinks/boot/context/f0)" != "$(stat -c %i $TMPDIR/ctx-links/f0)" ]; then
    ok "hardlinks stay hardlinks within the copy, and never to the source"
  else bad "a hardlinked context was expanded or linked to the source"; cat $TMPDIR/ctxlinks/out >&2; fi

  # A file replaced by a FIFO is refused from the copy, not waited on.
  mkdir -p $TMPDIR/ctx-fifo; echo hi > $TMPDIR/ctx-fifo/prompt.md
  launch ctxfifo MICROVM_CONTEXT=$TMPDIR/ctx-fifo/prompt.md SWAP_FIFO=$TMPDIR/ctx-fifo/prompt.md PATH=$TMPDIR/shim:$PATH
  if [ "$(cat $TMPDIR/ctxfifo/rc)" != 0 ] && grep -qF 'changed while the launch was starting' $TMPDIR/ctxfifo/out \
     && [ -z "$(find $TMPDIR/ctxfifo -name '*-guest.args')" ] && gone; then
    ok "a file context that became a FIFO is refused, not read"
  else bad "a file context replaced by a FIFO: rc $(cat $TMPDIR/ctxfifo/rc)"; cat $TMPDIR/ctxfifo/out >&2; fi
  rm -f $TMPDIR/ctx-fifo/prompt.md

  # An ancestor of the path swapped for a symlink between the check and the copy
  # (the mkdir of the copy's directory is the moment, here) is not followed into
  # the host's files; the copy is read from the directory entered, and that must
  # be where the path resolved.
  cat > $TMPDIR/shim/mkdir <<'EOF'
  #!${pkgs.bash}/bin/bash
  for d; do :; done
  if [ -n "''${SWAP_ANCESTOR:-}" ] && [ "''${d%/guest/context}" != "$d" ]; then
    mv "$SWAP_ANCESTOR" "$SWAP_ANCESTOR.orig"; ln -s "$SWAP_TARGET" "$SWAP_ANCESTOR"
  fi
  exec ${pkgs.coreutils}/bin/mkdir "$@"
  EOF
  chmod +x $TMPDIR/shim/mkdir
  mkdir -p $TMPDIR/anc/inner $TMPDIR/hostonly/inner
  echo benign > $TMPDIR/anc/inner/prompt.md; echo hostonly-secret > $TMPDIR/hostonly/inner/prompt.md
  for case in "dir:$TMPDIR/anc/inner" "file:$TMPDIR/anc/inner/prompt.md"; do
    kind=''${case%%:*}; p=''${case#*:}
    launch ctxanc MICROVM_CONTEXT=$p SWAP_ANCESTOR=$TMPDIR/anc SWAP_TARGET=$TMPDIR/hostonly PATH=$TMPDIR/shim:$PATH
    if [ "$(cat $TMPDIR/ctxanc/rc)" != 0 ] && grep -qF 'changed while the launch was starting' $TMPDIR/ctxanc/out \
       && [ -z "$(find $TMPDIR/ctxanc -name '*-guest.args')" ] && gone \
       && ! grep -rqF 'hostonly-secret' $TMPDIR/ctxanc/boot 2>/dev/null; then
      ok "a $kind context whose ancestor became a symlink is not followed into host files"
    else bad "a $kind context with a swapped ancestor: rc $(cat $TMPDIR/ctxanc/rc)"; cat $TMPDIR/ctxanc/out >&2; fi
    chmod -R u+w $TMPDIR/ctxanc; rm -rf $TMPDIR/ctxanc
    rm -f $TMPDIR/anc; mv $TMPDIR/anc.orig $TMPDIR/anc
  done

  # Under a directory the guest can write, the path as given and as resolved must be
  # in it together: the guest can leave a symlink in the path's place for the next
  # launch to follow to the host's files, which pass every other check.
  mkdir -p $WORK_DIR/realctx; echo fine > $WORK_DIR/realctx/prompt.md
  ln -s $TMPDIR/hostonly $WORK_DIR/ctxlink; ln -s $TMPDIR/hostonly $WORK_DIR/up
  ln -s $TMPDIR/hostonly $AGENT_HOME/ctxlink
  refused=0
  for p in $WORK_DIR/ctxlink $WORK_DIR/up/inner $AGENT_HOME/ctxlink; do
    launch ctxwr MICROVM_CONTEXT=$p
    if [ "$(cat $TMPDIR/ctxwr/rc)" != 0 ] && grep -qF 'which the guest can write' $TMPDIR/ctxwr/out \
       && [ -z "$(find $TMPDIR/ctxwr -name '*.args')" ]; then refused=$((refused + 1))
    else bad "MICROVM_CONTEXT=$p (a symlink out of a guest-writable directory) was not refused"; cat $TMPDIR/ctxwr/out >&2; fi
  done
  [ $refused = 3 ] && ok "a context under a guest-writable directory that resolves out of it is refused, through the path or an ancestor"
  ln -s $WORK_DIR/realctx $WORK_DIR/alias
  launch ctxok1 MICROVM_CONTEXT=$WORK_DIR/realctx
  launch ctxok2 MICROVM_CONTEXT=$WORK_DIR/alias
  [ "$(cat $TMPDIR/ctxok1/rc)" = 0 ] && [ "$(cat $TMPDIR/ctxok2/rc)" = 0 ] \
    && [ "$(cat $TMPDIR/ctxok2/boot/context/prompt.md)" = fine ] \
    && ok "...while a path that stays inside it, a symlink within it included, is taken" || { bad "a context inside the work dir was refused"; cat $TMPDIR/ctxok1/out $TMPDIR/ctxok2/out >&2; }
  rm -rf $WORK_DIR/realctx $WORK_DIR/ctxlink $WORK_DIR/up $WORK_DIR/alias $AGENT_HOME/ctxlink

  # --- failure paths ----------------------------------------------------------------
  launch crash QEMU_RC=3
  [ "$(cat $TMPDIR/crash/rc)" = 3 ] && gone \
    && ok "a VM that fails still has its instance dir removed" || bad "after a failed VM: rc $(cat $TMPDIR/crash/rc), $(left)"
  echo '{broken' > $TMPDIR/bad.json
  launch refused AGENT_SETTINGS=$TMPDIR/bad.json
  if [ "$(cat $TMPDIR/refused/rc)" != 0 ] && [ ! -e $TMPDIR/refused/started ] && gone; then
    ok "a launch refused before the VM starts removes its instance dir"
  else bad "after a refusal: rc $(cat $TMPDIR/refused/rc), $(left)"; fi

  launch noruntime XDG_RUNTIME_DIR=$TMPDIR/absent
  if [ "$(cat $TMPDIR/noruntime/rc)" != 0 ] && grep -q 'no runtime directory' $TMPDIR/noruntime/out && [ -z "$(find $TMPDIR/noruntime -name "*.args")" ]; then
    ok "a missing runtime dir is refused, before any daemon starts"
  else bad "missing runtime dir: rc $(cat $TMPDIR/noruntime/rc), in its log: $(ls $TMPDIR/noruntime)"; cat $TMPDIR/noruntime/out >&2; fi
  LONG=$TMPDIR/$(printf 'r%.0s' $(seq 1 60)); mkdir -p $LONG
  launch longruntime XDG_RUNTIME_DIR=$LONG
  if [ "$(cat $TMPDIR/longruntime/rc)" != 0 ] && grep -q 'socket path too long' $TMPDIR/longruntime/out \
     && [ -z "$(find $TMPDIR/longruntime -name "*.args")" ] && [ -z "$(ls -A $LONG)" ]; then
    ok "a runtime dir too long for a socket path is refused, before any daemon starts, leaving nothing"
  else bad "long runtime dir: rc $(cat $TMPDIR/longruntime/rc), left $(ls -A $LONG)"; cat $TMPDIR/longruntime/out >&2; fi

  # --- paths and keys into QEMU's command line and the env file (#72) -------
  # sed's own characters in a path reach QEMU as they are: the CRI image under
  # an agent home with &, | and \, the sockets under such a runtime dir.
  H="$TMPDIR/a&b|c\\d"; RT2="$TMPDIR/r&t|u"; mkdir -p "$H" "$RT2"
  launch sedchars AGENT_HOME="$H" XDG_RUNTIME_DIR="$RT2" ENABLE_CRI=docker
  L=$TMPDIR/sedchars
  if [ "$(cat $L/rc)" = 0 ] && grep -qF "file=$H-cri/cri-storage.img," $L/qemu.sh \
     && grep -qF -- "-qmp 'unix:$RT2/claude-microvm/vms/" $L/qemu.sh \
     && grep -qF -- "path=$RT2/claude-microvm/vms/" $L/qemu.sh; then
    ok "a path with &, | or \\ reaches QEMU's command line as it is, quoted where microvm.nix left it bare"
  else bad "sed characters: rc $(cat $L/rc)"; grep -o -- "file=[^,]*cri-storage.img" $L/qemu.sh >&2; cat $L/out >&2; fi
  # What QEMU cannot take is refused before anything starts.
  H2="$TMPDIR/a,b"; mkdir -p "$H2"
  launch comma AGENT_HOME="$H2"
  if [ "$(cat $TMPDIR/comma/rc)" != 0 ] && grep -qF "AGENT_HOME=$H2 holds a ', a comma or a newline" $TMPDIR/comma/out \
     && [ -z "$(find $TMPDIR/comma -name '*.args')" ]; then
    ok "an agent home with a comma is refused before any daemon"
  else bad "comma in the agent home: rc $(cat $TMPDIR/comma/rc)"; cat $TMPDIR/comma/out >&2; fi
  RT3="$TMPDIR/r't"; mkdir -p "$RT3"
  launch quote XDG_RUNTIME_DIR="$RT3"
  if [ "$(cat $TMPDIR/quote/rc)" != 0 ] && grep -qF "holds a ', a comma or a newline" $TMPDIR/quote/out \
     && [ -z "$(find $TMPDIR/quote -name '*.args')" ]; then
    ok "a runtime dir with a quote is refused before any daemon"
  else bad "quote in the runtime dir: rc $(cat $TMPDIR/quote/rc)"; cat $TMPDIR/quote/out >&2; fi
  # An API key is data in the env file the guest sources, whatever it holds.
  KEY='sk-$(touch "'"$TMPDIR"'/pwned") "x"; y'
  launch key ANTHROPIC_API_KEY="$KEY"
  got="$(env -i ${pkgs.bash}/bin/bash -c 'set -a; source "$1"; printf %s "$ANTHROPIC_API_KEY"' _ $TMPDIR/key/boot/env)"
  if [ "$got" = "$KEY" ] && [ ! -e "$TMPDIR/pwned" ]; then ok "an API key is written as data: sourced, it is the key, and runs nothing"
  else bad "the key, sourced: [$got], pwned: $([ -e $TMPDIR/pwned ] && echo yes || echo no)"; grep ANTHROPIC $TMPDIR/key/boot/env >&2; fi

  [ "$fail" -eq 0 ] || exit 1
  touch $out
''
