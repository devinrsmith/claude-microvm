# What the guest's gateway leads to, with the agent VM's own QEMU and the
# launcher's netdevs run for real (issue #59). A NixOS VM plays the host:
# services on its loopback only (127.0.0.1:8080 and [::1]:8080), its resolver
# on loopback too (systemd-resolved, 127.0.0.53), a default route, and a
# second VM, `outside`, standing in for the internet. In it, as an ordinary
# user, a small probe guest (tests/lib/probe-guest.nix) boots once per
# netdev — under the launcher's -sandbox — and fetches from each address:
#
#   - slirp, as the unsealed modes ran before: 10.0.2.2 and fec0::2 are the
#     host's loopback, IPv4 and IPv6 alike;
#   - slirp with restrict=on, as the sealed modes run: neither is;
#   - passt with HOST_LOOPBACK=1: both are again — the control that shows
#     the probe can tell;
#   - passt as the unsealed modes run now (passtArgs + passtNoHostLoopback,
#     the launcher's own lists): neither is, nor is 10.0.2.3 beyond DNS,
#     while `outside` answers by name (DNS through the host's loopback
#     resolver), over IPv4 and over IPv6; filter-dump on the passt netdev
#     records the session, and egress-report reads it; passt ends with QEMU.
#
# In each, the guest also runs the agent VM's boot-time host-loopback check
# (microvm-policy's host-loopback-probe, #62) against the launcher's own
# canary (mkLoopbackCanary) on the host's loopback, through 10.0.2.2 and
# fec0::2: it fails (the agent would not start) under slirp and under passt
# without --no-map-gw — the mapping restored without HOST_LOOPBACK=1 — and
# passes under sealed slirp and under passt as the unsealed modes run.
#
# What it cannot show is the launcher's own wiring — that it starts passt
# with these lists and points QEMU at it: tests/net-backend.nix.
{ pkgs, lib, qemu, passtArgs, passtNoHostLoopback, egressReport, hostLoopbackCanary, hostLoopbackProbe }:

let
  guest = import ./lib/probe-guest.nix { inherit pkgs hostLoopbackProbe; };
  # The canary's port on the host; the launcher picks a free one.
  canaryPort = 50123;
  # A one-line HTTP answer, for socat to serve.
  answer = text: pkgs.writeShellScript "answer-${text}" ''
    read -r _
    printf 'HTTP/1.0 200 OK\r\nContent-Type: text/plain\r\n\r\n%s\n' ${text}
  '';
  listen = name: addr: text: {
    "${name}" = {
      wantedBy = [ "multi-user.target" ];
      after = [ "network-online.target" ];
      wants = [ "network-online.target" ];
      serviceConfig.ExecStart = "${pkgs.socat}/bin/socat ${addr},reuseaddr,fork SYSTEM:${answer text}";
    };
  };
  # The netdev under test, as the launcher writes it into the QEMU command
  # line; passt, when it is one, started as the launcher starts it.
  run = pkgs.writeShellScript "probe-run" ''
    set -u
    mode=$1 probes=$2 pcap=''${3:-} checks=''${4:-}
    sock=$(mktemp -u /tmp/passt-XXXXXX.sock)
    passt_pid=""
    case $mode in
      slirp)        netdev="user,id=usernet" ;;
      slirp-sealed) netdev="user,id=usernet,restrict=on" ;;
      passt|passt-reach)
        extra=(${lib.escapeShellArgs passtNoHostLoopback})
        [ $mode = passt-reach ] && extra=()
        ${pkgs.passt}/bin/passt --foreground --quiet --one-off --socket-path="$sock" \
          ${lib.escapeShellArgs passtArgs} ''${extra[@]+"''${extra[@]}"} &
        passt_pid=$!
        for _ in $(seq 1 50); do [ -S "$sock" ] && break; sleep 0.1; done
        netdev="stream,id=usernet,server=off,addr.type=unix,addr.path=$sock" ;;
    esac
    dump=()
    [ -n "$pcap" ] && dump=(-object "filter-dump,id=egress-dump,netdev=usernet,file=$pcap,maxlen=4096")
    # Emulated (accel=tcg), always: 30 to 50 seconds a boot in a test VM
    # with KVM. With KVM the test VM usually has a /dev/kvm of its own, and
    # this guest would run under KVM nested two deep, three on a CI runner,
    # which is itself a VM: 10 to 46 seconds a boot here, but 700 to over
    # 1500 on CI's runners (#78), with /dev/kvm on all of them. Emulation
    # does not depend on how well the machine nests. The bound is over ten
    # times the slowest boot. (A test VM that is itself emulated is stopped
    # before any boot: see the test script.)
    # The whole guest is its initramfs, unpacked into memory, and the
    # host-loopback check's closure (iproute2 since microvm-policy v0.9.1)
    # takes about 100 MiB of it: 256 MiB failed to unpack it. A panic
    # reboots, which -no-reboot turns into QEMU ending, at once rather than
    # at the timeout.
    _t0=$(date +%s)
    timeout 600 ${qemu}/bin/qemu-system-x86_64 -machine q35,accel=tcg -m 512 \
      -nographic -no-reboot -nodefaults -serial stdio \
      -sandbox on,obsolete=deny,resourcecontrol=deny \
      -kernel ${guest}/bzImage -initrd ${guest}/initrd \
      -append "console=ttyS0 quiet panic=-1 probe=$probes''${checks:+ check=$checks}" \
      -netdev "$netdev" -device virtio-net-pci,netdev=usernet ''${dump[@]+"''${dump[@]}"} 2>&1 | tr -d '\r'
    echo "== guest ran $(( $(date +%s) - _t0 ))s"
    if [ -n "$passt_pid" ]; then
      for _ in $(seq 1 50); do kill -0 $passt_pid 2>/dev/null || break; sleep 0.1; done
      if kill -0 $passt_pid 2>/dev/null; then echo "== passt still running"; kill $passt_pid; else echo "== passt ended"; fi
    fi
  '';
in
pkgs.testers.runNixOSTest {
  name = "passt-host-loopback";
  # Four guest boots inside the test VM; see probe-run's timeout.
  globalTimeout = 7200;

  nodes.host = { nodes, ... }: {
    virtualisation.memorySize = 1536;
    virtualisation.cores = 2;
    users.users.alice = { isNormalUser = true; uid = 1000; extraGroups = [ "kvm" ]; };
    # A default route, as a real host has: passt takes its template
    # interface from it. The router itself is not there; `outside` is on-link.
    networking.defaultGateway = { address = "192.168.1.254"; interface = "eth1"; };
    networking.defaultGateway6 = { address = "2001:db8:1::fe"; interface = "eth1"; };
    # The common desktop case: a resolver on the host's loopback, which
    # answers for `outside` from /etc/hosts.
    services.resolved.enable = true;
    # Dotted: egress-report leaves single-label names out as resolver noise.
    networking.hosts.${nodes.outside.networking.primaryIPAddress} = [ "outside.test" ];
    networking.hosts.${nodes.outside.networking.primaryIPv6Address} = [ "outside.test" ];
    systemd.services = listen "lo4" "TCP4-LISTEN:8080,bind=127.0.0.1" "host-lo-v4"
      // listen "lo6" "TCP6-LISTEN:8080,bind=[::1],ipv6only=1" "host-lo-v6"
      // {
        # The launcher's canary, on 127.0.0.1 and ::1, as it runs it.
        canary = {
          wantedBy = [ "multi-user.target" ];
          serviceConfig.ExecStart = "${hostLoopbackCanary} ${toString canaryPort} 6";
        };
      };
  };

  nodes.outside = { ... }: {
    networking.firewall.allowedTCPPorts = [ 8080 ];
    systemd.services = listen "web4" "TCP4-LISTEN:8080" "outside-v4"
      // listen "web6" "TCP6-LISTEN:8080,ipv6only=1" "outside-v6";
  };

  testScript = { nodes, ... }: let
    out4 = nodes.outside.networking.primaryIPAddress;
    out6 = nodes.outside.networking.primaryIPv6Address;
  in ''
    import re, shlex

    GW4, GW6, DNS4 = "http://10.0.2.2:8080/", "http://[fec0::2]:8080/", "http://10.0.2.3:8080/"
    BYNAME, OUT4, OUT6 = "http://outside.test:8080/", "http://${out4}:8080/", "http://[${out6}]:8080/"
    PROBES = ",".join([GW4, GW6, DNS4, BYNAME, OUT4, OUT6])
    CHECKS = "10.0.2.2:${toString canaryPort},[fec0::2]:${toString canaryPort}"

    def boot(mode, pcap=""):
        out = host.succeed("su alice -c " + shlex.quote(f"${run} {mode} {PROBES} '{pcap}' {CHECKS}"))
        print(out)
        assert "== done" in out, f"{mode}: the probe guest did not finish"
        return dict(re.findall(r"^PROBE (\S+) => \[(.*)\]$", out, re.M)), out

    def check(out):
        # The guest's host-loopback check: 0 passed, 1 a target answered.
        m = re.search(r"^CHECK rc=(\d+) \[(.*)\]$", out, re.M)
        assert m, "the guest did not run the host-loopback check"
        return int(m.group(1)), m.group(2)

    def reaches_host(got, url):
        return "host-lo" in got[url]

    # Emulation inside emulation is out of reach: with the test VM itself
    # emulated (no KVM on the machine running the test), each probe guest
    # boot would take many times its timeout. Rather than fail after the
    # four timeouts, stop here and say what to do. systemd-detect-virt says
    # kvm under KVM and qemu under QEMU's emulation.
    host.start()
    virt = host.execute("systemd-detect-virt")[1].strip()
    assert virt != "qemu", (
        "the test VM runs emulated (systemd-detect-virt: qemu), so the probe guests "
        "would be emulated inside it, a hundred times slower than with KVM and past "
        "every timeout. Build checks.x86_64-linux.passt-host-loopback on a machine "
        "with KVM and push the result to the cache: "
        "nix build --print-out-paths .#checks.x86_64-linux.passt-host-loopback | cachix push nix-gizmos"
    )
    start_all()
    host.wait_for_unit("lo4.service"); host.wait_for_unit("lo6.service")
    host.wait_for_unit("systemd-resolved.service")
    outside.wait_for_unit("web4.service"); outside.wait_for_unit("web6.service")
    host.wait_until_succeeds("curl -sf http://127.0.0.1:8080/ | grep -q host-lo-v4")
    host.wait_until_succeeds("curl -sf 'http://[::1]:8080/' | grep -q host-lo-v6")
    host.wait_for_unit("canary.service")
    host.wait_until_succeeds("bash -c 'exec 3<>/dev/tcp/127.0.0.1/${toString canaryPort}' && bash -c 'exec 3<>/dev/tcp/::1/${toString canaryPort}'")
    host.wait_until_succeeds("curl -sf http://outside.test:8080/ | grep -q outside")
    host.succeed("grep -q '^nameserver 127.0.0.53' /etc/resolv.conf")
    # The test VM's own eth0 (the driver's user-mode network) takes router
    # advertisements, and its IPv6 default route (metric 1002) wins over
    # eth1's: passt then takes eth0, the outer slirp, for its IPv6 template, and
    # the probe guest gets no IPv6 default route (not seen with one uplink,
    # link-local gateway or not). A real host's uplink is the one it routes by.
    host.succeed("sysctl -w net.ipv6.conf.eth0.accept_ra=0 && ip -6 route flush dev eth0 proto ra")

    with subtest("slirp, as the unsealed modes ran before: the gateway is the host's loopback, v4 and v6"):
        got, out = boot("slirp")
        assert got[GW4].startswith("host-lo-v4"), got[GW4]
        assert got[GW6].startswith("host-lo-v6"), got[GW6]
        rc, said = check(out)
        assert rc == 1 and "10.0.2.2:${toString canaryPort}" in said and "[fec0::2]:${toString canaryPort}" in said, \
            f"slirp: the host-loopback check did not fail on both: rc {rc}, {said}"

    with subtest("slirp with restrict=on, as the sealed modes run: it is not"):
        got, out = boot("slirp-sealed")
        assert not reaches_host(got, GW4) and not reaches_host(got, GW6), got
        assert check(out)[0] == 0, f"sealed slirp: the host-loopback check failed: {check(out)}"

    with subtest("passt with HOST_LOOPBACK=1: it is again (the probe can tell)"):
        got, out = boot("passt-reach")
        assert got[GW4].startswith("host-lo-v4"), got[GW4]
        assert got[GW6].startswith("host-lo-v6"), got[GW6]
        # The mapping back without HOST_LOOPBACK=1 is what the check is for.
        rc, said = check(out)
        assert rc == 1 and "10.0.2.2:${toString canaryPort}" in said and "[fec0::2]:${toString canaryPort}" in said, \
            f"passt without --no-map-gw: the host-loopback check did not fail on both: rc {rc}, {said}"
        assert "== passt ended" in out, "passt outlived QEMU"

    with subtest("passt, as the unsealed modes run: the host's loopback is out of reach, the outside is not"):
        got, out = boot("passt", "/tmp/passt.pcap")
        for url in (GW4, GW6, DNS4):
            assert not reaches_host(got, url), f"{url} reached the host's loopback: {got[url]}"
        assert got[BYNAME].startswith("outside-v4"), f"by name: {got[BYNAME]}"
        assert got[OUT4].startswith("outside-v4"), got[OUT4]
        assert got[OUT6].startswith("outside-v6"), got[OUT6]
        assert check(out)[0] == 0, f"passt: the host-loopback check failed: {check(out)}"
        assert "inet 10.0.2.15/24" in out and "default via 10.0.2.2" in out and "nameserver 10.0.2.3" in out, \
            "the guest's network is not slirp's layout"
        assert "== passt ended" in out, "passt outlived QEMU"

    with subtest("filter-dump on the passt netdev records the session, and egress-report reads it"):
        report = host.succeed("${egressReport}/bin/egress-report summarize /tmp/passt.pcap")
        print(report)
        assert re.search(r"^\s+\d+\s+outside\.test$", report, re.M), "the DNS query for outside.test is not in the report"
        # The attempt on the gateway is recorded too, by address: monitor and
        # alert still show what the guest tried, though it leads nowhere now.
        assert "10.0.2.2:8080" in report, "the connection attempt to 10.0.2.2 is not in the report"
  '';
}
