        # --- Configure at the pause (#61, part 5) ---
        # "c" at the pause: a menu of the settings a launch is usually
        # adjusted by, each with its help, then where the changes go — this
        # launch only, the user file, or the project file. It writes nothing
        # but those plain files' KEY=value lines, so the files work without
        # it. The launch then starts over (_relaunch) and reads everything
        # again: the session contract shows the new settings, and a changed
        # project file is shown for trust, as any change to it is.
        @av:configureTables@
        _ui_gum () { @av:gum@/bin/gum "$@"; }
        _UI_ENV=()
        # A setting's line: its value in this launch, where that came from.
        _ui_label () { # name, the change if any
          local k="$1" v="${!1:-}"
          printf '%-20s %-16s %s' "$k" "${v:-(unset)}" "${_CFG_ORIGIN[$k]:-default}"
          if [ -n "${2+set}" ]; then printf '  → %s' "${2:-(as the files have it)}"; fi
        }
        # A new value for one setting; empty is "as the files have it".
        _ui_value () { # name
          local k="$1" v
          local -a opts
          if [ -n "${_UI_CHOICES[$k]}" ]; then
            read -r -a opts <<< "${_UI_CHOICES[$k]}"
            v="$(_ui_gum choose --header "$k: ${_UI_HELP[$k]}" "${opts[@]}" "(as the files have it)")" || return 1
            [ "$v" = "(as the files have it)" ] && v=""
          else
            v="$(_ui_gum input --header "$k: ${_UI_HELP[$k]}" --value "${!k:-}" --placeholder "empty: as the files have it")" || return 1
            v="${v#"${v%%[![:space:]]*}"}"; v="${v%"${v##*[![:space:]]}"}"
            case "${_UI_TYPE[$k]}" in
              int) [[ -z "$v" || "$v" =~ ^[0-9]{1,18}$ ]] || { echo "$k takes a whole number" >&2; return 1; } ;;
              duration) [[ -z "$v" || "$v" =~ ^[0-9]{1,9}[smh]?$ ]] || { echo "$k takes seconds, or a number with s, m or h" >&2; return 1; } ;;
            esac
          fi
          printf '%s' "$v"
        }
        # One setting's line in a config file: the first line for the key
        # replaced, any others for it dropped, every other line kept; a new
        # key at the end, an empty value removes it. Replaced whole, with
        # the file's mode (600 for a new one).
        # 0 saved; 1 not, the file as it was. The new file is put in place
        # only once it is whole: a write that fails (a full disk, say) is
        # thrown away.
        _cfg_save () { # file, name, value
          local f="$1" tmp
          ( umask 077; mkdir -p -- "$(dirname -- "$f")" ) || return 1
          tmp="$(mktemp "$f.XXXXXX")" || return 1
          if [ -f "$f" ]; then
            chmod --reference="$f" -- "$tmp" \
            && K="$2" L="$2=$3" @av:gawk@/bin/awk '
              { line = $0; sub(/^[[:space:]]+/, "", line) }
              index(line, ENVIRON["K"]) == 1 && substr(line, length(ENVIRON["K"]) + 1) ~ /^[[:space:]]*=/ {
                if (!done && ENVIRON["L"] !~ /=$/) print ENVIRON["L"]
                done = 1; next
              }
              { print }
              END { if (!done && ENVIRON["L"] !~ /=$/) print ENVIRON["L"] }' "$f" > "$tmp" \
            || { rm -f -- "$tmp"; return 1; }
          elif [ -n "$3" ]; then
            printf '%s=%s\n' "$2" "$3" > "$tmp" || { rm -f -- "$tmp"; return 1; }
          else
            rm -f -- "$tmp"; return 0
          fi
          mv -f -- "$tmp" "$f" || { rm -f -- "$tmp"; return 1; }
        }
        # _configure's changes saved to a file, from its order, ch, saved and
        # env_wins. A save that fails stops there. What was saved before it
        # is in the file, so the launch still starts over, to show it.
        # 0 all saved; 2 some; 1 none.
        _cfg_save_each () { # file
          local k
          for k in "${order[@]}"; do
            if ! _cfg_save "$1" "$k" "${ch[$k]}"; then
              echo "error: cannot save $k to $(_cfg_tilde "$1"); it is as it was" >&2
              if [ "${#saved[@]}" -eq 0 ]; then return 1; fi
              echo "saved before it: ${saved[*]}" >&2
              return 2
            fi
            saved+=("$k")
            if [ "${_CFG_ORIGIN[$k]:-}" = environment ]; then env_wins+=("$k"); fi
          done
        }
        # The menu. 0: changes made (in a file, or in _UI_ENV for this launch
        # only), start over; 1: nothing to change, back to the pause.
        _configure () {
          local pick k v dest _rc
          local -A ch=()
          local -a order=() items dests env_wins=() saved=()
          _UI_ENV=()
          while :; do
            items=()
            for k in "${_UI_NAMES[@]}"; do
              if [ -n "${ch[$k]+set}" ]; then items+=("$(_ui_label "$k" "${ch[$k]}")")
              else items+=("$(_ui_label "$k")"); fi
            done
            pick="$(_ui_gum choose --header "Configure this launch: a setting to change, then done" "${items[@]}" "done" "cancel")" || return 1
            case "$pick" in
              done) break ;;
              cancel) return 1 ;;
            esac
            k="${pick%% *}"
            v="$(_ui_value "$k")" || continue
            [ -n "${ch[$k]+set}" ] || order+=("$k")
            ch[$k]="$v"
          done
          [ "${#order[@]}" -gt 0 ] || return 1
          dests=("this launch only" "save to $(_cfg_tilde "$_CFG_USER")")
          if [ -n "${_CFG_ROOT:-}" ]; then dests+=("save to $(_cfg_tilde "$_CFG_ROOT/.agent-vm.conf")"); fi
          dest="$(_ui_gum choose --header "Where the changes go" "${dests[@]}" "cancel")" || return 1
          case "$dest" in
            "this launch only")
              for k in "${order[@]}"; do
                if [ -n "${ch[$k]}" ]; then _UI_ENV+=("$k=${ch[$k]}"); fi
              done
              return 0 ;;
            "save to $(_cfg_tilde "$_CFG_USER")") dest="$_CFG_USER" ;;
            "save to "*) dest="$_CFG_ROOT/.agent-vm.conf" ;;
            *) return 1 ;;
          esac
          # One save at a time, of every changed setting together: under the
          # config lock, so two launches saving to one file at once do not
          # drop each other's lines. Back to the pause if the lock is not had.
          _rc=0
          _cfg_locked -x _cfg_save_each "$dest" || _rc=$?
          case "$_rc" in 0) ;; 2) return 0 ;; *) return 1 ;; esac
          echo "saved to $(_cfg_tilde "$dest"): ${order[*]}" >&2
          if [ "${#env_wins[@]}" -gt 0 ]; then
            echo "note: the environment sets ${env_wins[*]}, which wins over the files; unset it there for the saved value" >&2
          fi
          return 0
        }
        # Start over: this launcher, as it was started — its environment
        # (read from the descriptor 05-config.sh keeps it on, never passed
        # as an argument: it holds the API keys), directory and arguments —
        # plus NAME=value for this launch only, which are settings, never
        # secrets. The caller has stopped what this launch started.
        _relaunch () { # NAME=value …
          exec env -i @av:bash@/bin/bash -c '
            _e="$(< "/dev/fd/$1")" || exit 1; eval "exec $1<&-"
            eval "$_e" || exit 1; unset _e; cd -- "$2" || exit 1; shift 2
            while [ "$1" != -- ]; do export "$1"; shift; done; shift
            exec "$@"' microvm-relaunch "$_MICROVM_ENV0_FD" "$_MICROVM_PWD0" "$@" -- "$_MICROVM_ARGV0" ${_MICROVM_ARGS+"${_MICROVM_ARGS[@]}"}
        }
