# Agent Router as Agent Substrate's egress gateway

This example makes [Agent Router](https://github.com/theagentrouter/agent-router) the only
egress gateway of [Agent Substrate](https://github.com/agent-substrate/substrate). Substrate
runs the agents (_actors_) in sandboxes and sends every connection they open to Agent Router.
All egress policy lives in Agent Router: Substrate's own egress gateway isn't installed and no
actor has a Substrate egress policy.

What you'll see:

1. Agents hold no credentials and need no egress configuration. Whatever address an agent
   dials, its connection arrives at Agent Router, together with the identity Substrate gave it.
2. Agent Router decides, per agent or per atespace (a Substrate tenant):
   - which **models** it may call;
   - which **MCP tools** it may see and call;
   - how many **credits** it may spend per day, with different prices per model;
   - which **provider key** is used. The agent never sees one.
3. An agent can't claim to be another agent, and everything Agent Router has no rule for is
   refused: other hosts, other paths, TLS to anywhere, and DNS.

It's written for platform engineers who run agents on Kubernetes. Everything runs on a local
kind cluster with a mock LLM and a mock MCP server, so no API keys are needed.

> This is a proof of concept on a Substrate release candidate (`v1.1.0-rc.1`). Substrate's
> support for replacing its egress gateway is still in progress (see
> [Things to know](#things-to-know)).

## How it works

```
Agent (gVisor sandbox: no credentials, no egress policy)
  │  POST http://192.0.2.10/v1/chat/completions      (any address works)
  ▼
atunnel ──mTLS CONNECT──▶ Agent Router's gateway, listener "pep" (:8443)
  • Substrate sends every actor's egress here (--default-egress-gateway-address)
  • requires the actor's certificate, signed by Substrate's Actor Identity CA:
      URI SAN spiffe://substrate-actor.local/worker-for-actor/<atespace>/<name>
  • ignores where the agent was going; keeps the verified SAN
  ▼
internal listener "ar_inner"
  • removes any x-actor-id / x-actor-atespace the agent sent
  • sets x-actor-id: <atespace>/<name> and x-actor-atespace: <atespace> from the SAN
  ▼
Agent Router (listener "ai", same Envoy)
  • models, MCP tools, budgets and provider keys, keyed on those two headers
  ▼
Mock LLM (200 tokens per call) / mock MCP server (tools echo, sum, ...)
```

Substrate vouches for _who_ is calling: the actor's tunnel certificate. Agent Router decides
_what_ that caller may do. The listeners `pep` and `ar_inner` are stock Envoy configuration
in the same Envoy as Agent Router, added through Envoy Gateway's `EnvoyProxy` bootstrap
([`gateway/gateway.yaml`](gateway/gateway.yaml)).

The policies in this example:

| Agent            | Models                    | MCP tools | Daily budget                        |
| ---------------- | ------------------------- | --------- | ----------------------------------- |
| `agents/actor-a` | demo-model, premium-model | echo, sum | 500 credits, and its atespace's 700 |
| `agents/actor-b` | demo-model                | echo      | 500 credits, and its atespace's 700 |
| `other/actor-x`  | none                      | none      | n/a                                 |

demo-model costs 1 credit per token, premium-model 10.

## Prerequisites

- Docker. Tested with Docker Desktop on Apple Silicon with 8 CPUs and 24 GiB. Plan for about
  15 GB of free disk, including the local registry and the build caches for Substrate's images.
- `kubectl`, `helm` (v3), `go` (1.27 or later; Go downloads the exact toolchain it needs),
  `git`, `jq`, `curl` and `make`.
- Bash. macOS's bash 3.2 is fine.

`setup.sh` uses Substrate's own scripts, which fetch the pinned kind version through Go. You
don't need kind, ko or `kubectl-ate` installed: `setup.sh` builds `kubectl-ate` into `.work/bin`.

## Pinned versions

| Component          | Version                                                                                                                                                                                            |
| ------------------ | -------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------- |
| Agent Substrate    | `v1.1.0-rc.1` at [`9b84e8b4`](https://github.com/agent-substrate/substrate/commit/9b84e8b4bf35ff343e2b1e022564fb4c97083df7), built from source                                                     |
| Agent Router       | `v1.3.0` (charts `oci://docker.io/envoyproxy/ai-gateway-crds-helm` and `ai-gateway-helm`)                                                                                                          |
| Envoy Gateway      | `v1.10.0` (`oci://docker.io/envoyproxy/gateway-helm`), Envoy `v1.40.2`                                                                                                                             |
| Rate limit service | `docker.io/envoyproxy/ratelimit:60d8e81b`, Redis `redis:8.2.4-alpine3.22` (from [`../token_ratelimit`](../token_ratelimit/))                                                                       |
| Kubernetes         | `kindest/node:v1.37.0`, via the kind version pinned in Substrate's `hack/tools/kind`                                                                                                               |
| Example images     | Go `1.27.3`, base `gcr.io/distroless/static-debian13:nonroot` pinned by digest: in the Dockerfiles, and passed to this repo's `Dockerfile` to build the mock MCP server (`tests/internal/testmcp`) |
| `test.sh` probe    | `curlimages/curl:8.16.0`, pinned by digest in `test.sh`                                                                                                                                            |

## Quick start

```shell
./setup.sh   # about 5 minutes with warm caches; it builds Substrate from source
./test.sh    # each check prints PASS or FAIL with evidence
./cleanup.sh # deletes the kind cluster (add --all to also remove the local registry and .work/)
```

`setup.sh`:

1. Clones Substrate at the pinned commit into `.work/substrate`.
2. Creates the kind cluster `agent-router-substrate-egress` and a local registry on
   `localhost:5001` with Substrate's `hack/create-kind-cluster.sh`.
3. Installs Substrate without its egress gateway, sending every actor's egress to Agent Router's:
   `--no-atenet-egress --default-egress-gateway-address=agent-router-egress-pep.ate-system.svc:443`.
4. Installs Redis, Envoy Gateway (with global rate limiting) and Agent Router.
5. Builds the agent, mock LLM and mock MCP server images and pushes them to the local registry.
6. Applies the mocks, the Agent Router policies in [`agent-router/`](agent-router/), and the
   gateway in [`gateway/`](gateway/).
7. Creates a gVisor worker pool, the atespaces `agents` and `other`, an `agent` actor template
   in each, and the actors `agents/actor-a`, `agents/actor-b` and `other/actor-x`. None gets
   an egress policy.
8. Waits for the first successful call from actor-a.

To use a cluster name other than `agent-router-substrate-egress`, set `KIND_CLUSTER_NAME` for
all three scripts.

## Walkthrough

The commands below assume you're in this directory, with the kind context selected:

```shell
kubectl config use-context kind-agent-router-substrate-egress
alias kubectl-ate="$PWD/.work/bin/kubectl-ate"
```

### 1. Reach the agents

Substrate's ingress is mTLS-only, so use `kubectl ate proxy` to open a local port to each
agent (run these in a second terminal, or background them):

```shell
kubectl-ate proxy actor actor-a 28301:80 -a agents &
kubectl-ate proxy actor actor-b 28302:80 -a agents &
kubectl-ate proxy actor actor-x 28303:80 -a other &
```

Each agent runs a small HTTP server ([`agent/main.go`](agent/main.go)) that makes calls from
inside its sandbox on request and reports what came back. `POST /chat` makes one chat
completion against `http://192.0.2.10/v1`:

```shell
curl -s localhost:28301/chat -d '{"model":"demo-model"}' | jq
```

```json
{
  "status": 200,
  "headers": {
    "x-ratelimit-limit": "500, 500;w=86400, 700;w=86400",
    "x-ratelimit-remaining": "500",
    "x-upstream-auth": "provider-key",
    "x-upstream-saw-actor-id": "agents/actor-a"
  },
  "usage": {
    "prompt_tokens": 50,
    "completion_tokens": 150,
    "total_tokens": 200
  }
}
```

The two `x-upstream-*` headers come from the mock LLM. It received Agent Router's provider
key, and the identity the gateway took from actor-a's tunnel certificate. `x-ratelimit-*`
describes the budgets: 500 credits for actor-a and 700 for atespace `agents`.

### 2. Models

actor-b may only call demo-model, and actor-x no model at all:

```shell
curl -s localhost:28302/chat -d '{"model":"premium-model"}' | jq -c '{status, body}'
curl -s localhost:28303/chat -d '{"model":"demo-model"}' | jq -c '{status, body}'
```

```json
{"status":404,"body":"No matching route found. It is likely because the model specified in your request is not configured in the Gateway."}
{"status":404,"body":"No matching route found. It is likely because the model specified in your request is not configured in the Gateway."}
```

### 3. MCP tools

`POST /mcp` opens an MCP session with `http://192.0.2.10/mcp` and makes one call in it:

```shell
curl -s localhost:28301/mcp -d '{"method":"tools/list"}' | jq -c '[.result.tools[].name]'
curl -s localhost:28302/mcp -d '{"method":"tools/list"}' | jq -c '[.result.tools[].name]'
curl -s localhost:28302/mcp -d '{"method":"tools/call","params":{"name":"mock-mcp__sum","arguments":{"a":1,"b":2}}}' | jq -c '{status, body}'
```

```json
["mock-mcp__echo","mock-mcp__sum"]
["mock-mcp__echo"]
{"status":400,"body":"invalid tool name: sum"}
```

### 4. Budgets

Every mock call reports 200 tokens, which is 200 credits on demo-model. actor-a runs out after
three calls; then actor-b's call takes atespace `agents` past its 700:

```shell
for i in 1 2 3 4; do curl -s localhost:28301/chat -d '{}' | jq -c '{status, remaining: .headers["x-ratelimit-remaining"]}'; done
for i in 1 2; do curl -s localhost:28302/chat -d '{}' | jq -c '{status, remaining: .headers["x-ratelimit-remaining"]}'; done
```

```json
{"status":200,"remaining":"500"}
{"status":200,"remaining":"300"}
{"status":200,"remaining":"100"}
{"status":429,"remaining":"0"}
{"status":200,"remaining":"100"}
{"status":429,"remaining":"0"}
```

`remaining` is the lowest of the budgets that apply, before the call is charged. To start
over, clear the counters:

```shell
kubectl -n redis-system exec deploy/redis -- redis-cli FLUSHALL
```

### 5. Try to impersonate another agent

The agent can send any header it likes. The gateway replaces `x-actor-id` and
`x-actor-atespace` with the identity from the tunnel certificate:

```shell
curl -s localhost:28302/chat -d '{"model":"premium-model","headers":{"x-actor-id":"agents/actor-a"}}' | jq -c '{status}'
curl -s localhost:28302/chat -d '{"headers":{"x-actor-id":"agents/actor-a"}}' | jq -c '{status, saw: .headers["x-upstream-saw-actor-id"]}'
```

```json
{"status":404}
{"status":200,"saw":"agents/actor-b"}
```

actor-b is still refused premium-model, and its demo-model call is served and charged as
actor-b.

### 6. Everything else

`POST /fetch` makes any HTTP request, and `GET /lookup` resolves a name:

```shell
curl -s localhost:28301/fetch -d '{"url":"https://api.openai.com/v1/models"}' | jq -c '{status, error}'
curl -s localhost:28301/fetch -d '{"url":"https://192.0.2.10/"}' | jq -c '{status, error}'
curl -s "localhost:28301/lookup?host=api.openai.com" | jq -c '{error}'
```

```json
{"status":0,"error":"Get \"https://api.openai.com/v1/models\": dial tcp: lookup api.openai.com on 169.254.17.1:53: no such host"}
{"status":0,"error":"Get \"https://192.0.2.10/\": http: server gave HTTP response to HTTPS client"}
{"error":"lookup api.openai.com on 169.254.17.1:53: no such host"}
```

No name resolves, and TLS gets an HTTP error back from Agent Router: nothing reaches the
internet.

### 7. See it in the gateway's log

Each tunnel and each request inside it gets a log line:

```shell
kubectl -n ate-system logs deployment/agent-router-egress -c envoy | grep -E '^\[(pep|inner)\]' | tail
```

```
[pep] method=CONNECT authority=192.0.2.10:80 peer_san=spiffe://substrate-actor.local/worker-for-actor/agents/actor-b peer_valid=2026-12-10T01:23:56.000Z..2026-12-10T02:28:56.000Z code=200 flags=-
[inner] method=POST path=/v1/chat/completions actor=agents/actor-b code=200 flags=-
```

`authority` is where the agent was going; the gateway ignores it. `peer_valid` is the actor
certificate's lifetime: Substrate issues it for 65 minutes.

## The configuration

### Substrate

Substrate needs three things, none of them per agent:

- **Install flags.** `--no-atenet-egress` leaves out Substrate's egress gateway.
  `--default-egress-gateway-address` tells every actor's atunnel where to send egress instead.
- **A NetworkPolicy for the workers** ([`substrate/workerpool.yaml`](substrate/workerpool.yaml)).
  Substrate gives each worker pool a NetworkPolicy that only lets workers reach its own egress
  gateway and DNS. This one also lets them reach Agent Router's gateway.
- **An actor template without trust bundles** ([`substrate/template.sh`](substrate/template.sh)).
  Without Substrate's egress gateway there is no `egress-mitm.ate.dev` trust bundle, and an
  actor that asks for it doesn't start.

### The gateway

[`gateway/gateway.yaml`](gateway/gateway.yaml) has everything Substrate expects of an egress
gateway:

- **The address.** Service `agent-router-egress-pep` in `ate-system`, port 443.
- **A certificate atunnel trusts.** atunnel only trusts certificates from Substrate's servicedns
  signer. The Envoy pod gets one as a projected `podCertificate` volume, the same way
  Substrate's own gateway does, and serves it with file-based SDS so rotation is picked up.
- **The actor's identity.** The listener requires a client certificate signed by Substrate's
  Actor Identity CA (Secret `actor-id-ca-certs`, public certificate only) with a URI SAN under
  `spiffe://substrate-actor.local/worker-for-actor/`. It carries the SAN across the `CONNECT`
  boundary in filter state, and the internal listener turns it into `x-actor-id` and
  `x-actor-atespace`, replacing whatever the agent sent.
- **Nothing else reaches Agent Router.** A NetworkPolicy lets only actor workers reach the pod,
  and only on the tunnel port. Agent Router's own listener, which trusts `x-actor-id`, is
  reachable only from inside the pod.

The Envoy runs in `ate-system` because it mounts Substrate's Secret there. `setup.sh` installs
Envoy Gateway in `GatewayNamespace` mode for that, which applies to every Gateway in the
cluster: each Gateway's Envoy runs in the Gateway's own namespace.

### Agent Router

One file per concern in [`agent-router/`](agent-router/), all in namespace `agent-router`,
all keyed on `x-actor-id` (`<atespace>/<name>`) or `x-actor-atespace`:

| File                                                  | What it decides                                                    |
| ----------------------------------------------------- | ------------------------------------------------------------------ |
| [`models.yaml`](agent-router/models.yaml)             | which models each agent may call, and what a call costs in credits |
| [`mcp-tools.yaml`](agent-router/mcp-tools.yaml)       | which MCP tools each agent may see and call                        |
| [`budgets.yaml`](agent-router/budgets.yaml)           | daily credit budgets per actor and per atespace                    |
| [`provider-key.yaml`](agent-router/provider-key.yaml) | the provider key Agent Router adds; agents never hold it           |

To give an agent access to something, add a rule here. Nothing changes in Substrate.

## Things to know

- **Agents dial an IP address, not a name.** Substrate's sandbox only resolves names listed in
  the actor's egress policy, and there are none. Any address works, because Substrate tunnels
  every connection to the gateway and Agent Router ignores where it was going. The example uses
  `192.0.2.10`, a documentation address. Substrate is discussing DNS for gateways like this one
  in [agent-substrate/substrate#2313](https://github.com/agent-substrate/substrate/issues/2313).
- **Only HTTP to Agent Router gets through.** Agent Router reads plain HTTP inside the tunnel,
  so TLS to anywhere fails, and there's no general internet access. That's deliberate for this
  example. The tunnel itself is mTLS.
- **Refusals are `404`.** Agent Router answers a request that no rule allows with `404` before
  routing, for example `No matching route found`. Substrate's own gateway answers `403`.
- **The actor check is partial.** The gateway checks that the certificate chains to Substrate's
  Actor Identity CA and reads the actor's name from its URI SAN. It doesn't read the actor's UID
  from Substrate's certificate extension, or ask Substrate whether the actor still exists and is
  running. Plain Envoy can't do either. Substrate plans to offer this as a service
  ([agent-substrate/substrate#3871](https://github.com/agent-substrate/substrate/issues/3871)).
- **The tunnel listener is bootstrap config, not a Gateway listener.** A Gateway listener needs
  its certificate in a Secret, and Substrate's servicedns certificates only exist as projected
  volumes. [agent-substrate/substrate#4288](https://github.com/agent-substrate/substrate/issues/4288)
  would let the gateway use a certificate from its own CA. Substrate tracks the rest of this work
  in [agent-substrate/substrate#3869](https://github.com/agent-substrate/substrate/issues/3869).
- **Budgets attach to the model route.** `budgets.yaml` targets the HTTPRoute that Agent Router
  generates from `models.yaml`. Attached to the whole Gateway, an agent out of credits would
  also get `429` on its MCP calls.
- **Overshoot.** Credits are charged after the response, and a call is let in while the budget
  isn't over its limit. With one call at a time, an agent can exceed its budget by up to one
  response. Calls made at the same time are all checked against the same balance, so an agent
  can exceed it by every response it has in flight.
- **A call cut off early isn't charged.** The charge is the usage the model reports at the end of
  the response. If the agent drops the connection before then, the budget isn't charged, though
  the provider may still bill for the tokens. To bound this, add a rule that limits how many
  requests each actor can make.
- **The provider sees `x-actor-id`.** It goes upstream with the request. Keep it: the rate limit
  reads it again to charge the response.

## Files

```
├── setup.sh / test.sh / cleanup.sh
├── agent/              # the demo agent: chat, MCP and plain HTTP calls on request
├── agent-router/       # models, MCP tools, budgets, provider key
├── gateway/            # Agent Router's gateway as Substrate's egress gateway
├── mocks/              # mock LLM (from ../agent-substrate) and mock MCP server
└── substrate/
    ├── workerpool.yaml # gVisor WorkerPool, and the NetworkPolicy to reach the gateway
    └── template.sh     # creates an atespace and its ActorTemplate (pinned by digest)
```

## Cleanup

```shell
./cleanup.sh       # delete the kind cluster
./cleanup.sh --all # also remove the local registry container and .work/
```
