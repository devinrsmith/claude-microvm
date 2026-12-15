# A malformed settings file would not fail loudly in the guest — the
# agent just behaves as if unconfigured. Catch it before boot.
if ! @av:jq@/bin/jq empty "$AGENT_SETTINGS" 2>/dev/null; then
  echo "error: AGENT_SETTINGS=$AGENT_SETTINGS is not valid JSON" >&2
  exit 1
fi
