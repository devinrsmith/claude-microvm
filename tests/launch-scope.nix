# The launch scope (scripts/launcher/10-scope.sh, "Launch scope"), against a
# real systemd --user.
#
# tests/instance-share.nix checks, with systemd-run stubbed, that the launcher
# asks for a scope and binds its daemons to it. Whether that does anything is
# up to systemd, so here it runs for real: a NixOS VM with a lingering user,
# the built launcher started from a login session as it would be from a
# terminal, real systemd-run, real virtiofsd, passt and the host-loopback
# canary. Only QEMU is replaced, by a stand-in that stays up — as a VM would —
# until told to exit.
#
#   - the launcher and its "VM" run in the launch scope, which with the three
#     virtiofsd units, passt and the canary makes up the launch's own slice,
#     nested in claude_microvm.slice; the units are bound to the scope,
#     described, and tagged in the journal with the launch's ID;
#   - stopping that slice stops the whole launch, and its cleanup runs;
#   - killing the launcher with SIGKILL, which no trap sees, leaves the daemons
#     running while the VM does, and systemd stops them when it exits;
#   - `systemctl --user stop <scope>` stops the VM, and the launcher's cleanup
#     still runs: its daemons and instance dir go;
#   - microvm-stop returns only once the instance dir has gone, and the dir
#     still goes when the cleanup cannot rename it out of the way first;
#     what it cannot remove at all, it reports, and the fallback keeps the
#     lock with it;
#   - a VM that exits normally leaves nothing, in vms/ either.
{ pkgs, lib, runner }:

let
  # The built launcher with QEMU, and only QEMU, swapped for $FAKE_QEMU — and
  # its scope probe made to fail when FAKE_NO_SCOPE=false, since systemd here
  # grants a scope even outside a session, and the unscoped path needs testing.
  # Likewise the cleanup's rename of the instance dir, with FAKE_MV=false, for
  # its fallback.
  launcher = pkgs.runCommand "microvm-run-fake-qemu" { } ''
    sed -E \
      -e 's|^( *)bash <\(|\1"$FAKE_QEMU" <(|' \
      -e 's|--scope --quiet --collect -- true 2>&1\)|--scope --quiet --collect -- "''${FAKE_NO_SCOPE:-true}" 2>\&1)|' \
      -e 's|&& mv -T -- "\$INSTANCE_DIR"|\&\& "''${FAKE_MV:-mv}" -T -- "$INSTANCE_DIR"|' \
      ${runner}/bin/microvm-run > $out
    grep -q '"$FAKE_QEMU" <(' $out || { echo "the QEMU invocation moved; update the pattern" >&2; exit 1; }
    grep -qF -- '-- "''${FAKE_NO_SCOPE:-true}" 2>&1)' $out || { echo "the scope probe moved; update the pattern" >&2; exit 1; }
    grep -qF -- '&& "''${FAKE_MV:-mv}" -T -- "$INSTANCE_DIR"' $out || { echo "the instance dir's rename moved; update the pattern" >&2; exit 1; }
    chmod +x $out
  '';
  # Answers QMP on one connection; the power button, or quit, "powers off".
  qmpResponder = pkgs.writeShellScript "fake-qmp" ''
    echo '{"QMP": {"version": {}, "capabilities": []}}'
    while IFS= read -r line; do
      echo '{"return": {}}'
      case "$line" in *system_powerdown*|*'"quit"'*) touch "$FAKE_QEMU_EXIT" ;; esac
    done
  '';
  # Stays up, like a running VM, until $FAKE_QEMU_EXIT appears, serving QMP
  # where the launcher told QEMU to (its -qmp, in the script it was handed).
  # SIGTERM takes the QMP listener with it, as QEMU's own socket goes with it.
  fakeQemu = pkgs.writeShellScript "fake-qemu" ''
    echo $$ > "$FAKE_QEMU_PID"
    qmp=$(grep -o -- "-qmp 'unix:[^']*" "$1" | head -1); qmp="''${qmp#"-qmp 'unix:"}"
    ${pkgs.socat}/bin/socat UNIX-LISTEN:"$qmp",fork EXEC:${qmpResponder} &
    listener=$!
    trap 'kill $listener 2>/dev/null; exit 143' TERM
    while [ ! -e "$FAKE_QEMU_EXIT" ]; do sleep 0.2; done
    kill $listener 2>/dev/null || true
  '';
in
pkgs.testers.runNixOSTest {
  name = "launch-scope";

  nodes.machine = { ... }: {
    users.users.alice = { isNormalUser = true; uid = 1000; linger = true; };
    # A logind session for `su`, so the launcher starts where a terminal
    # login's shell would: in a session scope, outside the user manager.
    security.pam.services.su.startSession = true;
    virtualisation.memorySize = 2048;
  };

  testScript = ''
    import json, shlex
    from datetime import timedelta

    ROOT = "/run/user/1000/claude-microvm"

    def alice(cmd):
        env = "export XDG_RUNTIME_DIR=/run/user/1000 DBUS_SESSION_BUS_ADDRESS=unix:path=/run/user/1000/bus; "
        return "su -l alice -c " + shlex.quote(env + cmd)

    def user(args):
        return alice("systemctl --user " + args)

    def prop(unit, name):
        return machine.succeed(user(f"show -p {name} --value {unit}")).strip()

    def launch(n, unscoped=False, ns=None, no_rename=False):
        # A project name long enough that the launcher keeps only its first
        # 12 characters, so the instance dir's socket paths under the real
        # /run/user/1000 are as long as they get by default.
        project = f"{n}-a-long-project-name"
        root = f"/run/user/1000/microvm-{ns}" if ns else ROOT
        machine.succeed(alice(
            f"mkdir -p ~/{project} && cd ~/{project} && "
            + ("FAKE_NO_SCOPE=false " if unscoped else "")
            + (f"MICROVM_NAMESPACE={ns} " if ns else "")
            + ("FAKE_MV=false " if no_rename else "") +
            f"FAKE_QEMU=${fakeQemu} FAKE_QEMU_PID=/tmp/qemu{n}.pid FAKE_QEMU_EXIT=/tmp/exit{n} NO_PAUSE=1 "
            f"setsid -f ${launcher} </dev/null >/tmp/launch{n}.log 2>&1"))
        machine.wait_until_succeeds(f"test -s /tmp/qemu{n}.pid", timeout=timedelta(seconds=120))
        # Found as a tool would: the instance.json under vms/ whose project is
        # this one; its dir is then vms/<id>, from the ID alone.
        for path in machine.succeed(f"ls {root}/vms/*/instance.json").split():
            inst = json.loads(machine.succeed(f"cat {path}"))
            if inst["work"] == f"/home/alice/{project}":
                break
        else:
            raise AssertionError(f"no instance.json under {root}/vms for {project}")
        d = f"{root}/vms/{inst['id']}"
        assert path == f"{d}/instance.json", path
        return inst, d, machine.succeed(f"cat /tmp/qemu{n}.pid").strip()

    def listed(lid):
        # What microvm-list --json says about one launch.
        entries = json.loads(machine.succeed(alice("${runner}/bin/microvm-list --json")))
        matches = [e for e in entries if e["id"] == lid]
        assert len(matches) == 1, f"microvm-list has {len(matches)} entries for {lid}: {entries}"
        return matches[0]

    def units_named(pattern):
        out = machine.succeed(user(f"list-units --no-legend --plain --all '{pattern}'"))
        return {line.split()[0] for line in out.splitlines() if line.strip()}

    def daemons(inst):
        # The three virtiofsd, passt and the host-loopback canary:
        # EGRESS_POLICY is open here.
        return [inst["units"][k] for k in ("work", "agentHome", "guest", "net", "loopbackCanary")]

    def wait_stopped(unit):
        machine.wait_until_fails(user(f"is-active --quiet {unit}"), timeout=timedelta(seconds=60))

    machine.wait_for_unit("multi-user.target")
    machine.wait_for_unit("user@1000.service")

    with subtest("the launch runs in its scope, in its own slice, and its daemons are bound to it"):
        inst, d, qemu = launch(1)
        scope, slice, lid = inst["units"]["scope"], inst["slice"], inst["id"]
        assert scope == f"claude_microvm-{lid}.scope", f"scope is {scope!r}"
        assert slice == f"claude_microvm-{lid}.slice", f"slice is {slice!r}"
        machine.succeed(user(f"is-active --quiet {scope}"))
        assert prop(scope, "Slice") == slice
        # Nested by its name: the launch's slice is in claude_microvm.slice.
        assert prop(slice, "Slice") == "claude_microvm.slice", f"{slice} is in {prop(slice, 'Slice')}"
        assert prop(scope, "Description") == f"claude microvm {lid}: the VM, for {inst['work']}", prop(scope, "Description")
        cgroup = prop(scope, "ControlGroup")
        for pid in (inst["pid"], qemu):
            got = machine.succeed(f"cut -d: -f3 /proc/{pid}/cgroup").strip()
            assert got == cgroup, f"pid {pid} is in {got}, not the scope's {cgroup}"
        for u in daemons(inst):
            machine.succeed(user(f"is-active --quiet {u}"))
            assert scope in prop(u, "BindsTo").split(), f"{u} is not bound to {scope}"
            assert scope in prop(u, "After").split(), f"{u} is not ordered after {scope}"
            assert prop(u, "Slice") == slice, f"{u} is in {prop(u, 'Slice')}, not {slice}"
            desc = prop(u, "Description")
            assert desc.startswith(f"claude microvm {lid}: ") and desc.endswith(f", for {inst['work']}"), f"{u}: {desc!r}"
        # The slice holds the launch and nothing else: the scope and its daemons.
        members = units_named(f"claude_microvm-{lid}*")
        assert members == {scope, slice} | {f"{u}.service" for u in daemons(inst)}, members
        machine.succeed(f"journalctl MICROVM_ID={inst['id']} -o cat | grep -q .")
        entry = listed(lid)
        assert entry["running"] is True and entry["dir"] == d, f"microvm-list: {entry}"

    with subtest("SIGKILL of the launcher: the daemons outlive it while the VM runs, then stop"):
        machine.succeed(f"kill -KILL {inst['pid']}")
        machine.wait_until_fails(f"kill -0 {inst['pid']}", timeout=timedelta(seconds=10))
        machine.sleep(2)
        machine.succeed(user(f"is-active --quiet {scope}"))
        for u in daemons(inst):
            machine.succeed(user(f"is-active --quiet {u}"))
        machine.succeed(f"kill {qemu}")
        for u in daemons(inst):
            wait_stopped(u)
        wait_stopped(scope)
        # No trap ran, so the instance dir is still there, and microvm-list
        # says so; removing it is the stale sweep's job, not written yet.
        entry = listed(inst["id"])
        assert entry["running"] is False, f"a killed launch is listed as running: {entry}"
        machine.succeed(alice("${runner}/bin/microvm-list") + f" | grep -E '^{inst['id']} +stale '")
        machine.succeed(f"rm -rf {d}")

    with subtest("stopping the scope stops the VM, and the launcher still cleans up"):
        inst, d, qemu = launch(2)
        machine.succeed(user(f"stop {inst['units']['scope']}"))
        machine.wait_until_fails(f"test -e {d}", timeout=timedelta(seconds=60))
        for u in daemons(inst):
            wait_stopped(u)

    with subtest("stopping the launch's slice stops all of it, and the launcher still cleans up"):
        inst, d, qemu = launch(4)
        machine.succeed(user(f"stop {inst['slice']}"))
        machine.wait_until_fails(f"test -e {d}", timeout=timedelta(seconds=60))
        for u in daemons(inst) + [inst["units"]["scope"]]:
            wait_stopped(u)

    STOP = "${runner}/bin/microvm-stop"

    with subtest("microvm-stop powers off a scoped launch, and the launcher cleans up"):
        inst, d, qemu = launch(5)
        assert inst["units"]["scope"], inst
        out = machine.succeed(alice(f"{STOP} {inst['id']}"))
        assert f"{inst['id']} stopped" in out, out
        machine.succeed(f"test ! -e {d}")
        for u in daemons(inst) + [inst["units"]["scope"]]:
            wait_stopped(u)

    with subtest("microvm-stop powers off an unscoped launch, and the launcher cleans up"):
        inst, d, qemu = launch(6, unscoped=True)
        assert inst["units"]["scope"] is None, f"the scope probe was meant to fail: {inst['units']}"
        machine.succeed("grep -q 'cannot run this launch in a systemd --user scope' /tmp/launch6.log")
        out = machine.succeed(alice(f"{STOP} {inst['id']}"))
        assert f"{inst['id']} stopped" in out, out
        machine.succeed(f"test ! -e {d}")
        for u in daemons(inst):
            wait_stopped(u)

    with subtest("microvm-stop, with the instance dir's rename failing: the fallback still removes it"):
        inst, d, qemu = launch(7, no_rename=True)
        out = machine.succeed(alice(f"{STOP} {inst['id']}"))
        assert f"{inst['id']} stopped" in out, out
        # Only the rmdir is left after the lock goes, so the dir may still be
        # there for that moment; what matters is that it, and its env, go.
        machine.wait_until_fails(f"test -e {d}", timeout=timedelta(seconds=10))

    # Something in guest/ the user cannot remove: a directory of root's, with
    # a file in it. (A file alone would not do: the instance dirs are sticky,
    # but the user owns them, and the owner may remove anything in them.)
    def stuck(d):
        machine.succeed(f"mkdir {d}/guest/stuck && touch {d}/guest/stuck/f")

    with subtest("what the cleanup cannot remove, it reports"):
        inst, d, qemu = launch(8)
        stuck(d)
        out = machine.succeed(alice(f"{STOP} {inst['id']}"))
        assert f"{inst['id']} stopped" in out, out
        machine.succeed(f"test ! -e {d}")
        machine.wait_until_succeeds(
            f"grep -q 'could not remove {ROOT}/vms/.gone-.* — it may still hold' /tmp/launch8.log",
            timeout=timedelta(seconds=10))
        machine.succeed(f"rm -rf {ROOT}/vms/.gone-*")

    with subtest("what the fallback cannot remove, it reports, and it keeps the lock"):
        inst, d, qemu = launch(9, no_rename=True)
        stuck(d)
        out = machine.succeed(alice(f"{STOP} {inst['id']}"))
        assert f"{inst['id']} stopped" in out, out
        machine.wait_until_succeeds(
            f"grep -qF 'could not remove {d} — it may still hold' /tmp/launch9.log",
            timeout=timedelta(seconds=10))
        machine.succeed(f"test -e {d}/lock")
        machine.succeed(f"rm -rf {d}")

    with subtest("MICROVM_NAMESPACE: units, slices and instance dir under the namespace"):
        NS = "custom-namespace"
        inst, d, qemu = launch(10, ns=NS)
        scope, slice, lid = inst["units"]["scope"], inst["slice"], inst["id"]
        assert d == f"/run/user/1000/microvm-{NS}/vms/{lid}", d
        assert inst["namespace"] == NS, inst
        assert scope == f"{NS}-{lid}.scope", f"scope is {scope!r}"
        assert slice == f"{NS}-{lid}.slice", f"slice is {slice!r}"
        assert [inst["units"][k] for k in ("work", "agentHome", "guest")] \
            == [f"{NS}-{lid}-work", f"{NS}-{lid}-agent-home", f"{NS}-{lid}-guest"], inst["units"]
        machine.succeed(user(f"is-active --quiet {scope}"))
        # Nested by its dashes:
        # custom.slice ⊃ custom-namespace.slice ⊃ custom-namespace-<id>.slice.
        assert prop(scope, "Slice") == slice
        assert prop(slice, "Slice") == f"{NS}.slice", f"{slice} is in {prop(slice, 'Slice')}"
        assert prop(f"{NS}.slice", "Slice") == "custom.slice", f"{NS}.slice is in {prop(NS + '.slice', 'Slice')}"
        for u in daemons(inst):
            machine.succeed(user(f"is-active --quiet {u}"))
            assert prop(u, "Slice") == slice, f"{u} is in {prop(u, 'Slice')}, not {slice}"
        # Nothing of it in the default namespace's names or root.
        assert not units_named(f"claude_microvm-{lid}*"), units_named(f"claude_microvm-{lid}*")
        machine.fail(f"test -e {ROOT}/vms/{lid}")
        machine.succeed(f"grep -qF 'stop: MICROVM_NAMESPACE={NS} ' /tmp/launch10.log && grep -qF 'microvm-stop {lid}' /tmp/launch10.log")

    with subtest("microvm-list and microvm-stop find a namespaced launch in its namespace only"):
        machine.fail(alice("${runner}/bin/microvm-list --json") + f" | grep -q {lid}")
        entries = json.loads(machine.succeed(alice(f"MICROVM_NAMESPACE={NS} ${runner}/bin/microvm-list --json")))
        assert [e["id"] for e in entries] == [lid], entries
        machine.fail(alice(f"{STOP} {lid}"))
        out = machine.succeed(alice(f"MICROVM_NAMESPACE={NS} {STOP} {lid}"))
        assert f"{lid} stopped" in out, out
        machine.succeed(f"test ! -e {d}")
        for u in daemons(inst) + [scope]:
            wait_stopped(u)

    with subtest("a MICROVM_NAMESPACE that breaks the rule is refused before anything starts"):
        out = machine.fail(alice(
            "mkdir -p ~/badns && cd ~/badns && FAKE_QEMU=/bin/false NO_PAUSE=1 "
            "MICROVM_NAMESPACE=Custom--Namespace ${launcher} </dev/null 2>&1"))
        assert "is not a namespace" in out, out
        machine.fail("ls -d /run/user/1000/Custom--Namespace")
        assert not units_named("Custom*"), units_named("Custom*")

    with subtest("a VM that exits normally leaves nothing"):
        inst, d, qemu = launch(3)
        machine.succeed("touch /tmp/exit3")
        machine.wait_until_fails(f"test -e {d}", timeout=timedelta(seconds=60))
        for u in daemons(inst) + [inst["units"]["scope"]]:
            wait_stopped(u)
        # The slice itself stays, empty, until logout; nothing is left in it.
        left = units_named(f"claude_microvm-{inst['id']}*")
        assert left <= {inst["slice"]}, left
        machine.fail("grep -i error /tmp/launch3.log")

    with subtest("no launch leaves anything in vms/, renamed remains included"):
        # The dir leaves its path at the rename; its remains go just after.
        machine.wait_until_succeeds(
            f"test -d {ROOT}/vms && test -z \"$(ls -A {ROOT}/vms)\"",
            timeout=timedelta(seconds=10))
  '';
}
