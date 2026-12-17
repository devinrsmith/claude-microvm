if [ -n "${API_BUDGET_TOKENS:-}" ]; then
  echo "error: API_BUDGET_TOKENS: the egress proxy cannot count @av:agentName@'s tokens (it reads only Anthropic's usage); API_BUDGET_REQUESTS caps it by requests" >&2
  exit 1
fi
