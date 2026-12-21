# Agent Service

## Overview

The Agent service is the AI layer of ZAQ. Configured agents own tool selection and
response formulation; shared Actions own knowledge search, translation and reranking.
The service also handles confidence scoring, prompt security and ingestion helpers.

Configured agents are runtime-managed. There is no built-in Default Agent fallback.
`Zaq.Agent.Supervisor` starts:
- `DynamicSupervisor` (named `:Zaq.Agent.AgentServerSupervisor`)
- `Zaq.Agent.ServerManager`

`ServerManager` maintains long-lived `Jido.AgentServer` runtimes. Runtime names are opaque
process identifiers; conversation history is selected separately through an explicit,
Engine-issued conversation binding.

Provider normalization and model-spec assembly are centralized in
`Zaq.Agent.ProviderSpec` + `Zaq.Agent.Factory`. Provider-specific ReqLLM translation
lives behind the static `Zaq.Agent.ProviderSpec.Registry`; consumers do not branch on
provider identity.

**Important**: Agent modules must never be called directly from BO LiveViews.
All calls from BO use `Zaq.NodeRouter.dispatch/1` with `%Zaq.Event{}` and supported
domain actions so they work in single-node and multi-node deployments. Follow the
[dispatch contract](../architecture.md#noderouter--critical); existing generic
invoke handlers/helpers are legacy, not the convention for new calls.

---

## Entry Point Decision Tree

Before writing any new agent-service code, verify which entry point already covers your case:

| I need to… | Use |
|---|---|
| Ask a configured agent with its tools, history and lifecycle | `Executor.run/2` → `Factory.ask_with_config/4` |
| Make a focused, tool-free one-shot LLM transformation | Keep generation in its owning Action/module; dedicated translation/title calls use `ProviderSpec.operation_runtime/1` for canonical authentication and adapter options. Do not add a generic Factory generation wrapper. |
| Execute a configured agent | `Executor.run/2` — handles server presence, config loading, factory delegation |
| Build a response from pipeline output | `Outgoing.from_pipeline_result/2` — do not construct response maps inline |
| Store or read conversation turns | `Zaq.Agent.History` — `build/1`, `entry_key/2` |
| Resolve provider credentials or endpoint URL | `get_ai_provider_credential/1` then `Factory.build_model_spec/1` — nowhere else |
| Translate a provider name to a ReqLLM atom | `ProviderSpec.reqllm_provider/1`; generation uses `ProviderSpec` for model and options regardless of the owning entry point |

Extend an entry point only when the operation belongs to its documented
responsibility. A one-shot translation is not a configured-agent session and
does not belong in `Factory` merely because it generates text.

Datasource file tools and communication attachments may return records with signed
`materialization_handle` values and data-source `provenance_ref` values. Tools
that need content should redeem materialization handles through
`Zaq.Materialization` rather than accepting records with embedded events or
constructing cross-service events inline. For communication media, including IMAP
email attachments, persisted conversation history stores durable source metadata,
not handles or bytes. Engine-authorized canonical projections are hydrated by
Channels before reaching Agent. `InputPrompt` formats both current Records and
history metadata, omitting the internal source payload. History aliases use the
same logical agent-server scope as tool callbacks, including incremental refresh
and completion synchronization. Tool calls expand aliases only on schema-declared
paths before validation. An unknown alias skips the Action and returns a tool
error so the model can copy the exact reference or repeat the lookup in the same
turn. To count these rejections, filter Jido's `[:jido, :ai, :tool, :rejected]`
telemetry event by `error_type: :unknown_opaque_alias`. The event does not include
the reference. Legacy descriptors without trusted source facts remain
display-only; Agent never constructs provider locators from prompt text.

---

## Module Responsibility Map

Use this to decide where new code belongs. When a function would violate the "Does NOT own" column, find the correct module first.

| Module | Owns | Does NOT own |
|---|---|---|
| `ProviderSpec` | Generic provider facade, normalized runtime context, model/option assembly and static runtime-behavior selection | Agent lifecycle, LLM calls, credential storage, provider-specific branches |
| `ProviderSpec.Registry` and provider implementations | Static provider selection and pure provider-specific ReqLLM translation | Credential lookup/selection, authorization, OAuth protocol, HTTP, persistence |
| `Factory` | Model spec assembly (`build_model_spec/0,1`), `ask/ask_with_config`, generation opts | Provider/URL logic (delegated to `ProviderSpec`), credential resolution, pipeline orchestration |
| `Executor` | Configured-agent lifecycle, config loading, factory delegation, `:answering` status broadcast | LLM call details, response struct construction |
| `StreamEvents` | Request-local stream reduction, accepted-answer correlation and native-input evidence dispatch, buffered updates, trace/tool capture, model/measurement extraction | Typed evidence conversion, artifact extraction (delegated to `TraceEvidence`), server lifecycle, provider config, database persistence or outcome finalization |
| `TraceEvidence` | Bounded metadata/result preparation, supported artifact externalization, legacy JSON persistence conversion | Action execution, event collection/correlation, authorization or database persistence |
| `ServerManager` | `AgentServer` start/stop/lookup per configured agent id | Provider logic, URL handling, answer building, branching by agent type |
| `Api` | `NodeRouter` dispatch entrypoint, PromptGuard gate, `:validating` status broadcast, route decision | Business logic beyond routing |
| `Status` | Ordered intermediate upserts routed via NodeRouter to Channels | Orchestration, agent lifecycle, UI logic, PubSub subscription |
| `History` | Conversation turn storage and retrieval helpers | LLM calls, pipeline logic |

**`ServerManager` state discipline**: state must be minimal. If a variable exists only to trigger future behavior, use `Process.send_after/3` instead of storing it in state.

**Security**: `nil` person_id is never an implicit permission grant. Any function that filters data by person must default `skip_permissions: false` and require an explicit opt-in for admin access:
```elixir
skip_permissions = Map.get(context, :skip_permissions, false)
# Never: skip_permissions = is_nil(person_id)
```

`context.actor` is the only supported caller identity for configured-agent tools
and workflow steps. Use `ActorNormalizer` to read person and team IDs from the
trusted actor, including actors loaded from JSON. Do not read caller IDs from
flat context keys or model parameters. A tool parameter may identify a target;
it does not supply authorization. For example, `Accounts.History` honors an
explicit target person only under `context[:skip_permissions] == true`.

Configured-agent tool calls carry `actor.configured_agent_id` from the runtime.
This identifies whose tool grants to check while preserving the original caller's
identity for the target tool's own permission checks.

---

## Configured-agent execution flow

The [incoming routing sequence](message-lifecycle.md#incoming-routing-overview)
shows how Engine admits execution and selects the Agent hop through `NodeRouter`;
Channels does not initiate a separate Agent dispatch after capture.

```
User question (BO Chat / Channel)
  → Engine incoming routing (:route_incoming_message)
  → Api.handle_event/3  (:run_pipeline)     ← final agent role boundary; runs on agent node
      → PromptGuard.validate/1              ← blocks prompt injection (single gate)
      → Status.broadcast(:validating)       ← PubSub → ChatLive
      → normalizes channel-resolved Incoming.person into Event.actor
      → explicit or Engine-resolved configured agent_selection
      → Executor.run/2  (agent_id: N)
          → Status.broadcast(:answering)    ← PubSub → ChatLive
          → Factory.ask_with_config/4
          → StreamEvents.consume/3           ← realtime updates + trace/measurements

  → %Outgoing{} → Router.deliver → WebBridge.send_reply → PubSub → ChatLive

```

The `:run_pipeline` event name remains a compatibility contract; it only executes
configured agents. Missing/invalid selection returns a safe error and follows the
existing outcome finalization path without starting a runtime. Internal workflow
runs also require an explicit configured agent. Scoped `Default` continues to
inherit routing rules; exhausted inheritance resolves to `None` in Engine, which
does not request an Agent hop. See [incoming routing](engine.md#incoming-message-routing).

Automatic busy-input controls use that same explicit configured identity when
locating a live request. A canonical input without it is refused; it cannot target
a synthetic `:answering` runtime or another configured agent's request. Existing
principal/grant, exact-incarnation and receipt/finalization checks remain in force.

### Status broadcast ownership

The confidential `:processing_status` Agent action reads existing Person-bound
runtime leases and returns canonical user-message references privately to Engine.
`RequestControl` uses `Factory.request_state/2` to distinguish pending generation
from uncertain finalization. No public caller receives runtime targets or a new
application-side request archive. Engine queries all available Agent nodes, checks
input membership in the authorized conversation and projects only `:active`, `:idle`
or `:unknown` through Channels, independently of the displayed history page.

Consumers may opt into `notify_execution_lifecycle` through trusted pipeline options.
`StreamEvents` reports `:execution_started` only on native `request_started`, not on
dispatch or ask-handle acquisition. Agent API reports safe `:submission_accepted` for
accepted no-answer inputs and `:submission_rejected` for failed asynchronous admission
through the existing ordered Status/Channels boundary. These are consumer-neutral
lifecycle facts; only Channels translates them into a web protocol. Agent API forwards
the option to Executor for final response mapping.

Each module broadcasts its own stage — orchestrators broadcast nothing:

| Stage | Owner | Notes |
|---|---|---|
| `:validating` | `Api` | after PromptGuard passes; before routing |
| `:retrieving` | `SearchKnowledgeBase` | when the configured agent invokes search |
| `:answering` | `Executor` | before `Factory.ask_with_config` |

---

## Modules

### Status (`Zaq.Agent.Status`)
- `broadcast/4,5` — ordered synchronous Channels upsert for intermediate stage and
  streaming edits; awaiting partial edits prevents a delayed edit from replacing
  the complete final answer delivered through the synchronous return hop.
- `broadcast/5` accepts an optional `tool_steps:` snapshot. It validates each
  entry through `Zaq.Contracts.ToolStep`, places the public list in
  `Outgoing.metadata[:tool_steps]`, and never retains it in Incoming metadata.
  StreamEvents explicitly supplies the current projection on subsequent edits.
  Omitting the option preserves the existing no-snapshot message shape.
- Accepts `%Incoming{}` or `nil`; a non-Incoming context map raises. The caller
  supplies the fourth-argument `node_router` module.
- Routes the PubSub broadcast via `NodeRouter.dispatch/1` to BO so the broadcast executes on the BO node where `ChatLive` is subscribed — safe for multi-node deployments where the agent node and BO node are separate
- Broadcasts `{:status_update, request_id, stage, message}` to `"chat:<session_id>"` — same topic and format `ChatLive` already handles
- Nil or incomplete context is silently ignored — missing context never crashes the pipeline
- Injectable via `status_module:` opt in `Api` and `Executor`; inject a `FakeNodeRouter` (calls `apply/3` locally) in unit tests to avoid real RPC

### Agent API + Executor
- `RequestControl` is the shared internal control boundary: Engine-authorized
  principal/grant checks, exact native-request/PID targeting, durable input queueing and
  Jido invocation live there rather than being duplicated by execution consumers.
- Steer/inject require the live runtime's same trusted principal; a request ID
  alone never grants control. A supplied execution scope must match the runtime
  binding. Controls without a fresh canonical input dispatch confidential
  `:authorize_execution_control` to Engine, rechecking the literal active Person
  and current grants. New canonical steer/inject inputs pass `:admit_execution`
  once, then use their recorded admission rather than reauthorizing the root.
  Runtime PID and actual Jido ID fences remain
  authoritative for steering/injection. Non-Person legacy controls require the
  same explicit kind/subject principal as their registered owner.
- Canonical controls require a separately Engine-admitted `conversation_binding`
  in the control request, matching its content. The Agent queues a private receipt
  before calling Jido with `extra_refs` containing stable input/execution UUIDs.
  `StreamEvents` records consumption only on the actual `input_injected` event;
  queued acknowledgement is never treated as an answer. Receipt persistence
  failure remains an execution error, not a successful consumption claim.
  Runtime refusal (including PID death after queueing) records a rejected receipt
  through Engine before returning failure; consumption winning that race remains
  authoritative and is never overwritten by rejection handling.
  Incoming/busy admission alone may return a private live-handoff disposition after
  definitive native `idle`/`closed` nonacceptance or Engine finalization-before-queue.
  Rejection is persisted first; consumed inputs, generic timeout, overflow, mismatch,
  unavailable/replaced runtime and admission failures never trigger it.
  Low-level `:steer_request`/`:inject_request` retain their native refusal behavior.
  Agent API reserves the same incarnation's FIFO history lease within its local
  completion session, waiting at most 60 seconds (or a shorter incoming deadline).
  Expired/dead waiters are removed; completion publishes synchronized context before
  granting the next lease. Accepted waiters and reservations survive history-access
  loss. Engine then prepares one immutable-receipt-linked root with a fresh
  capability. Only its creating caller replaces the trusted binding and enters the
  normal Executor path, adopting rather than reacquiring the reserved lease.
  The internal handoff result/reservation is never public outgoing metadata or a
  scheduler; crashes do not resume it, and ambiguous starts are not retried.
  Native completion already visible during discovery follows ordinary admission.
- A provider-ingressed explicit input from the active root's Person uses that
  same control path before creating new status messages. Lookup matches canonical
  transcript/Person scope and immutable configured-agent identity. ServerManager
  snapshots live actor/scope/configured-agent incarnations; Factory reads the native
  active ID and status outside the manager. Canonical root UUIDs and the bound Jido
  request ID come from the exact process-owned history lease, not archived traces.
  Stream-derived phase labels never decide activity or authorize controls.
  Exact-incarnation admission pins protect already accepted targeting; native admission remains authoritative
  after discovery (which does not eliminate check-then-steer races). Busy admission
  races in Executor fall back to the exact active PID/Jido request; legacy
  unscoped runs retain busy rejection. Queued receipts stop the return hop and
  never finalize a second public answer.
- `InputPrompt` shares attachment formatting between ordinary execution and incoming
  steering. Admission checks the original content before formatting the native
  payload with the exact runtime's opaque aliases. Stable receipt UUIDs prevent
  canonical refresh from duplicating that attachment-bearing input.
- `Zaq.Agent.Api` is the role boundary entrypoint used by `NodeRouter.dispatch/1`
- Channel requests require an Engine admission binding with non-empty conversation ID,
  user-message ID and finalization token. Missing or malformed bindings return
  `{:error, :invalid_conversation_binding}` before prompt processing, status or execution.
  Internal workflow runs with `provider: nil` remain exempt. There is no whole-exchange
  persistence fallback; Engine verifies the admission capability during finalization.
  Canonical bindings also carry an exact private `execution_id`, propagated through
  native input refs, history reads, receipt consumption/rejection and finalization.
  Input UUIDs alone never select arbitrarily between a rejected receipt and its
  recovered root. No execution capability is exposed in inspection or tool results.
- `:run_pipeline` is a single entrypoint with three sequential responsibilities:
  1. **Guard**: `PromptGuard.validate/1` — if it fails, returns a guard-blocked `Outgoing` through the standard persist + channels return-hop path (same delivery flow as regular pipeline responses)
  2. **Signal**: `Status.broadcast(:validating)` — fired once after the guard passes, before routing
  3. **Execute**: a configured `agent_id` is required for `Executor.run/2`; missing selection is finalized as a safe refusal, not a default runtime.
- `event.assigns["agent_selection"]` is produced upstream by Engine incoming routing. It may come from transient BO Chat explicit selection (`source: "bo_explicit"`) or persisted routing policy (`source: "channel"`, `"topic"`, `"provider"`, `"global"`, etc.). Agent API consumes both the same way.
- Both `prompt_guard:` and `status_module:` are injectable via event opts for testing
- `Zaq.Agent.Executor` loads the explicitly selected configured agent, ensures server presence, broadcasts `:answering`, delegates dispatch to `Factory`, then consumes stream events through `StreamEvents`
- **Auditability rule (mandatory):** Engine admits and persists the incoming user message before Agent dispatch. `Zaq.Agent.Api` then finalizes the returned success or handled failure against that user-message ID before scheduling `:deliver_outgoing`. If finalization fails, the API returns `{:error, {:persist_failed, reason}}`, logs a sanitized reason, and does not deliver the generated answer. Agent keeps trace collection request-local; handled failures retain the trace at finalization, while process/node crashes are a separate durability guarantee.
- **Assistant identity:** accepted streams obtain their selected root's Engine UUID
  before assistant-bearing output. API rechecks that reservation before finalizing
  channel-bound responses, including nonstreaming and pre-stream handled failures.
  A contradictory outgoing or persisted UUID blocks delivery; persistence must not
  silently replace live identity. `assistant_message_id` remains the reservation,
  while `persisted_assistant_message_id` records an actual persisted answer UUID.
  An explicit no-answer finalization result retains that evidence key with nil;
  older acknowledgements lacking an answer-identity field leave it absent.
  A legacy acknowledgement without that UUID does not manufacture persistence
  evidence. Queue acknowledgements carry the active root's assistant UUID but do
  not finalize another answer. Provider edit handles and request/input IDs remain
  separate; internal provider-less calls keep their existing non-persisting path.
- Runtime sync actions also enter through `Zaq.Agent.Api` and call `Zaq.Agent.RuntimeSync`:
  - `:configured_agent_updated`
  - `:configured_agent_deleted`
  - `:mcp_endpoint_updated`
  - `:agent_skill_updated`
  - `:agent_skill_deleted`
- Registered tool `message.upsert_incoming_routing_rules` creates, updates, or clears incoming-message routing rules by dispatching to the Engine node. It accepts a required `rules` list; single-rule updates use a one-item list, e.g. `%{rules: [%{channel_config_id: 12, topic_id: "INBOX", routing_mode: "agent", configured_agent_id: 34}]}`. This is the same command used by BO routing screens and workflows.

### Configured Agents (`Zaq.Agent` context)
- Schema: `Zaq.Agent.ConfiguredAgent` (`configured_agents` table)
- BO CRUD route: `/bo/agents`
- Chat selector route: `/bo/chat` top bar dropdown
- Key fields: `name`, `job`, `model`, `credential_id`, `temperature`, `top_p`, `model_max_context_tokens`, `enabled_tool_keys`, `enabled_mcp_endpoint_ids`, `enabled_skill_ids`, `conversation_enabled`, `strategy`, `advanced_options`, `active`
- Sampling is explicit per agent (new defaults `0.0`/`0.9`) and overrides duplicate JSON keys. Factory does not inherit global sampling or credentials. The synthetic answering agent explicitly populates its own fields from global settings before entering the shared lifecycle.
- The BO form groups Name, Conversation enabled and Active at the top. Sampling, iterations, idle timeout, context window, strategy and the existing JSON editor live in collapsed Advanced options; validation errors expand it.

### Skills (`Zaq.Agent.Skills` context)

BO-managed skills built on **Open Agent Skills**, using Jido's *stateless* skill surface
(`Jido.AI.Skill.Spec`, `Loader`, `Diagnostics`, `Prompt`, `AgentIntegration`, and native
`Actions.Skill.*`).

**Lifecycle: DB → validate → Spec → index → `load_skill`**

1. **Declaration.** `Zaq.Agent.Skill` (`agent_skills` table) is the source of truth: `name`
   (kebab-case, unique), `description` (**required**), `body` (markdown), `provided_tool_keys`
   (ZAQ `Tools.Registry` keys), `allowed_tools` (OAS tool names), `enabled_mcp_endpoint_ids`,
   `resource_root`, `tags`, `active`. BO CRUD at `/bo/skills`;
   agents attach via `enabled_skill_ids` (array, no FK — ghost ids dropped at runtime).
2. **Validation** (`Zaq.Agent.Skills.Validation`). Field shape is validated **by Jido's
   `Loader`**, not by ZAQ regexes: attrs are serialized to SKILL.md text and round-tripped
   through `Loader.parse/3` (strict). This guarantees what we store is exactly what a real
   SKILL.md produces. **Why the round trip:** Jido's validators are `defp`, reachable only via
   `Loader.parse/3` on text — there is no `Skill.validate(%Spec{})`.
3. **Seam** (`Skills.to_spec/1`). Each record → `%Jido.AI.Skill.Spec{}` with
   `body_ref: {:inline, body}`. Invalid records are **skipped and logged**, never fatal to boot.
   ZAQ tool/MCP concepts never enter the Spec.
4. **Native prepared index.** Factory calls `Jido.AI.Skill.AgentIntegration.prepare/1` with
   `Skills.to_specs/1` and appends the returned `index` to the configured agent's job prompt.
   Skill bodies are not eagerly injected; Jido supplies the catalog and runtime tool context.
5. **Native skill actions** (`Jido.AI.Actions.Skill.LoadSkill` and `LoadResource`). The model
   pulls full instructions and resources on demand through Jido's runtime tool context.

**Two kinds of "tools" — kept apart on purpose:**
- `provided_tool_keys` (ZAQ) — registry keys ZAQ *provisions* on the agent when a skill is
  attached. Unioned by `provisioned_tool_keys/2`. This is what actually installs tools.
- `allowed_tools` (OAS) — tool *names* the skill may use. Stored and rendered into the prompt,
  **not enforced** in Part 1 (enforcement needs per-skill request scoping — a Part 2 item).

**Why validation round-trips through Jido.** Jido owns OAS field-shape validation and rejects
over-long fields in strict mode. ZAQ serializes DB-backed skills to `SKILL.md`, parses them back,
and rejects lossy fields such as `allowed_tools` so persisted skills remain import/export safe.

**Body size** is capped at write time (`Zaq.Agent.Skills.Limits`, global config
`:agent_skills`): a hard token cap and an un-gameable byte cap. A loaded body
stays in the agent's context for the server's life, so this protects the very window progressive
disclosure exists to preserve.

**Runtime config boundary:** server state owns structural runtime config. The `runtime_config`
stored in `Jido.AgentServer.status/1` is authoritative during asks for model/provider,
credentials, LLM options, and context-window settings. Registered tools live in Jido's
strategy config; Factory's pre-request hook derives the tool execution budget from those
live modules' optional `tool_timeout_ms/0` declarations, with the inherited strategy
default as a floor. It writes strategy config before Jido builds the worker runtime
config: ask options are not a supported timeout override. Hot registration/removal
affects the next request, and removing the last declaration restores the default.
`Factory.ask_with_config/4` falls back to `Factory.runtime_config/1` only when a
server has no stored runtime config, and propagates fallback errors.

**Dynamic skill refresh:** skill content is the only per-request refresh. On each ask, Factory
re-runs `Jido.AI.Skill.AgentIntegration.prepare/1` for the current attached skills, rebuilds the
skill index in the prompt, and merges only Jido's reserved skill/resource `tool_context` entries
into the caller's existing context. Caller actor, permissions, conversation metadata, and
context-window data are preserved.

Factory and RuntimeSync pass `paths: []` when preparing DB-backed specs, preventing filesystem
skill discovery even when every attached record is invalid and `Skills.to_specs/1` returns `[]`.

**RuntimeSync owns tool registration:** attaching or detaching skills reconciles native
`LoadSkill`/`LoadResource` through `RuntimeSync.sync_agent_configured_tools/3`. If a request sees
current skills but the corresponding native tools are not registered on the server, Factory returns
an explicit runtime-sync error rather than issuing a request with an unusable skill catalog.

**Accepted behaviors (intentional — do not "fix"):**
- A skill **edited mid-loop** serves its pre-edit body for the in-flight request; the next ask
  rebuilds the spec.
- A skill **deleted while a conversation is using it** does not retract — the body is already in
  that conversation's context. It leaves the index on the next ask.
- **MCP endpoints stay eagerly provisioned** at attach time, not at activation (Part 2 M6 weighs
  lazy connection on telemetry).

### Skill resources (`Zaq.Agent.Skill.Resources`)

Pure path derivation for a skill's resource files. Files live in a flat `{slug}/` folder
under the globally configured Skills data-source folder — there is no separate storage
mechanism and no hardcoded `.agents/skills/` prefix.

- `default_root/1` — `{slug}` derived from `Skill.name`
- `root/1` — the skill's effective root: the stored `resource_root` when present and safe,
  else `default_root/1`. Skill deletion removes manifest-listed files from this root,
  not the directory itself
- `destination/2` — `{root}/{basename}`; the client filename is reduced to a bare basename
  so directory components and traversal segments cannot survive
- `slug/1` — defensive normaliser; identity for any persisted skill, since Jido already
  constrains `name` to `~r/^[a-z0-9]+(-[a-z0-9]+)*$/`
- Runtime resources live in `agent_skill_resources`. The row is the authoritative manifest
  entry exposed to Jido: `provider_resource_id` is the opaque provider `id`, with `name`,
  `resource_type`, `size`, optional MIME type, and modified time.

**The module never touches the filesystem.** It derives path *strings* only; resolution and
the authoritative containment check belong to the `:ingestion` role, the only node
guaranteed to have the volume mounted. The sanitising here is a shape guard, not a security
boundary — `FileExplorer.resolve_path/2` still rejects traversal independently.

`resource_root` is **sticky**: written once on the first successful upload and reused
thereafter, so renaming a skill does not orphan files already uploaded under the old name.

**Write path (BO):** `SkillsLive` resolves `Skills.resource_location/1`, then writes through
the configured data-source provider via `NodeRouter.dispatch/1` and `:data_source_create_file`.
The first successful write pins `resource_provider`, `resource_config_id`, optional scope/folder
fields, and `resource_root` on the skill. Each successful upload also stores an
`agent_skill_resources` row with the canonical data-source document id and selected resource
classification. Later global config changes do not move or retarget existing skill resources.

**Asset file types:** assets intentionally accept any file format, including files without
an extension. The BO picker advertises "Any file" and omits HTML `accept` rather than
maintaining an incomplete extension allowlist. Reference and script classifications retain
their extension compatibility checks; upload size/count limits still apply to assets.
HTML `accept` is only a picker hint, not a security boundary. Accepting a file for storage
does not guarantee the model can consume it; runtime resource policy and model capabilities
determine supported content.

**Staged uploads on an unsaved skill.** Resources can be added before a skill exists, as
soon as a name is typed — the name is all the destination needs. Those entries are held in
the LiveView's own upload buffer (uploaded to the server, deliberately **not** consumed) and
written by `save_skill/2` once the record exists, against the name as *saved* rather than
the one typed at staging time. A failed save keeps entries staged so the operator can
correct and retry.

No staging directory is created on the volume, so an abandoned form leaves nothing to clean
up. The temp file is owned by the `UploadChannel` process (via `Plug.Upload.random_file/1`),
which monitors the LiveView; when the LiveView dies the channel stops and `Plug.Upload`
deletes the file. Note the guarantee comes from `Plug.Upload`'s process ownership, **not**
from `UploadTmpFileWriter.close/2`, which only closes the handle.

Staged entries must be dropped whenever the form changes which skill it is about —
`new_skill`, `select_skill` and `reset_form` all call `drop_staged_resources/1`.
`consume_uploaded_entries/3` consumes *every* done entry in the config, so a leftover entry
would otherwise be written into the next skill the operator touches.

**Delete path (BO):** deleting a skill snapshots its persisted resource rows before deleting
the skill row, then deletes each data-source document by its stored provider resource id.
Removing one file from the Skill UI uses the same stored id and removes the DB row only after
the provider delete succeeds. Runtime resource listing never scans directories.

### Native `load_skill` / `load_skill_resource`
- `Factory.runtime_config/1` calls `Jido.AI.Skill.AgentIntegration.prepare/1` with DB-backed
  runtime specs and `Zaq.Agent.Skill.ResourceProvider`.
- `RuntimeSync.sync_agent_configured_tools/3` treats `Jido.AI.Actions.Skill.LoadSkill` and
  `Jido.AI.Actions.Skill.LoadResource` as managed tools so attaching/removing the last skill hot
  patches a warm server.
- `Factory.ask_with_config/4` forwards Jido's reserved skill/resource tool context on each ask.
- The ZAQ resource provider returns `resource_type` with both list and load callbacks so agents
  can distinguish references, assets, and scripts without deriving meaning from paths.
- The provider's `:list` callback reads only `agent_skill_resources`, returning an empty list for
  a resource-less skill. The `:load` callback resolves the stored id through `get_document`,
  receives a fresh `materialization_handle`, and immediately calls `download_document`; handles
  are never persisted.
- Both callbacks resolve only an active skill with the exact, case-sensitive spec name.
  They never fall back to substring/description search or normalize a missing name.
- Skill resources are private through ordinary file access but readable through the skill loader.
  After validating the active skill and its persisted resource manifest, the provider explicitly
  sets `skip_permissions: true` only on its document-read context, preserving the requesting actor.
  This works regardless of the requesting person's identity, including absent identity; it does
  not create grants, make files public, or elevate other tools or the shared execution context.
  Jido still owns session activation and listed-resource selection; existing activation lifetime
  semantics are unchanged. Resource contents enter the model context and may appear in answers,
  so this privacy boundary does not hide those contents from people using the skill.
- Runtime integration enables Jido's binary resource policy. The provider decodes ZAQ's base64
  data-source transport into raw bytes and supplies filename, MIME type, and decoded size so Jido
  can validate and project supported images and files into model-facing content parts.
- Skill resource bytes are removed from JSON traces and persisted separately as trace artifacts;
  the trace retains only resource metadata.

### Runtime Sync (`Zaq.Agent.RuntimeSync`)
- Owns runtime orchestration after configured-agent, MCP endpoint, and skill mutations.
- Responsibilities:
  - configured agent create/update/delete runtime handling
  - MCP endpoint update fanout to impacted configured agents
  - skill update/delete fanout (tool re-sync) to impacted configured agents
  - hydration/sync of MCP assignments into running agent runtimes
  - unsync of MCP assignments when endpoint is disabled/deleted
- Exposes a single orchestration boundary so BO code dispatches events and does not call low-level runtime modules directly.

### MCP Context (`Zaq.Agent.MCP`)
- Context boundary for MCP endpoint CRUD and related orchestration entrypoints
- Works with RuntimeSync/MCP runtime modules instead of exposing low-level runtime operations to BO callers

### MCP Runtime IDs + Signal Adapter (`Zaq.Agent.MCP.Runtime`)
- Owns deterministic runtime endpoint id mapping:
  - DB endpoint id `123` -> runtime id `:"mcp_123"`
  - runtime id `:"mcp_123"` -> DB endpoint id `123`
- Owns runtime registration/sync/unsync adapters used by RuntimeSync.
- Implements the MCP signal adapter pattern: BO/system-config changes produce one agent-domain event (`:mcp_endpoint_updated`) that RuntimeSync translates into runtime operations.

### MCP Endpoint Schema (`Zaq.Agent.MCP.Endpoint`)
- Ecto schema for persisted MCP endpoints and runtime linkage fields
- Source of truth for endpoint records used by runtime sync

### MCP Signal Adapter (`Zaq.Agent.MCP.SignalAdapter`)
- Normalizes MCP update/delete signals before runtime sync orchestration
- Keeps BO/system-config mutation payload contracts stable for agent-runtime consumers

### Tool Registry (`Zaq.Agent.Tools.Registry`)
- Code-defined allowlist of tool keys and modules
- Runtime validation of selected tools
- Three-state tool capability check via `LLMDB` (`capabilities[:tools].enabled`):
  confirmed support, confirmed lack of support, or unknown metadata. Unknown capability
  does not block tool/MCP selection; the BO warns about possible runtime failures.

Document processing keys sit under `ingestion.*`. Select individual tools
(`convert_document_to_markdown`, `chunk_content`, `generate_embeddings`,
`store_embedded_chunks`) or `index_document` on the configured Agent. Storage
and indexing both require a current Back Office super admin. Pass the whole
Record from `GetDocument` to `DownloadDocument` to retain format metadata
and signed ancestry. The Agent relays embedding vectors as scoped `vec_`
aliases; pass the returned value unchanged to `StoreEmbeddedChunks`.
Workflow and direct Action calls continue to use numeric lists.
When composing conversion and storage, pass converted `content` unchanged as
`StoreEmbeddedChunks.markdown`, including when the value is a scoped `doc_`
reference. `IndexDocument` instead returns a `root_job_id`; enable
`basic.get_job_status` to monitor indexing from the Agent.
See the [ingestion contracts](ingestion.md)
for the supported formats, bounds, and resume behavior.

Enable `ingestion.set_document_watch` on an Agent to start or stop watching
one signed file or folder Record or a nonempty batch. Pass the Records from
Channels unchanged and set `watching` to `true` or `false`. The call requires a
current Back Office actor with access to the selected Records. See
[watch state and provider deltas](ingestion.md#public-api-zaqingestion) for eligibility
and provider behavior.

### DataSource Success Payload Contract
- Any successful DataSource bridge callback must return one of these shapes only:
  - `{:ok, %Zaq.Contracts.RecordPage{...}}`
  - `{:ok, %Zaq.Contracts.Record{...}}`
  - `{:ok, map}` where the map wraps at least one `%Zaq.Contracts.Record{}` or `%Zaq.Contracts.RecordPage{}` value (for example `%{record: %Record{...}}`, `%{result: %RecordPage{...}}`, `%{status: "updated", record: %Record{...}}`).
- Returning raw provider payload maps as success responses is not allowed.
- This contract applies to new operations added in any module implementing `@behaviour Zaq.Channels.DataSourceBridge`.

The `data_source.list_documents` Action lists one page of file and folder metadata.
Use `config_id` and `scope_id` to select a source and `parent_id` to open a folder
using its returned record ID. Omit `parent_id` for the source root. Replace old
`path` inputs with the folder's canonical ID when updating a workflow.
When `pagination.has_more?` is true, pass `pagination.cursor` as `page_token`
with the same listing arguments. A page can contain zero visible records and still
have a continuation. `count` is the number of records in the current page.
For `GetDocument`, pass the record's `id` as `document_id` with the same provider
and configuration. Pass its `materialization_handle` to `DownloadDocument` or the
complete signed record to update, permission, and delete Actions.

The `data_source.update_document_permissions` Action is usable by agents and workflow action
steps. It requires a loaded provenance-bearing file or folder Record and dispatches through
Channels so the provider bridge owns the mutation. Disk delegates ACL writes to Storage.
After a successful bridge write, Channels notifies Ingestion to refresh indexed-document
permission projections. Inherited and unmentioned direct grants are preserved; provider bridges
without safe permission mutation support return `:unsupported`.

`Zaq.Agent.Tools.Sheets.FormatSheetRange` applies or copies cell formatting through Channels.
Its key `data_source.format_sheet_range` must be selected explicitly; registry
membership does not enable it for existing agents.
It requires `provider`, `spreadsheet_id`, a finite sheet-qualified destination `range`,
and exactly one of `format` or `source_range`. Optional `config_id` selects a
datasource configuration. To highlight a cell, use `range: "Sheet1!B4"` with
`format: %{background_color: "#FFFF00"}`. To match headers, use
`range: "'sheet 1 copied'!A1:G1"` with `source_range: "Sheet1!A1:G1"`.
Source and destination must be in the same spreadsheet with matching row and
column counts. These constraints appear in the exported schema descriptions and
are enforced at runtime; the typed Zoi schema retains a top-level object.
The Action embeds the connector's shared style schema and validates styles and mode
selection before dispatch. The connector validates range syntax and dimensions
before making any provider request.

Explicit `format` must be nonempty. Colors use `#RRGGBB`; supported styles include text,
alignment, wrapping, number format and named border edges. Omitted properties
remain unchanged, and explicit `false` removes bold or italic. Values and formulas
are preserved. Success requires `status: "formatted"` and a spreadsheet Record
with nil content, destination range and applied field summary. A copy also includes
`source_range` and reports `applied_fields: ["format"]`, without claiming inspected styles.

Qualify a follow-up cell such as `B4` with a known tab or use `inspect_sheet`;
never assume the first tab. Creation, value writes and formatting are separate
operations. If formatting fails after earlier writes succeed, report partial
success. For matching existing styles, provide `source_range` rather than inventing
formatting. The server-side `PASTE_FORMAT` operation excludes data validation and
does not copy column widths. It preserves values and formulas but replaces the
destination cell formatting. The Action does not inspect source styles, restore
previous formatting, duplicate sheets, copy between spreadsheets, apply conditional
formatting, or change spreadsheet structure. It also satisfies the workflow
Action contract without a custom Step or workflow registry. The existing Sheets
authorization and connector confirmation behavior is documented in
[Channels](channels.md#data-source-api-actions).

### Built-in Agent Tools (`Zaq.Agent.Tools.SearchKnowledgeBase`, `Zaq.Agent.Tools.GetKnowledgeBaseChunks`)
- Tool implementations exposed to configured agents through `Tools.Registry`
- Availability remains controlled by enabled tool keys and provider capabilities
- `SearchKnowledgeBase` requires `query` and accepts optional `search_mode`:
  `hybrid` (default) runs vector and keyword retrieval concurrently and fuses
  each language's results; `semantic` uses vectors without keyword search or
  fusion; `keyword` uses lexical retrieval without embeddings or fusion.
  Keyword/hybrid require nonempty, meaningful `lexical_terms`, preserving names
  and identifiers. Clauses match independently (OR), without first-N or length
  truncation. Semantic search does not require lexical terms.
- Language discovery remains in Ingestion's ETS inventory. One internal
  `TranslateKnowledgeQuery` call prepares mode-appropriate queries for detected
  languages using `ProviderSpec`; `simple` passes the originals through without
  generation. Missing translations are not silently retried untranslated.
  Successful language results retain the existing per-language errors and
  `partial` flag. A failed hybrid leg fails that language rather than silently
  falling back to single-mode search.
- The internal workflow-compatible Actions are
  `Zaq.Agent.Actions.SemanticKnowledgeSearch`, `KeywordKnowledgeSearch`,
  `FuseKnowledgeResults` and `RerankKnowledgeResults`. Invoke them through
  validated `Jido.Exec` execution. They reuse Ingestion's queries, access
  filtering and weighted RRF; none is automatically exposed in `Tools.Registry`.
  Fusion accepts ranked retrieval lists and retains redacted candidates' ranks
  without re-exposing their measured scores. Search orchestration owns a linked
  supervised cancellation tree and runs nested validated Actions inline in it;
  caller cancellation and deadlines terminate both active retrieval legs.
- After all languages are merged and deduplicated, the configured RAG model
  re-ranks the complete authorized candidate set against the original query.
  This applies to every mode, including keyword; hybrid re-ranks after fusion,
  not just its vector leg. Unconfigured re-ranking is an exact no-op. A configured
  model failure is a search error, not partial success or an implicit fallback.
  Denied placeholders are never sent for inference. Model `rerank_score`, RRF
  score, backend keyword score and measured cosine distance remain separate.
- Optional positive-integer `max_total_results` defaults to `100`, globally
  across languages/legs, and is enforced only after re-ranking alongside the
  caller token budget. The tool requires trusted `context_window.max_context_tokens`
  and currently allocates one fifth of it, rounded down, to returned chunks.
  Missing/invalid caller capacity returns `:context_budget_unavailable`; capacities
  below five yield a zero result budget. This is a fixed-share heuristic, not
  remaining-capacity accounting; shared runtime allocation is deferred to
  [#915](https://github.com/www-zaq-ai/zaq/issues/915). It is an output ceiling, not a retrieval-candidate
  budget or guaranteed count; increasing it cannot bypass the token budget.
- Search returns direct matches only, never automatic section siblings.
  Accessible matches already contain usable content, not just references. Tool
  descriptions instruct agents to use it directly, avoid near-identical parallel
  searches without distinct information needs, and stop when evidence is sufficient.
  Both knowledge tools declare deduplicated `sources` from returned chunks. Each
  entry has a citation `path` and may have a filename `label`. Denied chunks can
  still declare their path but do not supply a label. Agents cite sources they
  use with `[[source:path]]`. StreamEvents collects successful tool declarations
  for web streaming and passes them through Executor for finalization. Unknown
  paths and uncited declarations do not produce badges. Opening a citation still
  requires authorization.
  Accessible chunks carry `chunk_id`, `previous_chunk_id` and `next_chunk_id`.
  The exact fetch tool `GetKnowledgeBaseChunks` (key `answering.get_knowledge_base_chunks`)
  accepts a nonempty list of positive integer `chunk_ids`; use a one-item list
  for one chunk, or previous/next IDs for incremental context expansion.
  Follow neighbor IDs returned by search or fetch; never infer contiguous ID ranges.
  Avoid fetching content already visible unless refreshing it or recovering pruned
  context. This is model guidance, not automatic suppression of repeated requests.
  It returns full requested accessible chunks in first-requested order, deduped,
  plus `count` and `unavailable_ids`. It performs no search, re-ranking, automatic
  expansion or search-budget truncation. Missing, stale, denied and out-of-source
  IDs are unavailable without distinguishing the reason. Every fetch rechecks
  trusted permissions and source scope. See [Ingestion](ingestion.md#knowledge-chunk-navigation)
  for adjacency and ID lifetime.
  Search, exact fetch, and knowledge overview derive access from the same actor
  and keep source restrictions separate from explicit permission bypass.
  Permission regression coverage exercises all three search modes, fetch, and overview
  through real Ingestion/SQL checks, including person/team grants, nil identity,
  trusted bypass, source restrictions, and revocation between search and fetch.
  The configured-agent navigation test uses a controlled external provider to
  verify missing-only retrieval; it does not establish autonomous model compliance.
- Persisted configured agents keep explicit tool selections: enable the
  fetch key alongside search when desired; deployment does not grant it silently.

### Conversation Recall Tool (`Zaq.Agent.Tools.Accounts.History`, key `accounts.fetch_history`)
- Recalls the requesting person's past conversations by topic (`query`) and/or time
  window (`last_n_days` integer or ISO `from_date`/`to_date`), grouped per conversation
  with titles
- Caller identity comes from `context.actor`; the `person_id` target parameter
  is honored only on `skip_permissions` runs.
- Doubles as a workflow action (`use Zaq.Engine.Workflows.Action`)
- Both `conversations[].messages[]` and flat `messages[]` preserve Conversations'
  structured `author` and `timestamp` metadata beside unchanged message content.
  Nested messages also retain `inserted_at`; flat results keep insertion-time
  chronological ordering. Directory attribution is resolved by the domain, not
  by this Action. The already-required summary read also supplies the window,
  avoiding a second directory lookup for the same conversation's messages.

### Person Notification Action (`Zaq.Agent.Tools.People.NotifyPerson`)
- Executes through `Jido.Exec.run/3`, including the private People authentication gateway.
- Trusted context `event_opts: [confidential: true]` suppresses Engine notification and
  Channels delivery events from NodeRouter observers. Only this boolean is forwarded;
  action parameters cannot supply event options or override the fixed action.
- Sent/skipped workflow payloads retain their shape, including nullable delivery/thread
  fields and echoed message/content. The authentication gateway returns only live challenge descriptors.
- Confidential errors are diagnosed at dispatch before Jido logging using safe phase,
  exception module and source module/function/arity; raw reasons and arguments are omitted.
  They return safe, non-retryable structured execution errors. Ordinary error strings remain compatible.

### Resource Query Tool (`Zaq.Agent.Tools.Resources.QueryResources`, key `resources.query`)
- `Zaq.Engine.Resources.Fields` supplies the output, filter, search and sort field lists for the tool definition and validation. Agent dispatches both `describe` and `query` to Engine, which owns schema bindings, authorization and database access.
- Omit `fields` to return all allowlisted output fields for resources the caller can read. Invalid output fields, filter keys and sort fields return a validation error with the corresponding allowlist and a correction hint.

### BO User Notification Tool (`Zaq.Agent.Tools.Accounts.NotifyUsers`, key `accounts.notify_users`)
- Sends one subject/body to BO users selected with `resources.query` by dispatching a `:notify_users` event to the Engine node.
- The tool accepts the `resources` list from `resources.query` with `resource_type: "user"`; only each user's `id` is trusted, and Engine resolves canonical account emails before Channels delivery.
- `resources.query` user search covers `username`, `email`, and `portal_consent`; exact filters are `role_id`, `must_change_password`, and `portal_consent`.
- The `user` resource is private, so callers need normal resource permissions or explicit machine/admin `skip_permissions: true` context.

### Message History Persistence Tool (`Zaq.Agent.Tools.Conversations.PersistMessageHistory`, key `conversation.persist_message_history`)
- Persists one user or assistant message into the Engine conversation history via `NodeRouter.dispatch/1`.
- Accepts either an existing `%Zaq.Engine.Messages.Incoming{}` routing envelope or generic routing fields (`channel_id`, `provider`, `author_id`, `thread_id`, `message_id`, `metadata`).
- Also accepts delivery aliases from notification workflows (`channel`, `channel_identifier`, `message`, `sent_message`). When an `Incoming` struct is supplied, other routing fields are not required.
- Defaults the stored message role to `"assistant"` so workflows can persist assistant-initiated notifications or follow-ups without creating a fake user turn.
- Conversation creation/reuse is delegated to `Zaq.Engine.Conversations.persist_message_history/2`, which consumes the same Channels-computed conversation identity as admission.

### Composed Action execution (`Zaq.Agent.Tools.ActionContract`)

`execute/4` normalizes parameters and delegates validation, retries, timeouts, and
execution to `Jido.Exec.run/4`, preserving the original result/effects. When trusted
context contains `tool_call_id` and a trace destination, each call creates a UUID
child segment and inherits `tool_invocation_path` and `on_tool_event`. Native root
IDs remain opaque; child IDs are `zaq.<base64url(root)>.<UUID>...` with the explicit
path retained as the structural source of truth. Internal Jido retries share that
invocation; separate executions get distinct child IDs. The pure
`Zaq.Contracts.ActionInvocation` contract owns the shared path/ID mapping used by
this boundary and workflow admission; it neither executes nor authorizes calls.

An arity-one `on_tool_event` receives existing Jido `tool_started` / `tool_completed`
envelopes. The default sends to `tool_event_sink: {:pid, consumer}` with Jido's
request/run correlation, without acknowledgements or tracing waits. Custom
callbacks override that route and receive redacted metadata-only evidence suitable
for synchronous workflow recording. The default route preserves supported typed
artifact payloads until the existing trace artifact projection externalizes them.
Result tuples are normalized only in evidence; outcome and duration are explicit.
Unknown runtime objects are omitted, not inspected. Missing tracing context keeps
execution untraced; callback errors never replace the Action result.

`TraceEvidence.metadata/1` prepares arguments and custom-callback evidence;
`TraceEvidence.result/1` retains supported typed bytes for the native stream only.
Their shared bounded traversal reuses Observe redaction, Record metadata and tool
error summaries without changing tagged envelopes. Generic transport sanitization
is not interchangeable: its tuple, struct and truncation contracts differ.

Knowledge search preserves its supervised deadline and zero-retry/inline child
execution options while forwarding only tracing keys through its existing narrow
context allowlists. Browsing uses the same boundary for screenshot folder/file
creation. Skill resource loading uses it for GetDocument/DownloadDocument without
changing the scoped permission bypass, actor, resource selection or decoded bytes.
Trace evidence redacts materialization handles and provenance capabilities; custom
workflow-style callbacks receive metadata, never inline loaded resource content.
Record evidence reuses `Record.metadata/1`'s public-field projection, excluding
provider `raw` payloads even when they contain a second copy of resource content.
Known Jido Action errors retain their bounded message through the shared tool
error formatter; exception details, workflow diagnostics and unknown struct
internals are not included in child error evidence.

`IndexDocument` accepts signed Channels files or folders, singly or in a
batch, and returns a root job ID once enqueue succeeds. Enable
`basic.get_job_status` to monitor that ID; see [background job status](engine.md#background-job-status).
Indexing executes outside the Agent turn. The tool trace retains the attempt
ID and enqueue result without copying the downloaded Record.

Document processing traces show which inputs were supplied and distinguish
input validation from execution failures. Known failures have a stable code
and message. Traces omit document bytes, vectors, capability values and raw
error details. A presence flag describes the tool arguments captured in the
event; it does not mean the input passed validation.

Agent tool results replace large downloaded strings and converted Markdown
with scoped `doc_` references before model transport. Pass these references
unchanged in the documented content fields. The Agent restores the original
values before Action validation and rejects references outside their runtime
scope. Direct Action and workflow calls continue to use full content values.

### Runtime Factory (`Zaq.Agent.Factory`)
- Standard runtime agent for all configured agents
- Supports per-request runtime tool/module selection and LLM options
- Supports runtime server configuration via system-prompt signal
- `runtime_config/1` builds structural inspection configuration. Actor-bound
  `runtime_config/2` is the lifecycle entrypoint: it dispatches the persisted
  AI-provider configuration ID and trusted actor to Engine's confidential
  `:resolve_ai_runtime_credential` action. Engine loads provider configuration and
  resolves the associated Connect credential once; Factory translates that single
  result into runtime authentication without calling Engine/System contexts locally.
- Stores `context_window` runtime state (`max_context_tokens`, fixed `tokens_per_character`, safety margin) and forwards it through Jido `tool_context` for each request transformer run
- Model-facing signed-value aliases use `OpaqueAliases`' existing schema traversal.
  With Zoi 0.18.11, defaults remain metadata on the underlying schema; traversal
  must not require the removed `Zoi.Types.Default` wrapper or apply defaults itself.

### Server Manager (`Zaq.Agent.ServerManager`)
- Ensures server presence and reconciles tracked runtimes.
- `ensure_server/4` requires `actor:` alongside configured agent, opaque server ID and optional `Jido.AI.Context`. Conversation-backed calls also provide `history_binding: %{conversation_id: id}`. Older arities return `{:error, :missing_execution_actor}`; they never create an anonymous runtime.
- An explicit custom `config:` provider resolves `:agent_server_drain_timeout_ms`
  through `Zaq.Config` when a runtime is created. The resolved timeout stays with
  that incarnation through warm reuse and credential-triggered shutdown, and is
  discarded when it is untracked. `Executor.run/2` forwards this option. Calls
  without a custom provider retain the application-configured timeout at shutdown.
- `Zaq.Identity.ExecutionActor` validates the shared contract: canonical `person.id`, or explicit `kind` (`bo_user`, `channel_subject`, `anonymous`, `system`) plus nonblank `subject`. JSON string-key actors normalize to the same identity. Conflicting/malformed declarations return `:invalid_execution_actor`, not a fallback identity. This validates identity shape, not authentication; only trusted origins may assert actors.
- Executor passes one effective actor to runtime creation and request tool context. API rejects missing/invalid raw declarations before deriving permissions or invoking an agent; permissive enrichment cannot discard conflicting aliases first.
- Cold starts pass actor context to `Factory.runtime_config/2`, which synchronously asks
  Engine to resolve Connect authentication before spawn. The confidential envelope is
  excluded from observer/workflow broadcasts. The server retains the resulting runtime
  options while `ServerManager` tracks only credential, effective Person, selected grant,
  and expiry identifiers. Supplied history remains cold-start-only; warm requests never
  resolve credentials again.
- Warm reuse requires both a stable actor identity and the same conversation history binding. `:execution_actor_mismatch` or `:history_binding_mismatch` leaves the existing server unchanged, even when configuration would otherwise trigger replacement. Unverifiable runtimes are rejected. Tool/MCP refreshes do not rebind identity.
- Connect derives Person identity from the trusted effective Actor, never from the opaque
  runtime name or history binding. Structured selection failures propagate without
  legacy/global fallback. A non-Person identity never implies permission bypass.
- `:connect_credential_mutated` events synchronously enter the local `ServerManager`.
  Person grant changes match effective Person plus credential (including org-fallback
  runtimes); credential and org-grant changes conservatively match the credential. The
  manager fences admission before stop/drain and acknowledges only afterward. Draining
  runtimes cannot be returned, and recreation remains lazy.
- Authentication expiry uses an incarnation-bound timer and the same local fence/drain
  path. A restarted manager stops children that survived under the dynamic supervisor
  before accepting them as reusable runtimes.
- An unexpected AgentServer crash terminates its active history-lease owner with
  `{:agent_runtime_down, reason}`, interrupting an Executor blocked on stream events.
  The monitor and lease must identify the same runtime PID. Pending lease waiters
  still receive `{:error, :stale_runtime}`; steering-only callers, released owners
  and managed stop/drain paths retain their existing behavior. Lease-free workflow
  and nested-agent calls retain their outer step/tool timeout boundaries.
- Executions fail closed when a live server lacks its cached runtime configuration;
  the warm path never reconstructs configuration or resolves authentication.
- Runtime lifecycle details (hot patch vs stop-only + lazy restart) are documented in [Architecture → Configured Agent Runtime Lifecycle](../architecture.md#configured-agent-runtime-lifecycle).
- Channel reachability policy for `conversation_enabled` is documented in [Channels Service → Conversation Agent Eligibility](channels.md#conversation-agent-eligibility).

### Runtime Sync Strategy (Hot Patch vs Restart)
- Runtime sync strategy is summarized in [Architecture → Configured Agent Runtime Lifecycle](../architecture.md#configured-agent-runtime-lifecycle).

### Atom Safety + Capacity Guards
- MCP runtime endpoint ids create atoms at runtime; safeguards are enforced before registration.
- Guardrails:
  - atom-memory usage threshold: `>= 85%` blocks new endpoint atom creation
  - endpoint hard cap: `2000` MCP endpoints
- These checks are implemented in `Zaq.Agent.MCP.Runtime` and must remain centralized there.

### Stream Events (`Zaq.Agent.StreamEvents`)

Nested Action lifecycle events enter the same request stream as native tool events.
The canonical collection retains `invocation_path`, `parent_id`, and `origin` on
both starts and completions; no second child collection or ID reconciliation is
used. Child sequence/iteration envelopes use zero as a synthetic fallback, with
first-observed collection order and the parent's displayed turn retained. Nested
activity does not change public status labels, root tool counts, or source/result
aggregation. Consumed completions survive request failure; unresolved starts become
unknown at termination. The consumer never waits for events emitted after closure.
Nested document Records are externalized by `TraceEvidence.externalize/4` through
the existing trace artifact path. StreamEvents retains flat relationships and turn
correlation; presentation owns tree construction. `StreamEvents.json_safe/1` remains
a compatibility delegate to the helper's unchanged legacy serializer, including
struct tags and inspection fallbacks; it is not a security sanitizer.
Content-part and Record extraction compose for mixed payloads, and content-part
artifact metadata is built only after Record bytes have been removed. Nested
artifacts are marked optional diagnostics; Engine owns their limit/validation
policy and records omission reasons without failing an otherwise valid answer.

`ToolStep.project/1` and `from_trace/1` omit explicit nested diagnostics before
applying public identity/display limits. Both live and final publication and
history reload therefore retain root-only public steps. Classification uses
hierarchy/origin metadata, never a native ID prefix or a tool-name guess.
- Reduces `Jido.AI.Agent.ask_stream/3` events into one request result consumed by `Executor`.
- `tool_calls` is the sole request-local invocation collection. Its records keep
  private arguments/results/timestamps alongside explicit native `invocation_id`,
  first-observed `sequence` and normalized `outcome`. Legacy private `id` fallback
  does not establish public invocation identity. Replay handling, late-start
  protection and terminal settlement all operate on these same records. Private
  trace rows use an explicit field allowlist retaining `invocation_id`, `sequence`
  and `outcome` alongside existing evidence. Starts are traced at first observation;
  terminal settlement updates those same rows, including unfinished `unknown` calls.
  Existing finalization persists this evidence; public reload presentation reuses
  `ToolStep.project/1` rather than storing another snapshot.
- Derives ordered public `tool_steps` through the shared pure
  `Zaq.Contracts.ToolStep.project/1`, never a second invocation map. The same
  projector serves live Status updates and final Channels delivery. Native event
  interpretation remains in Agent; Contracts validates and projects normalized facts.
  Each public step is a string-keyed JSON-safe
  map with `id`, `kind: "tool"`, `name`, `label`, `sequence`, `state`, and optional
  nonnegative integer `duration_ms`. Strings are bounded to 256 UTF-8 bytes;
  invalid/overlong invocation IDs are omitted, never truncated or replaced by
  event IDs or tool names. Display strings are shortened safely. Sequence is
  positive, assigned at first observation within one request and stable on replay;
  completion-only events also receive an entry. Correlation stays in the envelope.
- Public states are `running`, `succeeded`, `failed`, and `unknown`. Tagged native
  `{:ok, value}` / `{:ok, value, effects}` completions succeed; tagged
  `{:error, reason}` / `{:error, reason, effects}` completions fail. Bare completion
  results are treated as successful for compatibility; the payload is not searched
  for incidental error-like keys. Known terminal tool facts never regress on a late
  start or replayed completion.
- `unknown` means only that a started invocation had no observed completion before
  an explicit request-terminal event. The native runner emits batch starts before
  executing tools concurrently and publishes completions after collecting the batch:
  an active worker exit can therefore leave even an actually successful tool with
  no observed completion. Request failure preserves known tool outcomes, never
  infers tool failure, and never triggers retry/cancellation from a step state.
  There is no separate interrupted state or request-exhaustion protocol here.
- Eligible snapshots are published through the existing synchronous Status upsert
  while reducing events; terminal settlement never forces an intermediate edit.
  Only the last published snapshot is retained
  for emission deduplication. StreamEvents and Executor
  carry canonical `tool_calls`, not parallel public snapshots, through success,
  handled-error and suppressed partial results. No-tool/pre-stream canonical
  results use `[]`. Agent API preserves private evidence for Engine finalization;
  Channels API then derives `Outgoing.metadata[:tool_steps]` on the final delivery
  copy, leaving the original internal result unchanged. Legacy messages without
  canonical tool calls keep their existing metadata shape.
  Arguments, output values, error details, credentials and artifacts are excluded
  from the step value. Adapter translation/rendering and persisted/history snapshots
  (including legacy projection) are separate downstream increments.
- Native ReAct event order relies on upstream `jido_ai` PR #370's dedicated worker
  directive, included in the current lock. Do not substitute generic per-event
  Emit tasks or add a ZAQ lifecycle/reorder workaround. See the
  [native ordering diagnostic](../operations/native-event-ordering.md).
- Broadcasts buffered realtime updates through `Status.broadcast/5` so all channels
  keep using the same channel update flow. Executor resolves the connector's
  secret-free `live_updates` policy once through Engine before stream consumption.
  The reducer owns one shared interval for `stream_delta`, `reasoning` and
  `tool_call` triggers. Defaults are all enabled with a 100 ms minimum interval;
  text additionally requires more than 20 newly buffered bytes. A disabled trigger
  cannot initiate an edit but its information may appear in another edit's snapshot.
  Disabling time limiting retains byte batching. All-off suppresses these streamed
  updates, not progress/status notifications: API, Executor, tool-authored progress
  and `execution_started` status keep their existing behavior and do not consume
  the reducer's interval. There is no timer, replay queue or separate publisher.
  Segment changes, terminal events and enumerable exhaustion finalize evidence,
  not forced intermediate display. Final answers/errors still use normal delivery.
  The result's internal `answer_published?` flag requires a submitted nonblank
  answer snapshot; whitespace and reasoning never suppress a stream error.
  Answer snapshots are retained separately from reasoning. After a partially
  published stream fails, internal `pending_answer` carries any outstanding
  answer snapshot into Executor's normal terminal delivery, not another streamed
  update. Fully published answers retain the empty suppressed terminal body;
  canonical failure evidence is preserved in both cases.
- Captures a uniform top-level message trace list, including content/reasoning segments and tool calls.
- `Factory.after_tool_call/3` uses `MediaResultTransformer` to wrap materialized
  communication media in `ReqLLM.ToolResult`, preserving the application-visible
  output while projecting supported images, PDFs, and UTF-8 text into model-facing
  ReqLLM content parts.
- `StreamEvents` extracts accessed media bytes from the `:tool_completed` result
  or `ReqLLM.ToolResult.output` into `trace_artifacts`, then removes content from
  its JSON trace copy.
- Extracts `measurements`, `model`, and sanitized `agent` metadata from the stream result; token counts come from stream usage.
- Turn/model-call measurements include native `llm_started`/`llm_completed`
  evidence, including tool-only calls without text deltas. Repeated lifecycle
  events are deduplicated by call identity; legacy delta-only consumers retain
  their fallback counts.
- Correlated tool starts/completions preserve known arguments across repeated or
  late starts and retain completed status/results. Completed trace rows are
  updated by tool-call identity, rather than duplicated by replayed events.
- Executor preserves accumulated trace, tool/LLM calls, artifacts, measurements, model and
  agent metadata when the stream returns a handled failure, so Engine can persist the
  available evidence without incremental database writes.
- A runtime that returns a handled stream failure is stopped rather than reused, keeping
  the next request's cold history consistent with the persisted history that excludes the
  failed turn. Cleanup is incarnation-fenced: a stale failing request cannot stop a newer
  replacement process registered under the same opaque runtime name.
- Executor supplies the actual Jido request handle to StreamEvents for stream and
  receipt correlation; legacy direct stream consumers retain their incoming-ID
  compatibility path. Stream reduction, broadcasts and final private diagnostics
  remain, but no application-owned request-observations archive is retained.
- Production steer/inject calls target the live runtime PID and actual request
  ID, not a reusable server name. Dead/removed incarnations are rejected; native
  expected-request controls enforce acceptance without a presentation status gate.
  Live-chat information uses outgoing response metadata; history inspection uses
  Engine-authorized persisted `Message` / `ExecutionRecord` data. The unused Agent
  `:inspect_request` action has been removed.

### Provider Spec (`Zaq.Agent.ProviderSpec`)
- Generic facade for provider normalization, model specs and runtime options
- `known_provider?/1` owns catalog/adapter recognition separately from execution
  fallback, so telemetry consumers do not inspect LLMDB or ReqLLM registries
- Selects pure Agent-owned implementations through `Zaq.Agent.ProviderSpec.Registry`;
  adding provider-specific ReqLLM behavior does not add branches to the facade
- Keeps OAuth protocol and selected-grant identity in Connect's separate OAuth behavior
- Builds provider spec maps and generation options consumed by `Factory`
- Dedicated decision evaluation requires catalog execution metadata and a compatible
  ReqLLM evaluation adapter; it never uses generation-provider fallback. Generation-only
  sampling options are omitted. ZAQRouter declares runtime and operation metadata and
  delegates decision and reranking execution to ReqLLM's shared catalog gateway.
- Dedicated transcription uses the global transcription pair and requires a catalog
  execution contract plus a ReqLLM transcription adapter. It retains the configured
  provider and endpoint and omits generation sampling. Unknown models fail without
  falling back to a chat model or another provider.
- Dedicated reranking resolves catalog models before generation-provider fallback,
  retaining provider identity, aliases and execution contracts for ReqLLM's shared
  adapters. Generation rejects catalog models explicitly marked non-chat; native
  ReqLLM adapters retain their identity, while catalog-only chat models may use the
  existing OpenAI-compatible path with an explicit configured endpoint, even when
  their provider supports a different operation natively. Agent runtime preflight
  delegates to the same model-spec resolution
- Resolves configured-agent provider configuration through
  `Zaq.System.get_ai_provider_credential/1` only on legacy/local paths; during lifecycle
  startup it translates Engine's secret-free provider projection plus the already-resolved
  Connect result and does not query System or select Person versus global grants
- Keeps OpenAI-compatible fallback behavior in the default runtime implementation so
  other modules do not branch by provider

### Decision evaluation (`Zaq.Agent.Actions.EvaluateDecisions`)

Evaluates supplied text or JSON state against named questions using the global
decision model. It is one reusable Workflow Action; agent use requires explicit
enablement of `general.evaluate_decisions`. It does not fetch data, grant access,
or replace the invoking agent's chat model.

`questions` maps string IDs to `type`, `instructions` and type-specific fields:
`choice` uses named `criteria`, `score` uses an ordered list of distinct rubric
labels, and `boolean` optionally sets a probability `threshold` (default `0.5`).
Boolean values use an inclusive `probability >= threshold` comparison. Scores
may be fractional indices between zero and the last rubric index.

Successful output is `%{decisions: answers}`. Each named answer contains `type`
and `value`. Choice/score answers include nullable `confidence` and
`probabilities`; choice probabilities are keyed by option ID and score
probabilities by zero-based index strings. Partial distributions remain partial,
zero is preserved, and missing probabilities are never invented or renormalized.
Boolean answers retain `probability` and the applied `threshold`.

The model-facing tool schema includes the full question union, required fields,
typed choice criteria and examples. Zoi remains the runtime validator; the Action
exports the two dynamic map-value schemas explicitly because Zoi's key/value-map
JSON encoder omits them. Parameter validation applies through both Jido and direct
workflow execution. It does not infer types or repair malformed question shapes.

No model selection, endpoint, credential or sampling override is accepted in
tool arguments. System/Connect and ProviderSpec resolve the configured runtime;
ReqLLM owns inference and wire protocols. Invalid inputs fail before inference.
Missing configuration, refusals, malformed/incomplete answers and provider errors
fail the whole operation with bounded `decision_*` errors, without raw provider
content. HTTP and Action failures are marked non-retryable; an explicit workflow
retry is a separate potentially billable invocation. Trusted callers can bound
HTTP execution with a monotonic `decision_deadline`; normal Jido execution owns
the outer timeout and cancellation. See [system configuration](system-config.md)
for model ownership and migration.

### Audio transcription (`Zaq.Agent.Actions.TranscribeAudio`)

Accepts `record: {materialization_handle: ...}` or a lazy file Record. Agent use
requires explicit enablement of `general.transcribe_audio`; the semantic Record
pipeline resolves opaque aliases. The Action invokes `DownloadDocument` as a
nested Action for lazy inputs. Source handlers apply their normal authorization
using trusted caller context. Nested traces record the lifecycle without the
handle or audio bytes.

A trusted, in-memory file Record from an earlier workflow step can supply its
materialized bytes directly. This includes Records restored from a completed
step's [workflow checkpoint](workflows.md#completed-step-replay).
JSON-supplied content is rejected because Record
provenance does not sign the bytes. Both paths decode declared base64 and check
filename, audio MIME type, container signature, nonempty bytes and a 25 MiB limit
(or a smaller artifact or catalog-declared model upload limit).

The global transcription pair and ProviderSpec resolve the runtime. ReqLLM owns
transcription requests, with no automatic retries and a 30-second deadline that
trusted callers can shorten. Jido and StepRunner retain execution ownership.
The Action declares a 60-second agent-tool budget for source materialization and
inference; Factory discovers it through the shared per-tool timeout contract.
Success returns only `%{text: transcript}`; empty transcripts and failures return
bounded `transcription_*` codes without provider payloads or audio.

### Image transcription (`Zaq.Agent.Actions.TranscribeImage`)

Use the `general.transcribe_image` agent tool or a workflow Action node with a
`record` and a non-blank `prompt`. The prompt can ask for visible text, an image
description, or other text grounded in the image. The Action sends the prompt
and image to the model configured in **System Config → RAG → Image to text**.
The model must support multimodal text generation through ReqLLM.

The Action accepts a lazy file Record or a signed handle (including an agent's
opaque alias). Lazy inputs use `DownloadDocument` under the caller's access
rules. A workflow can also pass a trusted materialized file Record, including
one restored from a completed step. Serialized inline bytes are rejected.

The Action accepts PNG, JPEG, GIF, and WebP up to 25 MiB, subject to lower source
and provider limits. Inference has a 30-second deadline and is not retried.
Success returns `%{text: text}`. The Action rejects responses marked as incomplete
or refused, even if they contain text. Invalid Action parameters return Jido
input validation errors. Execution failures return `image_transcription_*`
codes without image bytes, credentials, or provider payloads.

### Query Filters (`Zaq.Agent.QueryFilters`)
- Canonical helper module for retrieval filter normalization and composition
- Prevents ad-hoc filter shaping across retrieval callers

### Citation Normalizer (`Zaq.Agent.CitationNormalizer`)
- `normalize/3` rewrites validated document and memory markers into numbered references. It removes unknown and unfinished markers.
- Answer streams normalize a copy of each cumulative display snapshot against declared retrieval sources. The raw answer stays available for Engine finalization and runtime history.
- Returns `%{body: String.t(), sources: [normalized_reference()]}`
- Supports custom memory labels via opts (defaults: `"llm-general-knowledge"`, `"llm-reasoning-inference"`, `"llm-linguistic-normalization"`)

### Conversation History (`Zaq.Agent.History`)
- `entry_key/2` — builds string keys for history map entries in the form `"<iso8601>_<index>_<role>"`
- `build/1` — converts history map to sorted `[LangChain.Message.t()]` list; handles `:user` and `:bot` roles

### Message presentation (`Zaq.Agent.InputPrompt`)

- `render_message/2` formats normalized message data once when supplying live,
  queued/steered, or restored text to Jido. Author/time do not enter Jido `refs`;
  existing UUID/execution references continue to serve identity and deduplication.
- User messages keep their unchanged body and attachment presentation, followed by
  `[Input context: "<escaped directory name>"; person <id>; sent <provider time>]`.
  Insertion-time fallback is labelled `recorded`, not `sent`; missing identifiers
  and timestamps are omitted. Names are single-line JSON-quoted data with bracket
  delimiters escaped, not instructions or authority.
- Assistant messages use their original response body without added attribution.
  Legitimate body text and attachment functionality are preserved. Attachment
  formatting continues to use the exact runtime's opaque aliases for both roles.
- `workflow.run_agent` forwards ordered Records as incoming attachments. It leaves
  their handles unresolved. The receiving agent sees them through the ordinary
  attachment presentation path and can request content with its enabled tools.
- Persisted input uses the authorized stored-message projection, never a fresh
  clock or later incoming timestamp hint. For non-persisted Engine-resolved input,
  only an existing trusted source time is shown; otherwise the time annotation is
  omitted. See [Engine's attribution contract](engine.md#conversations).
- Native system/tool payloads and tool-call structure remain intact. Already
  retained entries are not rerendered, and loaded names are not refreshed on
  directory edits. RequestTransformer receives
  formatted text for budgeting; it does not add or update these annotations.
- Factory composes `InputPrompt.system_instruction/0` with the configured job and
  skill index through `runtime_system_prompt/2`. Existing initial configuration
  and `ensure_system_prompt/2` → `Jido.AI.set_system_prompt/3` synchronize it without
  a separate prompt-update mechanism. The instruction remains static: input
  annotations are reference-only, and responses use the configured output format
  without added attribution or message wrappers.

### History Loader (`Zaq.Agent.HistoryLoader`)
- The [Engine lifecycle gates](engine.md#message-lifecycle-gates) distinguish
  execution authorization from factual capture, context reads and finalization.
  Agent runtime lease acquisition is a separate concurrency boundary, not another
  implementation of Engine permission policy. Compatibility names such as
  `HistorySync.admit/4` still acquire that lease; `execution_admission/4` obtains
  and carries Engine authorization within the live session.
- Loads initial context for runtime agent cold starts
- Legacy reads use `Conversations.list_agent_history/1`, retaining completion
  filtering, scope, ordering and the 500-row fetch cap. Conversations batches
  directory attribution; HistoryLoader only converts and renders the results.
- Canonical input authorization runs once before Agent status/guard side effects
  through confidential Engine `:admit_execution`. `HistorySync` carries that result
  only in its owning live completion session, keyed by binding, Person identity and
  exact input content. Standalone canonical Executor calls enter the same gate.
  A persisted pending row or caller-supplied reference/projection is not admission.
  Failed authorization never falls back to the legacy loader.
- `from_projection/2` converts only authorized canonical messages to attributed
  Jido entries with UUID/placement references. It does not query Engine storage.
  Executor supplies this context on cold start and selects a transcript/Person
  scope. Warm runtimes retain the incorporated association cursor ledger, not the
  fresh admission projection's later captured end.
- Executor also forwards that admission and its fixed incorporated cursor map in trusted
  per-request runtime context. Before each internal model call, the existing
  RequestTransformer reads cumulative Engine-authorized deltas through confidential
  dispatch. HistoryLoader merges UUID-referenced additions into a request-local
  projection, excluding retained/consumed steering inputs and preserving active
  tool exchanges, then existing context-window enforcement applies. This does not
  modify retained Jido state or advance runtime cursors. The exact live lease retains
  the last bounded authorized projection. A verified effective-access denial stops
  new history reads but uses that projection to continue accepted model/tool work;
  identity, cursor and infrastructure failures still fail truthfully.
- `Factory.apply_history_context/3` provides the native idle-apply mechanic for
  request-boundary synchronization: it accepts only an exact PID and operation ID, rejects
  active runs before dispatch, and verifies Jido's applied-operation receipt and
  resulting context rather than treating a queued command as success. Its caller
  must serialize runtime lease acquisition across the operation. ServerManager's
  `begin_history_request/3` and `complete_history_request/4` maintain an exact-PID,
  process-owned lease and incorporated cursor ledger, releasing queued callers
  only after native apply confirmation. Abandoned owners or failed application
  invalidate the runtime instead of advancing cursors. `HistorySync` coordinates
  an explicit, caller-owned API completion session around Executor and
  Engine outcome persistence; session references and leases never enter outgoing
  metadata. After successful persistence, it rereads authorized additions, binds
  the native final answer to its persisted UUID, merges without duplicating inputs
  or tool pairs, and confirms idle application before releasing the runtime lease. Capped
  pages publish only their read cursors, never unseen captured ends. On verified
  access loss, completion binds the persisted answer using already-authorized context
  and releases accepted waiters without fetching forbidden additions. Failed runs,
  unhandled outcomes, and synchronization failures dispose the runtime. Successful
  persistence still permits delivery if subsequent synchronization fails. Direct
  canonical Executor calls without an API persistence owner dispose rather than
  retain an uncommitted warm exchange. Real Jido tests cover lease fencing,
  stale incarnations and failed application; the provider integration suite covers
  warm reuse, post-completion additions, revocation and admission paused through
  an actual Engine finalization transaction.
- Engine's verified effective-access denial requests local soft retirement using
  immutable Person/source/PID bindings. No runtime is created to retire it; invalid
  bindings and outages do not select victims. Admission pins, leases, accepted
  waiters and live reservations drain before asynchronous native idle checks and
  exact-PID disposal. Retirement never uses the credential force-drain timer or
  suppresses accepted output. New authorized work after regrant waits outside the
  manager for a fresh incarnation. Idle expiry is PID-bound and protects accepted
  work; stale callbacks cannot stop replacements. Inspection and separate protected
  operations continue to require current authorization.
- Factory hydrates conversation-backed runtimes only from the explicit Engine-issued
  `conversation_id`; it never parses a runtime server name to recover persistence identity.
- The legacy loader excludes pending and failed admitted user messages. Canonical
  projections retain them as factual history but exclude the current admitted input.
  The current
  input is supplied as the active request rather than loaded twice on a cold start.
- The direct loader retains person/provider lookup for legacy callers, but normal Engine
  ingress resolves a concrete conversation before Agent execution.
- Used by `Factory.build_initial_context/4`
- Does not enforce model context-window limits. It only bounds DB reads; outbound LLM projection owns request-size enforcement.

### Context Window (`Zaq.Agent.ContextWindow.*`)
- Factory attaches a request-local execution-root reference to the native input
  and runtime context. RequestTransformer carries that boundary through history
  projection: the original task, consumed corrections and tool exchanges are all
  mandatory. It evicts background first and returns `:mandatory_payload_too_large`
  when the complete active execution cannot fit; a new steering user message never
  makes the original task evictable.
- `RequestEstimator` estimates a full outbound request from messages, tools, schemas, options, model metadata, and structured-output config using the runtime fixed character/token coefficient.
- Binary content-part data (including skill PDFs and images) is counted using its base64 representation, matching ReqLLM's JSON encoding without modifying model-bound bytes. This is a textual size heuristic, not a provider-specific media token count.
- `RequestTransformer` is registered as the Jido ReAct `request_transformer` and runs before every model turn.
- Configured agents request a generation limit per model call. Existing and new agents start at 4,096 tokens; reasoning uses the provider default unless explicitly configured. Dedicated fields override equivalent advanced JSON options. The transformer reserves the requested generation limit, then applies the 5% safety margin and any known separate input limit. Provider enforcement varies.
- Save validates limits and reasoning controls advertised by the model catalog. Missing metadata permits saving an unverified setting. ReqLLM translates it at runtime; ZAQ surfaces a safe error if translation rejects the setting, reports ignoring it, or would raise the generation limit above the reservation.
- Enforcement is non-destructive: it may omit older history from a provider request, but it does not truncate Jido's retained context/state.
- Eviction removes oldest eligible logical history units without reordering retained
  messages. A leading system prompt stays leading; multiple or interleaved system
  messages preserve their original relative positions. Tool-call/result units are
  kept or removed together, including when a unit intersects the active boundary.
- Mandatory request material is preserved: system messages, the latest user turn, active ReAct/tool interaction, tools, and output schema. If mandatory material cannot fit after reserving output tokens and safety margin, the transformer returns `context_window_exceeded` instead of sending an invalid provider request.
- `Zaq.Agent.ErrorMessage` maps `context_window_exceeded` failures to safe, actionable user-facing messages and metadata `error_type: :context_window_exceeded`.
- A final answer that hits the provider's output limit is surfaced as `error_type: :output_limit_reached`. Visible partial text is returned with the notice; a completed tool call can still proceed to the next model turn.

### Prompt Security (`Zaq.Agent.PromptGuard`)
- `validate/1` — blocks prompt injection and persona hijacking at entry point
- `output_safe?/1` — detects system prompt leakage in LLM output
- Regex-based detection: injection patterns, jailbreak patterns, data exfiltration
- Role-play signal counting with configurable threshold
- Runs on the BO node (does not need to be routed)

### Confidence Scoring (`Zaq.Agent.LogprobsAnalyzer`)
- Converts logprobs to probabilities via `exp(logprob)`
- `calculate_confidence/2` — average confidence across all tokens; accepts `logprobs_content` list and optional `round` flag
- Confidence helpers normalize provider logprobs; Executor uses confidence only when supplied by the runtime.
- `confidence_from_metadata_or_nil/2` — convenience variant that returns `nil` on error instead of `{:error, reason}`
- `token_confidences/1` — per-token confidence list with alternatives; defined but not called by the pipeline
- Only invoked when logprobs are enabled for the active provider/options path

### Token Estimation (`Zaq.Agent.TokenEstimator`)
- Word-count heuristic: `word_count × 1.3`, rounded up
- Used by `DocumentChunker` for section sizing and `DocumentProcessor` for context window limits
- Lightweight — no Bumblebee/Nx dependency

### Idle Lifecycle (`Zaq.Agent.IdleLifecycle`)
- Runtime idle policy helper used by server lifecycle management
- Centralizes idle-time behavior choices to avoid per-caller drift

### Prompt Templates (`Zaq.Agent.PromptTemplate`)
- Ecto schema backed by `prompt_templates` DB table
- Editable via Back Office (`prompt_templates_live`)
- Built-in slug: `"image_to_text"`. Configured-agent prompts come from their stored job and enabled skills, not legacy answering/retrieval templates.
- `body` is the prompt used at runtime; `default_body` stores an independent baseline.
- `body_customized` records user ownership, not text equality. A persisted body change sets it;
  metadata edits and unchanged saves preserve it. Ordinary form parameters cannot change the
  default or this flag. Typing the default manually does not opt back into default updates.
- New custom templates snapshot their initial body as their default. Legacy custom templates
  have no recoverable default and retain their body, with Restore default disabled.
- EEx-style placeholders interpolated via `render/2`
- `get_active!/1` — returns body string, raises if slug not found; agents depend on templates being seeded
- `get_active/1` — returns `{:ok, body} | {:error, :not_found}` without raising
- `get_by_slug/1` — returns full record (not just body)
- `list/0` — returns all templates ordered by slug
- `create/1`, `update/2`, `delete/1` — context-owned CRUD, dispatched by the BO through Agent events and NodeRouter.
- `restore_default/1` — atomically copies the latest persisted default into the used body and
  clears customization. It persists immediately, discards unsaved body content, and leaves
  unrelated unsaved editor fields unsaved. Returns `:not_found` or `:no_default` errors safely.
- Initial defaults are seeded by historical migrations. Migration
  `20261016193000_add_prompt_template_defaults` adds independent baselines and uses original
  equal creation/update timestamps **once** to adopt the new default for untouched built-ins.
  Unequal or missing timestamps preserve the active body. This deliberately accepts historical
  ambiguity from metadata edits or same-second edits; it never compares prompt text.
- Future default migrations must provide immutable release literals and atomically update
  `default_body`, replacing `body` only where `body_customized = false`. Never derive built-in
  defaults from edited database bodies or repeat the timestamp heuristic. Do not recreate
  intentionally deleted templates.
- During rollout, quiesce template editing until migration and all flag-aware application
  writers are deployed. Schema rollback preserves current used bodies; old prompt data is not
  reconstructible, so prompt reversions require a deliberate forward migration.
- Image extraction's default limits output to visible content, preserves uncertainty, and
  prohibits outside knowledge and estimated chart values. Prompt wording reduces risk but does
  not guarantee hallucination-free model output; representative output review remains necessary.

---

## Files

```
lib/zaq/agent/
├── configured_agent.ex          # Ecto schema for BO-managed configured agents
├── executor.ex                  # Selected-agent execution path; broadcasts :answering
├── citation_normalizer.ex      # Rewrites [[source:...]] markers to numbered refs
├── factory.ex                  # Runtime-configured standard Jido agent
├── history.ex                  # Conversation history map helpers
├── history_loader.ex           # Loads initial runtime context from stored history
├── idle_lifecycle.ex           # Runtime idle-lifecycle policy helpers
├── logprobs_analyzer.ex        # Confidence scoring from logprobs
├── opaque_aliases.ex  # Scoped short aliases for model-facing signed Record values
├── media_result_transformer.ex # Projects materialized media into ReqLLM content parts
├── mcp.ex                      # MCP endpoint context + orchestration
├── mcp/
│   ├── endpoint.ex             # MCP endpoint schema
│   ├── runtime.ex              # MCP runtime id mapping, guards, registration helpers
│   └── signal_adapter.ex       # MCP signal normalization for RuntimeSync
├── prompt_guard.ex             # Prompt injection + leakage protection
├── prompt_template.ex          # Ecto schema + context for DB-stored prompts
├── provider_spec.ex            # Provider normalization + model spec policy
├── query_filters.ex            # Retrieval query filter helpers
├── runtime_sync.ex             # Runtime orchestration for agent + MCP mutations
├── stream_events.ex            # Stream reduction, realtime updates, trace capture
├── server_manager.ex           # Ensures one AgentServer per configured agent id
├── status.ex                   # Fire-and-forget PubSub status broadcast
├── supervisor.ex               # Agent role supervisor with dynamic AgentServer tree
├── trace_evidence.ex           # Typed diagnostic preparation, artifact and legacy JSON conversion
├── tools/
│   ├── list_knowledge_base_files.ex # Built-in tool: list KB files
│   ├── registry.ex             # Code-defined tool allowlist and capability checks
│   └── search_knowledge_base.ex # Built-in tool: semantic KB search
└── token_estimator.ex          # Word-based token count heuristic
```

---

## Configuration

Configured agents own their model, credential reference, sampling, context window,
job and enabled tools. The legacy global LLM selection does not select a fallback
chat runtime. Search budgets come from the invoking agent, while retrieval tuning
and dedicated operation models retain their storage contracts; see [System configuration](system-config.md) for those
settings and the canonical credential boundary.

For the routing cutover, retained compatibility names and retired Pipeline hooks,
see [the deployment upgrade guide](../operations/deployment.md#upgrading-to-configured-only-agent-execution).

## Outbound HTTP Tool

`general.http_request` sends external HTTP requests through the channels role, never directly from the agent node.

- The tool accepts method, URL, non-secret headers/query/body fields, timeout, doc reference, and optional `credential_id`.
- Plaintext credentials are forbidden in agent-supplied headers, query, body, URL userinfo, event opts, logs, and responses.
- `credential_id` references a BO-managed Auth Credential whose provider is `http:<provider_id>`.
- `Zaq.Channels.Api` asks Engine to load policy and credentials, then `Zaq.Channels.HttpClient` resolves DNS, blocks private/special-use addresses, disables redirects/retries, and injects the Engine-rendered credential into final Req options.
- BO policy and provider management live under `/bo/system-config?tab=outbound_http`.

## Web Browsing Tool

`Zaq.Agent.Tools.Web.Browsing` runs one allowlisted `agent-browser` CLI command
per call, except that screenshots also read the current URL. The daemon keeps
state between commands in the same request. The session defaults to the native
request ID; an explicit name selects a session within that request. Each request
and session incarnation has a private socket directory, so requests can use the
same logical name independently.

The browser Action registers an incarnation with the
[Engine resource lifecycle](engine.md#resource-lifecycle) before launching it.
The existing Executor ends the native request's holder when execution finishes;
Engine also monitors its execution owner and runtime. Steering continues that
holder. `RunAgent` dispatches a separate request with its own native request ID.
Browser calls need a trusted native request context. Lifecycle events are
confidential and stay out of workflow payloads, Records, and traces.

Engine waits for admitted invocations before dispatching the internal
`CloseBrowserSession` Action to the browser's node. Explicit close detaches the
current session and uses the same cleanup path; if no session is attached, it
succeeds without starting the CLI. MuonTrap manages each CLI invocation through
`Zaq.System.Command`; agent-browser manages the daemon and Chromium across invocations.

The action reads the global domain policy from Engine before browser operations.
Closing an owned session does not depend on that lookup.
Agents cannot pass an `allowed_domains` override. A blank administrator policy
passes an explicit empty CLI argument so newly started browser daemons do not
inherit `AGENT_BROWSER_ALLOWED_DOMAINS`. Running daemons retain their original
policy until all Agent containers are restarted. An unreadable policy prevents
execution rather than falling back to unrestricted browsing. See
[Web Browsing Configuration](system-config.md#web-browsing-configuration)
for setup and migration.

`snapshot` returns interactive accessibility refs, not a guarantee that text is
absent. Use `text` on `body` for readable content and to diagnose a `Blocked`
page. A successful `open` or `click` confirms CLI execution, not that the
requested content loaded or a form submitted; verify with `url` and page text.
`screenshot` captures a viewport PNG from the current session to the BO-managed
datasource. The action obtains the final page URL and selects a hostname folder,
then uploads through the validated `create_document` Action. It returns the
canonical signed `Record` only after successful storage. Capture bytes and its
bounded temporary PNG are never surfaced to the model; missing destination,
invalid page and storage failures are errors. A failed screenshot CLI invocation
reports its exit status and a bounded, sanitized CLI reason; temporary paths and
page URLs are redacted. A capture error occurs before the PNG upload step.

---

## Key Design Decisions

- **`Api` is the security boundary** — `PromptGuard.validate/1` runs once in `Api` before configured execution; streaming output is not automatically filtered by `output_safe?/1`.
- **Status ownership follows work ownership** — each module broadcasts its own stage signal (`Api` → `:validating`, `SearchKnowledgeBase` → `:retrieving`, `Executor` → `:answering`).
- **Status broadcasts route via NodeRouter** — `Status.broadcast/4` routes through `NodeRouter.dispatch/1` so the PubSub broadcast runs on the BO node where `ChatLive` is subscribed; the 4th `node_router` arg is injectable (default `Zaq.NodeRouter`) so unit tests pass a `FakeNodeRouter` that calls `apply/3` locally
- **`Api` is the only supported cross-role entrypoint** — dispatch a `%Zaq.Event{}` to `:agent` with compatibility action `:run_pipeline` and a configured selection; incoming channel messages first pass through Engine routing. Follow the [dispatch contract](../architecture.md#noderouter--critical), not generic invoke helpers.
- **Runtime dependencies** — Api/Executor accept their established dependency options; legacy Pipeline module overrides are removed.
- **Hook system** — ingestion, conversation and channel events remain. The five legacy Pipeline stage events are retired; see `Zaq.Hooks.documented_events/0`.
- **Provider policy has one boundary** — `ProviderSpec` is the generic facade and its
  static Agent-owned implementations contain provider-specific ReqLLM translation;
  generation callers use Factory while model discovery uses narrow ProviderSpec APIs
- **Prompt templates in DB** — editable at runtime without deploys; agents raise if missing
- **Confidence is optional** — gracefully skipped when `supports_logprobs?` is false
- **NodeRouter for cross-node calls** — BO uses the [Event/dispatch contract](../architecture.md#noderouter--critical), never direct remote Agent calls; generic invoke helpers are legacy

### Public error contract

`Zaq.Agent.ErrorMessage` is the canonical translation boundary for failures returned
to Channels. Credential resolution errors become actionable messages, safe reason
atoms, recovery categories and retryability hints. Personal recovery is selected only
from `:personal_credential_required` or trusted resolver `owner_type: "person"`
provenance; provider HTTP status alone must not classify a failure as personal.

Public result metadata must not contain credential/grant IDs, raw provider response
bodies, exception details or secrets. Provider authentication failures without trusted
ownership provenance give neutral credential guidance rather than disclosing whether a
personal or organization grant exists.

Factory records the selected credential `owner_type` in the runtime's secret-free
credential dependency. Executor uses that trusted value only to classify provider
authentication rejection; Channels owns appending the People credentials URL. Login
and post-login continuation remain People portal concerns.

### Harness-Critical Checks for Coding Agents
- **Role boundary**: Agent Actions dispatch explicit events for foreign role
  operations. Use the [Agent Boundary exports](../architecture.md#noderouter--critical)
  for shared contracts and event builders.
- **Doc ↔ code parity**: service docs must only reference real modules.
- **Single execution path**: before implementing LLM calls, agent lifecycle or response builders, check `Factory`, `Executor`, `Outgoing` and `History`. Use/extend existing infrastructure, never create a parallel path; follow the Entry Point Decision Tree above.
- **Provider ownership**: ProviderSpec orchestrates normalized runtime context; its
  registered implementations own provider-specific ReqLLM options and endpoint policy.
  Connect resolves authentication/identity and Factory assembles generation runtimes.
  Do not add provider branches to ProviderSpec, Factory or consumers.
- **Configured-only execution**: an explicit configured-agent ID is required. `ServerManager` must not branch by agent type or manufacture a default answering agent.
- **Minimal lifecycle state**: if state exists only to trigger future behavior, use `Process.send_after/3` instead.
- **Provider catalog**: read provider names, endpoint configuration and capability flags from `llm_db` at runtime, not hardcoded source lists.
- **Ownership-aligned telemetry**: avoid duplicate emitters; module doing work emits the stage/metric.
- **Security defaults**: `person_id: nil` without explicit `skip_permissions: true` allows only public data. Never derive permissions from nil; admin access must be explicit opt-in.
- **MCP runtime safety**: keep runtime id mapping and atom guards centralized in `Zaq.Agent.MCP.Runtime`.
- **Property testing for invariants**: follow `docs/testing-approach.md`; add property tests for normalization, safety defaults, and deterministic mappings when agent code changes.

---

## What's Left

### Should Do
- [ ] Knowledge gap tracking (detect unanswered questions, store for review)
- [ ] Classifier module (route questions to different agents or topics)
- [ ] Add Agent GenServers to `Zaq.Agent.Supervisor` when stateful components are needed

### Nice to Have
- [ ] Streaming responses for long answers
- [ ] Per-session LLM config overrides
- [ ] HTML parser for `DocumentChunker` (currently raises `"not implemented"`)
