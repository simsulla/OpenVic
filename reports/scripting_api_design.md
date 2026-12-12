# OpenVic — Script Execution API Design (PDX → Native → QuickJS)

- Status: **approved design; stages A/B/C/X implemented** (inspector transport/UI pending)
- Branch: `seto_js` (OpenVic, openvic-simulation, openvic-dataloader)
- Decision record: engine = **QuickJS**, same engine in debug and release, inspector-based
  debugging over loopback; AHD/HoD script features in scope; `on_actions` deferred but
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

`openvic-dataloader` AST  →  `openvic-simulation` semantic IR  →  **interpreter (native)**
→  *optional* **JS frontend** (QuickJS) over the same IR and the same host API.

- Grammar stays in `openvic-dataloader` (already present: `TriggerGrammar.hpp`,
  `EffectGrammar.hpp`, `EventGrammar.hpp`, `DecisionGrammar.hpp`).
- IR and evaluation live in `openvic-simulation/scripts/` (simulation logic; layer law).
- JS engine is a **sibling dependency of `openvic-simulation`**, never referenced from
  `extension/` or `game/` for game logic; the Godot layer only triggers loads/queries.
- The native interpreter is authoritative. JS is a second *frontend* that can be
  validated against it (snapshot tests), not a replacement runtime.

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

- QuickJS (or quickjs-ng for newer ES + maintained inspector) is C, builds with
  `-fno-exceptions -fno-rtti` hosts, no GN/depot_tools, works on MinGW GCC — unlike V8.
- One `JSContext` per evaluation thread (thread pool `WorkBundle`), created once, reused;
  no `JSValue` crosses threads.
- Bindings are hand-rolled (no heavyweight binding generator); host functions are thin
  adapters calling the same evaluator functions the native interpreter uses — a single
  semantics implementation, two dispatch layers.

## 6. Debug mode

- **Same engine in debug and release** (no browser-as-runtime divergence).
- Debug build exposes the engine inspector on **loopback only** with a random token in
  the URL path (CSWSH/DNS-rebinding hardening), plus a small self-served debugger page;
  Chromium-family browsers attach directly, other browsers use the served page.
- Native interpreter keeps a trace mode (log the `ConditionNode` walk) as the
  engine-independent fallback for reproducing issues.
- **Implemented (library side):** `ScriptEngine` exposes `set_trace`, `set_instruction_budget`
  (<= 0 means unlimited) and one-shot `request_break`/`consume_break`; its interrupt handler
  aborts runaway scripts and reports breaks. `ScriptInspector` is the token-gated command
  surface a transport drives (`auth <token>`, `trace on|off`, `budget <n>`, `break`, `status`,
  `quit`), with the token generated per session from a `RandomU32`. The loopback socket and
  the browser page are host-layer work (`stageC#inspector-transport-ui`), kept out of the
  simulation library.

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
| **C** | QuickJS frontend: IR → JS codegen, host API, fixed-point/RNG bindings, inspector debug mode, native-vs-JS snapshot harness | corpus snapshot parity; determinism CI green | **Done except the browser transport** — codegen, opt-in engine, condition/effect host bindings (`OV.c`/`scope`/`from`/`e`/`eScope`) with identifier resolution, event-target scopes, Math.random ban + interrupt budget, a token-gated `ScriptInspector` with trace/budget/break, and real-corpus condition+effect parity all pass; `stageC#inspector-transport-ui` remains |
| **X** | Cross-cutting: RNG threading, trace mode, corpus regression fixtures, native-vs-JS determinism CI | — | **Done** — trace mode, redistributable fixtures, two-run self-diff, ScriptRuntime deterministic RNG wiring and corpus parity harness |

Deferred: `on_actions` execution and other `common/` semi-scripts (pop_types, rebel_types,
issues, reforms, triggered_modifiers) — revisit after Stage B defines the scheduler.

## 8. Risks

| Risk | Mitigation |
|---|---|
| PDX quirk fidelity (`>=` semantics, case-insensitive keys, implicit AND) | IR resolves quirks once; corpus snapshot tests |
| Mods ship arbitrary JS | interrupt budget, no native handles beyond the API object, loopback-only inspector with token |
| Dual dispatch drift (native vs JS) | single semantics implementation; parity CI |
| Effect parser absent today | Stage B builds `EffectScript` IR before any codegen |
