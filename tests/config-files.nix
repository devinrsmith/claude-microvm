# The config files (scripts/launcher/05-config.sh), through the built
# launcher's --show-config, which reads every layer and exits before anything
# starts: the read order, the parser (no code runs, unknown keys, list lines,
# quotes), what the project file may set, the user file's permissions, the
# reserved EXTRA_ENV keys, and the project file's trust — new and changed
# files refused when nobody can be asked, --trust, the named files' content
# (a certificate directory's too) covered by it, one set of copies per
# trusted version, the config lock, and a control sequence shown,
# not obeyed — and an earlier launch record removed when they refuse a launch.
{ pkgs, runner }:

pkgs.runCommand "config-files" { nativeBuildInputs = [ pkgs.diffutils pkgs.util-linux ]; } ''
  R=${runner}/bin/microvm-run
  fail=0
  ok ()  { echo "ok: $1"; }
  bad () { echo "FAIL: $1" >&2; fail=1; }
  # A fresh host: a home, a project; HOME and the project are per case.
  fresh () {
    rm -rf "$TMPDIR/t"; mkdir -p "$TMPDIR/t/home/.config/agent-vm" "$TMPDIR/t/proj" "$TMPDIR/t/run"
    chmod 755 "$TMPDIR/t/home/.config/agent-vm"
    H="$TMPDIR/t/home"; P="$TMPDIR/t/proj"; U="$H/.config/agent-vm/config"
  }
  user () { printf '%s\n' "$@" > "$U"; chmod 644 "$U"; }
  proj () { printf '%s\n' "$@" > "$P/.agent-vm.conf"; }
  # The launcher in the project, stdin not a terminal; extra env first.
  run () { (cd "$P" && env -i PATH="$PATH" HOME="$H" XDG_RUNTIME_DIR="$TMPDIR/t/run" "$@" < /dev/null > "$TMPDIR/out" 2> "$TMPDIR/err"); }
  show () { run "$@" "$R" --show-config; }
  # A setting's row: NAME ORIGIN... VALUE, spaces squeezed.
  row () { grep -E "^  $1 " "$TMPDIR/out" | tr -s ' '; }
  has_row () { # name, wanted row text (after the name)
    if [ "$(row "$1")" = " $1 $2" ]; then ok "$1: $2"; else bad "$1: wanted '$2', got '$(row "$1")' $(cat "$TMPDIR/err")"; fi
  }
  refused () { # wanted message; then the command (show …)
    local want=$1; shift
    if "$@"; then bad "accepted (wanted: $want): $(cat "$TMPDIR/out")"
    elif grep -qF -- "$want" "$TMPDIR/err"; then ok "refused: $want"
    else bad "refused, but not with '$want': $(cat "$TMPDIR/err")"; fi
  }

  # Nothing at all: every setting a default.
  fresh
  if show && grep -q "user file .*(none)" "$TMPDIR/out" && grep -q "project file  (none)" "$TMPDIR/out"; then ok "no files"
  else bad "no files: $(cat "$TMPDIR/out" "$TMPDIR/err")"; fi
  has_row VM_MEM "default yes 8192"

  # The order: user < project < environment.
  fresh
  user "VM_MEM=4096" "EGRESS_POLICY=monitor" "VM_VCPU=2"
  proj "EGRESS_POLICY=enforce" "VM_VCPU=3"
  run "$R" --trust --show-config || bad "--trust: $(cat "$TMPDIR/err")"
  show VM_VCPU=6
  has_row VM_MEM "~/.config/agent-vm/config:1 yes 4096"
  has_row EGRESS_POLICY ".agent-vm.conf:1 yes enforce"
  has_row VM_VCPU "environment yes 6"

  # The parser: data, never code.
  fresh
  user 'AGENTS_ARGS=$(touch '"$TMPDIR"'/pwned) `touch '"$TMPDIR"'/pwned`' 'WORK_CACHE = "never"' "MICROVM_NAME='quoted'" 'EXTRA_ENV=A=1' 'EXTRA_ENV=B=two words' '  # a comment' ""
  show
  if [ ! -e "$TMPDIR/pwned" ] && grep -qF '$(touch' "$TMPDIR/out"; then ok "a value is not run"; else bad "a value ran or changed"; fi
  has_row WORK_CACHE "~/.config/agent-vm/config:2 yes never"
  has_row MICROVM_NAME "~/.config/agent-vm/config:3 yes quoted"
  has_row EXTRA_ENV "~/.config/agent-vm/config:4,5 literal A=1,B=two words"
  user 'touch '"$TMPDIR"'/pwned2'
  refused "config:1: not a KEY=value line" show
  [ ! -e "$TMPDIR/pwned2" ] && ok "a command line is not run" || bad "a command line ran"
  user "VM_MEMORY=1"
  refused "VM_MEMORY is not a setting; did you mean VM_MEM?" show
  user "egress_policy=open"
  refused "egress_policy is not a setting; did you mean EGRESS_POLICY?" show
  user "VM_MEM=1024" "VM_MEM=2048"
  refused "config:2: VM_MEM is already set, on line 1" show
  user "HOST_LOOPBACK_PROBE_IGNORE=1"
  refused "HOST_LOOPBACK_PROBE_IGNORE is read in the guest: set it with EXTRA_ENV=HOST_LOOPBACK_PROBE_IGNORE=" show
  # A relative path in the user file is the user file's directory's.
  user "AGENT_SETTINGS=settings.json"
  show
  has_row AGENT_SETTINGS "~/.config/agent-vm/config:1 path $H/.config/agent-vm/settings.json"

  # The user file's permissions, and secrets in it.
  fresh
  user "ANTHROPIC_API_KEY=sk-test"
  refused "holds ANTHROPIC_API_KEY, but others can read it: chmod 600" show
  chmod 600 "$U"
  show
  has_row ANTHROPIC_API_KEY "~/.config/agent-vm/config:1 no (set, not shown)"
  grep -q sk-test "$TMPDIR/out" "$TMPDIR/err" && bad "the key was printed" || ok "the key is not printed"
  user "VM_MEM=4096"; chmod 664 "$U"
  refused "and its directory must be yours and writable by no one else" show
  chmod 644 "$U"; chmod 775 "$H/.config/agent-vm"
  refused "and its directory must be yours and writable by no one else" show

  # What the project file may set.
  for line in "ANTHROPIC_API_KEY=x" "HOST_LOOPBACK=1" "EGRESS_ENDPOINTS=eps.json" "LAUNCH_RECORD=r.json" "WORK_DIR=/"; do
    fresh; proj "$line"
    refused "''${line%%=*} may not be set in the project file, trusted or not" show
  done
  fresh; echo x > "$TMPDIR/t/outside.txt"; ln -s "$TMPDIR/t/outside.txt" "$P/link.txt"
  for v in ../outside.txt "$TMPDIR/t/outside.txt" "~/x" link.txt; do
    proj "EGRESS_ALLOWLIST=$v"
    refused "EGRESS_ALLOWLIST in the project file must be a path inside the project" show
  done
  proj "EXTRA_ENV=FOO=1,HOME"
  refused "takes NAME=value entries only: a bare HOME would forward the host's" show
  fresh; ln -s "$TMPDIR/t/outside.txt" "$P/.agent-vm.conf"
  refused ".agent-vm.conf must be a regular file, not a link" show

  # EXTRA_ENV may not set the guest's policy keys, from any layer.
  fresh
  refused "EXTRA_ENV may not set WORKSPACE_GUARD: the launcher writes it as the guest's policy. Set WORKSPACE_GUARD itself" show EXTRA_ENV=FOO=1,WORKSPACE_GUARD=0
  user "EXTRA_ENV=EGRESS_SEAL_PROBE=x"
  refused "EXTRA_ENV may not set EGRESS_SEAL_PROBE" show

  # The user file and the trust state may not lie in what the guest gets.
  fresh; mkdir -p "$P/cfg/agent-vm"; chmod 755 "$P/cfg/agent-vm"; echo "VM_MEM=4096" > "$P/cfg/agent-vm/config"
  refused "lies in" show XDG_CONFIG_HOME="$P/cfg"
  fresh
  proj "VM_MEM=4096"
  refused "lies in" run XDG_STATE_HOME="$P/state" "$R" --trust --show-config
  [ ! -e "$P/state" ] && ok "no trust state written there" || bad "trust state written in the project"

  # Trust: a new file stops a launch nobody can be asked about.
  fresh
  proj "EGRESS_POLICY=enforce" "EGRESS_ALLOWLIST=allow.txt"
  echo example.org > "$P/allow.txt"
  refused ".agent-vm.conf is not trusted (new, or changed since it was); not starting" run "$R"
  grep -qF "example.org" "$TMPDIR/err" && ok "a new file is shown with the files it names" || bad "the new file was not shown: $(cat "$TMPDIR/err")"
  show
  has_row EGRESS_POLICY ".agent-vm.conf:1 (not trusted) yes enforce"
  if run "$R" --trust --show-config && grep -q "^trusted " "$TMPDIR/err"; then ok "--trust records it"; else bad "--trust: $(cat "$TMPDIR/err")"; fi
  show
  grep -q "project file .*(trusted)" "$TMPDIR/out" && ok "trusted, then" || bad "not trusted after --trust: $(cat "$TMPDIR/out")"
  # A named file is used as the trusted copy, from the trust state.
  _al="$(row EGRESS_ALLOWLIST | awk '{print $NF}')"
  case "$_al" in "$H/.local/state/agent-vm/trusted/"*/files.*/EGRESS_ALLOWLIST) ok "the allowlist is the trusted copy" ;; *) bad "the allowlist is $_al" ;; esac
  [ "$(cat "$_al")" = example.org ] && ok "the copy holds what was trusted" || bad "the copy holds $(cat "$_al")"
  # A change to a named file alone is a change: shown as a diff, refused.
  echo evil.example >> "$P/allow.txt"
  refused "not trusted (new, or changed since it was)" run "$R"
  grep -q "^+evil.example" "$TMPDIR/err" && ok "the change is shown as a diff" || bad "no diff: $(cat "$TMPDIR/err")"
  # Each trusted version keeps copies of its own, never changed: a launch
  # that checked the first still reads the first after the second is
  # trusted. Copies no launch has used for an hour go at the next trust;
  # the old layout (one files/ for every version) is made over, unasked.
  _e="$(dirname "$(dirname "$_al")")"
  run "$R" --trust --show-config || bad "--trust: $(cat "$TMPDIR/err")"
  _al2="$(row EGRESS_ALLOWLIST | awk '{print $NF}')"
  [ "$_al2" != "$_al" ] && [ "$(cat "$_al")" = example.org ] && [ "$(tail -n1 "$_al2")" = evil.example ] \
    && ok "a new version's copies, the old ones as they were" || bad "copies: $_al ($(cat "$_al")), $_al2"
  touch -d '2 hours ago' "$(dirname "$_al")"
  echo more.example >> "$P/allow.txt"
  run "$R" --trust --show-config || bad "--trust: $(cat "$TMPDIR/err")"
  [ ! -e "$_al" ] && [ -e "$_al2" ] && ok "copies unused for an hour go, recent ones stay" || bad "after the next trust: $(ls "$_e")"
  _al3="$(row EGRESS_ALLOWLIST | awk '{print $NF}')"
  mv "$(dirname "$_al3")" "$_e/files"
  show
  _al4="$(row EGRESS_ALLOWLIST | awk '{print $NF}')"
  if [ "$_al4" = "$_al3" ] && [ "$(tail -n1 "$_al4")" = more.example ] && [ ! -e "$_e/files" ] && grep -q "project file .*(trusted)" "$TMPDIR/out"; then
    ok "the old layout: trusted still, its copies made over"
  else bad "the old layout: $_al4; $(ls "$_e"); $(cat "$TMPDIR/err")"; fi
  # The trust check takes the config lock: another launch's trust or save
  # holding it makes this one wait, then give up.
  exec {_held}>>"$H/.local/state/agent-vm/config.lock"; flock -x "$_held"
  refused "another launch has held ~/.local/state/agent-vm/config.lock for 1s" show _CFG_LOCK_WAIT=1
  exec {_held}>&-
  show && ok "the lock free again: the check goes on" || bad "after the lock: $(cat "$TMPDIR/err")"
  # NO_PAUSE=1 on a terminal is automation too; covered by the same branch.
  # A control sequence in the file is shown, not sent to the terminal.
  printf '# \033[2Khidden\nEGRESS_POLICY=enforce\n' > "$P/.agent-vm.conf"
  refused "not trusted" run "$R"
  if grep -qF '^[[2Khidden' "$TMPDIR/err" && ! grep -q $'\033' "$TMPDIR/err"; then ok "a control sequence is shown as text"; else bad "a control sequence reached the terminal"; fi

  # A directory of CA certificates: its files are trusted with it, and used
  # as the trusted copies.
  fresh
  proj "EXTRA_CA_CERTS=certs"
  mkdir "$P/certs"; echo "PEM-ONE" > "$P/certs/a.pem"
  refused "not trusted" run "$R"
  grep -qF "=== EXTRA_CA_CERTS: certs/a.pem" "$TMPDIR/err" && grep -qF PEM-ONE "$TMPDIR/err" \
    && ok "a certificate directory is shown with its files" || bad "the certificates were not shown: $(cat "$TMPDIR/err")"
  run "$R" --trust --show-config || bad "--trust: $(cat "$TMPDIR/err")"
  _ca="$(row EXTRA_CA_CERTS | awk '{print $NF}')"
  case "$_ca" in "$H/.local/state/agent-vm/trusted/"*/files.*/EXTRA_CA_CERTS) ok "the certificates are the trusted copies" ;; *) bad "EXTRA_CA_CERTS is $_ca" ;; esac
  [ "$(cat "$_ca/a.pem")" = PEM-ONE ] && ok "the copy holds what was trusted" || bad "the copy holds $(cat "$_ca/a.pem")"
  echo "PEM-TWO" > "$P/certs/b.pem"
  refused "not trusted (new, or changed since it was)" run "$R"
  grep -q "^+PEM-TWO" "$TMPDIR/err" && ok "a new certificate is a change" || bad "no diff: $(cat "$TMPDIR/err")"

  # A control sequence in a refusal is shown as text, too.
  fresh
  printf 'EXTRA_ENV=\033[2Kx\n' > "$P/.agent-vm.conf"
  refused "takes NAME=value entries only" show
  ! grep -q $'\033' "$TMPDIR/err" && ok "no control sequence in the error" || bad "a control sequence reached the terminal"

  # A launch the config refuses removes an earlier launch record;
  # --show-config leaves it.
  fresh; mkdir -m 700 "$TMPDIR/t/rec"; echo '{"old":1}' > "$TMPDIR/t/rec/r.json"
  proj "VM_MEM=4096"
  show LAUNCH_RECORD="$TMPDIR/t/rec/r.json"
  [ -e "$TMPDIR/t/rec/r.json" ] && ok "--show-config keeps the record" || bad "--show-config removed the record"
  refused "not trusted" run LAUNCH_RECORD="$TMPDIR/t/rec/r.json" "$R"
  [ ! -e "$TMPDIR/t/rec/r.json" ] && ok "a refused launch leaves no record" || bad "the earlier record is still there"
  echo '{"old":1}' > "$TMPDIR/t/rec/r.json"
  user "LAUNCH_RECORD=$TMPDIR/t/rec/r.json" "VM_MEMORY=1"
  refused "VM_MEMORY is not a setting" run "$R"
  [ -e "$TMPDIR/t/rec/r.json" ] && ok "a broken user file: its record is not known yet" || bad "a record named by a broken user file was removed"

  # Profiles: under every other layer, named in any of them.
  PD=${runner.profiles}
  line () { grep -n "^$1=" "$PD/$2.conf" | cut -d: -f1; }
  fresh
  show PROFILE=develop
  grep -q "^  profile       develop (built in: $PD/develop.conf)" "$TMPDIR/out" && ok "the profile is named" || bad "no profile line: $(cat "$TMPDIR/out")"
  has_row EGRESS_POLICY "profile develop:$(line EGRESS_POLICY develop) yes enforce"
  has_row PROFILE "environment yes develop"
  user "PROFILE=develop" "EGRESS_POLICY=shadow"
  show
  has_row EGRESS_POLICY "~/.config/agent-vm/config:2 yes shadow"
  has_row API_BUDGET_REQUESTS "profile develop:$(line API_BUDGET_REQUESTS develop) yes 3000"
  # The project file names a built-in one; its settings fill under the
  # project's own, and the environment's choice wins over both.
  proj "PROFILE=audit" "VM_TIMEOUT=1h"
  run "$R" --trust --show-config || bad "--trust: $(cat "$TMPDIR/err")"
  has_row WORKSPACE_MODE "profile audit:$(line WORKSPACE_MODE audit) yes ephemeral"
  has_row VM_TIMEOUT ".agent-vm.conf:2 yes 1h"
  show PROFILE=develop
  has_row WORKSPACE_MODE "default yes passthrough"
  proj "PROFILE=./mine.conf"
  refused "PROFILE in the project file names a built-in profile (audit develop)" show
  # A profile file of your own: the user file's rules, and no more.
  fresh
  printf '%s\n' "# mine" "VM_MEM=4096" "EXTRA_ENV=A=1" > "$H/.config/agent-vm/mine.conf"
  user "PROFILE=~/.config/agent-vm/mine.conf"
  show
  has_row VM_MEM "profile ~/.config/agent-vm/mine.conf:2 yes 4096"
  grep -q "^  profile       ~/.config/agent-vm/mine.conf$" "$TMPDIR/out" && ok "a profile file is named" || bad "no profile line: $(cat "$TMPDIR/out")"
  chmod 666 "$H/.config/agent-vm/mine.conf"
  refused "mine.conf and its directory must be yours and writable by no one else" show
  chmod 644 "$H/.config/agent-vm/mine.conf"
  for l in "WORK_DIR=/tmp" "AGENT_HOME=/tmp" "LAUNCH_RECORD=/tmp/r.json"; do
    echo "$l" >> "$H/.config/agent-vm/mine.conf"
    refused "''${l%%=*} says where this launch runs, not how: a profile may not set it" show
    sed -i '$d' "$H/.config/agent-vm/mine.conf"
  done
  echo "ANTHROPIC_API_KEY=sk-x" >> "$H/.config/agent-vm/mine.conf"
  refused "ANTHROPIC_API_KEY holds a secret: set it in ~/.config/agent-vm/config or the environment, not in a profile" show
  sed -i '$d' "$H/.config/agent-vm/mine.conf"
  echo "PROFILE=develop" >> "$H/.config/agent-vm/mine.conf"
  refused "a profile may not name another" show
  fresh
  refused "nope is not a built-in profile (audit develop)" show PROFILE=nope
  user "PROFILE=nope"
  refused "config:1: nope is not a built-in profile" show
  fresh; echo "VM_MEM=4096" > "$P/p.conf"
  refused "lies in" show PROFILE="$P/p.conf"

  # The launcher's own arguments.
  fresh
  refused "unknown argument '-p'" run "$R" -p hi

  [ "$fail" = 0 ] && touch $out
''
