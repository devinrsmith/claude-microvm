# --- Writable /nix/store overlay volume (ext4 block image) ---
# The guest's writable store lives on this disk rather than on its
# RAM-backed rootfs: `nix develop` snapshots the whole working tree into
# the store whenever a flake input is a dirty git worktree, and a day of
# those fills tmpfs and takes the VM down with ENOSPC. Host-only sibling
# dir for the same reason as the CRI image — never exported through the
# agent-home share, so the guest cannot reach its own backing file.
#
# Deliberately recreated empty on every launch. The guest imports a
# snapshot of the *host's* nix DB at boot, which knows nothing about
# paths a previous run built, so a persistent image would accumulate
# store paths that nix considers invalid and never reuses — and it would
# break the documented "restart the VM to get a clean store" escape
# hatch. A VM still running off this image keeps its own open fd, so the
# unlink below does not disturb it.
STORE_STATE_DIR="$AGENT_DIR-store"
_private_dir "$STORE_STATE_DIR"
STORE_IMG="$STORE_STATE_DIR/nix-store-overlay.img"
rm -f "$STORE_IMG"

