# ADR 001 — Ship fa-gateway with free-agent

Accepted for implementation · 2026-12-29

## Context and decision

Concurrent CLI sessions and model consultations share provider credentials and budgets. A process-local limiter in each agent would multiply those limits. Ship two executables from this repository. The agent selects direct or gateway transport. One independent gateway process owns admission, scheduling and accounting for a deployment. Reuse the existing HTTP provider implementation, Stream decoder, provider catalog and Usage calculator. Direct mode remains the default. Gateway mode uses HTTP/SSE, including for Responses. Interactive WebSocket steering is deferred.

## Lifecycle and trust

The local client probes readiness and authenticated access before a turn. Serialize startup with a lock in a shared gateway directory, probe again, then detach a daemon with independent stdio. The server also holds an exclusive lifetime lock. Agents never stop it. A supervisor manages remote gateways and restarts after machine failure. Remote connections require HTTPS and preconfigured credentials. Failure is closed. Never fall back to direct provider traffic.

Standalone local callers share a private token and are trusted to supply their own policy. In managed mode a trusted host signs short-lived identity, endpoint, model, pricing and limit claims. Children inherit the same client independently of their model profile. Keep credentials in memory and out of session files, prompts, request logs and usage records. Use UTC periods and one accounting database per gateway.

## Request contract

POST /v1/requests carries a unique request ID, provider operation, JSON body, credentials and policy. Validate the allowed route and model before dispatch. SSE carries waiting, started, delta, result and error events. The terminal result contains the decoded provider response and usage. Keep partial deltas separate from the final result. The gateway owns upstream throttling. Never replay a partially emitted generation. Track upstream 429 cooldowns and communicate retry delays. Consumers must distinguish temporary throttling, quota exhaustion and outages.

## Scheduling and accounting

Intersect provider, model, user and project limits. Use FIFO within each user and rotate eligible users. Enforce queue limits, wait deadlines and cancellation. Reserve tokens, spend and concurrency atomically before dispatch, then reconcile with actual usage. Retain uncertain charges after an interrupted upstream response. Decline unpriced monetary reservations. Persist usage, request IDs, reservations and cooldowns in SQLite WAL. The queue is transient. A restart releases active slots and preserves uncertain debits. Use one worker per database. Horizontal replication requires coordinated admission and shared durable state.

## Consequences and rollout

Start with one gateway per host or one supervised remote deployment. Check simultaneous startup, concurrent reservations, date rollover, cancellation, SSE chunk boundaries, quota errors, nested calls and direct-mode regression. A provider-specific tokenizer and hard output bounds are prerequisites for guaranteed financial caps. Estimates are operational limits. Future work includes durable replay/status lookup, WebSocket proxying and shared scheduling across replicas.

## Running this implementation

Install dependencies with `bundle install`. Run `bin/free-agent --gateway -p "Hello"` for the default loopback listener, or supply `--gateway=https://gateway.example.org`. Use `bin/fa-gateway start`, `status`, `stop`, `logs` and `stats [--user ID] [--project ID] [--model CONNECTION/MODEL]`. The foreground command is `bin/fa-gateway serve`. Set FA_GATEWAY_HOME to choose the daemon state directory. The optional gateway config.json contains host and port. FA_GATEWAY_HOST and FA_GATEWAY_PORT override those values for an explicitly launched server. Use the matching URL on the client.

Example agent config.json (limits are illustrative)

```json
{
  "gateway": {
    "enabled": true,
    "url": "http://127.0.0.1:7842",
    "autostart": true,
    "queue": {"mode":"wait","max_wait_seconds":120,"max_per_user":10,"max_size":50},
    "identity": {"user_id":"42","project_id":"8"},
    "quota": {"user":{"requests_daily":100},"project":{"cost_usd_monthly":50}},
    "provider_limits": {"concurrency":4},
    "max_output_tokens": 2048
  },
  "rate_limit": {"rpm":30,"tpm":20000}
}
```

Each model catalog entry can have its own rate_limit. Rate keys are rpm, rph, rpd, tpm, tpd, input_tpm, output_tpm and concurrency. Quota keys combine cost_usd, requests or tokens with _daily or _monthly. Choose wait, reject or wait_forever. A monetary quota fails closed for operations without a usable price and reservation method, including image editing and decisions. Token admission estimates one token per three serialized bytes. USD reservation uses the full byte length. Groq rate windows exclude reported cache hits after reconciliation. Output reservation uses an explicit request limit or defaults to 4096 tokens when token or cost limits are enabled. Successful usage replaces the estimate. Unknown usage retains its reservation. Only upstream HTTP 429 before streaming can trigger an automatic retry, at most twice.

Use FA_GATEWAY_SECRET (at least 32 bytes) on the managed server and the signing application. Bind the server behind a TLS terminator for remote deployment. The client receives FA_GATEWAY_TOKEN through its environment. POST /healthz and /v1/requests carry the token in the JSON body to accommodate large signed model catalogs. The server checks the exact model and URI against the signed catalog. Credentials travel with the HTTP request to the trusted gateway. Never enable request body logging. Each running gateway requires an exclusive directory, separate from the session home.
