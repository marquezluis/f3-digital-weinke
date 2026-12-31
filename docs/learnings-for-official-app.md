# Learnings for the Official App

For Moneyball's ground-up build. This is what Digital Weinke (DW) has to hand
over — access patterns, API quirks, auth lessons, Q workflow logic, field UX,
and answers to the wireframes' own open questions — not the codebase itself.
Everything here is drawn from working, tested code as of this demo-prep pass
(`feat/moneyball-wireframe-demo`), not speculation. The API notes below
were re-checked against the F3 API's code and OpenAPI spec on `main` (API
7.5.0) on 2026-12-31, not against live responses.

## API access patterns, by flow

Base URL `https://api.f3nation.com` (`F3_API_BASE_URL` override for staging).
Every call below goes through the signed-in PAX's own OAuth access token —
DW has never shipped a shared app-level API key.

| Flow | Endpoint(s) | Notes |
|---|---|---|
| **Sign in / identity** | OIDC discovery against the issuer, then `GET /v1/me/profile` | Today: `auth2.f3nation.com` (`/api/oauth/*`). Next: the new provider, issuer `https://auth.f3nation.com/api/auth` (`/oauth2/*` under it). See auth lessons. |
| **Browse AOs (signed out)** | `GET /v1/location` (paginated), `GET /v1/event` (paginated), `GET /v1/org` (paginated) | All three serve DW's public read tier with no Authorization header — the real precedent for "browse before account" (see open questions below). |
| **Schedule (a PAX's calendar)** | `GET /v1/event-instance/calendar-home-schedule?regionOrgId=…&userId=…&startDate=…&limit=…` | `regionOrgId` is required: omit it and the endpoint 400s, which silently looks like "nothing scheduled" unless the caller checks. `userId` is optional and only used for a caller with a session (for HC/Q status and `onlyUserEvents`); signed out, it is ignored and only public instances come back. |
| **HC (sign up)** | `POST /v1/attendance` `{eventInstanceId, userId, attendanceTypeIds: [1]}` | Self-signup needs only the user's own token — no editor role. |
| **Un-HC** | `DELETE /v1/attendance/event-instance/{id}/user/{id}` | Deletes the whole attendance record — if the PAX was Q, this drops the Q too. |
| **Take Q** | `POST /v1/attendance/take-q` `{eventInstanceId, userId}` | |
| **Drop Q (stay HC'd)** | `DELETE /v1/attendance/remove-q` with a JSON body, not query params | See quirk below — this one bit us. |
| **Who's HC'd/Q'd (preblast visibility)** | `GET /v1/attendance/event-instance/{id}?isPlanned=true` | Needs *some* authenticated caller, confirmed — not fully public. |
| **Preblast** | `POST /v1/event-instance` `{id, orgId, startDate, preblast, preblastRich, preblastTs, isActive}` | `orgId` must be the event's own **AO**-level org, never the region — sending the region reassigns the event to it. `preblastRich` (a minimal Slack rich_text block) is required too: the API's `hasPreblast` flag other consumers (Slackbot) trust is computed from `preblastRich IS NOT NULL`, not the plain-text column. |
| **Backblast + attendance publish** | `POST /v1/event-instance` (backblast text + counts), `POST /v1/attendance/actual` per PAX | Same AO-org-id rule as preblast. `attendanceTypeIds`: `1` = PAX, `2` = Q, `3` = Co-Q. The API now also has `POST /v1/event-instance/backblast`, which saves the fields, event type and the whole actual attendance list (`q`/`co_q`/`pax`) in one transaction. A new build should use that instead of DW's two-step write. |
| **Past Qs with no backblast posted** | `GET /v1/event-instance/past-qs?userId=…&regionOrgId=…&notPostedOnly=true` | Powers "which of my Q'd events still need a backblast." |
| **Self-service profile edit** | `PATCH /v1/me/profile` | Switched to this from an app-key `POST /v1/user` this pass — see auth lessons. |
| **Editable locations (admin)** | `GET /v1/location?onlyMine=true`, `POST /v1/location` | Server-side-enforced editor role, resolved from the bearer token. |

One structural note worth carrying over: **the event instance id is the
thread that ties everything together.** HC, take-Q, preblast, backblast, and
attendance all key off the same `eventInstanceId` — DW's own "I'm at the
flag" GPS check-in resolves that id once and then threads it through every
later step, so the PAX is never asked "which event is this for?" twice in
one session. Worth keeping as a first-class concept in a ground-up build,
not an afterthought.

## API quirks actually hit in production use

- **`/v1/org` sends `id`/`parentId` as numbers, and the type field is
  `orgType`, not `type`.** A `String?` cast crashed the region picker on
  every real fetch until caught against live staging data. Coerce
  defensively (`.toString()`) rather than assuming a JSON type contract
  holds.
- **`DELETE` routes without a path-template parameter (e.g. `remove-q`)
  read their input from the request body, not the query string.** A query
  string there fails the server's own input validation with a 400
  ("expected object, received undefined") before the handler even runs.
- **`/v1/org` searches with `searchTerm`, nothing else.** `name`/`search`/`q`
  are silently ignored (unknown query params are dropped), which is what DW
  hit. `searchTerm` matches org name or description. DW still fetches once
  and filters client-side, which also works offline.
- **List endpoints page with `pageIndex` (zero-based) and `pageSize` (max
  100).** A `pageSize` over 100 is a 400 validation error, not a truncated
  page, and `page` is not a parameter. Omitting both returns one default
  page of 10, not everything. `/v1/org` returns `total`; `/v1/location`
  and `/v1/event` return `totalCount`. DW's own walk sent `page=` and
  `pageSize=500` until 2026-12-31, so against the current API its first
  request failed and Browse fell back to cache. Walk pages and stop on the
  total, not on "the page I asked for came back."
- **Region/org ids need strict numeric types in write payloads**, not
  numeric-looking strings. Validate client-side before sending — a
  malformed id is a confusing server error otherwise, not a clear one.
- **`/v1/location` carries the region, not the AO** (the field is now
  named `regionId`, with `regionName`; older responses called it `orgId`). The AO's own
  identity (name, org id, for a logo lookup) only shows up by joining
  `/v1/event`'s `parents[].parentId` against `/v1/location` on
  `locationId` — `/v1/location` alone can't answer "what AO is this."

## Auth lessons

- **Public PKCE client, no client secret, ever.** A secret can't stay
  confidential once it ships in a compiled binary — DW's client
  (`digital-weinke`) is registered as public, Authorization Code + PKCE
  (S256), confirmed working end-to-end with no secret sent on either the
  `authorization_code` or `refresh_token` grant.
- **No API key in the binary either.** DW's compiled builds have never
  shipped a shared credential — every authenticated call uses the
  signed-in PAX's own token; signed-out reads use the API's public tier
  instead of a fallback key.
- **Take endpoints from OIDC discovery (`issuer:`), not a hardcoded
  path, wherever the OAuth library supports it.** DW's sign-in and
  token-refresh calls already do this. One spot didn't — the end-session
  (logout) call hardcoded `/api/oauth/authorize|token|logout` — and it's
  now discovery-first with the hardcoded paths as a last-resort fallback
  only. Worth building this pattern in from day one rather than retrofitting
  it.
- **Request `offline_access` explicitly once the issuing server goes
  strict OIDC.** A looser server may always include a refresh token; a
  strict one only issues one when the client scope says so — losing that
  scope silently breaks "stay signed in."
- **Moving providers means registering again, not a server-side
  migration.** The 2026-11-05 plan said auth3 would carry public clients
  over. That plan was replaced by the F3 auth epic (#2111 in
  F3-Nation/f3-nation): the new provider is a fresh Better Auth install at
  `auth.f3nation.com`, issuer `https://auth.f3nation.com/api/auth`, and it
  brings no clients or tokens with it. For DW that means: a nation admin
  registers it again as a public "stays signed in" client (expect a new
  client id), its redirect URI is also registered as a post-logout
  redirect URI (matched exactly), the build gets the new issuer and client
  id, and every user signs in once. Discovery handles an issuer with a
  path, so the code needs no endpoint changes; DW's last-resort logout
  fallback now picks `/oauth2/*` for the new issuer.
- **The API checks `iss` and `aud`, not a client allow-list.** A
  new-provider token works only once the client has API access on the
  provider and the API accepts the new issuer.
- **Never send `prompt=consent`.** The provider has no consent page.
  `prompt=login` is fine and is what forces the account chooser on a fresh
  sign-in.
- **Serialize token refreshes.** Refresh tokens rotate, and a second use of
  the same refresh token is treated as a replay that revokes the whole
  token family, so the user is silently signed out. Two API calls that both
  find the access token expired must share one refresh. DW now runs every
  refresh through one in-flight Future (`SingleFlight` in
  `lib/utils/single_flight.dart`), re-reads the stored refresh token inside
  it, and drops a refresh result that lands after sign-out. The
  Convergence plan lists the same mutex as an M0 requirement.
- **A token-refresh call needs its own timeout, independent of the rest
  of your HTTP client's defaults.** A stalled connection to the token
  endpoint with no timeout hangs that await forever with nothing to
  catch — DW hit this as a real bug: the Profile screen got stuck on an
  infinite spinner, with no way to even sign out, because the one
  refresh call that mattered had no timeout while every other network call
  in the same file did.
- **A 401 means different things depending on who's asking.** A 401 on a
  call authenticated with the signed-in user's own token is a genuinely
  dead session (revoked/expired refresh token) — worth re-prompting
  sign-in for. A 401 on anything else (a network blip, an app-level
  credential) is not the same signal and re-signing in won't fix it;
  conflating the two trains users to distrust the sign-in prompt.

## Q workflow business logic

- **The 50-minute template**: Disclaimer (1 min) → Warm-O-Rama (7 min, ~4
  exercises) → The Thang (32 min, ~8 exercises, bodyweight/coupon split
  by settings) → Mary (6 min, ~4 exercises) → COT (4 min). This maps
  directly onto RES-04's live runner.
- **Coupon mode** (No Coupons / Mixed 50-50 / Coupons Only) and
  **intensity** (Beginner / Intermediate / Advanced) are per-PAX settings
  that bias exercise selection, not per-event — a Q's own device decides
  what it generates, nothing server-side gates it.
- **Call styles per block** differ by phase (Warm-O-Rama vs The Thang vs
  Mary have different cadences/call conventions) — worth encoding as
  data per exercise/block type, not assumed uniform.
- **COT capture** (Count-O-Rama, Name-O-Rama, FNG naming, announcements,
  closing word) is a fixed checklist DW surfaces at the right moment in
  the live timer — treat it as a first-class phase, not an afterthought
  tacked onto "the end of the workout."
- **An event instance id, once known, should never be re-asked for.**
  Backblast auto-fill and publish both key off the same id the check-in
  flow resolved — see "API access patterns" above.

## Field UX lessons

- **5:30 AM, sweaty, often gloved hands.** Big tap targets, big glanceable
  timer digits, high-contrast dark theme as the default (not a light
  theme nobody asked for at that hour). A destructive/irreversible action
  (skipping straight to Mary, dropping Q) needs a confirmation dialog —
  not because users are careless, but because gloved/wet fingers
  mis-tap.
- **Permission priming needs to run on every app resume, not just once
  after backgrounding.** A cold launch used to skip priming entirely — a
  feature needing a permission later (GPS for a check-in suggestion, a
  notification) could hit an unresolved OS dialog mid-flow instead of
  having already asked at a calmer moment.
- **A silent Android regression nearly broke every release build.**
  Scheduled local notifications depend on a serialization step (Gson)
  that a general release-build config change can quietly break — it's
  the kind of thing that passes every manual smoke test on a debug build
  and only shows up as "nobody got their Saturday reminder." Cover it
  with an explicit test, not just manual spot-checks.
- **A write that must survive a screen going away.** A PAX taps "publish"
  and immediately navigates elsewhere — the real HC/Q/preblast/backblast
  write still has to complete and the UI update has to check `mounted`
  before touching state, but the write itself must never be silently
  dropped just because the screen isn't visible anymore by the time the
  network round-trip finishes.

## Answers to the wireframes' open questions

- **FNG-01's framing question ("should a new visitor browse before
  creating an account?")** — yes, and DW already proves it works: the
  map/AO browse reads through the API's public tier with no
  Authorization header at all, so a visitor can see real, live AOs
  before ever touching sign-in. No backend change needed to support
  this in a ground-up build; it's a client-side choice about which
  reads require a token.
- **FNG-06's open question (how to auto-approve an FNG into a region
  without a human in the loop)** — DW's "I'm at the flag" GPS check-in is
  a real, working signal for exactly this: a device physically present at
  a known AO's location at the time of a real scheduled event is strong
  evidence the person showing up is legitimate. It's not wired to any
  approval decision today (there's no approval endpoint to wire it to),
  but it's the kind of signal a ground-up build's region-approval flow
  could reasonably key off, rather than inventing one from scratch.
- **"Is a private Q plan field actually necessary, or can the client
  just keep it local?"** — DW's experience, for what it's worth: DW keeps
  its Weinke draft on the device (only the public preblast text goes to
  the API), and that has held up for a single Q on a single phone. What it
  can't do is what a server-side plan gives you: a Co-Q or Site Q seeing
  the plan, and picking it up on another device. The Convergence plan
  chose a private server-side `q_plan` for the M5 Q Planner, and DW's
  local draft is a fine stand-in until then, not an argument against it.
