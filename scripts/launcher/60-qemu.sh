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
        @av:systemd@/bin/systemd-run --user --unit="$GUEST_UNIT" --collect "${_UNIT_PROPS[@]}" "$(describe "virtiofsd for the read-only guest share")" \
          -- @av:virtiofsd@/bin/virtiofsd \
            --socket-path="$GUEST_SOCK" \
            --shared-dir="$INSTANCE_GUEST" \
            --readonly \
            --sandbox=namespace \
            --uid-map ":0:$(id -u):1:" \
            --gid-map ":0:$(id -g):1:" \
            --translate-uid "map:1000:0:1" \
            --translate-gid "map:1000:0:1" \
            --socket-group="$(id -gn)"

        for _ in $(seq 1 50); do
          [ -S "$GUEST_SOCK" ] && break
          sleep 0.1
        done
        [ -S "$GUEST_SOCK" ] || { echo "error: guest-share virtiofsd socket did not appear"; exit 1; }

        # --- Extra shares (virtiofsd each) ---
        # As agent home's, files shown as the agent's; --readonly unless the
        # guest declared the share writable, which holds against root in the
        # guest as it does for the guest share.
        for _i in "${!_SHARE_NAMES[@]}"; do
          _RO_ARGS=()
          [ "${_SHARE_RO[$_i]}" = 1 ] && _RO_ARGS=(--readonly)
          @av:systemd@/bin/systemd-run --user --unit="${_SHARE_UNIT[$_i]}" --collect "${_UNIT_PROPS[@]}" \
            "$(describe "virtiofsd for share ${_SHARE_NAMES[$_i]} ($([ "${_SHARE_RO[$_i]}" = 1 ] && echo read-only || echo read-write)) → ${_SHARE_MP[$_i]}")" \
            -- @av:virtiofsd@/bin/virtiofsd \
              --socket-path="${_SHARE_SOCK[$_i]}" \
              --shared-dir="${_SHARE_HOST[$_i]}" \
              "${_RO_ARGS[@]}" \
              --sandbox=namespace \
              --uid-map ":0:$(id -u):1:" \
              --gid-map ":0:$(id -g):1:" \
              --translate-uid "map:1000:0:1" \
              --translate-gid "map:1000:0:1" \
              --socket-group="$(id -gn)"
        done
        for _i in "${!_SHARE_NAMES[@]}"; do
          for _ in $(seq 1 50); do
            [ -S "${_SHARE_SOCK[$_i]}" ] && break
            sleep 0.1
          done
          [ -S "${_SHARE_SOCK[$_i]}" ] || { echo "error: virtiofsd socket for share ${_SHARE_NAMES[$_i]} did not appear"; exit 1; }
        done

        # $CRI_IMG is used as sed replacement text below. Escape characters
        # that are special on the replacement side (\, &) and the | delimiter
        # so a path with such characters can't corrupt the generated command.
        # Every value put into a replacement below goes through _sed_rep: a
        # \, & or | in it would otherwise be sed's own, and break the
        # expression or change what it writes. (What QEMU's command line
        # cannot take at all, a ', a comma or a newline, was refused where
        # the paths were made.)
        _sed_rep () { printf '%s' "$1" | @av:gnused@/bin/sed -e 's/[\\&|]/\\&/g'; }
        _CRI_IMG_ESC="$(_sed_rep "$CRI_IMG")"
        @av:storeImgEsc@

        # Build sed arguments for QEMU runner
        _SED_ARGS=(
          # Process and QEMU name: inject project basename
          -e "s|microvm@@av:hostname@|microvm@$VM_ID|g"
          -e "s|-name @av:hostname@|-name $VM_ID|g"
          # Paths and sockets
          -e "s|/tmp/@av:hostname@-work|$(_sed_rep "$WORK")|g"
          -e "s|@av:hostname@-virtiofs-work.sock|$(_sed_rep "$SOCK")|g"
          -e "s|/tmp/@av:hostname@-home|$(_sed_rep "$AGENT_DIR")|g"
          -e "s|@av:hostname@-virtiofs-agent-home.sock|$(_sed_rep "$AGENT_SOCK")|g"
          -e "s|/tmp/@av:hostname@-instance|$(_sed_rep "$INSTANCE_GUEST")|g"
          -e "s|@av:hostname@-virtiofs-instance.sock|$(_sed_rep "$GUEST_SOCK")|g"
          @av:shareSockSedArgs@
          # QEMU's QMP socket: microvm.socket is a relative "<hostname>.sock",
          # which would land in whatever directory the launcher runs from, and
          # two launches from one directory would take it from each other.
          # microvm.nix leaves the argument unquoted (it is all characters the
          # shell takes as they are), so the path is quoted here: an & or | in
          # the runtime dir would otherwise be the shell's.
          -e "s|-qmp unix:@av:hostname@.sock,|-qmp 'unix:$(_sed_rep "$QMP_SOCK")',|g"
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
          -e "s|cri-storage.img|$_CRI_IMG_ESC|g"@av:storeSedArgs@
          # CRI storage volume size (CRI_STORAGE_SIZE env var, MiB). microvm.nix
          # emits `truncate -s <size>M` inside an `[ ! -e <image> ]` guard, so
          # this sizes a freshly created image only: an existing one keeps the
          # size it was made with, and growing it means resize2fs or deleting
          # the image (see README "Container runtime support").
          -e "s|truncate -s @av:defaultCriSize@M|truncate -s ${CRI_STORAGE_SIZE}M|g"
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
          -e "s| -m @av:defaultMem@M | -m ${VM_MEM}M |g"
          -e "s| -smp @av:defaultVcpu@ | -smp $VM_VCPU |g"
          -e "s|size=@av:defaultMem@M|size=${VM_MEM}M|g"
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
              -e "s|-netdev 'user,id=usernet'|-netdev 'user,id=usernet' -object 'filter-dump,id=egress-dump,netdev=usernet,file=$_EGRESS_PCAP_ESC,maxlen=${EGRESS_PCAP_MAXLEN:-4096}'|"
            )
            if [ "$EGRESS_POLICY" = "alert" ]; then
              EGRESS_UNIT="$_EGRESS_UNIT_NAME"
              @av:systemd@/bin/systemd-run --user --unit="$EGRESS_UNIT" --collect "${_UNIT_PROPS[@]}" "$(describe "egress alert follower")" \
                -- @av:egressReport@/bin/egress-report follow "$EGRESS_PCAP" \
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
              -e "s|-netdev 'user,id=usernet'|-netdev 'user,id=usernet,restrict=on,guestfwd=tcp:@av:egressGuestAddr@-cmd:@av:socat@/bin/socat STDIO TCP:127.0.0.1:$_EGRESS_PORT'|"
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

