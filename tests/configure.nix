# The configure step at the pause (scripts/launcher/parts/configure.sh), on its
# own: the runner's passthru.parts.configure, sourced with gum replaced by a
# script of answers. Covers the edits to a config file (a line replaced in
# place, comments kept, an empty value removing it, a new file owner-only),
# the menu's ways out (a file, this launch only, nothing, a value refused),
# the config lock around a save, and the fresh start, which restores the
# environment the launcher began with.
{ pkgs, runner }:

pkgs.runCommand "configure" { } ''
  set -u
  fail=0
  ok ()  { echo "ok: $1"; }
  bad () { echo "FAIL: $1" >&2; fail=1; }

  # What 05-config.sh would have set.
  _cfg_tilde () { case "$1" in "$HOME"/*) printf '~/%s' "''${1#"$HOME"/}" ;; *) printf '%s' "$1" ;; esac; }
  declare -A _CFG_ORIGIN=()
  export HOME="$TMPDIR/home"; mkdir -p "$HOME"
  _CFG_USER="$HOME/.config/agent-vm/config"
  _CFG_ROOT="$TMPDIR/proj"; mkdir -p "$_CFG_ROOT"
  source ${runner.parts.configure}
  # The config lock, as the launcher has it.
  _CFG_LOCK="$TMPDIR/state/agent-vm/config.lock"; _CFG_LOCK_WAIT=1
  eval "$(sed -n '/^ *_cfg_locked () {/,/^        }$/p' ${runner}/bin/microvm-run)"
  declare -F _cfg_locked > /dev/null && ok "the lock helper, from the launcher" || bad "no _cfg_locked in the launcher"

  # gum, scripted: each call takes the next answer (counted in a file, as
  # each runs in a subshell); for choose, the first option that starts
  # with it.
  ANSWERS=()
  answers () { ANSWERS=("$@"); echo 0 > "$TMPDIR/gum-at"; }
  _ui_gum () {
    local cmd="$1" a i; shift
    i="$(cat "$TMPDIR/gum-at")"
    [ "$i" -lt "''${#ANSWERS[@]}" ] || { echo "gum: out of answers" >&2; return 1; }
    a="''${ANSWERS[$i]}"; echo $((i + 1)) > "$TMPDIR/gum-at"
    if [ "$cmd" = input ]; then printf '%s\n' "$a"; return 0; fi
    while [ "$#" -gt 0 ]; do
      case "$1" in --header) shift 2; continue ;; esac
      case "$1" in "$a"*) printf '%s\n' "$1"; return 0 ;; esac
      shift
    done
    echo "gum: no option for '$a'" >&2; return 1
  }

  # The menu offers this flavor's settings, the profiles among the choices.
  case " ''${_UI_NAMES[*]} " in *" PROFILE "*) ok "the menu offers PROFILE" ;; *) bad "no PROFILE in: ''${_UI_NAMES[*]}" ;; esac
  [ "''${_UI_CHOICES[PROFILE]}" = "audit develop" ] && ok "the built-in profiles are the choices" || bad "PROFILE choices: ''${_UI_CHOICES[PROFILE]}"

  # A line replaced where it was, a second one for the key dropped,
  # comments and the mode kept; a new key at the end; empty removes.
  f="$TMPDIR/conf"
  printf '%s\n' "# mine" "  VM_MEM = 1  " "VM_MEMORY_X=2" "# keep" "VM_MEM=3" > "$f"; chmod 640 "$f"
  _cfg_save "$f" VM_MEM 4096
  [ "$(cat "$f")" = "$(printf '%s\n' "# mine" "VM_MEM=4096" "VM_MEMORY_X=2" "# keep")" ] && ok "a line replaced in place" || bad "after the save: $(cat "$f")"
  [ "$(stat -c %a "$f")" = 640 ] && ok "the mode kept" || bad "mode $(stat -c %a "$f")"
  _cfg_save "$f" VM_VCPU 2
  [ "$(tail -n1 "$f")" = VM_VCPU=2 ] && ok "a new key at the end" || bad "no new key: $(cat "$f")"
  _cfg_save "$f" VM_MEM ""
  ! grep -q '^VM_MEM=' "$f" && ok "an empty value removes the line" || bad "still there: $(cat "$f")"
  _cfg_save "$TMPDIR/new/dir/conf" VM_MEM 1024
  [ "$(stat -c %a "$TMPDIR/new/dir/conf")" = 600 ] && [ "$(cat "$TMPDIR/new/dir/conf")" = VM_MEM=1024 ] && ok "a new file, owner-only" || bad "new file: $(stat -c %a "$TMPDIR/new/dir/conf")"
  _cfg_save "$TMPDIR/none" VM_MEM ""
  [ ! -e "$TMPDIR/none" ] && ok "nothing to save, no file" || bad "an empty file was made"
  # A rewrite that fails leaves the file as it was, and no temporary file.
  printf '%s\n' "# as it was" VM_MEM=1 > "$TMPDIR/ro"; chmod 200 "$TMPDIR/ro"
  if _cfg_save "$TMPDIR/ro" VM_MEM 2 2>/dev/null; then bad "a failed rewrite reported saved"; fi
  chmod 600 "$TMPDIR/ro"
  [ "$(cat "$TMPDIR/ro")" = "$(printf '%s\n' "# as it was" VM_MEM=1)" ] && [ -z "$(ls "$TMPDIR" | grep '^ro\.')" ] \
    && ok "a failed rewrite: the file as it was, no temporary file" || bad "after a failed rewrite: $(cat "$TMPDIR/ro"); $(ls "$TMPDIR")"

  # To the user file.
  answers EGRESS_POLICY enforce done "save to ~/.config"
  if _configure 2> "$TMPDIR/err"; then ok "a change: start over"; else bad "_configure: $(cat "$TMPDIR/err")"; fi
  [ "$(cat "$_CFG_USER")" = EGRESS_POLICY=enforce ] && ok "saved to the user file" || bad "the user file: $(cat "$_CFG_USER" 2>&1)"
  [ "''${#_UI_ENV[@]}" = 0 ] && ok "nothing for this launch only" || bad "_UI_ENV: ''${_UI_ENV[*]}"
  # To the project file, with the environment's value winning: said so.
  _CFG_ORIGIN[PROFILE]=environment
  answers PROFILE audit done "save to $_CFG_ROOT"
  _configure 2> "$TMPDIR/err" || bad "_configure: $(cat "$TMPDIR/err")"
  [ "$(cat "$_CFG_ROOT/.agent-vm.conf")" = PROFILE=audit ] && ok "saved to the project file" || bad "the project file: $(cat "$_CFG_ROOT/.agent-vm.conf" 2>&1)"
  grep -q "the environment sets PROFILE, which wins over the files" "$TMPDIR/err" && ok "the environment's value is named" || bad "no note: $(cat "$TMPDIR/err")"
  # This launch only; a value refused goes back to the menu.
  answers VM_MEM lots VM_MEM 4096 VM_TIMEOUT 2h done "this launch"
  _configure 2> "$TMPDIR/err" || bad "_configure: $(cat "$TMPDIR/err")"
  [ "''${_UI_ENV[*]}" = "VM_MEM=4096 VM_TIMEOUT=2h" ] && ok "this launch only: as environment" || bad "_UI_ENV: ''${_UI_ENV[*]}"
  grep -q "VM_MEM takes a whole number" "$TMPDIR/err" && ok "a bad number is refused" || bad "no refusal: $(cat "$TMPDIR/err")"
  # A save that fails: nothing saved, back to the pause; the first saved
  # and the second not, start over to show it.
  mkdir "$TMPDIR/locked"; chmod 500 "$TMPDIR/locked"
  _CFG_USER="$TMPDIR/locked/config"
  answers VM_MEM 4096 done "save to"
  if _configure 2> "$TMPDIR/err"; then bad "a failed save, yet a start over"; else ok "a failed save: back to the pause"; fi
  grep -q "cannot save VM_MEM to $TMPDIR/locked/config; it is as it was" "$TMPDIR/err" && ok "the failed save is named" || bad "no error: $(cat "$TMPDIR/err")"
  _CFG_USER="$HOME/.config/agent-vm/config"
  eval "$(declare -f _cfg_save | sed '1s/_cfg_save/_cfg_save_real/')"
  _cfg_save () { [ "$2" != VM_VCPU ] || return 1; _cfg_save_real "$@"; }
  answers VM_MEM 2048 VM_VCPU 4 done "save to ~/.config"
  if _configure 2> "$TMPDIR/err"; then ok "a save that fails after one that did not: start over"; else bad "partial save: back to the pause"; fi
  grep -q "saved before it: VM_MEM" "$TMPDIR/err" && grep -q '^VM_MEM=2048$' "$_CFG_USER" && ! grep -q VM_VCPU "$_CFG_USER" \
    && ok "...which says what was saved" || bad "partial save: $(cat "$TMPDIR/err"); $(cat "$_CFG_USER")"
  eval "$(declare -f _cfg_save_real | sed '1s/_cfg_save_real/_cfg_save/')"
  # The config lock: a save waits for another launch's trust or save, and
  # gives up, saving nothing, when it is not had in time.
  mkdir -p "$(dirname "$_CFG_LOCK")"; exec {_held}>>"$_CFG_LOCK"; ${pkgs.util-linux}/bin/flock -x "$_held"
  cp "$_CFG_USER" "$TMPDIR/before"
  answers VM_MEM 1024 done "save to ~/.config"
  if _configure 2> "$TMPDIR/err"; then bad "a save with the lock held elsewhere, yet a start over"; else ok "the lock held elsewhere: back to the pause"; fi
  grep -q "another launch has held .*config.lock for 1s" "$TMPDIR/err" && cmp -s "$_CFG_USER" "$TMPDIR/before" \
    && ok "...said so, and nothing saved" || bad "with the lock held: $(cat "$TMPDIR/err"); $(cat "$_CFG_USER")"
  ( exec {_held}>&-; _CFG_LOCK_WAIT=10; _cfg_locked -x _cfg_save "$_CFG_USER" VM_VCPU 6 ) & _waiting=$!
  sleep 1
  ! grep -q '^VM_VCPU=6$' "$_CFG_USER" && ok "a save waits while the lock is held" || bad "saved with the lock held elsewhere"
  exec {_held}>&-
  wait "$_waiting" && grep -q '^VM_VCPU=6$' "$_CFG_USER" && ok "...and saves once it is free" || bad "after the lock was freed: $(cat "$_CFG_USER")"
  # Nothing changed, or cancelled: back to the pause.
  answers done
  if _configure 2>/dev/null; then bad "nothing changed, yet a start over"; else ok "nothing changed: back to the pause"; fi
  answers VM_VCPU 8 done cancel
  if _configure 2>/dev/null; then bad "cancelled, yet a start over"; else ok "cancelled: back to the pause"; fi

  # The fresh start: the first environment, directory and arguments, plus
  # this launch's values; nothing of what the run set since.
  cat > "$TMPDIR/launcher" <<'EOF'
  #!${pkgs.bash}/bin/bash
  echo "pwd=$PWD args=$* FIRST=''${FIRST:-} LATER=''${LATER:-} VM_MEM=''${VM_MEM:-}"
  EOF
  chmod +x "$TMPDIR/launcher"
  mkdir "$TMPDIR/start"
  # As 05-config.sh keeps it: in a removed file, open on a descriptor.
  (cd "$TMPDIR/start" && env -i PATH="$PATH" FIRST='a b' SECRET_KEY=s3cr3t-value ${pkgs.bash}/bin/bash -c 'export -p') > "$TMPDIR/env0"
  exec {_MICROVM_ENV0_FD}<"$TMPDIR/env0"; rm "$TMPDIR/env0"
  _MICROVM_PWD0="$TMPDIR/start"
  _MICROVM_ARGV0="$TMPDIR/launcher"
  _MICROVM_ARGS=(--trust "x y")
  got="$(export LATER=set; _relaunch VM_MEM=4096)"
  [ "$got" = "pwd=$TMPDIR/start args=--trust x y FIRST=a b LATER= VM_MEM=4096" ] && ok "a fresh start, as first started" || bad "relaunched: $got"
  # The start's environment is never an argument: every exec on the way,
  # traced, has none of it in its argument list.
  ${pkgs.strace}/bin/strace -f -qq -s 65536 -e trace=execve -o "$TMPDIR/trace" \
    ${pkgs.bash}/bin/bash -c "$(declare -f _relaunch); $(declare -p _MICROVM_ENV0_FD _MICROVM_PWD0 _MICROVM_ARGV0 _MICROVM_ARGS); _relaunch VM_MEM=4096" > /dev/null
  grep -q execve "$TMPDIR/trace" && ! grep -q s3cr3t-value "$TMPDIR/trace" \
    && ok "the start's environment is in no exec's arguments" || bad "in an exec's arguments: $(grep s3cr3t "$TMPDIR/trace" | head -c 300)"
  exec {_MICROVM_ENV0_FD}<&-

  [ "$fail" = 0 ] && touch $out
''
