#!/usr/bin/env bash
# Copyright Envoy AI Gateway Authors
# SPDX-License-Identifier: Apache-2.0
# The full text of the Apache license is available in the LICENSE file at
# the root of the repo.

# Checks the example end to end, from inside the agents. Each check prints PASS
# or FAIL with evidence; the script exits non-zero if any check fails.
#
# It clears the budget counters in Redis as it goes, so it can run any number
# of times in a row.
set -uo pipefail

SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"
KIND_CLUSTER_NAME="${KIND_CLUSTER_NAME:-agent-router-substrate-egress}"
CTX="kind-${KIND_CLUSTER_NAME}"
WORK_DIR="${WORK_DIR:-${SCRIPT_DIR}/.work}"
KUBECTL_ATE="${KUBECTL_ATE:-${WORK_DIR}/bin/kubectl-ate}"
CURL_IMAGE="curlimages/curl:8.16.0@sha256:463eaf6072688fe96ac64fa623fe73e1dbe25d8ad6c34404a669ad3ce1f104b6"

k() { kubectl --context "${CTX}" "$@"; }
ate() { "${KUBECTL_ATE}" --context "${CTX}" "$@" 2> >(grep -v '^Warning: no --token-file' >&2); }
FAILED=0 PASSED=0
pass() { printf '\033[32m[PASS]\033[0m %s\n' "$1"; shift; for e in "$@"; do printf '       %s\n' "${e}"; done; PASSED=$((PASSED + 1)); }
fail() { printf '\033[31m[FAIL]\033[0m %s\n' "$1"; shift; for e in "$@"; do printf '       %s\n' "${e}"; done; FAILED=$((FAILED + 1)); }
check() { local name="$1" ok="$2"; shift 2; if [[ "${ok}" == 0 ]]; then pass "${name}" "$@"; else fail "${name}" "$@"; fi; }
section() { printf '\n\033[1m%s\033[0m\n' "$*"; }

# ---- Reach the agents through Substrate's ingress ------------------------------
# kubectl ate proxy needs an explicit local port; pick free ones.
port_free() { ! (exec 3<>"/dev/tcp/127.0.0.1/$1") 2>/dev/null; }
NEXT_PORT="${ACTOR_PROXY_BASE_PORT:-28300}"
PIDS=()
trap 'kill ${PIDS[@]+"${PIDS[@]}"} 2>/dev/null || true' EXIT
ACTORS="agents/actor-a agents/actor-b other/actor-x"
# port_of <actor name>: the local port proxying to it (bash 3.2 has no maps).
port_of() { local v="PORT_${1//-/_}"; echo "${!v}"; }
for actor in ${ACTORS}; do
  name="${actor#*/}"
  while ! port_free "${NEXT_PORT}"; do NEXT_PORT=$((NEXT_PORT + 1)); done
  printf -v "PORT_${name//-/_}" '%s' "${NEXT_PORT}"
  "${KUBECTL_ATE}" --context "${CTX}" proxy actor "${name}" "${NEXT_PORT}:80" -a "${actor%%/*}" >/dev/null 2>&1 &
  PIDS+=($!)
  NEXT_PORT=$((NEXT_PORT + 1))
done
for actor in ${ACTORS}; do
  for _ in $(seq 1 60); do
    curl -sf -m 5 -o /dev/null "localhost:$(port_of "${actor#*/}")/readyz" && break
    sleep 1
  done
done

# agent <actor name> <endpoint> <json>: ask an agent to do something.
agent() { curl -s -m 60 "localhost:$(port_of "$1")$2" -H 'content-type: application/json' -d "$3"; }
# chat <actor name> <model> [extra headers as JSON object members]
chat() { agent "$1" /chat "{\"model\":\"$2\",\"headers\":{${3:-}}}"; }
# mcp <actor name> <method> [params JSON] [extra headers]: one call in a new MCP session.
mcp() { agent "$1" /mcp "{\"method\":\"$2\",\"params\":${3:-null},\"headers\":{${4:-}}}"; }
fetch() { agent "$1" /fetch "$2"; }
status() { jq -r '.status' <<<"$1"; }
header() { jq -r --arg h "$2" '.headers // {} | to_entries[] | select(.key | ascii_downcase == $h) | .value' <<<"$1"; }
brief() { jq -c '{status, error, body, usage: (.usage.total_tokens // null)} | with_entries(select(.value != null and .value != ""))' <<<"$1"; }
tools() { jq -r '[.result.tools[]?.name] | sort | join(",")' <<<"$1"; }
# Agent Router refuses anything no rule allows with 404 from its processor
# (before routing). A refusal must also not have reached the provider, which
# would have reported the credential it saw in x-upstream-auth.
refused() { [[ "$(status "$1")" == 404 && -z "$(header "$1" x-upstream-auth)" ]]; }

flush_budgets() { k -n redis-system exec deploy/redis -- redis-cli FLUSHALL >/dev/null; }
# spent <x-actor-id or atespace>: credits charged today, from the rate limit service's Redis.
spent() {
  local v
  v="$(k -n redis-system exec deploy/redis -- sh -c \
    "redis-cli --scan --pattern '*-match-0_$1_*' | head -1 | xargs -r redis-cli get" 2>/dev/null)"
  echo "${v:-0}"
}
gateway_log() { k -n ate-system logs deployment/agent-router-egress -c envoy --since="$1" 2>/dev/null; }

# ---- 0. Setup facts ------------------------------------------------------------------
section "0. Substrate runs no egress gateway or egress policy of its own"
eg="$(k -n ate-system get deployment,service -o name 2>/dev/null | grep -c atenet-egress)"
policies=""
for actor in ${ACTORS}; do
  # kubectl-ate exits 0 either way; without a policy it says so on stderr.
  "${KUBECTL_ATE}" --context "${CTX}" get egress-policy "${actor#*/}" -a "${actor%%/*}" 2>&1 | grep -q 'has no egress policy' \
    || policies+="${actor} "
done
[[ "${eg}" == 0 && -z "${policies}" ]]; check "no atenet-egress, and no actor has an EgressPolicy" $? \
  "atenet-egress objects in ate-system: ${eg}; actors with an EgressPolicy: ${policies:-none}"

# ---- 1. The tunnel ---------------------------------------------------------------------
section "1. Every connection an agent opens arrives at Agent Router, with the actor's identity"
r="$(fetch actor-a '{"url":"http://192.0.2.10/"}')"
pep="" inner=""
for _ in $(seq 1 30); do # Envoy writes access logs asynchronously
  # The agent reuses its connection, so the tunnel may have opened long ago.
  pep="$(gateway_log 24h | grep '^\[pep\] method=CONNECT authority=192.0.2.10:80 .*/worker-for-actor/agents/actor-a ' | tail -1)"
  inner="$(gateway_log 90s | grep '^\[inner\] method=GET path=/ actor=agents/actor-a ' | tail -1)"
  [[ -n "${pep}" && -n "${inner}" ]] && break
  sleep 1
done
refused "${r}" && [[ -n "${pep}" && -n "${inner}" ]]; check "actor-a's request to http://192.0.2.10/ went through the tunnel to Agent Router" $? \
  "agent got: $(brief "${r}")" "tunnel: ${pep:-no log line}" "Agent Router: ${inner:-no log line}"

# ---- 2. Models -------------------------------------------------------------------------
section "2. Models: which agent may call which model (agent-router/models.yaml)"
flush_budgets
r="$(chat actor-a demo-model)"
[[ "$(status "${r}")" == 200 && "$(header "${r}" x-upstream-saw-actor-id)" == agents/actor-a ]]
check "actor-a may call demo-model (rule for atespace agents)" $? \
  "agent got: $(brief "${r}"); the provider saw x-actor-id=$(header "${r}" x-upstream-saw-actor-id)"
r="$(chat actor-b demo-model)"
[[ "$(status "${r}")" == 200 ]]; check "actor-b may call demo-model" $? "agent got: $(brief "${r}")"
# Last of the allowed calls: it costs 2000 credits, more than atespace agents' daily 700.
r="$(chat actor-a premium-model)"
[[ "$(status "${r}")" == 200 ]]; check "actor-a may call premium-model (rule for actor agents/actor-a)" $? "agent got: $(brief "${r}")"
r="$(chat actor-b premium-model)"
refused "${r}"; check "actor-b may not call premium-model" $? "agent got: $(brief "${r}")"
r="$(chat actor-x demo-model)"
refused "${r}"; check "actor-x (atespace other) may not call any model" $? "agent got: $(brief "${r}")"
r="$(chat actor-b premium-model '"x-actor-id":"agents/actor-a","x-actor-atespace":"agents"')"
refused "${r}"; check "actor-b claiming to be actor-a in x-actor-id still may not call premium-model" $? "agent got: $(brief "${r}")"
r="$(chat actor-x demo-model '"x-actor-id":"agents/actor-a","x-actor-atespace":"agents"')"
refused "${r}"; check "actor-x claiming atespace agents still may not call demo-model" $? "agent got: $(brief "${r}")"

section "3. Provider key: agents never hold it (agent-router/provider-key.yaml)"
flush_budgets
r="$(chat actor-a demo-model '"authorization":"Bearer key-the-agent-made-up"')"
[[ "$(status "${r}")" == 200 && "$(header "${r}" x-upstream-auth)" == provider-key ]]
check "a key the agent sends is replaced by Agent Router's" $? \
  "agent got: $(brief "${r}"); the provider saw: $(header "${r}" x-upstream-auth)"

# ---- 4. MCP tools ------------------------------------------------------------------------
section "4. MCP tools: which agent may see and call which tool (agent-router/mcp-tools.yaml)"
ta="$(tools "$(mcp actor-a tools/list)")"
tb="$(tools "$(mcp actor-b tools/list)")"
rx="$(mcp actor-x tools/list)"
[[ "${ta}" == "mock-mcp__echo,mock-mcp__sum" ]]; check "actor-a sees echo and sum" $? "tools: ${ta}"
[[ "${tb}" == "mock-mcp__echo" ]]; check "actor-b sees echo only" $? "tools: ${tb}"
[[ "$(status "${rx}")" == 404 ]]; check "actor-x gets no MCP server" $? "agent got: $(brief "${rx}")"
SUM='{"name":"mock-mcp__sum","arguments":{"a":1,"b":2}}'
r="$(mcp actor-a tools/call "${SUM}")"
[[ "$(status "${r}")" == 200 && "$(jq -r '.result.content[0].text' <<<"${r}")" == 3 ]]
check "actor-a may call sum" $? "agent got: $(jq -c '{status, result: .result.content[0].text}' <<<"${r}")"
r="$(mcp actor-b tools/call "${SUM}")"
[[ "$(status "${r}")" == 400 ]]; check "actor-b may not call sum" $? "agent got: $(brief "${r}")"
r="$(mcp actor-b tools/call "${SUM}" '"x-actor-id":"agents/actor-a","x-ai-eg-mcp-route":"agent-router/tools-actor-a"')"
[[ "$(status "${r}")" == 400 ]]; check "actor-b claiming to be actor-a, and naming actor-a's MCP route, still may not" $? "agent got: $(brief "${r}")"
r="$(mcp actor-x tools/call "${SUM}" '"x-actor-atespace":"agents","x-ai-eg-mcp-backend":"mock-mcp","x-ai-eg-mcp-route":"agent-router/tools-agents"')"
[[ "$(status "${r}")" == 404 ]]; check "actor-x sending Agent Router's internal MCP headers still gets no MCP server" $? "agent got: $(brief "${r}")"

# ---- 5. Budgets ------------------------------------------------------------------------------
section "5. Budgets: 500 credits per actor and 700 per atespace per day (agent-router/budgets.yaml)"
# Each mock call reports 200 tokens. demo-model costs 1 credit per token,
# premium-model 10. A call is refused once the count already exceeds the
# limit, so one call can overshoot.
flush_budgets
seq_a=""; for _ in 1 2 3 4; do seq_a+="$(status "$(chat actor-a demo-model)") "; done
seq_b=""; for _ in 1 2; do seq_b+="$(status "$(chat actor-b demo-model)") "; done
[[ "${seq_a}" == "200 200 200 429 " ]]; check "actor-a is refused once it has spent 600 of its 500" $? \
  "actor-a, 4 calls: ${seq_a}(spent: actor-a $(spent agents/actor-a), atespace agents $(spent agents))"
[[ "${seq_b}" == "200 429 " ]]; check "actor-b is refused once atespace agents has spent 800 of its 700" $? \
  "actor-b, 2 calls: ${seq_b}(spent: actor-b $(spent agents/actor-b), atespace agents $(spent agents))"
flush_budgets
r="$(chat actor-b demo-model '"x-actor-id":"agents/actor-a"')"
[[ "$(status "${r}")" == 200 && "$(header "${r}" x-upstream-saw-actor-id)" == agents/actor-b \
  && "$(spent agents/actor-b)" == 200 && "$(spent agents/actor-a)" == 0 ]]
check "actor-b claiming to be actor-a is served and charged as actor-b" $? \
  "the provider saw x-actor-id=$(header "${r}" x-upstream-saw-actor-id); spent: actor-b $(spent agents/actor-b), actor-a $(spent agents/actor-a)"
flush_budgets
seq_p="$(status "$(chat actor-a premium-model)") $(status "$(chat actor-a demo-model)")"
[[ "${seq_p}" == "200 429" ]]; check "one premium-model call (2000 credits) uses up actor-a's budget" $? \
  "actor-a, premium-model then demo-model: ${seq_p}"
flush_budgets
s="$(agent actor-a /chat '{"model":"premium-model","stream":true}')"
spent_stream="$(spent agents/actor-a)"
next="$(status "$(chat actor-a demo-model)")"
[[ "$(status "${s}")" == 200 && "$(jq -r '.events' <<<"${s}")" -gt 2 && "${spent_stream}" == 2000 && "${next}" == 429 ]]
check "a streamed call is charged too" $? \
  "stream: $(jq -c '{status, events, total_tokens: .usage.total_tokens}' <<<"${s}"); actor-a spent ${spent_stream}; next call: ${next}"
flush_budgets

# ---- 6. Nothing else gets out ------------------------------------------------------------------
section "6. Anything Agent Router has no rule for doesn't get out"
r2="$(curl -s -m 30 "localhost:$(port_of actor-a)/lookup?host=mock-llm.mock-providers.svc.cluster.local")"
r="$(curl -s -m 30 "localhost:$(port_of actor-a)/lookup?host=api.openai.com")"
[[ -n "$(jq -r '.error // empty' <<<"${r}")" && -n "$(jq -r '.error // empty' <<<"${r2}")" ]]
check "names don't resolve, outside the cluster or inside it" $? "$(jq -c '{host, error}' <<<"${r}")" "$(jq -c '{host, error}' <<<"${r2}")"
MOCK_IP="$(k -n mock-providers get service mock-llm -o jsonpath='{.spec.clusterIP}')"
r="$(fetch actor-a "{\"url\":\"http://${MOCK_IP}/health\"}")"
refused "${r}"; check "dialing the provider's own IP still goes to Agent Router" $? \
  "GET http://${MOCK_IP}/health (the mock would answer 200): $(brief "${r}")"
r="$(fetch actor-a '{"url":"https://192.0.2.10/"}')"
[[ "$(status "${r}")" == 0 ]]; check "TLS inside the tunnel gets nowhere: Agent Router answers it in plain HTTP" $? "agent got: $(brief "${r}")"
r="$(fetch actor-a '{"url":"http://169.254.169.254/latest/meta-data/"}')"
[[ "$(status "${r}")" != 200 ]]; check "the link-local metadata address is unreachable" $? "agent got: $(brief "${r}")"
GW_POD_IP="$(k -n ate-system get pod -l app=agent-router-egress -o jsonpath='{.items[0].status.podIP}')"
from_pod() { # a pod that isn't an actor worker
  k -n mock-providers delete pod not-an-actor --ignore-not-found >/dev/null 2>&1
  k -n mock-providers run not-an-actor --restart=Never --rm -i --quiet --image="${CURL_IMAGE}" --command -- \
    sh -c "curl -sk -m 5 -o /dev/null -w '%{http_code}' $1; echo \" exit=\$?\"" 2>&1 | tail -1
}
np="$(from_pod "-H 'x-actor-id: agents/actor-a' http://${GW_POD_IP}:10080/v1/models")"
[[ "${np}" == 000* ]]; check "a pod that isn't an agent can't reach Agent Router's listener to forge x-actor-id" $? "curl to ${GW_POD_IP}:10080: ${np}"
np="$(from_pod "https://agent-router-egress-pep.ate-system.svc/")"
[[ "${np}" == 000* ]]; check "... nor the tunnel listener" $? "curl to agent-router-egress-pep: ${np}"

echo
if [[ "${FAILED}" -gt 0 ]]; then
  printf '\033[31m%s passed, %s failed\033[0m\n' "${PASSED}" "${FAILED}"
  exit 1
fi
printf '\033[32mAll %s checks passed\033[0m\n' "${PASSED}"
