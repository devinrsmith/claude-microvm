# AGENT_SETTINGS pre-seeds the agent's own config file into the agent
# home before boot, so a fresh workspace starts with your settings
# instead of the agent's defaults. Seed, not sync: the copy happens when
# the destination is missing or when the *source* has changed since the
# last seed (hash sidecar), so settings changed inside the VM persist
# across launches until the host file moves — at which point the host
# wins, whole-file. This is convenience, not enforcement: the guest can
# rewrite the file mid-session like any other agent-home state.
# tests/settings-seed.nix sources this block on its own (the runner's
# parts.settings-seed) and drives it against fixtures; keep it
# self-contained on AGENT_SETTINGS, AGENT_DIR and the tools in the runner
# closure.
if [ -n "${AGENT_SETTINGS:-}" ]; then
  if [ ! -f "$AGENT_SETTINGS" ]; then
    echo "error: AGENT_SETTINGS=$AGENT_SETTINGS is not a file" >&2
    exit 1
  fi
  @av:settingsJsonCheck@
  # Two launches on one project share the agent home, and would otherwise
  # both read the hash, copy and write it at once. The host's flock on the
  # home itself (a lock the guest cannot take) makes them take turns.
  exec {_SEED_LOCK_FD}<"$AGENT_DIR"
  @av:flock@ "$_SEED_LOCK_FD"
  _SETTINGS_DEST="$AGENT_DIR/@av:settingsFile@"
  _SETTINGS_HASH="$(sha256sum < "$AGENT_SETTINGS" | cut -c1-16)"
  _SEEDED_HASH=""
  [ -f "$AGENT_DIR/.microvm-settings.hash" ] && _SEEDED_HASH="$(cat "$AGENT_DIR/.microvm-settings.hash")"
  if [ ! -f "$_SETTINGS_DEST" ] || [ "$_SETTINGS_HASH" != "$_SEEDED_HASH" ]; then
    if [ -f "$_SETTINGS_DEST" ] && [ -z "$_SEEDED_HASH" ]; then
      # The destination exists but was never seeded by us: it was
      # written inside a VM. Passing AGENT_SETTINGS says "use mine",
      # but destroying the only copy silently would be rude.
      cp "$_SETTINGS_DEST" "$_SETTINGS_DEST.pre-seed"
      echo "note: replacing existing @av:settingsFile@ (backup: @av:settingsFile@.pre-seed)"
    fi
    mkdir -p "$(dirname "$_SETTINGS_DEST")"
    install -m 600 "$AGENT_SETTINGS" "$_SETTINGS_DEST"
    echo "$_SETTINGS_HASH" > "$AGENT_DIR/.microvm-settings.hash"
    echo "seeded @av:settingsFile@ from $AGENT_SETTINGS"
  fi
  exec {_SEED_LOCK_FD}<&-
fi
