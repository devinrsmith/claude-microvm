        set -euo pipefail
        # --- Configuration (#61): config files, origins, the project file's trust ---
        # A setting comes from, later winning:
        #
        #   1. its default (lib/settings.nix, assigned by the settings checks);
        #   2. the user file, ~/.config/agent-vm/config ($XDG_CONFIG_HOME);
        #   3. the project file, .agent-vm.conf at the workspace root;
        #   4. the environment, for a one-off change.
        #
        # The files are KEY=value lines, parsed here and never sourced: a
        # value is the rest of the line, trimmed, with one pair of matching
        # quotes taken off — no escapes, no $ expansion, no command, and a ~
        # only as a leading ~/ in a path. A comma-joined setting may take one
        # entry per line instead. An unknown key is an error, and so is a key
        # the file may not set.
        #
        # The project file lies in the workspace, which the agent writes. So
        # it is read only once trusted: the launcher keeps its last trusted
        # version, and the files it names, in host-only state
        # (~/.local/state/agent-vm/trusted/, $XDG_STATE_HOME), and a new or
        # changed one stops the launch with the file or its diff; --trust (or
        # "y" at the prompt) accepts it. A file it names is used as the
        # trusted copy, never read again from the workspace. Settings that
        # reach host data never come from it at all (lib/settings.nix
        # sources).
        #
        # Runs before anything else: the launch record, the name and the
        # scope already read settings. The launcher then re-runs itself in its
        # scope (10-scope.sh) with these values exported, so that second run
        # takes the origins from _MICROVM_CONFIG instead of reading anything
        # again.

        # Every setting's checks, from lib/settings.nix (run in 10-scope.sh,
        # and by --show-config).
        _settings_checks () {
        @av:settingsChecks@
        }

        @av:configTables@
        _CFG_USER="${XDG_CONFIG_HOME:-$HOME/.config}/agent-vm/config"
        _CFG_STATE="${XDG_STATE_HOME:-$HOME/.local/state}/agent-vm/trusted"
        _CFG_LOCK="${XDG_STATE_HOME:-$HOME/.local/state}/agent-vm/config.lock"
        _CFG_LOCK_WAIT="${_CFG_LOCK_WAIT:-10}" # seconds; the tests shorten it
        declare -A _CFG_ORIGIN=() _CFG_LV=() _CFG_LO=()
        _CFG_USER_USED=""   # the user file, when there is one
        _CFG_PROJECT=""     # the project file, when there is one
        _CFG_PROJECT_SHA="" # the sha256 of what was trusted
        _CFG_TRUSTED=1      # 0: --show-config of a project file not trusted
        _CFG_PROFILE=""     # the profile: a built-in's name, or a file's path
        _cfg_tilde () { case "$1" in "$HOME"/*) printf '~/%s' "${1#"$HOME"/}" ;; *) printf '%s' "$1" ;; esac; }
        # An error: control characters shown as ?, since some of the text is
        # the project's, which the agent wrote. A launch refused here removes
        # an earlier launch record, as one refused later does.
        _CFG_RESET=0
        _cfg_err () {
          local m="$*"
          printf 'error: %s\n' "${m//[[:cntrl:]]/?}" >&2
          if [ "$_CFG_RESET" = 1 ]; then _record_reset; fi
          exit 1
        }
        # --- Launch record (LAUNCH_RECORD): where it may go ---
        # What this launch ran with, as JSON, for whatever drove it — written
        # just before boot, completed at exit; see README "Launch record".
        # An earlier launch's record at the path is removed here: a launch
        # that never boots must not leave the last one's standing for its
        # own. So this runs as early as what it reads is known — once the
        # environment and the user file are in (the project file may set none
        # of it, and its shares lie in WORK_DIR) — and again whenever the
        # config refuses a launch; 10-scope.sh calls it too, which in the
        # scope's second run sets _RECORD. The path is checked before that
        # removal, so a path that is refused loses nothing. Paths are
        # compared canonical (-m: nothing need exist yet), so a symlinked
        # parent is followed to where the file would be.
        #
        # Evidence, so nowhere the guest can write — the work share, this
        # launcher's state, agent home, a writable share — and in a directory
        # only this user can write, so no one else can swap the file or plant
        # one in its place.
        _RECORD="" _RECORD_CHECKED=0
        _record_reset () {
          [ "$_RECORD_CHECKED" = 0 ] || return 0
          _RECORD_CHECKED=1
          if [ -n "${LAUNCH_RECORD:-}" ]; then
            _RECORD="$(realpath -m "$LAUNCH_RECORD")"
            _GUEST_WRITES=("$(realpath -m "${WORK_DIR:-$(pwd)}")" "$(realpath -m "${XDG_DATA_HOME:-$HOME/.local/share}/@av:dataDirName@")")
            if [ -n "${AGENT_HOME:-}" ]; then _GUEST_WRITES+=("$(realpath -m "$AGENT_HOME")"); fi
            for _v in @av:writableShareVars@; do
              if [ -n "${!_v:-}" ]; then _GUEST_WRITES+=("$(realpath -m "${!_v}")"); fi
            done
            for _g in "${_GUEST_WRITES[@]}"; do
              case "$_RECORD" in "${_g%/}"/*)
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
        }

        # How this launcher was started, for the configure step's fresh start
        # (parts/configure.sh): its arguments, and — in the first run, before
        # anything here exports a setting — its environment and directory.
        # The environment is kept in a file removed at once, open on a
        # descriptor that the scope's re-exec inherits, and only the
        # descriptor's number is exported. It holds the API keys, so it is
        # not put in an argument list, which any local user can read in
        # /proc; and not exported as one string, which past 128 KiB would
        # make every later exec fail. Closed after the pause (70-contract.sh),
        # so QEMU does not inherit it; the daemons are units, which do not.
        # Without it, configure is not offered.
        _MICROVM_ARGV0="$0"
        _MICROVM_ARGS=("$@")
        if [ -z "${_MICROVM_SCOPE:-}" ]; then
          unset _MICROVM_ENV0_FD
          if _f="$(umask 077; mktemp 2>/dev/null)"; then
            # No redirection of exec's own here: on an exec without a
            # command, a 2>/dev/null would stay for the rest of the run.
            exec {_MICROVM_ENV0_FD}<>"$_f"
            rm -f -- "$_f"
            export -p >&"$_MICROVM_ENV0_FD"
            _MICROVM_PWD0="$PWD"
            export _MICROVM_ENV0_FD _MICROVM_PWD0
          fi
        elif ! [[ "${_MICROVM_ENV0_FD:-}" =~ ^[0-9]+$ ]] || ! [ -r "/dev/fd/$_MICROVM_ENV0_FD" ]; then
          unset _MICROVM_ENV0_FD
        fi

        # The launcher's own arguments: one-off actions. The agent's go in
        # AGENTS_ARGS.
        _ARG_SHOW=0 _ARG_TRUST=0
        for _a in "$@"; do
          case "$_a" in
            --show-config) _ARG_SHOW=1 ;;
            --trust) _ARG_TRUST=1 ;;
            -h|--help)
              echo "usage: $(basename -- "$0") [--show-config] [--trust]"
              echo "  --show-config  print every setting, its value and where it came from, then exit"
              echo "  --trust        accept the project's .agent-vm.conf as it is now"
              echo "Settings are environment variables and the lines of $(_cfg_tilde "$_CFG_USER") and"
              echo "the project's .agent-vm.conf; see the README's Configuration section."
              exit 0 ;;
            *) _cfg_err "unknown argument '$_a': the launcher takes --show-config and --trust; the agent's arguments go in AGENTS_ARGS" ;;
          esac
        done
        if [ "$_ARG_SHOW" = 0 ]; then _CFG_RESET=1; fi

        # The nearest setting to a mistyped key, for the error.
        _cfg_dist () { # Levenshtein distance of two strings
          local a="$1" b="$2" i j cost
          local -a prev cur
          for ((j = 0; j <= ${#b}; j++)); do prev[j]=$j; done
          for ((i = 1; i <= ${#a}; i++)); do
            cur=("$i")
            for ((j = 1; j <= ${#b}; j++)); do
              if [ "${a:i-1:1}" = "${b:j-1:1}" ]; then cost=0; else cost=1; fi
              cur[j]=$(( prev[j] + 1 < cur[j-1] + 1 ? prev[j] + 1 : cur[j-1] + 1 ))
              if (( prev[j-1] + cost < cur[j] )); then cur[j]=$(( prev[j-1] + cost )); fi
            done
            prev=("${cur[@]}")
          done
          echo "${prev[${#b}]}"
        }
        _cfg_nearest () {
          local u="${1^^}" best="" bd=99 c d
          for c in "${_CFG_NAMES[@]}"; do
            d="$(_cfg_dist "$u" "$c")"
            if [ "$d" -lt "$bd" ]; then bd=$d; best=$c; fi
          done
          if [ -n "$best" ] && [ "$bd" -le $(( ${#u} / 3 + 1 )) ]; then printf '; did you mean %s?' "$best"; fi
        }

        # A file into _CFG_LV (values) and _CFG_LO (origins, label:line). The
        # project layer's values are held to their sources rule here, and its
        # paths resolved inside the project, so what is shown for trust is
        # what will be used.
        # A path in a file: a leading ~/ is the home, a relative path is the
        # file's directory's.
        _cfg_path () { # value dir
          case "$1" in
            "~") printf '%s' "$HOME" ;;
            "~/"*) printf '%s' "$HOME/${1#"~/"}" ;;
            ""|/*) printf '%s' "$1" ;;
            *) printf '%s' "$2/$1" ;;
          esac
        }
        _cfg_profile_name () { # error prefix, name
          case " @av:profileNames@ " in *" $2 "*) ;; *)
            _cfg_err "$1$2 is not a built-in profile (@av:profileNames@); a profile file's path has a /, as in ./$2" ;;
          esac
        }
        _cfg_parse () { # file label layer(user|project|profile) dir(relative paths)
          local f="$1" lab="$2" layer="$3" dir="$4" n=0 line k v e p
          local -a ents
          _CFG_LV=(); _CFG_LO=()
          while IFS= read -r line || [ -n "$line" ]; do
            n=$((n + 1))
            line="${line%$'\r'}"
            line="${line#"${line%%[![:space:]]*}"}"; line="${line%"${line##*[![:space:]]}"}"
            case "$line" in ''|'#'*) continue ;; esac
            if ! [[ "$line" =~ ^([A-Za-z_][A-Za-z0-9_]*)[[:space:]]*=[[:space:]]*(.*)$ ]]; then
              _cfg_err "$lab:$n: not a KEY=value line"
            fi
            k="${BASH_REMATCH[1]}"; v="${BASH_REMATCH[2]}"
            if [ "${#v}" -ge 2 ] && { [[ "$v" == \"*\" ]] || [[ "$v" == \'*\' ]]; }; then
              v="${v:1:${#v}-2}"
            fi
            if [ -z "${_CFG_SRC[$k]+set}" ]; then
              case "$k" in
                SHARE_*) _cfg_err "$lab:$n: $k is not a share this guest declares$(_cfg_nearest "$k")" ;;
                *) _cfg_err "$lab:$n: $k is not a setting$(_cfg_nearest "$k")" ;;
              esac
            fi
            case "${_CFG_KIND[$k]}" in
              guest) _cfg_err "$lab:$n: $k is read in the guest: set it with EXTRA_ENV=$k=…" ;;
              profile)
                # A name is a built-in profile; a path has a /.
                if [ -n "$v" ] && [[ "$v" != */* ]]; then
                  _cfg_profile_name "$lab:$n: " "$v"
                elif [ "$layer" = project ]; then
                  _cfg_err "$lab:$n: PROFILE in the project file names a built-in profile (@av:profileNames@): put a profile's settings in .agent-vm.conf itself"
                else
                  v="$(_cfg_path "$v" "$dir")"
                fi ;;
              path|file) v="$(_cfg_path "$v" "$dir")" ;;
            esac
            if [ "$layer" = profile ]; then
              if [ "$k" = PROFILE ]; then _cfg_err "$lab:$n: a profile may not name another"; fi
              if [ "${_CFG_KIND[$k]}" = secret ]; then
                _cfg_err "$lab:$n: $k holds a secret: set it in $(_cfg_tilde "$_CFG_USER") or the environment, not in a profile"
              fi
              case " $_CFG_NOPROFILE " in *" $k "*)
                _cfg_err "$lab:$n: $k says where this launch runs, not how: a profile may not set it" ;;
              esac
            fi
            if [ "$layer" = project ]; then
              case "${_CFG_SRC[$k]}" in
                not-project)
                  _cfg_err "$lab:$n: $k may not be set in the project file, trusted or not: it reaches the host's data or holds a secret. Set it in $(_cfg_tilde "$_CFG_USER") or the environment" ;;
                project-path)
                  if [ -n "$v" ]; then
                    p="$(realpath -m -- "$v")"
                    case "$p" in
                      "$_CFG_ROOT"|"$_CFG_ROOT"/*) v="$p" ;;
                      *) _cfg_err "$lab:$n: $k in the project file must be a path inside the project ($p is not)" ;;
                    esac
                  fi ;;
                project-literal)
                  IFS=, read -r -a ents <<< "$v"
                  for e in ${ents+"${ents[@]}"}; do
                    read -r e <<< "$e" || true
                    if [ -n "$e" ] && [[ "$e" != *=* ]]; then
                      _cfg_err "$lab:$n: $k in the project file takes NAME=value entries only: a bare $e would forward the host's \$$e"
                    fi
                  done ;;
              esac
            fi
            if [ -n "${_CFG_LV[$k]+set}" ]; then
              if [ "${_CFG_KIND[$k]}" != append ]; then
                _cfg_err "$lab:$n: $k is already set, on line ${_CFG_LO[$k]##*:}"
              fi
              _CFG_LV[$k]="${_CFG_LV[$k]:+${_CFG_LV[$k]},}$v"
              _CFG_LO[$k]="${_CFG_LO[$k]},$n"
            else
              _CFG_LV[$k]="$v"
              _CFG_LO[$k]="$lab:$n"
            fi
          done < "$f"
        }
        # The parsed layer over what is there, unless the environment set it.
        _cfg_apply () {
          local k
          for k in "${!_CFG_LV[@]}"; do
            [ "${_CFG_ORIGIN[$k]:-}" = environment ] && continue
            export "$k=${_CFG_LV[$k]}"
            _CFG_ORIGIN[$k]="${_CFG_LO[$k]}"
          done
        }
        # The profile's layer under what is there: it fills only what no other
        # layer set.
        _cfg_fill () {
          local k
          for k in "${!_CFG_LV[@]}"; do
            [ -n "${_CFG_ORIGIN[$k]:-}" ] && continue
            export "$k=${_CFG_LV[$k]}"
            _CFG_ORIGIN[$k]="${_CFG_LO[$k]}"
          done
        }
        # A file of yours that sets the policy (the user file, a profile file):
        # it and its directory yours and writable by no one else.
        _cfg_private () { # canonical path, label
          if [ "$(find "$1" "$(dirname -- "$1")" -maxdepth 0 -user "$(id -u)" ! -perm /022 | wc -l)" != 2 ]; then
            _cfg_err "$2 and its directory must be yours and writable by no one else"
          fi
        }
        # A copy of a file the project names: a regular file, at most 1 MiB.
        _cfg_copy () { # from to label
          if [ ! -f "$1" ]; then _cfg_err "$3: $(_cfg_tilde "$1") is not a regular file"; fi
          if [ "$(stat -c %s -- "$1")" -gt 1048576 ]; then _cfg_err "$3: $(_cfg_tilde "$1") is over 1 MiB"; fi
          cat -- "$1" > "$2"
        }
        # A command run under the config lock: shared (-s) to read the trust
        # state, exclusive (-x) to write it or to save to a config file
        # (parts/configure.sh). It serialises the launcher's own writers,
        # nothing else: flock is advisory, so an editor or the agent writing
        # a file never waits for it, and the change shows at the next
        # launch, as before. Held for the command only, never across a
        # question, and closed once it returns: the lock is free again
        # before anything starts.
        # 0 or the command's status; 1 if the lock is not had in time.
        _cfg_locked () { # -s|-x, command…
          local _m="$1" _lfd _rc; shift
          ( umask 077; mkdir -p -- "$(dirname -- "$_CFG_LOCK")" ) || return 1
          exec {_lfd}>>"$_CFG_LOCK" || return 1
          if ! @av:util-linux@/bin/flock "$_m" -w "$_CFG_LOCK_WAIT" "$_lfd"; then
            exec {_lfd}>&-
            echo "error: another launch has held $(_cfg_tilde "$_CFG_LOCK") for ${_CFG_LOCK_WAIT}s (a trust or a save); try again" >&2
            return 1
          fi
          "$@"; _rc=$?
          exec {_lfd}>&-
          return "$_rc"
        }

        if [ -n "${_MICROVM_SCOPE:-}" ] && [ -n "${_MICROVM_CONFIG+set}" ]; then
          # The second run, in the scope: everything was read before it.
          while IFS= read -r _l; do
            case "$_l" in
              "") ;;
              @user=*) _CFG_USER_USED="${_l#@user=}" ;;
              @project=*) _CFG_PROJECT="${_l#@project=}" ;;
              @sha=*) _CFG_PROJECT_SHA="${_l#@sha=}" ;;
              @profile=*) _CFG_PROFILE="${_l#@profile=}" ;;
              *) _CFG_ORIGIN[${_l%%=*}]="${_l#*=}" ;;
            esac
          done <<< "$_MICROVM_CONFIG"
        else
          # The environment, first: it wins over every file. An empty
          # variable counts as unset, as it always has.
          for _k in "${_CFG_NAMES[@]}"; do
            if [ -n "${!_k:-}" ]; then _CFG_ORIGIN[$_k]=environment; fi
          done

          # The user file: yours, and writable by no one else (nor its
          # directory), since it sets the policy; readable by no one else
          # too if it holds an API key.
          if [ -e "$_CFG_USER" ] || [ -L "$_CFG_USER" ]; then
            _f="$(realpath -e -- "$_CFG_USER" 2>/dev/null)" || _cfg_err "$(_cfg_tilde "$_CFG_USER") is a link to nothing"
            [ -f "$_f" ] || _cfg_err "$(_cfg_tilde "$_CFG_USER") is not a regular file"
            _cfg_private "$_f" "$(_cfg_tilde "$_CFG_USER")"
            _cfg_parse "$_f" "$(_cfg_tilde "$_CFG_USER")" user "$(dirname -- "$_f")"
            for _k in "${!_CFG_LV[@]}"; do
              if [ "${_CFG_KIND[$_k]}" = secret ] && [ -n "$(find "$_f" -maxdepth 0 -perm /077)" ]; then
                _cfg_err "$(_cfg_tilde "$_CFG_USER") holds $_k, but others can read it: chmod 600 $(_cfg_tilde "$_CFG_USER")"
              fi
            done
            _cfg_apply
            _CFG_USER_USED="$_CFG_USER"
          fi
          if [ "$_CFG_RESET" = 1 ]; then _record_reset; fi

          # The workspace, as the user file and the environment have it. One
          # that does not exist has no project file; 10-scope.sh refuses it,
          # after it has dealt with the launch record.
          _CFG_ROOT="$(realpath -e -- "${WORK_DIR:-$(pwd)}" 2>/dev/null)" || _CFG_ROOT=""

          # The user file and the trust state hold the policy, and the
          # user file may hold keys: neither may lie in a directory a guest
          # gets, read-only or not — when this launch uses them. Checked
          # before the project file, whose trust writes the state; its own
          # shares lie in the project, which is on the list already.
          _guest_dirs=("$(realpath -m -- "${XDG_DATA_HOME:-$HOME/.local/share}/@av:dataDirName@")")
          if [ -n "$_CFG_ROOT" ]; then _guest_dirs+=("$_CFG_ROOT"); fi
          _guest_vars=(AGENT_HOME @av:allShareVars@)
          for _v in "${_guest_vars[@]}"; do
            if [ -n "${!_v:-}" ]; then _guest_dirs+=("$(realpath -m -- "${!_v}")"); fi
          done
          _used=()
          if [ -n "$_CFG_USER_USED" ]; then _used+=("$(realpath -m -- "$_CFG_USER")"); fi
          if [ -n "$_CFG_ROOT" ] && { [ -e "$_CFG_ROOT/.agent-vm.conf" ] || [ -L "$_CFG_ROOT/.agent-vm.conf" ]; }; then _used+=("$(realpath -m -- "$_CFG_STATE")"); fi
          for _p in ${_used+"${_used[@]}"}; do
            for _g in "${_guest_dirs[@]}"; do
              case "$_p" in "$_g"|"${_g%/}"/*)
                _cfg_err "$(_cfg_tilde "$_p") lies in $(_cfg_tilde "$_g"), which this launch shares into the guest" ;;
              esac
            done
          done

          # The project file: read from a snapshot, so what is shown, hashed
          # and used is one and the same.
          _pf="$_CFG_ROOT/.agent-vm.conf"
          if [ -n "$_CFG_ROOT" ] && { [ -e "$_pf" ] || [ -L "$_pf" ]; }; then
            if [ -L "$_pf" ] || [ ! -f "$_pf" ]; then
              _cfg_err "$(_cfg_tilde "$_pf") must be a regular file, not a link"
            fi
            _CFG_PROJECT="$_pf"
            _snap="$(mktemp -d "${XDG_RUNTIME_DIR:-/tmp}/agent-vm-config.XXXXXX")"
            trap 'rm -rf "$_snap"' EXIT
            trap 'rm -rf "$_snap"; exit 130' INT TERM HUP
            _cfg_copy "$_pf" "$_snap/conf" ".agent-vm.conf"
            _cfg_parse "$_snap/conf" ".agent-vm.conf" project "$_CFG_ROOT"
            # What is trusted: the file, and every file it names (an
            # allowlist, a settings file, CA certificates), whose content is
            # policy too.
            mkdir "$_snap/files"
            {
              echo "=== .agent-vm.conf"
              cat "$_snap/conf"; [ -z "$(tail -c1 "$_snap/conf")" ] || echo
              for _k in "${_CFG_NAMES[@]}"; do
                [ -n "${_CFG_LV[$_k]:-}" ] || continue
                case "${_CFG_KIND[$_k]}" in path|file) ;; *) continue ;; esac
                _v="${_CFG_LV[$_k]}"
                if [ -f "$_v" ]; then
                  _cfg_copy "$_v" "$_snap/files/$_k" ".agent-vm.conf: $_k"
                  echo "=== $_k: ${_v#"$_CFG_ROOT"/}"
                  cat "$_snap/files/$_k"; [ -z "$(tail -c1 "$_snap/files/$_k")" ] || echo
                elif [ -d "$_v" ] && [[ " $_CFG_SNAPDIRS " == *" $_k "* ]]; then
                  # A directory of policy (CA certificates): its regular
                  # files, top level only, as the launch reads them.
                  mkdir "$_snap/files/$_k"
                  _n=0
                  while IFS= read -r -d '' _c; do
                    _b="${_c##*/}"
                    case "$_b" in *[[:cntrl:]]*) _cfg_err ".agent-vm.conf: $_k: $(_cfg_tilde "$_v") holds a file whose name has a control character" ;; esac
                    _n=$((_n + 1))
                    [ "$_n" -le 64 ] || _cfg_err ".agent-vm.conf: $_k: $(_cfg_tilde "$_v") holds more than 64 files"
                    _cfg_copy "$_c" "$_snap/files/$_k/$_b" ".agent-vm.conf: $_k"
                    echo "=== $_k: ${_v#"$_CFG_ROOT"/}/$_b"
                    cat "$_snap/files/$_k/$_b"; [ -z "$(tail -c1 "$_snap/files/$_k/$_b")" ] || echo
                  done < <(find "$_v" -mindepth 1 -maxdepth 1 -type f -print0 | LC_ALL=C sort -z)
                fi
              done
            } > "$_snap/bundle"
            _CFG_PROJECT_SHA="$(sha256sum < "$_snap/bundle" | cut -d' ' -f1)"
            _entry="$_CFG_STATE/$(printf '%s' "$_CFG_ROOT" | sha256sum | cut -d' ' -f1)"
            # The copies of the files it names, one directory per trusted
            # version, never changed once written: a launch uses the one for
            # the digest it checked, which another launch's trust (of a newer
            # version, or of this one again) leaves as it is.
            _files="$_entry/files.$_CFG_PROJECT_SHA"
            # Under the shared lock, so the digest and the bundle are one
            # version's: _tstate is trusted (its copies are there, and marked
            # as in use, so a cleanup leaves them), copies (trusted, but the
            # copies are not there: kept the old way, in one files/), or
            # untrusted, the last trusted bundle, if any, in $_snap/last.
            _cfg_trust_read () {
              _tstate=untrusted
              if [ -f "$_entry/sha256" ] && [ "$(cat -- "$_entry/sha256")" = "$_CFG_PROJECT_SHA" ]; then
                if [ -d "$_files" ]; then touch -- "$_files" && _tstate=trusted; else _tstate=copies; fi
              elif [ -f "$_entry/bundle" ]; then
                cp -- "$_entry/bundle" "$_snap/last"
              fi
            }
            # Under the exclusive lock. The digest goes first and comes back
            # last: a trust cut short leaves the file untrusted, not its old
            # digest over a new bundle. Another launch's trust in between
            # (the question is asked without the lock) is replaced by this
            # one; each was accepted, and each launch uses its own copies.
            # The copies of other versions go once no launch has used them
            # for an hour: a launch reads them while it starts, before its
            # pause, and marks them as in use first.
            _cfg_trust_write () {
              ( umask 077
                mkdir -p -- "$_entry" \
                && rm -f -- "$_entry/sha256" \
                && { [ -d "$_files" ] || { rm -rf -- "$_files.tmp" && cp -r -- "$_snap/files" "$_files.tmp" && mv -T -- "$_files.tmp" "$_files"; }; } \
                && touch -- "$_files" \
                && cp -- "$_snap/bundle" "$_entry/bundle.new" && mv -f -- "$_entry/bundle.new" "$_entry/bundle" \
                && printf '%s\n' "$_CFG_ROOT" > "$_entry/path" \
                && printf '%s\n' "$_CFG_PROJECT_SHA" > "$_entry/sha256.new" && mv -f -- "$_entry/sha256.new" "$_entry/sha256" \
                && find "$_entry" -mindepth 1 -maxdepth 1 \( -name files -o -name 'files.*' ! -name "files.$_CFG_PROJECT_SHA" -mmin +60 \) -exec rm -rf -- {} + )
            }
            _cfg_locked -s _cfg_trust_read || _cfg_err "$(_cfg_tilde "$_CFG_STATE"): cannot read the trust state"
            if [ "$_tstate" = copies ]; then
              # Trusted as it is: the copies are made again, from this
              # snapshot, which the digest says is the same.
              _cfg_locked -x _cfg_trust_write || _cfg_err "$(_cfg_tilde "$_entry"): cannot write the trust state"
            elif [ "$_tstate" = untrusted ]; then
              # Shown with cat -v: the agent wrote it, and a control
              # sequence must not hide a line from the one who decides.
              if [ -f "$_snap/last" ]; then
                echo "$(_cfg_tilde "$_pf") changed since you last trusted it:" >&2
                @av:diffutils@/bin/diff -u --label "last trusted" --label "now" "$_snap/last" "$_snap/bundle" | cat -v >&2 || true
              else
                echo "$(_cfg_tilde "$_pf") is new: no launch has used it yet. It reads:" >&2
                cat -v "$_snap/bundle" >&2
              fi
              # Interactive is a terminal and no NO_PAUSE: of the
              # environment or the user file, the project file's own not
              # being read yet.
              if [ "$_ARG_TRUST" = 1 ]; then
                _trust=1
              elif [ "$_ARG_SHOW" = 1 ]; then
                _trust=0; _CFG_TRUSTED=0
              elif [ -t 0 ] && [ -t 2 ] && [ "${NO_PAUSE:-0}" != 1 ]; then
                read -r -p "trust it, and launch? [y/N] " _ans || _ans=""
                case "$_ans" in y|Y|yes) _trust=1 ;; *) _cfg_err "$(_cfg_tilde "$_pf") is not trusted; not starting" ;; esac
              else
                _cfg_err "$(_cfg_tilde "$_pf") is not trusted (new, or changed since it was); not starting. Review it, then run again with --trust"
              fi
              if [ "$_trust" = 1 ]; then
                _cfg_locked -x _cfg_trust_write || _cfg_err "$(_cfg_tilde "$_entry"): cannot write the trust state"
                echo "trusted $(_cfg_tilde "$_pf") (kept in $(_cfg_tilde "$_entry"))" >&2
              fi
            elif [ "$_ARG_TRUST" = 1 ]; then
              echo "$(_cfg_tilde "$_pf") is trusted already" >&2
            fi
            # The files it names are used as trusted: the copies in the
            # trust state, which the guest cannot reach.
            if [ "$_CFG_TRUSTED" = 1 ]; then
              for _k in "${!_CFG_LV[@]}"; do
                if [ -e "$_snap/files/$_k" ]; then _CFG_LV[$_k]="$_files/$_k"; fi
              done
            fi
            _cfg_apply
            rm -rf "$_snap"
            trap - EXIT INT TERM HUP
          elif [ "$_ARG_TRUST" = 1 ]; then
            echo "there is no .agent-vm.conf in ${_CFG_ROOT:-the workspace} to trust" >&2
          fi

          # The profile, named in any layer: its lines fill only what none of
          # them set. A built-in one comes with the launcher; a file of your
          # own is held to the user file's rules.
          if [ -n "${PROFILE:-}" ]; then
            if [[ "$PROFILE" != */* ]]; then
              _cfg_profile_name "PROFILE=" "$PROFILE"
              _CFG_PROFILE="$PROFILE"
              _pf_file="@av:profilesDir@/$PROFILE.conf"
              _pf_label="profile $PROFILE"
            else
              _pf_file="$(realpath -e -- "$PROFILE" 2>/dev/null)" || _cfg_err "PROFILE=$PROFILE: there is no such file"
              [ -f "$_pf_file" ] || _cfg_err "PROFILE=$PROFILE is not a regular file"
              _cfg_private "$_pf_file" "$(_cfg_tilde "$_pf_file")"
              for _g in "${_guest_dirs[@]}"; do
                case "$_pf_file" in "$_g"|"${_g%/}"/*)
                  _cfg_err "$(_cfg_tilde "$_pf_file") lies in $(_cfg_tilde "$_g"), which this launch shares into the guest" ;;
                esac
              done
              _CFG_PROFILE="$_pf_file"
              _pf_label="profile $(_cfg_tilde "$_pf_file")"
            fi
            _cfg_parse "$_pf_file" "$_pf_label" profile "$(dirname -- "$_pf_file")"
            _cfg_fill
          fi

          # EXTRA_ENV is written after the guest's policy state in the env
          # file, so an entry naming one of its keys would override, unseen,
          # what the launcher set.
          if [ -n "${EXTRA_ENV:-}" ]; then
            IFS=, read -r -a _ee <<< "$EXTRA_ENV"
            for _e in ${_ee+"${_ee[@]}"}; do
              read -r _e <<< "$_e" || true
              _e="${_e%%=*}"
              case " $_CFG_RESERVED " in *" $_e "*)
                if [ -n "${_CFG_SRC[$_e]+set}" ]; then
                  _cfg_err "EXTRA_ENV may not set $_e: the launcher writes it as the guest's policy. Set $_e itself"
                fi
                _cfg_err "EXTRA_ENV may not set $_e: the launcher writes it as the guest's policy" ;;
              esac
            done
          fi

          _MICROVM_CONFIG="@user=$_CFG_USER_USED"$'\n'"@project=$_CFG_PROJECT"$'\n'"@sha=$_CFG_PROJECT_SHA"$'\n'"@profile=$_CFG_PROFILE"
          for _k in "${!_CFG_ORIGIN[@]}"; do _MICROVM_CONFIG+=$'\n'"$_k=${_CFG_ORIGIN[$_k]}"; done
          export _MICROVM_CONFIG
        fi

        # --show-config: every setting, its value and where it came from.
        # The settings checks run first (in a subshell: nothing of theirs
        # stays), so values are checked and defaults filled in.
        _cfg_show () {
          local k v o p
          echo "@av:agentName@ configuration — later wins: default < profile < user file < project file < environment"
          if [ -z "$_CFG_PROFILE" ]; then echo "  profile       (none)"
          elif [[ "$_CFG_PROFILE" != */* ]]; then echo "  profile       $_CFG_PROFILE (built in: @av:profilesDir@/$_CFG_PROFILE.conf)"
          else echo "  profile       $(_cfg_tilde "$_CFG_PROFILE")"; fi
          if [ -n "$_CFG_USER_USED" ]; then echo "  user file     $(_cfg_tilde "$_CFG_USER")"
          else echo "  user file     $(_cfg_tilde "$_CFG_USER") (none)"; fi
          if [ -z "$_CFG_PROJECT" ]; then echo "  project file  (none)"
          elif [ "$_CFG_TRUSTED" = 1 ]; then echo "  project file  $(_cfg_tilde "$_CFG_PROJECT") (trusted)"
          else echo "  project file  $(_cfg_tilde "$_CFG_PROJECT") (NOT TRUSTED: a launch stops; --trust accepts it)"; fi
          echo
          printf '  %-26s %-32s %-8s %s\n' SETTING ORIGIN PROJECT VALUE
          for k in "${_CFG_NAMES[@]}"; do
            [ "${_CFG_KIND[$k]}" = guest ] && continue
            v="${!k:-}"
            if [ -z "$v" ]; then v="(unset)"
            elif [ "${_CFG_KIND[$k]}" = secret ]; then v="(set, not shown)"; fi
            o="${_CFG_ORIGIN[$k]:-default}"
            if [ "$_CFG_TRUSTED" = 0 ]; then case "$o" in .agent-vm.conf:*) o="$o (not trusted)" ;; esac; fi
            case "${_CFG_SRC[$k]}" in
              any) p=yes ;; project-path) p=path ;; project-literal) p=literal ;; *) p=no ;;
            esac
            printf '  %-26s %-32s %-8s %s\n' "$k" "$o" "$p" "$v"
          done | tr -d '\000-\010\013-\037\177'
          echo
          echo "  PROJECT: what .agent-vm.conf may set — yes; path: a path inside the project;"
          echo "  literal: NAME=value entries only; no: only the user file or the environment."
        }
        if [ "$_ARG_SHOW" = 1 ]; then
          ( _settings_checks; _cfg_show )
          exit 0
        fi

        # For the session contract: the settings that are not defaults, by
        # where they came from, names only (the rows say what they do).
        _cfg_contract () {
          local k o src out
          local -A by=()
          local -a order=()
          for k in "${_CFG_NAMES[@]}"; do
            o="${_CFG_ORIGIN[$k]:-}"
            [ -n "$o" ] || continue
            src="${o%:*}"
            [ -n "${by[$src]+set}" ] || order+=("$src")
            by[$src]="${by[$src]:+${by[$src]}, }$k"
          done
          for src in ${order+"${order[@]}"}; do
            out="$src"
            [ "$src" = .agent-vm.conf ] && out=".agent-vm.conf (trusted)"
            printf '%s: %s\n' "$out" "${by[$src]}"
          done
        }
        # The origins, as JSON, for the launch record.
        _cfg_origins_json () {
          local k
          for k in "${!_CFG_ORIGIN[@]}"; do printf '%s\t%s\n' "$k" "${_CFG_ORIGIN[$k]}"; done \
            | @av:jq@/bin/jq -Rn '[inputs | split("\t") | {(.[0]): .[1]}] | add // {}'
        }
        # Host variables that look like the agent's settings but stay on the
        # host: the launcher passes the guest only what EXTRA_ENV names.
        _cfg_unforwarded () { # names EXTRA_ENV forwards
          local n out=""
          for n in $(compgen -e); do
            case "$n" in CLAUDE_CODE_*|ANTHROPIC_*|DISABLE_*|GEMINI_*|CODEX_*|OPENAI_*) ;; *) continue ;; esac
            [ -n "${_CFG_SRC[$n]+set}" ] && continue
            case " $1 " in *" $n "*) continue ;; esac
            out="$out $n"
          done
          printf '%s' "${out# }"
        }

