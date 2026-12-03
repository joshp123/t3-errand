<!-- Written by AI on 2026.12.03 by model gemini 4 neon -->

# Errand — Design Specification

**App name:** Errand (iOS, MIT license)  
**Repository name:** `t3-errand` (replaces placeholder `t3-todo`)  
**Target platform:** Native SwiftUI, iOS 27.2 SDK (Xcode 27.2), zero third-party dependencies

Errand is a minimal native iOS todo list that turns any task into a live T3 Code agent thread with a single right-swipe ("pull to agent"). Swiping a row starts a thread in a configured T3 project, streams live agent status updates straight into the row subtitle, and resolves each task to either **Done** (with a crisp two-part summary) or **Needs you** (in amber, ready for a quick reply).

Everything runs directly against a stock T3 Code server (protocol v2, verified against `0.1.14-nightly`) over HTTPS/WSS (`t3 pair --tailscale`). Plaintext HTTP/WS is rejected for all non-loopback hosts (loopback `127.0.0.1` / `localhost` is allowed only for local Simulator and automated tests). No relay server, webhook receiver, hosted backend, custom MCP server, or APNs push infrastructure is required.

---

## 1. Architecture at a Glance

```
┌───────────────────────────┐       HTTPS / WSS (LAN or Tailscale)        ┌──────────────────────────┐
│  Errand (iOS / SwiftUI)   │ ──────────────────────────────────────────▶ │   Stock T3 Code Server   │
│                           │  1. POST /oauth/token (pairing → Bearer)    │   (protocol v2, :3773)   │
│  • Local JSON todo store  │  2. GET  /api/projects                      │                          │
│  • Keychain bearer token  │  3. POST /api/auth/websocket-ticket/rpc     │  • Project threads       │
│  • URLSessionWebSocketTask│  4. WSS  /ws (Effect RPC JSON)              │  • Built-in MCP tool:    │
│    - thread.create        │       ├─ thread.create + message.dispatch   │    t3_submit_output      │
│    - message.dispatch     │       └─ subscribeThread (live push events) │  • Persists runs[].output│
└───────────────────────────┘ ◀────────────────────────────────────────── └──────────────────────────┘
                                       run.output-submitted / run.updated
```

**Data ownership:**
- **Unstarted todos** live in a local atomic JSON file (`Application Support/todos.json`) — simple, inspectable, and zero migration boilerplate.
- **Delegated todos** store their linked `threadId` plus a cached display snapshot; once linked, the **T3 server is the single source of truth** for agent status, output, pending requests, and messages.
- The app intentionally does **not** fetch the full `/api/orchestration/shell` thread dump (which can contain thousands of threads across dozens of projects). It reads `GET /api/projects` for the project picker and subscribes only to the `threadId`s present in the user's todo list via `orchestration.subscribeThread`.

---

## 2. Verified T3 Server API Surface

All endpoints, headers, and wire frames below were verified live against a running T3 Code v2 server.

### 2.1 Auth & Pairing Flow

Required scopes (least privilege, verified sufficient for every call below):
- `orchestration:read`
- `orchestration:operate`

**Step 1 — Discover & validate server** (unauthenticated):
```http
GET /.well-known/t3/environment
```
Verify `orchestrationProtocolVersion == 2`. Capture `label` (shown in Settings) and `environmentId`.

**Step 2 — Pair (two user paths, same Bearer token result):**
1. **Scan QR or paste pair link (primary):** User runs `t3 pair --tailscale --scope orchestration:read --scope orchestration:operate`. The QR encodes:
   ```
   https://<host>/pair#token=<ONE_TIME_CODE>
   ```
   Errand extracts the base URL and fragment `token`, enforces HTTPS (rejecting non-loopback `http://` and cross-origin redirects), then exchanges the one-time token for a **30-day Bearer access token** (`expires_in: 2591999`), explicitly requesting `scope=orchestration:read orchestration:operate`:
   ```http
   POST /oauth/token
   Content-Type: application/x-www-form-urlencoded

   grant_type=urn:ietf:params:oauth:grant-type:token-exchange
   &subject_token=<ONE_TIME_CODE>
   &subject_token_type=urn:t3:params:oauth:token-type:environment-bootstrap
   &requested_token_type=urn:ietf:params:oauth:token-type:access_token
   &scope=orchestration%3Aread%20orchestration%3Aoperate
   &client_label=Errand
   &client_device_type=mobile
   &client_os=iOS
   ```
   *(Important: `/oauth/token` requires `application/x-www-form-urlencoded`, not JSON. Errand verifies both the returned `scope` and `GET /api/auth/session`'s `permissions` array and refuses to save any token with broader or missing permissions.)*
2. **Manual / long-lived token (power-user fallback):** User enters an HTTPS Server URL plus either a one-time pairing code or a pre-issued bearer token from `t3 auth session issue --scope orchestration:read --scope orchestration:operate --ttl 365d --token-only` (likewise refused if `permissions` are broader than `orchestration:read` + `orchestration:operate`).

Store `{ environmentId, serverBaseURL, bearerToken, environmentLabel, expiresAt }` in Keychain (`kSecAttrAccessibleWhenUnlockedThisDeviceOnly`, surfacing Keychain write/delete errors). Validate with `GET /api/auth/session` (`Authorization: Bearer <token>`).

*Note on expiry:* Plain Bearer sessions cannot self-renew at `/oauth/token` (renewal requires DPoP); on HTTP 401 after 30 days, Errand shows a one-tap "Reconnect" banner to scan a fresh QR while keeping all local todos and `threadId` links intact.

### 2.2 HTTP Endpoints

| Purpose | Request | Required Headers |
|---|---|---|
| Environment check | `GET /.well-known/t3/environment` | None |
| Session check | `GET /api/auth/session` | `Authorization: Bearer <token>` |
| List projects | `GET /api/projects` | `Authorization: Bearer <token>` |
| Mint WS ticket (5 min TTL) | `POST /api/auth/websocket-ticket/rpc` | `Authorization: Bearer <token>` |
| Cold-start thread fetch | `GET /api/orchestration/threads/:threadId/bounded` | `Authorization: Bearer <token>`, `x-t3-orchestration-protocol: 2` |

`GET /api/projects` returns `{ projects: [...] }` where each project includes `id`, `title`, `workspaceRoot`, `defaultModelSelection`, `pinnedAt`, `archivedAt`, `deletedAt`. Filter out archived/deleted projects in the picker.

### 2.3 WebSocket Effect RPC Wire Protocol

1. Mint a short-lived ticket via `POST /api/auth/websocket-ticket/rpc` → `{ "ticket": "...", "expiresAt": "..." }`.
2. Connect `URLSessionWebSocketTask` to:
   ```
   ws(s)://<host>/ws?wsTicket=<url-encoded-ticket>&orchestrationProtocol=2&clientSurface=mobile&clientDeviceType=phone&clientOs=iOS
   ```
3. **JSON framing (Effect RPC):**
   - **Send request (unary or stream):**
     ```json
     {"_tag":"Request","id":"1","tag":"<method>","payload":{...},"headers":[]}
     ```
   - **Receive unary reply:**
     ```json
     {"_tag":"Exit","requestId":"1","exit":{"_tag":"Success","value":{...}}}
     ```
     *(Errors return `"_tag":"Failure","cause":...`.)*
   - **Receive stream chunk:**
     ```json
     {"_tag":"Chunk","requestId":"2","values":[...]}
     ```
     **Acknowledge every chunk immediately** to keep the stream flowing:
     ```json
     {"_tag":"Ack","requestId":"2"}
     ```
   - **Unsubscribe stream:** `{"_tag":"Interrupt","requestId":"2","interruptors":[]}`
   - **Keepalive:** Reply `{"_tag":"Pong"}` whenever the server sends `{"_tag":"Ping"}`.

### 2.4 Exact RPC Methods Used

1. **Resolve fallback model (`server.getConfig`):**
   Used if the selected project has `defaultModelSelection == null` or when the user chooses a custom model in Settings. Returns `settings.defaultModelSelection` and `providers` (each with enabled status and models). `modelSelection.options` accepts either array (`[{id, value}]`) or dictionary (`{effort: "medium"}`) format.

2. **Start a todo agent (two commands — critical verified behavior):**
   `thread.create` with `initialMessage` creates an idle thread with `runs: []` and does **not** start execution. The app must:
   - **(a) Create thread** via `orchestration.dispatchCommand`:
     ```json
     {
       "type": "thread.create",
       "commandId": "cmd:<uuid>",
       "threadId": "thread:errand:<uuid>",
       "projectId": "<selectedProjectId>",
       "title": "<todo.title>",
       "createdBy": "user",
       "creationSource": "mobile",
       "modelSelection": "<project.defaultModelSelection ?? settings.defaultModelSelection>",
       "runtimeMode": "<settings.runtimeMode>",
       "interactionMode": "default",
       "branch": null,
       "worktreePath": null
     }
     ```
   - **(b) Subscribe immediately** via `orchestration.subscribeThread`:
     ```json
     { "threadId": "thread:errand:<uuid>", "acceptBoundedSnapshot": true }
     ```
     Subscribing *before* `message.dispatch` guarantees zero early events are missed.
   - **(c) Start run with callback schema** via `orchestration.dispatchCommand`:
     ```json
     {
       "type": "message.dispatch",
       "commandId": "cmd:<uuid>",
       "threadId": "thread:errand:<uuid>",
       "messageId": "msg:<uuid>",
       "createdBy": "user",
       "creationSource": "mobile",
       "text": "<rendered prompt + callback instructions>",
       "attachments": [],
       "outputSchema": { ... },
       "dispatchMode": { "type": "start_immediately" }
     }
     ```

3. **Follow-up reply from Detail sheet:**
   - If `pendingRuntimeRequest` is active (`kind == "user_input"` or tool approval): dispatch `runtime-request.respond` (`{ type: "runtime-request.respond", commandId, threadId, requestId, answers | decision }`).
   - Otherwise: dispatch `message.dispatch` with the same `outputSchema` and `dispatchMode: { type: "start_immediately" }` (or `{ type: "queue_after_active" }` if a run is active).

4. **Stream events handled from `orchestration.subscribeThread`:**
   - `chunk.kind == "snapshot"` → full initial `projection` (`thread`, `runs`, `runtimeRequests`, `turnItems`).
   - `chunk.kind == "event"` → incremental `event.type`: `run.created`, `run.updated`, `run.output-submitted`, `turn-item.updated`, `runtime-request.updated`, `thread.settled`, `thread.unsettled`.

5. **Stop / Settle / Delete:**
   - Stop active run: `thread.stop` (`{ type: "thread.stop", commandId, threadId }`).
   - Manual check-off on a linked thread: `thread.settle` / `thread.unsettle`.
   - Deleting a todo in Errand deletes only the local todo item (never destroys the user's T3 thread history).

---

## 3. Agent-to-App State Callback Channel

### 3.1 Mechanism: Built-in `outputSchema` + `t3_submit_output`

Because an iPhone cannot receive inbound webhooks, agent state updates must land natively on the T3 server.

T3 Code has an eager, built-in MCP tool `t3_submit_output` enabled automatically whenever a run is dispatched with `outputSchema`. Live verification against the server confirmed three key properties:
1. **Repeated mid-turn updates work:** `dispatchRunOutputSubmit` allows calling `t3_submit_output` any number of times while a run is active. Each call validates the JSON against `outputSchema`, emits a real-time `run.output-submitted` event on `orchestration.subscribeThread`, and persists the latest value to `runs[].output` in SQLite.
2. **Cold-start persistence is automatic:** `GET /api/orchestration/threads/:threadId/bounded` and `subscribeThread` snapshots return the persisted `runs[].output` after app kill/relaunch.
3. **Zero transcript or title pollution:** Unlike embedding magic tokens in assistant prose or hijacking `t3_thread_update` (thread rename), the thread stays completely clean and readable in T3 Code desktop/web. *(Note: `latestVisibleMessage` on `subscribeShell` is always `null` on current T3 servers, so per-thread `subscribeThread` is also necessary for reading messages and outputs.)*

### 3.2 Callback JSON Schema

Attached to every `message.dispatch` sent by Errand:

```json
{
  "type": "object",
  "required": ["state", "label"],
  "additionalProperties": false,
  "properties": {
    "state": {
      "type": "string",
      "enum": ["working", "done", "needs_you"]
    },
    "label": {
      "type": "string",
      "maxLength": 32
    },
    "detail": {
      "type": "string",
      "maxLength": 96
    }
  }
}
```

Examples matching the target UI:
- Mid-turn progress: `{"state":"working","label":"Checking 4 places","detail":"6 people"}` → `Checking 4 places · 6 people`
- Completed: `{"state":"done","label":"Booked","detail":"Sat 7:30 PM · table for 6"}` → **Booked** `· Sat 7:30 PM · table for 6`
- Needs input: `{"state":"needs_you","label":"Needs you","detail":"photo + signature"}` → **Needs you** `· photo + signature`

### 3.3 How the Agent Learns to Use It

When `outputSchema` is set, the T3 server automatically appends schema instructions to the turn — including a line `"A program reads the result of this turn, not a person"` and `"call t3_submit_output once"`. Live probing confirmed that adding a short, explicit callback block right before that server footer overrides both cleanly: agents call `t3_submit_output` mid-turn for progress, call it again with the final outcome, **and** still write a concise human-readable reply for the chat view.

Errand appends this callback block automatically at dispatch time (separate from the user-editable prompt template, so users can customize their prompt freely without breaking callbacks):

```text
[Errand status updates]
A person will also read your chat reply in T3 Code — write a normal, concise reply for them.
Use `t3_submit_output` to keep their mobile todo list updated (you may call it multiple times during this run):
- As you start or switch steps, call it with state="working", a brief label (e.g. "Checking options"), and optional short detail.
- Before finishing, call it with your final state:
  - state="done" when the task is actually complete (label: 1–2 word outcome like "Booked", "Canceled", "Sent"; detail: key facts).
  - state="needs_you" when you need a decision, approval, or missing info from the user (label: "Needs you"; detail: what is needed).
```

### 3.4 Deterministic UI State Reducer (With Native Fallbacks)

Even if an agent skips `t3_submit_output`, delegates to subagents between runs, or the user continues the thread from T3 desktop/web (where no `outputSchema` is attached), the row state rests on T3's own in-tray and background-work state — with the callback supplying the words. Derive `AgentRowState` from the thread projection using strict precedence:

1. **Pending runtime request (`runtimeRequests` has `status == "pending"`):**
   → `.needsYou(label: "Needs you", detail: requestSummary)` (e.g. question prompt or `"Approval needed"`).
2. **Thread-level working state (matches T3's own background-work model):**
   `isThreadWorking` is true if any run has active status (`preparing | queued | starting | running | waiting`), **or** any subagent in `projection.subagents` has active status (`pending | running | waiting`), **or** the active `providerThread` has non-empty `pendingBackgroundTasks`, **or** any background `turnItem` (`command_execution | dynamic_tool | subagent`) on a non-rolled-back run is still `pending | running | waiting`.
   → `.working(subtitle)` using the most recent run's `output` (if `working`), else active subagent title/progress, else active tool title, else `"Working…"`. This keeps the row smoothly working across delegation gaps between parent runs.
3. **Settled thread (`thread.isSettled`: `settledAt != nil` and `settledOverride != "active"`):**
   → `.done(label, detail)` taking words from the **most recent run that has an `output`** (never wiped by a later wake-up run with no `outputSchema`), or `"Done"` + first line of last assistant message.
4. **Snoozed thread (`thread.snoozedUntil` in the future):**
   → muted `.waiting(until: snoozedUntil, detail: lastOutputDetail)` (`Waiting · Dec 10`), not amber `"Needs you"`.
5. **Failed / interrupted / cancelled latest run:**
   → `.failed(detail: lastError ?? "Stopped")`.
6. **Most recent run that has a `t3_submit_output` payload (`lastOutput`):**
   - `state == "done"` → `.done(label: lastOutput.label, detail: lastOutput.detail)` (unless `thread.settledOverride == "active"` with no fresher post-reopen output, in which case the explicit Reopen is honoured as `.needsYou(label: "Reopened")`). On fresh live transitions to `done`, Errand dispatches T3's guarded `thread.auto-settle` (`snapshotAt: thread.updatedAt`) so the app and T3's thread list stay aligned without undoing a reopen.
   - `state == "needs_you"` → `.needsYou(label: lastOutput.label, detail: lastOutput.detail)`.
   - `state == "working"` (all runs & subagents ended without a final update) → `.needsYou(label: "Needs you", detail: firstLineOfLastAssistantMessage ?? lastOutput.detail)`.
7. **Unsettled completed run with no `output` on any run:**
   → `.needsYou(label: "Needs you", detail: firstLineOfLastAssistantMessage)`.
8. **No linked `threadId`:**
   → `.idle` (or `.manualDone` if checked off locally).

---

## 4. Default Prompt Template

Editable in Settings, stored in `UserDefaults`, with a "Reset to Default" action. Supports `{{todo}}` (todo title) and `{{notes}}` (optional subtitle/note; line omitted when empty).

```text
Handle this todo item: {{todo}}
{{notes}}

First, gather relevant context from whatever surfaces and tools you have available in this environment (such as email/Gmail, OpenTrawl, calendar, notes, local project files, or web search).

Surface the key facts and options clearly. Never send external messages, emails, bookings, payments, or take irreversible external actions unless explicitly authorized — stop and ask me instead.
```

At dispatch time, Errand renders `{{todo}}` / `{{notes}}` and appends the `[Errand status updates]` block from §3.3.

---

## 5. Screens, Visual Language & SwiftUI Motion

### 5.1 Visual System (Matched to Reference Video)

- **Canvas:** Pure black (`#000000`) background, dark mode first (respects Dynamic Type; dark appearance default).
- **Card container:** Single elevated dark rounded card (`#141416`, `22 pt` corner radius, `16 pt` horizontal screen inset) grouping all todos with `0.5 pt` `#262629` inset hairlines between rows.
- **Header:** Bold `"To do"` title (`32 pt` bold) + inline circular/capsule count badge (`#262629` fill, `#9A9AA2` text) displaying the count of **unfinished** items (`idle`, `working`, `needsYou`, `failed`), animated with `.contentTransition(.numericText(countsDown: true))`. Top bar holds a subtle project pill (showing connected project name, tap to switch) and a circular `...` Settings button.
- **Four Row States (leading `22 pt` indicator + two-line content):**
  - **Idle:** `1.5 pt` hollow circle (`#4A4A4F`). White title (`16 pt`), optional muted note (`13 pt`, `#7A7A82`). Tapping the circle toggles manual completion so Errand still works as a plain todo list.
  - **Working:** `22 pt` dark ring (`#2C2C30`) with a centered `5 pt` white dot and a rotating white `90°` arc (`TimelineView` / continuous linear `1.1s` rotation). Muted live subtitle cross-fading via `.contentTransition(.opacity)`.
  - **Done:** Solid white `22 pt` circle with black checkmark (`.transition(.scale.combined(with: .opacity))` + spring pop). Two-tone subtitle: **semibold white `label`** + regular gray ` · detail`.
  - **Needs you:** `1.5 pt` amber ring (`#F59E0B`) with centered `6 pt` amber dot. Amber two-tone subtitle: **semibold `Needs you`** + regular ` · detail` (`#F59E0B`).
  - **Failed / Stopped:** Muted red ring with `!` icon + short error subtitle; swipe right again to retry.

### 5.2 "Pull to Agent" Swipe Interaction in SwiftUI

From frame-by-frame inspection of the reference video: dragging right from anywhere on a row slides the row content right while revealing an edge-attached **solid white full-height panel** clipped cleanly to the card's rounded corners, containing a black dot-in-circle agent glyph stacked above `"Agent"`. Crossing the trigger threshold and releasing snaps the row back and immediately starts the agent (a **pull-and-release** trigger, not a reveal-then-tap button).

**Why a custom row gesture instead of `.swipeActions` / `.swipeActionsContainer()`:**
System `.swipeActions` renders tinted iOS action tiles and requires a ~60% screen-width pull for `allowsFullSwipe`, preventing the crisp white edge-attached panel and short pull threshold seen in the video.

**SwiftUI implementation (`SwipeableTodoRow`):**
- Place rows inside a `ScrollView` + `VStack(spacing: 0)` inside the clipped rounded card (`.clipShape(RoundedRectangle(cornerRadius: 22, style: .continuous))`).
- Attach a direction-locked `UIGestureRecognizerRepresentable` wrapping `UIPanGestureRecognizer` whose delegate `gestureRecognizerShouldBegin(_:)` requires `velocity.x > 0 && abs(velocity.x) > abs(velocity.y) * 1.4`. Vertical drags never begin the row recognizer and go straight to `ScrollView` with native physics.
- **Drag curve:**
  - Leading drag (`dx > 0`, enabled when state is `.idle`, `.needsYou`, or `.failed`): `offset = dx <= 96 ? dx : 96 + (dx - 96) * 0.28` (rubber-band resistance past the `88 pt` arm threshold).
  - White panel width tracks `max(0, offset)` directly on the leading edge behind the shifted row, fading icon + `"Agent"` opacity from `0 → 1` over `36...72 pt`.
  - **Haptics:** `.sensoryFeedback(.impact(flexibility: .solid, intensity: 0.7), trigger: isArmed)` fires once when `offset` crosses `88 pt` (and a lighter tick if pulled back under).
  - **Release:** If `isArmed`, immediately trigger `dispatchToAgent(todo)` and spring back with `.spring(response: 0.34, dampingFraction: 0.82)`.
  - **Completion haptic:** `.sensoryFeedback(.success, trigger: completedCount)` on foreground transitions to `.done`; `.sensoryFeedback(.warning, trigger: needsYouCount)` on transitions to `.needsYou`.
- **Trailing action / Context menu:** Standard `.contextMenu` on each row for *Open Thread*, *Retry*, *Stop Agent*, *Mark Done / Reopen*, and *Delete* (keeping the horizontal gesture 100% dedicated to Pull to Agent with zero accidental deletes).

### 5.3 Screens (3 Total)

1. **Todo List (`TodoListView`):** Root screen matching the visual design above, plus a minimal docked bottom quick-add bar (`TextField("New to do…")` with optional second-line note field and Return/Add button). If not yet paired, shows a clean inline "Connect to T3 Code" banner/sheet trigger while still letting the user jot down todos locally.
2. **Task Detail Sheet (`TodoDetailSheet`):** Presented on row tap (`.sheet` with `.presentationDetents([.medium, .large])`). Shows:
   - Editable title/note (if idle) or read-only title + live status pill (if linked).
   - Compact conversation feed (user & assistant messages from the subscribed thread projection, Markdown rendered via SwiftUI `Text(LocalizedStringKey)` / `AttributedString`).
   - If `pendingRuntimeRequest` is active: inline answer card (option buttons / free-text input for `user_input`, or Allow/Decline for approvals).
   - Bottom reply bar (dispatches `message.dispatch` with `outputSchema`, returning row to `.working`) + Stop button while running + Mark Done / Reopen toggle.
3. **Settings & Connection Sheet (`SettingsSheet`):** Opened from the `...` button.
   - **T3 Server:** Connection status dot, server label, "Scan Pairing QR" (`VisionKit` `DataScannerViewController` for `.qr` barcodes), "Connect Manually" (Server URL + pairing code or bearer token), "Disconnect".
   - **Project:** Picker populated from `GET /api/projects`.
   - **Agent Defaults:** Runtime Mode picker (`auto`, `full-access`, `approval-required`, defaulting to `auto`). Model selection always follows the target project's default configured in T3 Code (with `server.getConfig` fallback if unset).
   - **Prompt Template:** Multiline editor with `{{todo}}` / `{{notes}}` hint and "Reset to Default".

### 5.4 SwiftUI & iOS 27.2 Implementation Notes

- Use `@Observable` `@MainActor` model classes (`TodoStore`, `T3ConnectionManager`) — no `ObservableObject` / `@Published`.
- **iOS 27 `@State` macro rule:** Never assign an initial value on a `@State` declaration if an `init` also assigns to it (causes compile errors / ignored values under SDK 27's `@State` macro).
- **File layout (flat and boring):**
  - `App/ErrandApp.swift`
  - `Models/TodoItem.swift`, `Models/AgentStatus.swift`, `Models/AppSettings.swift`
  - `Networking/T3AuthClient.swift`, `Networking/T3RPCClient.swift`, `Networking/T3Models.swift`, `Networking/KeychainStore.swift`
  - `State/TodoStore.swift`, `State/ThreadStateReducer.swift`
  - `Views/TodoListView.swift`, `Views/SwipeableTodoRow.swift`, `Views/StatusIndicatorView.swift`, `Views/TodoDetailSheet.swift`, `Views/SettingsSheet.swift`, `Views/QRScannerSheet.swift`

---

## 6. Deliberately Out of Scope (v1)

- **No push notifications, Live Activities, relay servers, or webhooks** (requires a hosted backend and paid Apple Developer account; WebSocket streaming while open + instant catch-up on foreground covers the real workflow).
- **No T3 Connect cloud sign-in** (stock direct LAN / Tailscale / pairing token works for any T3 user).
- **No DPoP automatic token renewal** (30-day Bearer token or manually issued long-lived token keeps auth small; clean v2 upgrade).
- **No cross-device sync of unstarted todos** (linked threads already persist on the T3 server).
- **No IDE features** (code diffs, git worktrees, terminal, file browser, multi-project tabs — users open T3 Code itself for deep sessions).

---

## 7. End-to-End Acceptance Test (Human Path)

Implementers must run this acceptance test against a **real stock T3 Code server** and a **throwaway scratch project** (never a real personal project) before calling the app done, then delete the scratch project, threads, and test session.

### Setup
1. Create a temporary directory (e.g. `/tmp/errand-e2e-scratch`) containing one fixture file `dinner-options.txt` with invented content (`Trattoria Verde — Sat 7:30 PM, table for 6`).
2. Register it with `t3 project add /tmp/errand-e2e-scratch --title "errand-e2e-scratch"`.
3. Mint a least-privilege pairing token: `t3 auth pairing create --scope orchestration:read --scope orchestration:operate --ttl 5m --base-url http://<host>:3773`.
4. Launch Errand in the iOS Simulator (on a Mac with spare memory; never leave simulators booted after verification).

### Steps & Assertions
1. **Pair & select project:** Paste or scan the `/pair#token=...` URL in Settings → verify `/.well-known/t3/environment` succeeds, token exchanges at `/oauth/token`, status shows Connected, and `"errand-e2e-scratch"` appears and is selected in the Project picker.
2. **Add todos & verify scrolling:** Add 12 invented items (the first two drive real agents; 10 more verify scrollability):
   - `"Check dinner options in dinner-options.txt"`
   - `"Ask me whether to book indoor or patio seating"`
   - Plus 10 ordinary invented items.
   - Assert header counter reads `12`, then swipe up and down across the list to verify smooth vertical scrolling without opening the `"Agent"` pull surface.
3. **Pull to Agent → Working → Done:**
   - Drag right on Row 1 past `88 pt` and release → assert white `"Agent"` panel expands cleanly, row springs back, leading icon becomes spinning dot-in-ring, and subtitle updates live from `t3_submit_output` (`working`).
   - Wait for completion → assert Row 1 transitions to solid white checkmark, two-tone bold label + detail (e.g. **Checked** `· Trattoria Verde · Sat 7:30 PM`), and header counter decrements `2 → 1`.
4. **Pull to Agent → Working → Needs you → Reply → Done:**
   - Drag right on Row 2 and release → assert Row 2 enters `working`, then transitions to amber ring + amber **`Needs you · ...`** subtitle while counter remains `1`.
   - Tap Row 2 → assert Detail sheet displays the agent's human-readable question.
   - Type `"Patio seating, please wrap up"` and send → assert Row 2 returns to `working`, then completes to `done` and counter decrements `1 → 0`.
5. **Cold-start persistence:** Force-quit and relaunch Errand → assert both linked rows immediately restore their persisted states, labels, and details from `GET /api/orchestration/threads/:threadId/bounded` / `subscribeThread`.
6. **Cleanup:** Delete test threads, run `t3 project remove <scratchProjectId> --force`, revoke the test session with `t3 auth session revoke <sessionId>`, and remove `/tmp/errand-e2e-scratch`.
