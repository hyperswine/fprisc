# FPRLive client initialization and the first visible frame

Date: 21 December 2026. Kind: defect analysis and proposed solution, against
FP-RISC `c1d20df5`.

Related: [typed client state](archive/2026-10-16-CLIENT-STATE-AND-GAPS.md),
[Live](archive/2026-09-20-LIVE.md), and the
[unified MVU migration](2026-12-17-MVU-MIGRATION.md).

## 1. Observed issue

In November, opening Inventory on a browser with a remembered device briefly
displayed the sign-in screen. After the browser restored its device token,
the application displayed the signed-in view. The same ordering can affect
remembered navigation, drafts and preferences that determine the initial view.

The sequence in Inventory was:

1. The server created a session with an empty user and projected its view.
2. The browser restored the device token from local storage through the
   storage hook and the declared client field.
3. `Live.SyncClientState` delivered `ClientState` with the restored value.
4. Inventory validated the remembered device and rendered the signed-in view.

The initial empty user was ambiguous. It represented both an anonymous
visitor and a session whose browser state had yet to arrive. The first
render treated both cases as unsigned and showed the login form.

Inventory's application-level fix (`hyperswine/inventory`, commit `cba3771`)
introduced `clientReady` in the session and projection. The view withholds
the login form until the first client-state message has been processed.
Recognized tokens open the application and absent or invalid tokens open
sign-in. Sign-out keeps readiness true. The original change was tested and
deployed in November. The current standalone Inventory source still
contains the gate. The bundled [Inventory example](../examples/inventory.fpr)
still renders its login view directly when unsigned, providing a concrete
candidate for a framework regression test.

## 2. Framework cause

The current [Live driver](../std/live.fpr) has two initial render paths.
`Preview` applies `Joined` and, for routed applications, the initial route
to a temporary model and projects the first HTTP document. `Join` applies
the session events to the live model and sends `Welcome` with its projection.
Only after `Welcome` does it send the `syncFrame` describing how the page
should mirror its client state.

[Live's browser runtime](../std/livejs.fpr) starts periodic mirroring on
receipt of that frame and flushes changed state before sending application
messages. [Browser storage](../std/browser.fpr) restores stored data into a
declared input. The subscription is designed for continuing client-state
synchronization. Its contract explicitly provides no render barrier.

The server can render HTML before the browser has executed any script.
Consequently, moving the periodic mirror earlier or reducing its interval
cannot guarantee a correct first visible frame for decisions that require
browser-only state. The application-specific `clientReady` flag compensates
for this missing lifecycle phase.

## 3. Proposed solution

Add an opt-in client initialization policy to the Live driver options.
Applications which depend on restored state declare the typed startup
snapshot and an initialization view. The driver owns the readiness state
for each session and the transition to the application view. The existing
client-state codec and application update turn should process the snapshot.

The policy belongs alongside `Live.projected`, `Live.routed` and the other
Live driver configuration helpers in the unified MVU architecture. The
pure `std/mvu` core already provides event processing and replay and can
continue to serve those roles. Browser initialization, transport ordering
and rendering are responsibilities of the Live surface driver.

Suggested configuration shape, illustrative only:

```text
Live options
    client initialization: immediate | await initial client state
    initial client state: typed message template and required restoration
                          sources
    initialization view: loading content, with typed client declarations
    initialization failure view: recoverable error and retry
```

The exact FP-RISC API is open. Prefer a composable options helper, for
example `Live.withClientInit`, using the existing typed state declaration
and `SyncClientState` template. For Inventory the first typed `ClientState`
turn can resolve remembered-device authentication directly. Apps that
need an asynchronous lookup or challenge must be able to resolve the
initialization explicitly after its result has been processed. The ordinary
rendering and periodic subscription then continue through the existing driver.

### 3.1. Initialization contract

For an opted-in session:

1. The initial HTTP document and first WebSocket frame render the
   initialization view. Include the client-state declarations and boot hooks
   needed for restoration in that view, including fields otherwise declared
   by the application's normal view. The browser can restore state before
   displaying any state-dependent content.
2. Establish the connection and complete the declared browser restoration
   sources. Each source must report completion even when its stored value
   is missing. An asynchronous source must finish before the snapshot is
   taken. Storage refusal has an explicit outcome which the application can
   interpret as absent state or an initialization error.
3. Send one typed startup snapshot immediately, regardless of whether its
   values differ from the defaults. This is an explicit initialization
   handshake with the active session. Subsequent mirror traffic retains its
   ordinary change detection and interval.
4. The server decodes the snapshot using the existing message codec and
   processes it through the session's update turn. Once initialization has
   resolved and the resulting model is ready for publication, the register
   permits the first application projection to reach the writer. A decode
   refusal, failed turn or pending asynchronous authentication keeps the
   normal view gated.
5. Publish that projection and enable application interaction. Resume regular
   Live mirroring, route updates and incremental frames. Further client-state
   messages do not re-enter initialization.

Both rendering paths obey the policy. Pending broadcasts must not publish
normal projections before readiness. The initial snapshot and its
completion are associated with the current session/connection generation,
so a duplicate delivery or stale completion cannot release another session.
A reconnect that creates a new server session initializes again. A bounded
wait leads to a recoverable failure view with retry if the browser or server
cannot complete the handshake. The wait bound should be configurable and
documented once the API is implemented.

### 3.2. Application responsibility and compatibility

The driver only establishes that the declared restoration and application
initialization have completed. Authentication and authorization remain in the
application. Restored values are untrusted client input and must satisfy
the same validation and authorization as other messages. Authenticated
content and controls gated by initialization must be absent from the raw
HTTP response, initial serialized frame and early socket patches. Server
actions and custom HTTP readers still enforce their own authorization.

For Inventory, the ordinary view can select login or the signed-in
application after the remembered device has been checked. The application
can remove the duplicated `clientReady` state, projection field and view
branch. A resolved anonymous visitor may sign in normally. Logout clears
the remembered token and publishes the anonymous view while initialization
remains complete.

Existing applications retain immediate server rendering by default. Public
routed pages, links, HTTP status selection and script-free documents continue
to work as they do today when the initialization policy is immediate.
Applications opting in must supply a useful initialization document (and
script-free guidance) because browser-only state cannot be resolved by a
script-free HTTP GET. A route whose content and HTTP status are known from
the request can continue to use immediate rendering. Any status decision
depending on browser-only state takes effect in the live view after
initialization, since the HTTP response has already been sent.

## 4. Implementation and acceptance

1. Define the opt-in driver policy and browser restoration completion
   contract. Reuse the typed client schema, message codec and existing
   storage capability. Keep the driver options and initialization lifecycle
   available to routed and projected Live applications through `Mvu.run`.
2. Extend the preview, register, reader and writer paths to implement the
   handshake and gate publication and early application input. Keep the
   startup state per session, with bounded failure and reconnect behaviour.
3. Add framework regression coverage using
   [`tests/check_client_state.cjs`](../tests/check_client_state.cjs),
   [`tests/check_live_dom.cjs`](../tests/check_live_dom.cjs) and a focused
   browser fixture. Migrate the bundled Inventory example and then validate
   the standalone Inventory app using the new driver policy.

Required browser and protocol checks:

| Scenario | Required result |
|---|---|
| Remembered valid device, deliberately delayed restoration | Every visible frame before resolution is the loading view, followed directly by the authenticated application. |
| Empty, expired or revoked remembered device | Initialization resolves to sign-in with no indefinite wait. |
| Initial state equals defaults, or local storage is refused | The handshake still terminates, using the documented absent-state or error policy. |
| Asynchronous authentication | Completion awaits the validated result, including rejection and failure paths. |
| Delayed or duplicate frames, reconnect, concurrent sessions | No stale completion, wrong-session state or premature application render. |
| Broadcast or user event during initialization | Normal projections stay gated, and application input is delivered only after initialization. |
| Malformed snapshot or stalled connection | The driver reaches a recoverable failure state within its bound. |
| Sign-out and a subsequent sign-in | Normal login UI and authentication work without repeating initialization. |
| Immediate rendering, including a routed page without scripts | Existing HTML, route status, Live frames and navigation retain their behaviour. |

Check the raw first HTTP response, its bootstrap data, received WebSocket
frames and actual browser DOM changes from navigation onward. A test that
only waits for the eventual correct page would pass the original bug.
Also verify that opting in adds no periodic polling beyond the existing
mirror, and the successful path uses a single initial snapshot/response
exchange after the connection and required source restoration. The proposal
is delivered when the Inventory startup regression passes without its
application-specific readiness flag and immediate-render applications pass
their existing Live regression suite.
