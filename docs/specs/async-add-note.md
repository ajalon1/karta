## Goal
Make `karta_add_note` return immediately and process the heavy write path asynchronously through the **existing** durable `CaptureQueue` + `run_worker`. Add a poll/wait tool for today. **Also** add the MCP Resources capability with server-pushed `notifications/resources/updated` on note completion, so the moment Droid surfaces `subscriptions/listen`, karta notifications "just work." Gate async behind a config flag (async default). **No changes to `karta-core`.**

## Phase 1 — async add_note + poll/wait (works today)
`handle_add_note` currently calls `karta.add_note_with_clock` synchronously and awaits 6–10+ serial local-LLM round-trips (attrs chat, enriched embed, link chat, an evolve loop, facts embed, slot voting, episode chats). `main.rs::serve` already spawns `run_worker` over `CaptureQueue`; only the MCP tool bypasses it.

```mermaid
sequenceDiagram
    participant Droid
    participant MCP as karta-mcp
    participant Q as CaptureQueue
    participant W as run_worker
    participant K as add_note_with_clock
    Droid->>MCP: karta_add_note(content,sid,turn)
    MCP->>Q: enqueue("add_note",{content,turn},sid)
    Q-->>MCP: queue_id
    MCP-->>Droid: {queued:true,queue_id,status:"pending"}
    W->>Q: claim_next()
    W->>K: add_note_with_clock(content,sid,turn)
    K-->>W: MemoryNote{id}
    W->>Q: mark_done_with_note(row_id,note_id)
    Droid->>MCP: karta_note_status(queue_id,timeout?)
    MCP-->>Droid: {status:"done",note_id}
```

Changes (all `crates/karta-mcp`):
1. **Config** — `src/config.rs`: add `async_add_note: bool`, env `KARTA_ASYNC_ADD_NOTE`, default `true`, parsed like `precompact` (opt-out `0`).
2. **Queue schema** — `src/queue.rs`: add nullable `note_id TEXT` to `capture_queue`; safe migration in `ensure_schema` via `PRAGMA table_info` probe + `ALTER TABLE ... ADD COLUMN`. Extend `QueueRow::from_row` + `get_row`/`all_rows` SELECTs. Add `mark_done_with_note(id, note_id)`. Make `get_row` public (currently `#[cfg(test)]`); add `list_rows(limit)` for Phase 2.
3. **Worker** — `src/queue.rs`: `process_row` captures the returned `MemoryNote.id`; `run_worker` calls `mark_done_with_note`. Add an `"add_note"` event-type arm forwarding `turn_index` from payload (generic capture `_ =>` arm hardcodes `None`).
4. **`handle_add_note`** — `src/tools.rs`: signature `(&KartaHandle, &CaptureQueue, async_add_note: bool)`. Async → validate non-empty, `enqueue("add_note", {content, turn_index}, session_id)`, return `{queued:true, queue_id, status:"pending"}`. Sync fallback → `add_note_with_clock` as today, return `{note_id, status:"ok"}`. `src/server.rs`: store `async_add_note` on `KartaMcpServer`; `karta_add_note` passes `&self.handle`, `&self.queue`, flag.
5. **`karta_note_status` tool** — `src/tools.rs` + `src/server.rs`: params `{ queue_id: i64, timeout_ms: Option<u64> }`. Load row; if `timeout_ms>0`, poll ~50ms up to the timeout for a terminal status; return `{ status: "pending"|"done"|"failed", note_id: Option<String>, error: Option<String> }`.

## Phase 2 — Resources push (dormant until Droid surfaces `subscriptions/listen`)
rmcp gives `SubscriptionContext::sink() -> SubscriptionSink` with `notify_resource_updated(uri)` (filter-enforced against `accepted().resource_subscriptions`), and `#[tool_handler]` preserves user methods in the impl block, so we can override `get_info` and add the subscription/resource methods.

```mermaid
sequenceDiagram
    participant Droid
    participant MCP as karta-mcp
    participant Bus as NoteEventBus
    participant W as run_worker
    Droid->>MCP: subscriptions/listen(karta://note/42)
    MCP->>MCP: accepted_subscription_filter -> Some
    MCP-->>Droid: acknowledged
    MCP->>MCP: listen(ctx): snapshot row 42; subscribe(Bus)
    Droid->>MCP: karta_add_note -> queue_id 42
    W->>W: process row 42 -> done
    W->>Bus: emit NoteEvent{queue_id:42,done}
    MCP->>MCP: listen receives, uri matches
    MCP->>Droid: notifications/resources/updated karta://note/42
```

Changes (all `crates/karta-mcp`):
6. **Event bus** — new `src/notify.rs`: `NoteEvent { queue_id: i64, note_id: Option<String>, status: String, uri: String }` over `tokio::sync::broadcast`; `NoteEventBus` with `emit()`/`subscribe()`. URI scheme `karta://note/{queue_id}`.
7. **Worker emits** — `src/queue.rs`: `run_worker` takes a `NoteEventBus` and emits after `mark_done_with_note`/`mark_failed`. `src/main.rs::serve`: build the bus, pass clones to both the worker and `KartaMcpServer`.
8. **`KartaMcpServer`** holds `note_events: NoteEventBus` (cloneable).
9. **`ServerHandler` overrides** — `src/server.rs` (added to the existing `#[tool_handler] impl ServerHandler` block; macro preserves them):
   - `get_info()`: `ServerCapabilities::builder().enable_tools().enable_resources().enable_resources_subscribe().build()` (custom so macro skips its auto `get_info`).
   - `accepted_subscription_filter(&requested)`: return `Some(filter)` accepting `resource_subscriptions` whose URIs parse as `karta://note/{id}`; else `None`.
   - `listen(context)`: snapshot accepted URIs' current queue state (emit `resources/updated` for already-done ones to close the subscribe-after-complete race), then `tokio::select!` between `context.cancelled()` and the broadcast receiver; on a matching event, `context.sink().notify_resource_updated(uri).await`.
   - `list_resources(...)`: return queue rows as `Resource` entries (uri, name=content preview, description=status).
   - `read_resource(ReadResourceRequestParams{uri})`: parse `karta://note/{id}`, look up the row, return `ReadResourceResponse` with note content + status; `RESOURCE_NOT_FOUND` if absent/unknown.

## Validation
- `cargo test -p karta-mcp` (mock LLM; worker drains fast). Phase 1 tests: async ack + drain → `karta_note_status` done; sync fallback; `turn_index` forwarding; `note_id` column migration.
- Phase 2 tests: `notify.rs` bus round-trip; `accepted_subscription_filter` accepts `karta://note/{id}`, rejects others; `list_resources`/`read_resource` shapes; **E2E push** using rmcp's own in-process client to connect to the server, call `karta_add_note`, issue `subscriptions/listen` for the returned URI, and assert a `notifications/resources/updated` arrives after the worker drains (no Droid needed).
- `cargo clippy -p karta-mcp`, `cargo fmt --check`. Optional live smoke: `karta-mcp --mock serve`.

## Out of scope
- No `karta-core` write-engine changes (no parallelizing serial LLM calls; no "pending" note status in core). Async boundary alone removes caller-perceived latency.
- Legacy `resources/subscribe`/`unsubscribe` (deprecated) not implemented; new `subscriptions/listen` path only. Add legacy later if an old client needs it.
- AGENTS.md session-memory note update is a follow-up for your dotfiles, not this repo.
