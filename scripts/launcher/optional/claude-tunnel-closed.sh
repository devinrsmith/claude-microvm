# api.anthropic.com's tunnel is closed by default (egressEndpoints):
# Claude Code then sends only the model API through the endpoint,
# and with its nonessential traffic off it tries the direct calls
# far less (microvm-policy#14). EXTRA_ENV, written below, can set
# it otherwise.
if [ "${EGRESS_BUILTIN_TUNNEL:-closed}" = closed ]; then
  echo "CLAUDE_CODE_DISABLE_NONESSENTIAL_TRAFFIC=1" >> "$INSTANCE_ENV"
fi
