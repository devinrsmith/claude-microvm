# A guest small enough to boot under QEMU inside a NixOS test VM (with TCG if
# there is no nested KVM): the kernel, virtio-net, busybox. It configures its
# network as the agent VM's would — DHCP for IPv4, router advertisements for
# IPv6 — then fetches each URL named by probe=<url>,<url>,… on its command
# line and prints one line per URL on the serial console:
#
#   PROBE <url> => [<body, or wget's error>]
#
# With check=<host:port>,… it also runs microvm-policy's host-loopback check
# (host-loopback-probe, the agent VM's boot-time check on its own) on them,
# and prints
#
#   CHECK rc=<0 none answered | 1 one did | 2 unreadable> [<its output>]
#
# then "== done", and powers off.
{ pkgs, hostLoopbackProbe ? null }:

let
  kernel = pkgs.linuxPackages.kernel;
  modules = pkgs.makeModulesClosure {
    kernel = kernel.modules;
    firmware = pkgs.runCommand "no-firmware" { } "mkdir -p $out/lib/firmware";
    rootModules = [ "virtio_pci" "virtio_net" "af_packet" ];
    allowMissing = true;
  };
  probeBin = if hostLoopbackProbe == null then "false" else "${hostLoopbackProbe}/bin/host-loopback-probe";
  init = pkgs.writeScript "init" ''
    #!${pkgs.busybox}/bin/sh
    export PATH=${pkgs.busybox}/bin
    mkdir -p /etc /tmp /proc /sys /dev
    mount -t proc proc /proc; mount -t sysfs sys /sys; mount -t devtmpfs dev /dev
    for m in virtio_pci failover net_failover virtio_net af_packet; do
      ${pkgs.kmod}/bin/modprobe -d ${modules} $m 2>/dev/null
    done
    ip link set lo up; ip link set eth0 up
    udhcpc -i eth0 -q -n -t 10 -s ${pkgs.busybox}/default.script >/dev/null 2>&1
    # Until SLAAC has a global address (fec0::/64) to probe IPv6 from, and a
    # router advertisement has given a default route: the first may come
    # without one.
    for _ in $(seq 1 40); do
      ip -6 addr show dev eth0 scope site | grep -q 'inet6' \
        && ! ip -6 addr show dev eth0 | grep -q tentative \
        && ip -6 route | grep -q '^default' && break
      sleep 0.5
    done
    echo "== network"; ip addr show eth0; ip route; ip -6 route; cat /etc/resolv.conf
    for t in $(cat /proc/cmdline); do
      case $t in probe=*)
        for u in $(echo "''${t#probe=}" | tr ',' ' '); do
          r=$(timeout 10 wget -q -T 6 -O - "$u" 2>&1 | head -c 200 | tr '\n' ' ')
          echo "PROBE $u => [$r]"
        done ;;
      check=*)
        # Under emulation in emulation a process starts slowly: a timeout
        # well above the guest's 2s, so that a connection that would succeed
        # is not cut short here. What the test is after is which netdev
        # lets it, not how long the guest waits.
        r=$(timeout 60 ${probeBin} -t 10 $(echo "''${t#check=}" | tr ',' ' ') 2>&1); rc=$?
        echo "CHECK rc=$rc [$(echo "$r" | tr '\n' ' ')]" ;;
      esac
    done
    echo "== done"
    poweroff -f
  '';
  initrd = pkgs.makeInitrd { contents = [ { object = init; symlink = "/init"; } ]; };
in
pkgs.runCommand "probe-guest" { } ''
  mkdir $out
  ln -s ${kernel}/bzImage $out/bzImage
  ln -s ${initrd}/initrd $out/initrd
''
