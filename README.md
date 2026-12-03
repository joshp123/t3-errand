# Errand

A minimal native iOS todo list that turns any task into a live **T3 Code** agent thread with a single right-swipe ("pull to agent").

<p align="center"><img src="docs/errand-demo.gif" width="300" alt="Pulling todos to agents: two finish as Booked and Canceled, one asks for input as Needs you"></p>

Pull a todo right to hand it off to an agent in your chosen T3 project. Watch live status updates stream straight into the row subtitle until the task resolves as **Done** (settling the thread in T3 Code) or **Needs you** (in amber, ready for a quick inline reply).

Everything talks directly to a stock T3 Code server (protocol v2) over Tailscale HTTPS or your local network — no relay server, webhook receiver, hosted backend, custom MCP server, or paid Apple Developer account required.

## How it works

1. **Pull right to delegate:** Dragging any todo right reveals a crisp `"Agent"` action and starts a thread in your target T3 project with an editable prompt template that tells the agent to gather context from your available surfaces (such as Gmail, OpenTrawl, calendar, notes, local files, or web search).
2. **Live state callbacks:** Errand attaches a small JSON Schema to each turn so the agent can call T3 Code's built-in `t3_submit_output` tool both for short mid-turn progress updates (`Checking 4 places · 6 people`) and for final outcomes (`Booked · Sat 7:30 PM · table for 6` or `Needs you · photo + signature`).
3. **Aligned with T3 Code's in-tray:** Row state rests on T3's own thread projection — staying `working` across delegated subagents, showing snoozed threads muted as `Waiting · <date>`, surfacing pending questions/approvals inline, and settling the T3 thread automatically when a task reaches Done.

## Pairing with your T3 Code server

Errand requests only the minimum scopes it needs: `orchestration:read` and `orchestration:operate`.

### Recommended: HTTPS over Tailscale

Because iOS App Transport Security requires HTTPS for non-IP hostnames (including Tailscale MagicDNS), `t3 pair --tailscale` is the recommended path:

```bash
t3 pair --tailscale \
  --scope orchestration:read \
  --scope orchestration:operate \
  --label "Errand iOS"
```

Open **Settings** (`•••`) in Errand, tap **Scan `t3 pair` QR Code** (or paste the printed `/pair#token=...` URL), then pick your target T3 project.

### Local network (LAN)

On your home Wi-Fi, you can pair directly using a LAN IP or `.local` hostname (`NSAllowsLocalNetworking` is enabled):

```bash
t3 pair \
  --scope orchestration:read \
  --scope orchestration:operate \
  --label "Errand iOS"
```

### Long-lived bearer token (optional)

Pairing tokens exchange for a 30-day session. If you prefer a longer-lived token, issue one on your T3 host and enter it under **Settings → Manual server & token**:

```bash
t3 auth session issue \
  --scope orchestration:read \
  --scope orchestration:operate \
  --ttl 365d \
  --label "Errand iOS" \
  --token-only
```

## Building & installing on your iPhone (free Apple ID works)

Errand uses zero third-party dependencies and requires no paid Apple Developer entitlements (no APNs, iCloud, or App Groups).

1. Clone this repository and open `Errand.xcodeproj` in Xcode. It is built and tested with Xcode 27.2; the deployment target is iOS 18.
2. Select the **Errand** target → **Signing & Capabilities**:
   - Choose your personal Apple ID under **Team**.
   - Change **Bundle Identifier** from `dev.errand.ios` to something unique (for example `com.yourname.errand`).
3. Plug in your iPhone, select it as the run destination, and press **⌘R**.
4. On your iPhone, trust your developer certificate under **Settings → General → VPN & Device Management** (required once for free personal signing).

With a free Apple ID, the installed app expires after 7 days; rebuild from Xcode to renew it.

## Running tests

Core networking and reducer unit tests (pure Swift, zero dependencies):

```bash
cd ErrandCore && swift test
```

See [DESIGN.md](DESIGN.md) for the full protocol specification, state-reducer precedence, and end-to-end human-path acceptance test against a live T3 server.

## License

MIT — see [LICENSE](LICENSE).
