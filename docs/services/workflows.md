# Workflows Service

DAG-based workflow engine built on [Runic](https://hexdocs.pm/runic). Workflows are defined as a graph of steps (nodes + edges) stored as JSONB, validated at save time, snapshotted at run creation, and executed synchronously by `WorkflowRunAgent` from a pre-built DAG. Iteration is an internal engine `map` primitive (Runic `FanOut`/`FanIn`) reached through the `Batch` action — never an authorable node type; workflows may also reference other workflows inline via composition.

---

## Module Responsibilities

| Module | Responsibility |
|---|---|
| `Zaq.Engine.Workflows` | Public context API for workflow definitions, triggers, and run operations |
| `Zaq.Engine.Workflows.Workflow` | Schema: workflow definition (steps JSONB, status, settings). `changeset/2` runs full save-time validation of nodes, edges, conditions, triggers |
| `Zaq.Engine.Workflows.WorkflowRun` | Schema: single run instance (snapshots, status, source_event). Virtual field `prepared_dag` carries the executable DAG in-memory (dropped on DB reload) |
| `Zaq.Engine.Workflows.Step.Run` | Schema: per-step execution record (crash-safe cursor); DB table `workflow_action_results`; statuses: `running`, `paused`, `waiting`, `completed`, `failed`, `failed_fatal`, `skipped` |
| `Zaq.Engine.Workflows.Step.Node` | Embedded schema for DAG nodes (file `steps/node.ex`); validates JSONB at changeset time and enforces the module contract — action/agent modules must resolve and satisfy the `Action` contract; translator modules exporting `enrich/2` (e.g. `Batch`) are exempt |
| `Zaq.Engine.Workflows.Step.Edge` | Embedded schema for DAG edges (file `steps/edge.ex`); validates condition op against `EdgeCondition.ops()` |
| `Zaq.Engine.Workflows.Trigger` | Schema (file `triggers/trigger.ex`): trigger config — `event_name` (string) + `enabled` (boolean); purely event-name-driven |
| `Zaq.Engine.Workflows.WorkflowRunAgent` | Execution-only engine (file `workflow_run_agent.ex`) — runs the pre-built DAG carried on `run.prepared_dag`; never builds one. Returns `{:error, :missing_prepared_dag}` if a run arrives without one |
| `Zaq.Engine.Workflows.ExecutionDriver` | Selects the execution lifetime. `PersistedDriver` runs inline or in the existing supervised task; `EphemeralDriver` addresses a temporary run owner. |
| `Zaq.Engine.Workflows.ExecutionStore` | Reads and changes run and step state. `DatabaseState` uses the existing rows; an ephemeral run owns its state in memory. |
| `Zaq.Engine.Workflows.AuditDestination` | Controls diagnostic logs and nested Action evidence independently of replay state. |
| `Zaq.Engine.Workflows.StepRunner` | Runs Jido Actions through the invocation's execution store, including validation, retries, timeouts, and trace callbacks. |
| `Zaq.Engine.Workflows.DagBuilder` | Builds the `Runic.Workflow` struct from the steps JSONB map; resolves modules, lowers translator nodes (e.g. `Batch`) onto `map` nodes, wires `FanOut`/`FanIn` for `map` nodes, injects `EdgeStep` and `MapCollect`. No longer re-validates persisted workflows beyond resolution/drift safety |
| `Zaq.Engine.Workflows.Node` | Behaviour for type-specific node modules; optional `enrich/2` (build-time enrichment, e.g. lowering a translator onto another node type) and `validate/1` (save-time validation) callbacks |
| `Zaq.Engine.Workflows.Composition` | Workflow-in-workflow composition: splices `"workflow"`-type nodes inline at run creation (`expand/2`), validates single entry/exit, namespacing, and acyclicity (`validate/2`) |
| `Zaq.Engine.Workflows.Action` | Behaviour + contract every `action`/`agent` node must satisfy; `resolve/1`, `validate/1`, `validate_ref/1`; callbacks `on_success/2`, `on_failure/2`; `use Zaq.Engine.Workflows.Action` provides default implementations |
| `Zaq.Engine.Workflows.EdgeCondition` | Operator vocabulary (`ops/0`) and pure evaluation (`evaluate/4`); used by `Step.Edge` for schema validation and `Steps.EdgeStep` at runtime |
| `Zaq.Engine.Workflows.Steps.EdgeStep` | Infrastructure `Jido.Action` injected by `DagBuilder` on conditional/mapping edges; raises `ConditionNotMet` on false; not wrapped by `StepRunner`, but writes its own `completed`/`skipped`/`failed` guard row per edge — see Crash-Safe Cursor below |
| `Zaq.Engine.Workflows.Steps.MapCollect` | Internal tail step for a `"map"` node; runs after the `FanIn` collects every successful per-item result; wrapped by `StepRunner` under the map node's own name and writes the single aggregate `Step.Run`; recovers per-item failures from the per-fork `Step.Run` rows |
| `Zaq.Engine.Workflows.Conditions.ConditionNotMet` | Exception raised by `Steps.EdgeStep` when a condition evaluates to false; triggers branch pruning |
| `Zaq.Engine.Workflows.Conditions.WaitingForApproval` | Non-retryable HITL signal returned as an error value. Identifies the run and step without exposing the approval token. |
| `Zaq.Engine.Workflows.StepApproval` | Schema: per-step approval record for a suspended run; table `step_approvals`; fields `step_name`, `approval_token`, `message`, `decision`, `approved_by`, `approved_at`; statuses: `pending`, `approved`, `rejected` |
| `Zaq.Engine.Workflows.Steps.HumanInTheLoop` | Jido action that creates a `StepApproval` record and returns `{:error, %WaitingForApproval{}}`. |
| `Zaq.Agent.Tools.Workflow.Batch` | Build-time translator (`@behaviour Zaq.Engine.Workflows.Node`, `enrich/2`) that lowers itself onto a `"map"` node. Not a runtime construct |

> **Removed:** `PipelineRunner`, the bespoke `Batch` runtime, and the standalone `WorkflowApproval` schema no longer exist. Iteration is the engine `map` primitive; approval is per-step (`StepApproval`).

---

## Workflow locking

Trusted Engine callers use `Workflows.lock_workflow/1` and
`Workflows.unlock_workflow/1`. Both return `{:ok, workflow}` and are idempotent.
A locked definition rejects edits, status changes, archiving, and deletion
with `{:error, :workflow_locked}`. The Engine checks the current database row,
so a workflow loaded before locking cannot bypass the restriction.

Locking does not change run permissions, execution modes, or trigger
management. The lock is not part of a workflow export, and imported workflows
start unlocked.

The Back Office shows a padlock next to locked workflows in the list and on
the detail page. Locked workflows are not selectable for bulk deletion. The
detail page still offers Run and Export. The Back Office has no lock or unlock
control.

## Execution Flow

Saved workflows use persisted execution and database audit by default. To run
one without writing workflow run, step, or approval rows:

```elixir
Workflows.create_and_start_run(workflow, source_event, %{}, mode: :ephemeral)
```

In a split invocation, pass `mode: :ephemeral` to `create_run/4`, before any
rows could be created. Start and resume keep the selected mode. Pausing an
ephemeral run stops its active work and retains the run in its owner process.
A waiting review also retains the owner. Owner or node loss expires that run;
retained execution results are not available after the owner exits. Actions
still perform their usual business writes and external effects.

### Invocation output and deadlines

Both modes support independent `return: :output` and `timeout_ms` options:

```elixir
Workflows.create_and_start_run(workflow, source_event, %{},
  mode: :ephemeral,
  return: :output,
  timeout_ms: 500
)
```

By default a synchronous invocation returns the updated run and has no
execution-wide deadline. With `return: :output`, success is `{:ok, output}`
from the last completed leaf in authored DAG order. Output uses string map
keys, preserves native Records, and omits the executor's cascade and map
bookkeeping. A pause or human review returns `{:suspended, run}`. Failed,
incomplete and cancelled runs return `{:error, {status, run}}` with an atom
status. Specific execution errors retain their reason.

A positive `timeout_ms` is one elapsed-time budget from invocation entry,
including workflow preparation, steps and retries. A shorter step timeout
still applies. On expiry the executor stops its work and settles the failed
attempt with reason `execution_timeout`. It returns `{:error, :timeout}` only
after settlement and required audit delivery; cleanup may extend the caller's
wait. A committed outcome takes precedence. Expiry before claim preserves an
existing pending or paused run. External effects already performed cannot be
undone by the deadline.

For split invocations, pass these options to `start_run/2`, not `create_run/4`.
Suspension ends the active budget; `resume_run/2` accepts a fresh one.
`start_run_async/2` and `resume_run_async/2` accept a timeout but cannot return
output. An opt-in synchronous invocation stops active work if its caller
exits. Background launches and suspended runs have independent lifetimes.

### Execution ownership

The ephemeral owner is a temporary child of the Engine supervisor tree. Its
execution tasks stop with the owner. Persisted runs keep a database attempt
claim; a stopped or older attempt cannot write to a resumed run. For pause
and cancellation, Engine locates the active attempt through the node-local
run registries and routes the operation to the matching Engine node. The
database stores no node address.

A driver monitor or graceful shutdown can interrupt the attempt it observed.
The startup sweep recovers unclaimed runs only. After an abrupt node loss
without a surviving monitor, a claim stays in place until the failed driver
is confirmed stopped and the run is explicitly interrupted. A missing peer
does not prove its driver stopped. A driver must register its watcher before
claiming a run.

Persisted runs can choose `audit_destination: :none` at creation to omit step
logs and nested Action evidence. Inputs and completed results are still stored
for execution and replay.

Ephemeral runs default to `:none`. Explicit `audit_destination: :database`
writes ordered lifecycle, step and nested Action evidence to
`workflow_audit_entries`. The records contain no workflow checkpoints, source
payload, approval tokens or ownership information. They survive owner loss and
are readable through the confidential Engine `:workflow` event
`%{action: "run.audit", run_id: id}` by a caller with permission to run that
workflow. Permanent workflow deletion removes this evidence. It does not appear
in persisted run lists or recovery scans.

The ephemeral owner writes required evidence before it accepts further work.
Transient database errors retry the same entry identity. If delivery still
fails, the owner stops and returns `{:error, :audit_delivery_failed}` to the
synchronous caller. Already completed Actions are not repeated. The last
written entry may be the only indication of progress if the owner expires
before a terminal entry is stored. Nested Action evidence is diagnostic;
failure to write it does not change the Action outcome.

Deploy the audit entries migration before using independent Database audit.
Rolling the migration back removes those inspection records.

DAG preparation for persisted runs is owned by `Workflows`. A build failure
marks the run `failed` and dispatches `run.failed` before `run.started` can be
emitted. The persisted driver claims the run before handing the prepared DAG
to `WorkflowRunAgent`.

```
Trigger fires → Workflows.create_run/4   # snapshot steps + settings → WorkflowRun (pending)
                                          # Composition.expand/2 splices "workflow" nodes inline
                                          # prepared_dag populated in-memory (best-effort)
  └─> Workflows.start_run/2
         ├─ ensure_prepared_dag/2
        │    ├─ reuse run.prepared_dag if present, else DagBuilder.build(steps_snapshot, run_id: run.id)
        │    └─ [build failure] → update_run "failed" + dispatch "run.failed" → {:error, reason}  (no run.started)
         ├─ PersistedDriver claims the run and publishes {:run_started, run}
         └─> WorkflowRunAgent.run_prepared/3
              ├─ dispatch "run.started"
              ├─ Runic.Workflow.react_until_satisfied(prepared_dag, input, checkpoint: ...)
              │    └─ StepRunner.run/2 (per step; map forks each write their own Step.Run)
              │         ├─ checkpoint re-reads run; if status == "paused" → throw(:pause_requested)
              │         ├─ if terminal Step.Run exists → return stored result
              │         ├─ insert Step.Run  status: "running"
              │         ├─ normalize Action params and execute via Jido.Exec
              │         └─ update Step.Run  status: "completed" | "failed"
              ├─ catch :pause_requested → return paused run (no dispatch)
              └─ finalize/2
                   ├─ any Step.Run "waiting"  → run = "waiting" + dispatch "run.waiting"
                   ├─ any Step.Run "failed" or "running" → run = "failed" + dispatch "run.failed"
                   ├─ no leaf (terminal) node completed → run = "incomplete" + dispatch "run.incomplete"
                   └─ a leaf node completed → run = "completed" + dispatch "run.completed"
```

---

## Steps JSONB Format

The `steps` column on `Workflow` (and `steps_snapshot` on `WorkflowRun`) must follow this shape when the workflow is `active`:

```json
{
  "nodes": [
    {"name": "load_items",  "type": "action", "module": "MyApp.LoadItems",        "params": {}, "index": 0},
    {"name": "notify_team", "type": "action", "module": "Zaq.Agent.Tools.Notify", "params": {}, "index": 1},
    {"name": "skip_notify", "type": "action", "module": "Zaq.Agent.Tools.Noop",   "params": {}, "index": 2}
  ],
  "edges": [
    {"from": "load_items", "to": "notify_team",
     "condition": {"field": "count", "op": "gt", "value": 0},
     "mapping":   {"email_count": "count"}},
    {"from": "load_items", "to": "skip_notify"}
  ]
}
```

**Authorable node types** (`Step.Node.types/0` ⇒ `action`, `agent`, `workflow`):
- `"action"` / `"agent"` — wrapped in `Jido.Runic.ActionNode`. When `run_id` is present, wrapped further by `StepRunner`. The `module` must satisfy the `Action` contract at save time.
- `"workflow"` — references another workflow by `params["workflow_ref"]`. Its steps are spliced inline at run creation by `Composition` (single entry/exit, namespaced node names, acyclicity validated at save). No child run is created.

Iteration is **not** an authorable node type. Authors express it through the `Batch` **action** (`type: "action"`, `module: "Zaq.Agent.Tools.Workflow.Batch"`). A Batch node carries a flat inline `process` pipeline (+ optional `post_process`) and a `delivery` param: `"item"` (one fan-out unit per item) or `"list"` (per chunk of `batch_size`, the default). `Zaq.Agent.Tools.Workflow.Iterate` is a separate action for sequential execution in input order. It finishes each item’s process and post-process before starting the next. Batch owns delivery modes and chunk sizes; Iterate has no chunking parameters. Both reuse StepRunner and the internal map machinery, including persistence, error strategies, and cascade mappings. `Batch.enrich/2` lowers it onto the internal `"map"` node at build time; `Batch.validate/1` validates the inline pipeline + delivery at save. The same rule holds for any future orchestration primitive — it ships as an `action` tool that enriches onto an internal node type, so the authoring surface stays `action`/`agent`/`workflow`.

**Internal `"map"` node** (produced only by a translator's `enrich/2`, never authored): the iteration primitive (Runic `FanOut`/`FanIn`). Runs an inline `params["body"]` pipeline once per item of the upstream collection named by `params["over"]`. Each item records its own step outcome; `MapCollect` records the aggregate. A fan-out cap applies: `params["max_items"]` or the global `:map_max_items` (default `10_000`). Exceeding it returns `{:error, {:map_over_limit, …}}`. `DagBuilder` accepts `"map"` in a run's `steps_snapshot` because that is where lowering writes it.

**Batch body mappings:** A `process` or `post_process` node may carry an incoming
`"mapping"` beside `"params"`, using the same target/source pairs and lookup rules
as workflow edges. For example, `"mapping": {"input": "pass_item.input.question"}`
binds a prior body node's output to the next Action. A pipeline with mappings
inherits the parent cascade (including `start`) and records each body output
under its local node name, isolated per item. Body names shadow identical parent
names after that body node completes; persisted step identities remain
`<batch>/<node>[index]`. Static node params take precedence over mapped values,
as they do over the incoming fact in existing Batch pipelines. Pipelines without
mappings retain their existing cascade and payload behavior. For mapped pipelines,
collection preserves the parent cascade alongside the aggregate results/errors,
including empty and all-failed batches; local item aliases do not escape the Batch.
Lua nodes can receive the cascade explicitly with `"mapping": {"data": "__cascade__"}`
and read named outputs from `data`. LuaEval does not inject request/input globals
or fetch workflow state.
In workflow JSON, LuaEval accepts `"return_mode": "first"` (the default) or `"return_mode": "list"` to expose one or all returned values under `result`.

**Edge fields:**
- `"from"` / `"to"` — node names (strings, matched to node `"name"` field).
- `"condition"` — optional map with `"field"`, `"op"`, and optionally `"value"`. Supported ops: `eq`, `neq`, `gt`, `lt`, `gte`, `lte`, `not_empty`, `empty`, `in`. When present, an `EdgeStep` is injected between the two nodes; a false condition raises `ConditionNotMet`, pruning that branch while sibling edges continue.
  - **Date conditions:** add an optional `"type"` of `"date"` or `"datetime"` to compare `%Date{}` / `%DateTime{}` values chronologically instead of by term order (term order sorts date structs by map key, which is wrong). With a `"type"`, `"value"` accepts an ISO8601 string, a `"today"` / `"now"` sentinel, or a relative map `%{"from" => "now" | "today", "days" | "hours" | "minutes" | "seconds" => <int>}`. "Older than 7 days" is `type: "date", op: "lt", value: %{"from" => "today", "days" => -7}`. The same `"type"` works on the `Condition` node's per-condition maps. Examples:
    ```json
    {"from": "check", "to": "overdue",
     "condition": {"field": "due_date", "type": "date", "op": "lt", "value": "today"}}
    ```
    ```elixir
    # Condition node: last email older than 7 days
    %{"key" => "last_sent_at", "type" => "datetime", "op" => "lt",
      "value" => %{"from" => "now", "days" => -7}}
    ```
- `"mapping"` — optional map of `"target_key" => "source_key"` string pairs. The `EdgeStep` renames source keys to target keys in the downstream fact. Source keys in the mapping are consumed (not passed through), except `__cascade__`, which remains available to StepRunner when copied into an Action input; all other keys pass through unchanged. This preservation also applies to Batch and Iterate body mappings through the shared mapper. A mapped value that is (or contains) a struct passes through unnormalized — only plain map/list values have their keys atomized.

---

## Fact Flow

For **event-driven triggers** (e.g., email received, webhook posted):

1. `NodeRouter.dispatch/1` broadcasts a `%Zaq.Event{}` via PubSub.
2. `Engine.EventRegistry` receives the event and calls `Engine.TriggerNode.fire/2` (`fire(event_name, event)`) for each matching trigger.
3. `TriggerNode` builds the `source_event` (private `build_source_event/2`), extracting the event's `request` payload and packaging it into:
   ```elixir
   assigns: %{
     trigger_type: :event,
     input: %{
       event: %{name, trace_id, payload: event.request, assigns: event.assigns}
     }
   }
   ```
4. `Workflows.create_run/4` snapshots this as the run's `source_event`.
5. `WorkflowRunAgent` extracts `run.source_event.assigns[:input]` (safely handling both atom and string keys from JSONB round-trips) as the initial Runic fact.
6. Each action node receives the accumulated fact map as `params` and returns `{:ok, result_map}`.
7. Runic merges the result map into the running fact for downstream nodes.
8. On edges with a `condition`, an `EdgeStep` evaluates the condition against the upstream fact. A false result raises `ConditionNotMet`, pruning that branch. On edges with a `mapping`, the `EdgeStep` renames keys before the fact reaches the downstream node.

The triggering event's payload is preserved through the fact flow as `params.event.payload` in the first action node.

`Zaq.Agent.Actions.EvaluateDecisions` is a workflow Action for named boolean,
choice and rubric-score questions. It uses the global decision model and returns
`decisions.<question>.value`, with optional choice/score `probabilities` maps.
Map `department` from `classify.decisions.department.value`, for example, or
branch on `classify.decisions.refund_requested.value == true`. Qualify paths with
the step name when later decision steps also emit `decisions`; the cascade keeps
the earlier result available. Map a whole probabilities map when an option ID is
awkward to express in a dotted path. Scores may be fractional rubric indices.
Refusals and incomplete answers fail the step, not a successful partial result.
See the [Agent decision contract](agent.md#decision-evaluation-zaqagentactionsevaluatedecisions).

`Zaq.Agent.Actions.TranscribeAudio` turns a canonical audio `record` with a signed
source handle into `%{text: transcript}` using the global transcription model.
For a two-step voice-note workflow, use `TranscribeAudio` followed by `RunAgent`
with the configured HelpMe agent. Map `transcript` from `transcribe.text` and use
`{{transcript}}` as HelpMe's input. Pass the Record in the initial workflow fact
or the transcription node's params; source identity and trusted actor context
survive the run snapshot. Source denial or transcription failure fails the first
step and prevents HelpMe from running. No ingestion index is required.

The portable example in
`test/support/fixtures/workflows/transcribe_audio_help_me.json` leaves the source
Record to the caller and uses agent ID `0` as a placeholder. Replace that ID with
the configured HelpMe agent before running it. See the
[audio contract](agent.md#audio-transcription-zaqagentactionstranscribeaudio) for
input validation and failure behavior.

---

## Completed step replay

Completed step results keep their existing JSON representation. The separate
`result_checkpoint` column marks native Records in those results, including lists
and cascades. Resume and approval restore those Records before passing results
downstream. For a materialized Record, replay uses the saved bytes even if the
source has changed or is gone.

Workflow inputs and unmarked result maps stay ordinary JSON data. Runs created
before the `AddWorkflowResultCheckpoints` migration have no type metadata and
retain their previous replay behavior.

## Nested Action evidence

`Step.Run.trace_events` stores JSON-safe child lifecycle events separately from
replaceable `logs`, business `results`, cascade, and run `log_summary`. Existing
rows default to `[]`; deploy the additive `AddWorkflowStepTraceEvents` migration
before running code that reads this field. Rolling back that migration removes
diagnostic child evidence, not workflow business results or lifecycle logs.

After creating its step row, StepRunner supplies `tool_call_id` and
`tool_invocation_path` rooted at that persisted UUID plus a local `on_tool_event`
callback capturing only the step ID. Nested ActionContract executions inherit it
and record synchronously using ordinary database timeouts, without a tracing wait
budget. Existing step retries/timeouts, map-fork identity, HITL and pause/resume
semantics remain authoritative. Cached terminal replay emits no new invocations;
interruption can leave a persisted start without a completion, displayed as unknown
once the enclosing execution is terminal. Callback failures do not replace Action
outcomes, and closures never enter workflow snapshots or service events.

`IndexDocument` completes when the document is queued. Map its `root_job_id`
to [`GetJobStatus`](engine.md#background-job-status) to monitor processing.
Branch on `terminal` and `successful` before running a step that needs the
finished index. Workflow history retains authorized inputs under its normal
run access rules.

Map `GetDocument.record` to `DownloadDocument.record` to preserve metadata
and its provenance while fetching the bytes. Map the resulting `record` to
`IndexDocument.record` and supply a new UUID as `attempt_id`.
For individual Actions, map `ConvertDocumentToMarkdown.content` to
`ChunkContent.content`. Build the ordered `GenerateEmbeddings.texts` from
`chunks[*].embedding_input`, then map each successful result's batch `index`
back to the corresponding `chunk_index` before building `StoreEmbeddedChunks.items`.
In an export-only workflow, bind the converted `content`, `name`, and `mime_type`
to `CreateDocument` with an explicit destination.

The local `Workflows.record_step_event/2` API validates the captured
`workflow_step:<step_run_uuid>` root, child identity/path and lifecycle kind, then
locks the latest step row to deduplicate by event ID and append atomically.
Child path/ID validation reuses `Zaq.Contracts.ActionInvocation`; workflow root,
parent, lifecycle and run admission remain Engine checks. Persistence retains its
stricter opaque-value rejection rather than using the legacy agent JSON serializer.
Recording never changes step outcome, including for valid late evidence. It
retains explicit child outcome through JSON conversion and redacts payloads;
callbacks and materialized resource bytes are excluded. Lifecycle functions return
and broadcast reloaded rows, preserving child evidence written after execution
started. Broadcasts retain the existing post-commit step-snapshot contract; no
per-broadcast reload is required. The BO viewer merges child events by ID and
retains a settled/suspended snapshot over a delayed running snapshot of that same
row. Resume creates a new step row. Mount/reload data access still goes through
NodeRouter; the workflow engine remains the sole persistence owner.

`WorkflowResultHelpers.step_trace_info/2` projects persisted starts/completions
using explicit outcomes, preserving completion-only and late-start evidence.
Unresolved children become unknown when the enclosing step/run is terminal or
paused: pausing ends that execution, and resume creates a distinct step row.
Known child completions are retained. Diagnostic-only snapshots of an already
running step do not override the viewer's manually selected node; auto-focus is
reserved for a newly running step (including its fork parent).
Generic steps and map/batch forks reuse AgentTracePanel with the existing step
card as their root; independently configured-agent traces remain separate.

`RunAgent` also retains observed agent telemetry when an agent response fails.
It uses the generic Action failure-results contract documented in
`Zaq.Engine.Workflows.Action`: an ordinary `ExecutionFailureError` carries a
JSON-safe `workflow_results` map. StepRunner stores that opaque map through
`fail_step_run`'s `:results` option and keeps the same failure message and status.
Diagnostic fields are neither cascaded as successful output nor dumped into step
failure logs. Errors without observed telemetry retain their plain-string reason.
The BO agent panel displays available evidence even on failed steps; business
output remains limited to successful/waiting steps. Native agent roots and known
child outcomes are preserved independently of the enclosing failure. A failure
before any tool work does not manufacture tool spans. Previously discarded
diagnostics cannot be recovered from an old step by reloading it.

## Crash-Safe Cursor (Step.Run)

`StepRunner` implements a write-before/update-after pattern:

1. Write a `Step.Run` row with `status: "running"` before calling the action.
2. Normalize submitted Action params and call `Jido.Exec.run/4` to apply schema validation and defaults.
3. On `{:ok, result}` → update to `"completed"` with `results` map.
4. On `{:error, reason}` → update to `"failed"` with `errors` map.
5. If the action raises → mark the row `"failed"` and re-raise the original exception.

`StepRunner` owns the step timeout and map retry policy. The inner `Jido.Exec` call disables Jido's default timeout and retries.

`Steps.EdgeStep` is NOT wrapped by `StepRunner` — it is infrastructure — but it writes its own idempotent guard row per edge (same create-then-update cursor, guarded by `get_step_run_by_name/2` so a Jido retry never double-writes):

| Outcome | Guard row status | Written | Downstream / run effect |
|---|---|---|---|
| condition true (or absent) + mapping succeeds | `completed` | only after the mapping has been applied — a crash can never leave a `completed` row for an edge that produced no fact | downstream node runs normally |
| condition false (`ConditionNotMet`) | `skipped` | before the raise | downstream subgraph pruned (no row for it); run may finalize `incomplete` if no leaf is ever reached |
| any other unexpected raise (bad op, mapping crash, etc.) | `failed` | before re-raising the original exception | downstream subgraph pruned; `finalize/2` sees the `failed` row and marks the run `"failed"` with the edge in `failed_steps`, instead of a silent `incomplete` |

An edge with no `run_id` (uninstrumented evaluation) writes no row in any of the three cases.

After `react_until_satisfied/3` returns, `WorkflowRunAgent.finalize/2` queries all `Step.Run` rows for the run — this includes `EdgeStep`'s own guard rows, not just `StepRunner`-wrapped node rows. Any row still at `"running"` (process crash mid-action) or `"failed"` causes the run to be marked `"failed"`.

On resume, `StepRunner` first calls `get_terminal_step_run/2` for the `(run_id, step_name)` pair. If a terminal row exists (`completed`, `failed`, `skipped`, or `waiting`), the stored result is returned immediately without calling the wrapped module. For `completed` rows the stored results are returned as `{:ok, results}`; for `failed` rows as `{:error, errors}`; for `skipped` as `{:error, :condition_not_met}`; for `waiting` as `{:error, :waiting_for_human}`. This makes resume idempotent and prevents duplicate step rows.

---

## WorkflowRun Status Lifecycle

```
pending → running → completed
                 → incomplete
                 → failed
                 → waiting → running (on approve → resume)
                               → completed
                               → failed (if downstream step fails)
                          → failed (on reject)
                 → paused → running (on resume)
                               → completed
                               → failed
                               → paused
```

- `waiting` means a `HumanInTheLoop` step has suspended execution pending approval. Submit a workflow review control to proceed.
- `incomplete` means execution reached quiescence without any terminal (leaf) node of the authored DAG completing — a branch was pruned by a false edge condition (`EdgeStep` leaves the downstream subgraph rowless) or otherwise starved. No step errored, so it is not `failed`; but the run stopped short of its end, so it is not `completed` either. `finalize/2` records the unreached leaves in `log_summary.unreached_leaves`. Note: a guarded "nothing to do" terminal step (e.g. `notify` behind `count > 0` when `count == 0`) also yields `incomplete` — give such workflows an explicit else-branch to a real leaf if a `completed` outcome is desired.
- A run can also reach `cancelled` (via `Workflows.cancel_run/2`) or `interrupted`. On Engine boot, `StartupRecovery` queues unclaimed `"running"` and `"pending"` runs for interruption. Active claims follow the driver monitoring and shutdown rules above.

---

## Workflow Events

Workflow control requests and lifecycle notifications share the `:workflow`
event. `run.pause`, `run.resume`, `run.cancel`, `run.approve`, and `run.reject`
use the same confidential `NodeRouter` hop for both modes. Send a trusted actor
with a durable `run_id` or the server-issued `execution_reference`. Every decision
requires the `approval_id` shown to the reviewer so a delayed request cannot
act on a later review. The Engine routes node-local controls to the exact
owner. An unreachable owner returns `:execution_unavailable`; a missing local
ephemeral owner returns `:execution_expired`.

| Action | Source module | Payload fields |
|---|---|---|
| `"workflow.created"` | `Zaq.Engine.Workflows` | `workflow_id` |
| `"run.started"` | `Zaq.Engine.Workflows.WorkflowRunAgent` | `run_id`, `workflow_id` |
| `"run.completed"` | `Zaq.Engine.Workflows.WorkflowRunAgent` | `run_id`, `workflow_id` |
| `"run.incomplete"` | `Zaq.Engine.Workflows.WorkflowRunAgent` | `run_id`, `workflow_id` |
| `"run.failed"` | `WorkflowRunAgent` during execution, or `Workflows` when DAG preparation fails before `run.started` | `run_id`, `workflow_id` |
| `"run.waiting"` | `Zaq.Engine.Workflows.WorkflowRunAgent` | `run_id`, `workflow_id` |

`"run.waiting"` is dispatched by `finalize/2` when a `HumanInTheLoop` step has suspended the run. See [Human-in-the-Loop](#human-in-the-loop).

Dispatch goes through `NodeRouter.dispatch/1` (async) to the Channels role, which re-broadcasts over `Zaq.PubSub` via `Zaq.Channels.Api` — engine code never calls `Phoenix.PubSub` directly.

### Subscribing

Register once for `:workflow` and branch on `action`:

```elixir
# In an EventRegistry subscriber or NodeRouter handler:
def handle_event(%Event{name: :workflow} = event, _action, _ctx) do
  case event.request do
    %{action: "run.completed", run_id: id} -> notify_downstream(id)
    %{action: "run.failed",    run_id: id} -> alert_on_call(id)
    _ -> event
  end
end
```

### Key invariant

Dispatch is **fire-and-forget**. A subscriber crash or NodeRouter timeout must never roll back a completed run. All dispatch calls happen after the DB write succeeds and are not wrapped in a transaction.

---

## Tracing a Failed Run

```sql
-- 1. Find the run
SELECT id, status, started_at, finished_at FROM workflow_runs WHERE id = '<run_id>';

-- 2. Find the failing step(s)
SELECT step_name, step_index, status, errors, started_at, finished_at
FROM workflow_action_results
WHERE workflow_run_id = '<run_id>'
ORDER BY step_index ASC;

-- 3. A row with status = 'running' and no finished_at = crash cursor (mid-flight on process death)
-- 4. A row with status = 'failed' contains errors->>'reason' with the failure message
```

---

## Trigger Model

Event and cron triggers use the same event-name matching. For each enabled
matching trigger, Engine starts a run for each active linked workflow, using
that trigger's settings. A cron job broadcasts its configured event name;
other enabled triggers sharing that name still match independently.

Set **Execution mode** and **Audit retention** in Back Office when creating
or editing either trigger type. Existing triggers default to persisted runs.
Inherited audit retention is `:database` for persisted runs and `:none` for
ephemeral runs. Either execution mode can explicitly use `:database` or `:none`.
Workflow exports include the trigger's `execution_mode` and `audit_destination`.
A JSON `null` audit destination restores inheritance when imported.

Trusted application callers can override either setting for a single event:

```elixir
Zaq.Event.new(payload, :engine,
  name: "order.placed",
  opts: [workflow_execution: [mode: :ephemeral, audit_destination: :none]]
)
```

Engine combines the supplied overrides with each matching trigger's settings
and validates the result before creating that run. Overriding only the mode
keeps explicit trigger audit settings. Keep overrides in server-built event
options; workflow input payloads do not control execution settings.

### Run identity and permission context

Every run's `source_event` carries the identity and permission context that
`StepRunner` injects into each step's context:

- **actor** — canonical execution identity. `TriggerNode` preserves an existing
  triggering event actor, or derives `actor.person` from a broadcast event whose
  request is `%Incoming{person: ...}` before creating the workflow run. Actorless
  events store `actor: nil` — never a fabricated identity, and any `run_agent` step
  fails closed without it. Invalid declarations remain invalid across JSON
  persistence rather than letting conflicting atom/string aliases select a Person.
  Cron triggers explicitly originate `system` actors with `cron_trigger:<id>`
  subjects; manual BO runs carry their linked Person or explicit `bo_user` subject.
  Run lifecycle events and `dispatch_event` preserve the originating actor.
- **source_request** — optional original `source_event.request` payload. It may be
  `%Incoming{}`, a plain map, nil, or another request shape; it is not the permission
  identity contract.
- **skip_permissions** — `source_event.assigns.skip_permissions` is `true` only when set
  explicitly at run creation: `CronTriggerWorker` marks its trigger payload with
  `machine: true` (translated by `TriggerNode`), and BO manual runs
  (`WorkflowsLive`/`WorkflowDetailLive`) set it directly. Actor categories do not
  grant the bypass, and a missing actor never implies it.

Steps authorize against this context — e.g. `Zaq.Agent.Tools.Accounts.History` resolves
the person from `ctx[:actor]["person"]["id"]` and honors its `person_id` parameter only
under `skip_permissions: true`.

`run_agent` forwards the actor through Agent API and Executor to server creation.
Workflow run/step scopes remain unchanged and do not encode Person IDs. Two steps
retain independent runtime servers with the same originating actor. Nested agent
calls use the same shared actor contract, not a workflow-specific identity path.
Warm servers reject different stable identities rather than rebinding credentials
or silently inheriting the first caller's identity.

A `run_agent` step can pass Records from earlier steps in `attachments` alongside
the required text. For example, with `report_record` and `appendix_record` bound to
source Records:

```elixir
%{
  agent_id: 42,
  input: "Summarize the report, then check it against the appendix.",
  attachments: [report_record, appendix_record]
}
```

The list defaults to `[]`. Map `start.attachments` for a channel message or
`record` from an upstream `GetDocument` step to `attachments`. `RunAgent` wraps
a single Record in a list and leaves materialization handles unresolved until
the receiving agent uses them.

---

## Adding a New Action Type

1. Define non-empty Zoi input and output schemas with `Zoi.object/1`.
2. Use `Zaq.Engine.Workflows.Action` directly and pass `schema: @schema` plus `output_schema: @output_schema`. Do not use new NimbleOptions keyword schemas for new Actions.
3. Add `Zoi.refine/2` on the narrowest object that owns cross-field validation, such as an item object inside a list.
4. Define `run(params, context)` returning `{:ok, result_map}` or `{:error, reason}`.
5. Register the module in the workflow's `steps` JSONB with `"type": "action"` and the fully-qualified module name in `"module"`.
6. `Step.Node.changeset` enforces the `Action` contract at **save time** (`create_workflow`/`update_workflow` → `Workflow.changeset`), so an invalid module is rejected before the workflow is persisted. `DagBuilder` then resolves the module at build time via `Action.resolve/1` (`Module.concat/1` + `Code.ensure_loaded/1`) — no other registration needed.

Example:

```elixir
defmodule Zaq.Agent.Tools.ExampleAction do
  @item_schema
  Zoi.object(%{
    mode: Zoi.enum(["agent", "none", "clear"]),
    configured_agent_id: Zoi.integer() |> Zoi.optional()
  })
  |> Zoi.refine({__MODULE__, :validate_item, []})

  @schema Zoi.object(%{items: Zoi.list(@item_schema)})
  @output_schema Zoi.object(%{count: Zoi.integer()})

  use Zaq.Engine.Workflows.Action,
    name: "example_action",
    description: "Example Zoi-backed action.",
    schema: @schema,
    output_schema: @output_schema

  def validate_item(%{mode: "agent"} = item, _opts) do
    if Map.has_key?(item, :configured_agent_id),
      do: :ok,
      else: {:error, "configured_agent_id is required for agent mode"}
  end

  def validate_item(_item, _opts), do: :ok

  @impl Jido.Action
  def run(%{items: items}, _context), do: {:ok, %{count: length(items)}}
end
```

When an Action must also be directly callable through `Jido.Exec.run/3` with JSON/string-keyed params, add `on_before_validate_params/1` and delegate to `Jido.Action.Tool.convert_params_using_schema/2`. This keeps direct Exec calls aligned with the AI tool bridge's schema-aware string-key conversion.

**Do not** add the module to any registry or hardcode it anywhere. The module string in JSONB is the only registration. A module that fails the `Action` contract (missing `on_success/2`, `on_failure/2`, `schema/0`, or `output_schema/0`) is rejected at save time. Translator modules that export `enrich/2` (e.g. `Batch`) are deliberately exempt — they are not `Action` modules and are lowered to another node type before execution.

---

## Conditional & Data-Connector Edges — Worked Example

```
A → B → C  condition {gender == "male"}   mapping {person_name ← name}  → D
     B → F  condition {gender == "female"} mapping {first_name  ← name}
```

```json
{
  "nodes": [
    {"name": "A", "type": "action", "module": "..Noop",          "params": {}, "index": 0},
    {"name": "B", "type": "action", "module": "..EmitPerson",    "params": {}, "index": 1},
    {"name": "C", "type": "action", "module": "..RequirePersonName", "params": {}, "index": 2},
    {"name": "D", "type": "action", "module": "..Noop",          "params": {}, "index": 3},
    {"name": "F", "type": "action", "module": "..RequireFirstName",  "params": {}, "index": 4}
  ],
  "edges": [
    {"from": "A", "to": "B"},
    {"from": "B", "to": "C",
     "condition": {"field": "gender", "op": "eq", "value": "male"},
     "mapping":   {"person_name": "name"}},
    {"from": "C", "to": "D"},
    {"from": "B", "to": "F",
     "condition": {"field": "gender", "op": "eq", "value": "female"},
     "mapping":   {"first_name": "name"}}
  ]
}
```

- `B` emits `%{name: "Sam", age: 30, gender: "male"}`.
- `DagBuilder` injects an `EdgeStep` on `B→C` and on `B→F`.
- For `gender = "male"`: `B→C` EdgeStep passes (renames `name` → `person_name`); `B→F` EdgeStep raises `ConditionNotMet` → `F` is pruned, its `ActionResult` records `"skipped"`. Run status = `"completed"`.
- For `gender = "female"`: inverse — `C` and `D` are pruned.
- For `gender = "other"`: both conditions fail; both branches pruned; run still `"completed"`.

---

## Key Invariants (Never Break)

**1. EdgeStep must not use `Runic.condition/2`.**

`Runic.Workflow.Condition` is a `:match` node. It emits `ConditionSatisfied` events consumed only by Rule reactions — it does NOT produce `FactProduced` events that downstream `:execute` (ActionNode) nodes wait for. A guard built with `Runic.condition/2` will silently starve all downstream action nodes. `DagBuilder` injects `EdgeStep` as a `Jido.Runic.ActionNode` (a `:execute` node) that raises on false. Do not change this.

**2. Steps snapshot is immutable for in-progress runs.**

The persisted driver prepares the DAG from `run.steps_snapshot` and reuses it when starting the same pending run with matching configuration. On resume it prepares a new DAG with a fresh attempt, still using the saved snapshot. Editing the workflow definition does not change an existing run.

**3. `StepRunner` wrapper keys must be stripped before delegating.**

`StepRunner` removes `[:wrapped_module, :run_id, :step_name, :step_index, :timeout_ms]` from params before calling `Jido.Exec`. It also strips `:__cascade__` and `"__cascade__"` (the result accumulator used for cross-step data flow). The wrapped module must only see its own domain params. Adding new wrapper-internal keys requires updating `@wrapper_keys`.

**4. The HITL signal is a return value, not an exception.**

`Steps.HumanInTheLoop.run/2` returns `{:error, %WaitingForApproval{}}` after persisting the approval. Return the exception as a value so Jido preserves the type and does not retry the Action. `StepRunner` matches the run and step, calls `Workflows.wait_step_run/1`, and returns `{:error, :waiting_for_human}`. `finalize/2` inspects `StepRun` statuses to detect suspension.

**5. Module resolution uses `Module.concat/1`, never `String.to_atom/1`.**

`DagBuilder.resolve_module/1` splits the module string on `"."` and calls `Module.concat/1`, then verifies existence with `Code.ensure_loaded/1`. This prevents atom table exhaustion from untrusted JSONB input.

**6. `params` key atomization uses `String.to_existing_atom/1`.**

`atomize_keys/1` in `DagBuilder` uses `String.to_existing_atom/1` inside a `rescue ArgumentError` block. Unknown string keys in `params` silently pass through as strings. Actions should document which param keys they require and whether they expect atoms or strings.

**7. Lifecycle event dispatch is fire-and-forget.**

`WorkflowRunAgent` and `Workflows.create_workflow/1` dispatch `:workflow` events via `NodeRouter` after each state transition. A dispatch failure must not affect run state — do not wrap dispatch calls in transactions or assert on their return values.

---

## What NOT to Do

- **Do not call `Runic.condition/2`** to build guard logic. It creates `:match` nodes that do not propagate facts to downstream `:execute` nodes. Routing conditions belong on edges via the `"condition"` field — `DagBuilder` injects an `EdgeStep` (`ActionNode`) that raises on false.
- **Do not read the live `Workflow` row inside `WorkflowRunAgent`** — only the snapshot fields and the prepared DAG on `WorkflowRun` are authoritative for a running execution.
- **Do not skip `StepRunner`** when `run_id` is present. Calling action modules directly bypasses the crash-safe cursor and leaves no audit trail.
- **Do not use `String.to_atom/1` for module resolution** from untrusted JSONB data. Always use `Module.concat/1` + `Code.ensure_loaded/1`.
- **Do not introduce type-based trigger dispatch** — triggers are event-name-driven only. New trigger sources should dispatch a `%Zaq.Event{}` with the appropriate `name` via `NodeRouter.dispatch/1`; the existing `EventRegistry` + `TriggerNode` path handles the rest.
- **Do not check permissions inside `Zaq.Engine.Workflows` functions** — the module doc explicitly states permission checks are the caller's responsibility.
- **Do not set `"waiting"` status directly** on a `Step.Run` or `WorkflowRun`. Let `HumanInTheLoop` create the approval before `StepRunner` calls `wait_step_run/1`. Direct status writes bypass approval creation and leave the run in an unresumable state.
- **Send review decisions through workflow control events** — `Engine.WorkflowEvents` enforces authorization before the workflow changes state.
- **Do not build a DAG inside `WorkflowRunAgent`** — it runs a prepared DAG.

---

## Human-in-the-Loop

Include `Steps.HumanInTheLoop` as a step to suspend a workflow at that point and wait for human approval before continuing.

The step creates a pending approval in the execution store and suspends the
run in `waiting`. `Engine.WorkflowEvents` authorizes `run.approve` and
`run.reject` before `Workflows` applies the decision. The store accepts an
approval or rejection only while the matching review is pending.

Approval completes the waiting step and resumes the run. `StepRunner`
replays the stored approval result to downstream steps without requesting
another review. Rejection fails the run without resuming it.
