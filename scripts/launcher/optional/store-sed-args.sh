
# Writable store volume size (VM_STORE_SIZE env var, MiB). Runs before
# the image path is rewritten below, so it can anchor on the image name
# and cannot be confused with the CRI volume's truncate line — sed
# applies -e expressions in order.
-e "s|truncate -s @av:defaultStoreSize@M 'nix-store-overlay.img'|truncate -s ${VM_STORE_SIZE}M 'nix-store-overlay.img'|g"
# Writable store volume image: as for the CRI image, microvm.nix emits
# the relative "nix-store-overlay.img" in both the createVolumesScript
# and the QEMU -drive.
-e "s|nix-store-overlay.img|$_STORE_IMG_ESC|g"
