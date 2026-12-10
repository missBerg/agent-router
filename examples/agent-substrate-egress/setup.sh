#!/usr/bin/env bash
# Copyright Envoy AI Gateway Authors
# SPDX-License-Identifier: Apache-2.0
# The full text of the Apache license is available in the LICENSE file at
# the root of the repo.

# Builds the whole example on a new kind cluster:
#   kind + Agent Substrate (without its built-in egress gateway) + Envoy Gateway
#   with global rate limiting and Redis + Agent Router + Agent Router's gateway as
#   Substrate's egress gateway + mocks + three agents, none with a Substrate
#   egress policy.
#
# Usage: ./setup.sh
# Re-running needs a fresh cluster: run ./cleanup.sh first.
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"
REPO_ROOT="$(cd "${SCRIPT_DIR}/../.." && pwd)"

# ---- Pinned versions (keep in sync with README.md) --------------------------
SUBSTRATE_REPO="${SUBSTRATE_REPO:-https://github.com/agent-substrate/substrate.git}"
SUBSTRATE_TAG="${SUBSTRATE_TAG:-v1.1.0-rc.1}"
SUBSTRATE_SHA="${SUBSTRATE_SHA:-9b84e8b4bf35ff343e2b1e022564fb4c97083df7}"
ENVOY_GATEWAY_VERSION="${ENVOY_GATEWAY_VERSION:-v1.10.0}"
AGENT_ROUTER_VERSION="${AGENT_ROUTER_VERSION:-v1.3.0}"
# Base images for the mock MCP server, which is built with the repo's Dockerfile.
# The same as the example's own Dockerfiles.
GOLANG_IMAGE="golang:1.27.3"
RUNTIME_IMAGE="gcr.io/distroless/static-debian13:nonroot@sha256:18f4cc26c9ffa7f20a359298be7deadac5c607c8e03a02b8119f1a5fc2f82c99"

# ---- Settings ----------------------------------------------------------------
export KIND_CLUSTER_NAME="${KIND_CLUSTER_NAME:-agent-router-substrate-egress}"
CTX="kind-${KIND_CLUSTER_NAME}"
WORK_DIR="${WORK_DIR:-${SCRIPT_DIR}/.work}"
SUBSTRATE_DIR="${SUBSTRATE_DIR:-${WORK_DIR}/substrate}"
KUBECTL_ATE="${WORK_DIR}/bin/kubectl-ate"
REGISTRY="localhost:5001"
IMAGE_PREFIX="${REGISTRY}/agent-substrate-egress"
# The address Substrate gives every actor for egress: the Service in gateway/gateway.yaml.
EGRESS_GATEWAY_ADDRESS="agent-router-egress-pep.ate-system.svc:443"

START=$(date +%s)
step() { printf '\n\033[1;36m==> [%ss] %s\033[0m\n' "$(($(date +%s) - START))" "$*"; }
die() { echo "error: $*" >&2; exit 1; }
k() { kubectl --context "${CTX}" "$@"; }
# kubectl-ate prints a warning about the shared identity on every call; it is
# expected on a dev cluster, so keep it out of the output.
ate() { "${KUBECTL_ATE}" --context "${CTX}" "$@" 2> >(grep -v '^Warning: no --token-file' >&2); }

# ---- Prerequisites -----------------------------------------------------------
for bin in docker kubectl helm go git jq curl make; do
  command -v "${bin}" >/dev/null || die "${bin} is required"
done
docker info >/dev/null 2>&1 || die "docker is not running"
# Substrate's cluster script deletes a same-named cluster; refuse instead.
if docker ps -a --filter "label=io.x-k8s.kind.cluster=${KIND_CLUSTER_NAME}" -q | grep -q .; then
  die "a kind cluster named ${KIND_CLUSTER_NAME} already exists. Run ./cleanup.sh first, or set KIND_CLUSTER_NAME."
fi
# Substrate builds its images with docker buildx and pushes them to the local
# registry. A docker-container builder can't reach localhost:5001, so default
# to the docker-driver builder of the current context.
export DOCKER_BUILD_FLAGS="${DOCKER_BUILD_FLAGS:---builder=$(docker context show)}"

# ---- 1. Agent Substrate source at the pinned release ------------------------------
step "Fetching Agent Substrate ${SUBSTRATE_TAG} (${SUBSTRATE_SHA:0:12})"
if [[ ! -d "${SUBSTRATE_DIR}/.git" ]]; then
  git clone --quiet --filter=blob:none "${SUBSTRATE_REPO}" "${SUBSTRATE_DIR}"
fi
git -C "${SUBSTRATE_DIR}" fetch --quiet origin "${SUBSTRATE_SHA}" 2>/dev/null || true
git -C "${SUBSTRATE_DIR}" -c advice.detachedHead=false checkout --quiet "${SUBSTRATE_SHA}"

# ---- 2. kind cluster + local registry (Substrate's script) ----------------------
step "Creating kind cluster ${KIND_CLUSTER_NAME} (Substrate's hack/create-kind-cluster.sh)"
(cd "${SUBSTRATE_DIR}" && hack/create-kind-cluster.sh)

# ---- 3. Agent Substrate, without its built-in egress gateway -----------------------
step "Installing Agent Substrate (builds images from source; the first run takes a while)"
(
  cd "${SUBSTRATE_DIR}"
  export ATE_INSTALL_KIND=true
  # --no-atenet-egress: don't install atenet-egress, Substrate's egress gateway.
  # --default-egress-gateway-address: send every actor's egress to Agent Router's.
  go run ./cmd/ate-setup deploy ate-system \
    --no-atenet-egress \
    --default-egress-gateway-address="${EGRESS_GATEWAY_ADDRESS}" \
    --ingress-allowed-spiffe-ids=spiffe://cluster.local/ns/ate-system/sa/atenet-client
)
mkdir -p "${WORK_DIR}/bin"
(cd "${SUBSTRATE_DIR}" && go build -o "${KUBECTL_ATE}" ./cmd/kubectl-ate)

# ---- 4. Envoy Gateway (global rate limit + Redis) and Agent Router -------------
step "Installing Redis, Envoy Gateway ${ENVOY_GATEWAY_VERSION} and Agent Router ${AGENT_ROUTER_VERSION}"
k apply -f "${REPO_ROOT}/examples/token_ratelimit/redis.yaml"
# GatewayNamespace: Envoy Gateway runs each Gateway's Envoy in the Gateway's own
# namespace. The egress gateway's Envoy runs in ate-system, next to the Substrate
# Secret it mounts (the Actor Identity CA certificate).
helm upgrade -i eg oci://docker.io/envoyproxy/gateway-helm \
  --version "${ENVOY_GATEWAY_VERSION}" --kube-context "${CTX}" \
  --namespace envoy-gateway-system --create-namespace \
  -f "${REPO_ROOT}/manifests/envoy-gateway-values.yaml" \
  -f "${REPO_ROOT}/examples/token_ratelimit/envoy-gateway-values-addon.yaml" \
  --set config.envoyGateway.provider.kubernetes.deploy.type=GatewayNamespace
helm upgrade -i aieg-crd oci://docker.io/envoyproxy/ai-gateway-crds-helm \
  --version "${AGENT_ROUTER_VERSION}" --kube-context "${CTX}" \
  --namespace envoy-ai-gateway-system --create-namespace
helm upgrade -i aieg oci://docker.io/envoyproxy/ai-gateway-helm \
  --version "${AGENT_ROUTER_VERSION}" --kube-context "${CTX}" \
  --namespace envoy-ai-gateway-system --create-namespace
k wait --timeout=5m -n envoy-gateway-system deployment/envoy-gateway --for=condition=Available
k wait --timeout=5m -n envoy-ai-gateway-system deployment/ai-gateway-controller --for=condition=Available
k wait --timeout=5m -n redis-system deployment/redis --for=condition=Available

# ---- 5. Example images -------------------------------------------------------------
step "Building the agent, mock LLM and mock MCP server images"
docker build --quiet -f "${SCRIPT_DIR}/agent/Dockerfile" -t "${IMAGE_PREFIX}/agent:dev" "${SCRIPT_DIR}" >/dev/null
# The mock LLM is shared with the agent-substrate example.
docker build --quiet -f "${REPO_ROOT}/examples/agent-substrate/mock-llm/Dockerfile" \
  -t "${REGISTRY}/agent-substrate-demo/mock-llm:dev" "${REPO_ROOT}/examples/agent-substrate" >/dev/null
# Agent Router's own MCP test server, built the way its e2e tests build it.
make -C "${REPO_ROOT}" --no-print-directory docker-build.testmcpserver CMD_PATH_PREFIX=tests/internal/testmcp \
  OCI_REPOSITORY_PREFIX="${IMAGE_PREFIX}/ai-gateway" TAG=dev \
  DOCKER_BUILD_ARGS="--load --quiet --build-arg GOLANG_BASE_IMAGE=${GOLANG_IMAGE} --build-arg RUNTIME_BASE_IMAGE=${RUNTIME_IMAGE}" >/dev/null
for image in "${IMAGE_PREFIX}/agent:dev" "${REGISTRY}/agent-substrate-demo/mock-llm:dev" \
  "${IMAGE_PREFIX}/ai-gateway-testmcpserver:dev"; do
  docker push --quiet "${image}" >/dev/null
  echo "  ${image}"
done
# Substrate only runs actor images pinned by digest.
AGENT_IMAGE="$(docker inspect --format '{{index .RepoDigests 0}}' "${IMAGE_PREFIX}/agent:dev")"

# ---- 6. Mocks, Agent Router policies, then the egress gateway --------------------------
step "Applying the mocks, the Agent Router policies and the egress gateway"
k apply -f "${SCRIPT_DIR}/mocks/mocks.yaml"
k create namespace agent-router --dry-run=client -o yaml | k apply -f -
# The routes go in before the Gateway, so Agent Router's webhook adds its
# processor to the first Envoy pod Envoy Gateway creates.
k apply -f "${SCRIPT_DIR}/agent-router/"
k apply -f "${SCRIPT_DIR}/gateway/gateway.yaml"
k -n mock-providers rollout status deployment/mock-llm --timeout=3m
k -n mock-providers rollout status deployment/mock-mcp --timeout=3m
k -n ate-system wait gateway/agent-router-egress --for=condition=Programmed --timeout=5m
for _ in $(seq 1 60); do k -n ate-system get deployment/agent-router-egress >/dev/null 2>&1 && break; sleep 2; done
k -n ate-system rollout status deployment/agent-router-egress --timeout=5m
has_processor() {
  k -n ate-system get pods -l app=agent-router-egress -o json | jq -e \
    '[.items[] | select(.metadata.deletionTimestamp == null)
      | [(.spec.containers + (.spec.initContainers // []))[].name] | index("ai-gateway-extproc") != null]
      | (length > 0 and all)' >/dev/null
}
if ! has_processor; then
  echo "  recreating the gateway pod so Agent Router's processor is added"
  k -n ate-system delete pods -l app=agent-router-egress --wait=false >/dev/null
  sleep 5
  k -n ate-system rollout status deployment/agent-router-egress --timeout=5m
  has_processor || die "Agent Router's processor wasn't added to the egress gateway pod"
fi
k -n agent-router wait backendtrafficpolicy/actor-budgets --timeout=2m \
  --for=jsonpath='{.status.ancestors[0].conditions[?(@.type=="Accepted")].status}'=True

# ---- 7. Substrate actors, none with an egress policy --------------------------------
step "Creating the worker pool, atespaces, templates and agents"
(
  cd "${SUBSTRATE_DIR}"
  KO_DOCKER_REPO="${REGISTRY}" KO_DEFAULTPLATFORMS="linux/$(go env GOARCH)" \
    hack/run-tool.sh ko resolve --base-import-paths -f "${SCRIPT_DIR}/substrate/workerpool.yaml"
) | k apply -f -
k -n agent-workers rollout status deployment/agent-workers --timeout=5m
for atespace in agents other; do
  KUBECTL_ATE="${KUBECTL_ATE}" KUBE_CONTEXT="${CTX}" "${SCRIPT_DIR}/substrate/template.sh" "${atespace}" "${AGENT_IMAGE}"
done
for actor in agents/actor-a agents/actor-b other/actor-x; do
  atespace="${actor%%/*}" name="${actor#*/}"
  ate get actor "${name}" -a "${atespace}" >/dev/null 2>&1 \
    || ate create actor "${name}" -a "${atespace}" --template agent >/dev/null
  ate resume actor "${name}" -a "${atespace}" >/dev/null
done
ate get actor -a agents
ate get actor -a other

# ---- 8. First call ---------------------------------------------------------------
step "Waiting for the first successful call (actor-a -> Substrate tunnel -> Agent Router -> mock LLM)"
PORT=28299
"${KUBECTL_ATE}" --context "${CTX}" proxy actor actor-a "${PORT}:80" -a agents >/dev/null 2>&1 &
PROXY_PID=$!
trap 'kill ${PROXY_PID} 2>/dev/null || true' EXIT
for _ in $(seq 1 60); do
  result="$(curl -s -m 10 "localhost:${PORT}/chat" -H 'content-type: application/json' -d '{}' || true)"
  if [[ "$(jq -r '.status // empty' <<<"${result}" 2>/dev/null)" == "200" ]]; then
    jq -c '{status, usage, headers}' <<<"${result}"
    step "Done: first successful call $(($(date +%s) - START))s after setup.sh started"
    # Start test.sh and the walkthrough with unspent budgets.
    k -n redis-system exec deploy/redis -- redis-cli FLUSHALL >/dev/null
    echo
    echo "Next: ./test.sh, or follow the walkthrough in README.md."
    exit 0
  fi
  sleep 2
done
die "no successful call after 2 minutes; last result: ${result}"
