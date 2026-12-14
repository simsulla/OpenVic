# OpenVic — Script Execution API Design (PDX → Native → QuickJS)

- Status: **approved design; stages A/B/C/X implemented** (CDP debugging shipped)
- Branch: `seto_js` (OpenVic, openvic-simulation, openvic-dataloader)
- Decision record: engine = **QuickJS**, same engine in debug and release, **Chrome DevTools
  Protocol** debugging over a loopback WebSocket (`chrome://inspect` / `brave://inspect`);
  AHD/HoD script features in scope; `on_actions` deferred but
  revisited alongside other `common/` semi-script files; native interpreter built before
  the JS layer; JS translation targets **legacy PDX scripts** (events, decisions, and the
  trigger/effect bodies nested in other `common/` files as they come in scope).

## 1. Scope — what actually has to be translatable

Corpus measured against `/Users/seto/Desktop/src/simsulla/Victoria2`:

| Source | Files | Size | Items | Translatable content |
|---|---|---|---|---|
| `decisions/*.txt` | 29 | ~5,500 lines | ~151 decisions | `potential`, `allow`, `effect`, `ai_will_do` |
| `events/*.txt` | 82 | ~59,700 lines | 910 `country_event` + 182 `province_event` | `trigger`, `mean_time_to_happen` (+ `modifier` factor blocks), `immediate`, `option` bodies, `ai_chance` |
| `common/on_actions.txt` | 1 | ~180 lines (mostly comments) | ~20 `on_action` blocks | **Data only** — `weight = event_id` tables; no script logic. Deferred by decision, stays modelled as `OnAction::weight_map_t`. |

Vocabulary actually used: **719 distinct keys** (structural + API), ~250 condition keys
(matching `ConditionManager`'s existing registry), ~15 scope-link keys
(`any_country`, `any_greater_power`, `any_neighbor_country`, `any_neighbor_province`,
`any_owned`, `any_owned_province`, `any_pop`, `any_state`, `random_country`,
`random_list`, `random_owned`, `random_pop`, `random_province`, `random_state`),
plus bare-key scopes (province IDs, country tags).

AHD/HoD features (in scope per decision, currently unused by this corpus but required):
script variables (`add_variable`, `check_variable`, ...), `EVENT_TARGET` chains,
`hidden_effect`, `save_event_target_as`, `random_list` weighting.

## 2. Layering

`openvic-dataloader` AST  →  `openvic-simulation` semantic IR  →  **converted JS (QuickJS)**  →
*native IR interpreter* (transitional fallback).

- Grammar stays in `openvic-dataloader` (already present: `TriggerGrammar.hpp`,
  `EffectGrammar.hpp`, `EventGrammar.hpp`, `DecisionGrammar.hpp`).
- IR and evaluation live in `openvic-simulation/scripts/` (simulation logic; layer law).
- JS engine is a **sibling dependency of `openvic-simulation`**, never referenced from
  `extension/` or `game/` for game logic; the Godot layer only triggers loads/queries.
- **JS is the execution path.** Decisions and events are converted to JavaScript once at session
  start, compiled once, and executed by QuickJS: `ConditionScript::evaluate` /
  `EffectScript::execute` hand the script to `ScriptJsDispatcher`, which calls the precompiled
  entry point. The native `ConditionNode`/`EffectNode` walk is the **transitional fallback** — used
  by builds without QuickJS, when `OPENVIC_JS_DISPATCH=0`, and for scripts with no generated JS
  (`mean_time_to_happen`, `ai_will_do`, `ai_chance` weights; anything that failed to compile).
- Leaf conditions and effects are host-mediated (`OV.c`, `OV.e`, `OV.scope`, …) straight into the
  native evaluators/executors, so both paths share one semantics implementation and cannot drift.

### 2.1 IR

- Triggers: existing `ConditionNode` tree (validated, identifier-resolved) — reused as-is.
- Effects: `EffectScript` currently a `TODO` stub; Stage B introduces an `EffectNode`
  tree with the same scope/identifier resolution rules as `ConditionNode`.
- Weights: existing `ConditionalWeight`/`ConditionalWeightTime` hold base + factor +
  condition lists — already an IR.
- Scope keys: country tags (`USA_1 = { ... }`) are ordinary scope-link nodes on both sides.
  Conditions import tag identifiers in `ConditionManager::setup_conditions` (GROUP,
  scope change COUNTRY); `EffectManager::setup_effects` registers the same tags as
  scope-link effects. Execution/evaluation resolve the tag to its single country instance
  through the shared scope collectors, so the codegen path (`OV.scope` / `OV.eScope`) and
  the native path see identical scopes. `save_event_target_as` dynamic names are implemented
  with inferred-but-gated semantics: a `<name> = { ... }` key is a target scope only when the
  same script saves that name (see `stageB#save-event-target-as`).

## 3. Runtime API (host surface)

Evaluation context (Stage A):

```cpp
struct ScriptEvaluationContext {
    using scope_value_t = std::variant<CountryInstance const*, ProvinceInstance const*>;
    scope_value_t this_scope;
    scope_value_t from_scope;
    DefinitionManager const* definition_manager; // static, name → definition resolution
    InstanceManager const* instance_manager;     // runtime lookups (flags, tag → instance)
};
```

Condition evaluators are registered per condition identifier:

```cpp
using condition_evaluator_t = bool (*)(ConditionNode const&, ScriptEvaluationContext const&);
```

Numeric conditions follow PDX semantics: `prestige = 10` means *at least* 10,
`steel_steamers = 1` means technology level ≥ 1. Imported identifier conditions
(technologies, goods, party policies, ...) are resolved by key identifier type.

## 4. Determinism — can it be enforced?

Yes, but only if the API surface is designed around it (it cannot be retrofitted):

1. **No raw floats across the boundary.** Host exposes integers/fixed-point only;
   JS sees a `Fixed` wrapper whose arithmetic is integer-only (mirrors `fixed_point_t`
   scaling exactly). Doubles exist only inside engine internals that never return to host.
2. **No `Math.random`.** Engine global is deleted on context init; `Random.*` host object
   is the only source of randomness and is driven by the per-`WorkBundle` RNG.
3. **Stable iteration.** Host passes arrays (already ordered); JS iteration order of
   `Map`/`Set`/object keys must never reach game state. Enforced by API shape (no
   unordered containers exposed) + lint rule on generated code.
4. **Interrupt budget.** QuickJS `set_interrupt_handler` enforces a step budget per
   evaluation to stop runaway mod scripts inside a lockstep tick.
5. **Snapshot proof.** CI job evaluates the full Vic2 corpus twice — native vs JS — and
   diffs results; plus a two-run self-diff in lockstep mode.

## 5. QuickJS embedding

- QuickJS (or quickjs-ng for newer ES + a maintained debugger) is C, builds with
  `-fno-exceptions -fno-rtti` hosts, no GN/depot_tools, works on MinGW GCC — unlike V8.
- One `JSContext` per evaluation thread (thread pool `WorkBundle`), created once, reused;
  no `JSValue` crosses threads.
- Bindings are hand-rolled (no heavyweight binding generator); host functions are thin
  adapters calling the same evaluator functions the native interpreter uses — a single
  semantics implementation, two dispatch layers.

## 6. Debug mode

- **Same engine in debug and release**: gameplay already executes the converted JS, so the debugger
  observes the code that actually runs instead of a parallel copy.
- Debugging is **Chrome DevTools Protocol (CDP)**: `chrome://inspect` and `brave://inspect`
  attach to the running game, so breakpoints, stepping, call stacks, scope inspection and
  evaluate-on-frame all use the browser's own DevTools — no bespoke debugger UI to maintain.
- Attaching **recompiles the definition scripts once**: QuickJS only emits statement-boundary
  breakpoint instrumentation for code parsed after the trace handler is installed, so normal play
  compiles clean bytecode and the debugger pays the instrumentation cost instead.
- Opt-in at build time via `-DOPENVIC_SCRIPTING_QUICKJS_CDP=ON` (implies
  `OPENVIC_SCRIPTING_QUICKJS`), and at run time via `OPENVIC_CDP_PORT` (default `9229`,
  `0` disables it). The endpoint binds **`127.0.0.1` only** and serves the `/json` and
  `/json/version` discovery documents that DevTools probes, so the game shows up under
  **Remote Target** with no configuration.
- **Scripts keep their original identity.** Every decision and event is generated into JS
  grouped by the `.txt` it came from, and registered with its dataloader-relative path —
  DevTools' **Sources** tree then reads like the Victoria 2 install
  (`decisions/France.txt`, `events/ACW.txt`, …). Nothing is flattened into one anonymous
  blob, so a breakpoint maps straight back to a shipped file.
- The bridge is `G-Yong/QuickJS-Debugger` (MIT, CDP `Debugger`/`Runtime` domains) on top of
  the `G-Yong/quickjs` fork of quickjs-ng that adds the parse-time debug-trace hook
  (`JS_SetDebugTraceHandler` / `OP_debug`) and the stack-frame inspection API
  (`JS_GetLocalVariablesAtLevel`, `JS_EvalInStackFrame`, `JS_SetVariableAtLevel`). It is
  built as a separate static library with exceptions enabled, so `openvic-simulation` itself
  stays `-fno-exceptions -fno-rtti`; the simulation only sees the exception-free
  `ScriptCdpServer` facade.
- Pausing runs the transport on a background thread: only the script-executing thread blocks
  (inside the trace callback), while DevTools keeps serving `getProperties`,
  `evaluateOnCallFrame`, step and resume — no deadlock with Godot's main loop.
- Native interpreter keeps a trace mode (log the `ConditionNode` walk) as the
  engine-independent fallback for reproducing issues.

## 6.1 Tooling

`openvic-simulation.headless script-to-js` (built with the headless binary) turns Paradox scripts into
the JavaScript the host evaluates and generates the API reference from the same registries:

```sh
export VIC2_DIR=/path/to/Victoria2
openvic-simulation.headless script-to-js --stats                     # what the loader read
openvic-simulation.headless script-to-js --file decisions/RUS.txt   # decisions -> JS
openvic-simulation.headless script-to-js --file events/SWEFlavor.txt -o out.js
openvic-simulation.headless script-to-js --docs docs/script_api.md  # List_of_* style reference
```

Decisions convert `potential`/`allow`/`ai_will_do`/`effect`; events convert `trigger`, the
`mean_time_to_happen` modifier conditions, `immediate` and every `option` body into named
`function <name>(scope)` wrappers over the `OV` host API. Conversion uses the same
`ConditionScript`/`EffectScript` parsers and `ScriptCodeGenerator` as the engine, so the output can
never drift from the interpreter; anything unconvertible is marked inline and counted.

## 7. Staged plan

| Stage | Deliverable | Acceptance | Status |
|---|---|---|---|
| **A** | Native trigger interpreter: `ScriptEvaluationContext`, evaluator dispatch on `Condition`, `ConditionNode::evaluate`, scope links, date/pop/province/global-flag conditions, `ConditionScript::evaluate` | library builds on all presets; snitch tests cover group logic + evaluators | **Done** — data-backed coverage now via the `VIC2_DIR`-gated corpus fixture; residual: COMPLEX-value conditions (ideology, dominant_issue, scaled_*) |
| **B** | Effect IR + native effect execution; event scheduler (MTTH, `days=` delays, `on_action` pulses); decision availability; variables/event targets (AHD/HoD) | decisions enable/disable and events fire correctly on a loaded vanilla game | **Done (tracked residuals)** — execution, scheduler, decision availability, prestige/badboy/leadership/modifiers, variables/check_variable and country-tag scope keys all implemented; residuals: `save_event_target_as` targets, effect registry/schemas |
| **C** | QuickJS frontend: IR → JS codegen, host API, fixed-point/RNG bindings, CDP debug mode, native-vs-JS snapshot harness | corpus snapshot parity; determinism CI green | **Done** — codegen, host API (`OV.c`/`scope`/`from`/`e`/`eScope`/`eRandomList`), `Math.random` ban, and real-corpus parity all pass; **JS is the execution path** (`ScriptJsDispatcher` routes every trigger/effect evaluation through the precompiled scripts, native interpreter as fallback), debugging is CDP over loopback (`OPENVIC_SCRIPTING_QUICKJS_CDP`), one DevTools script per source `.txt` |
| **X** | Cross-cutting: RNG threading, trace mode, corpus regression fixtures, native-vs-JS determinism CI | — | **Done** — trace mode, redistributable fixtures, two-run self-diff, ScriptRuntime deterministic RNG wiring and corpus parity harness |

Deferred: `on_actions` execution and other `common/` semi-scripts (pop_types, rebel_types,
issues, reforms, triggered_modifiers) — revisit after Stage B defines the scheduler.

## 8. Risks

| Risk | Mitigation |
|---|---|
| PDX quirk fidelity (`>=` semantics, case-insensitive keys, implicit AND) | IR resolves quirks once; corpus snapshot tests |
| Mods ship arbitrary JS | no native handles beyond the API object, `Math.random` banned, loopback-only CDP endpoint that is build- and env-gated (off by default) |
| Dual dispatch drift (native vs JS) | single semantics implementation; parity CI |
| Effect parser absent today | Stage B builds `EffectScript` IR before any codegen |
