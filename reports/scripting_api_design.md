# OpenVic — Script Execution API Design (PDX → Native → QuickJS)

- Status: **approved design, Stage A in progress**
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

## 7. Staged plan

| Stage | Deliverable | Acceptance | Status |
|---|---|---|---|
| **A** | Native trigger interpreter: `ScriptEvaluationContext`, evaluator dispatch on `Condition`, `ConditionNode::evaluate`, scope links, date/pop/province/global-flag conditions, `ConditionScript::evaluate` | library builds on all presets; snitch tests cover group logic + evaluators | **Done** — 10 snitch cases; residual: COMPLEX-value conditions (ideology, dominant_issue), any_neighbor_province/location, data-backed fixture blocked by design (see backlog) |
| **B** | Effect IR + native effect execution; event scheduler (MTTH, `days=` delays, `on_action` pulses); decision availability; variables/event targets (AHD/HoD) | decisions enable/disable and events fire correctly on a loaded vanilla game | **Done (with tracked residuals)** — effect execution, queue/tick scheduler, MTTH roll, on_action pick, decision availability + ConditionalWeight evaluation implemented and tested; residuals: prestige/badboy/modifier mutators, check_variable/event targets, full effect registry (backlog) |
| **C** | QuickJS frontend: IR → JS codegen, host API, fixed-point/RNG bindings, inspector debug mode, native-vs-JS snapshot harness | corpus snapshot parity; determinism CI green | **In progress** — IR→JS code generator done and snapshot-tested; quickjs-ng vendored + builds as `openvic::quickjs`; engine host bindings, inspector and parity harness pending |
| **X** | Cross-cutting: RNG threading, trace mode, corpus regression fixtures, native-vs-JS determinism CI | — | **Partial** — trace mode, redistributable corpus fixtures and a native/codegen two-run self-diff harness are implemented and tested; game-loop RNG wiring and engine-executed JS parity remain (tracked) |

Deferred: `on_actions` execution and other `common/` semi-scripts (pop_types, rebel_types,
issues, reforms, triggered_modifiers) — revisit after Stage B defines the scheduler.

## 8. Risks

| Risk | Mitigation |
|---|---|
| PDX quirk fidelity (`>=` semantics, case-insensitive keys, implicit AND) | IR resolves quirks once; corpus snapshot tests |
| Mods ship arbitrary JS | interrupt budget, no native handles beyond the API object, loopback-only inspector with token |
| Dual dispatch drift (native vs JS) | single semantics implementation; parity CI |
| Effect parser absent today | Stage B builds `EffectScript` IR before any codegen |
