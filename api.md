# IPL Platform — API Contracts

RESTful, read-only HTTP API powering three surfaces: **Matches/Results**, **Points Table**, and **Teams & Squad**.

This contract is **self-contained and independent of the storage layer**. Field names, shapes, and semantics defined here are the public interface; the database in [`schema.sql`](./schema.sql) is one valid implementation and may change without changing this contract. Where the two use the same names it is for readability, not coupling.

**Design stance:** resources (nouns) over actions, stable integer IDs, consistent envelopes, UTC timestamps, cursor pagination, server-side validation, and additive/backward-compatible evolution. The current surface is **read-only (`GET`)**; the write surface (`POST`/`PATCH`/`PUT`/`DELETE`) is specified as non-normative in [Appendix A](#appendix-a--future-write-surface-non-normative) to show the model extends without breaking changes.

---

## 1. Resource model

| Resource | Collection | Item |
|---|---|---|
| Season | `/v1/seasons` | `/v1/seasons/{seasonId}` |
| Match | `/v1/seasons/{seasonId}/matches` (scoped list) | `/v1/matches/{matchId}` (global item) |
| Standings | `/v1/seasons/{seasonId}/standings` | — (singleton per season) |
| Team (in season) | `/v1/seasons/{seasonId}/teams` | `/v1/seasons/{seasonId}/teams/{teamId}` |

Relationships are modelled by nesting under their parent (`/seasons/{id}/teams`). A `match` item is exposed at the top level because a match id is globally unique and is linked from many places (least-surprise, fewer round-trips).

---

## 2. Conventions

### 2.1 Versioning
All paths are prefixed with a major version: **`/v1`**. Breaking changes ship under a new prefix (`/v2`); within a major version, only additive changes are made (new fields, new endpoints, new optional params). Clients must ignore unknown response fields.

### 2.2 Transport security
**HTTPS only** (TLS 1.2+). Plain-HTTP requests are refused/redirected. Responses set `Strict-Transport-Security`.

### 2.3 Media type
Requests and responses are JSON. Responses set `Content-Type: application/json; charset=utf-8`. If a client sends an `Accept` header that excludes JSON, the server returns `406 Not Acceptable`.

### 2.4 Identifiers
Resources are addressed by **stable, immutable integer IDs**, never by mutable names. IDs are 64-bit, serialized as JSON numbers.

### 2.5 Date & time
All timestamps are **ISO 8601 in UTC** with a `Z` suffix, e.g. `2024-03-22T14:00:00Z`. (Storage is timezone-aware; the API always serializes UTC. A 19:30 IST start is returned as `14:00:00Z`.) Calendar-only values use `YYYY-MM-DD`.

### 2.6 Field naming
`snake_case` keys, consistently, across every endpoint. Field names are a **contract decision**, not a reflection of column names.

### 2.7 Standard response envelope
Every success response uses one envelope:

```json
{
  "data": {},
  "meta": { "request_id": "3f9a1b2c-7d4e-4a1f-9c2b-8e5f6a7b8c9d" },
  "links": { "self": "/v1/..." }
}
```

- `data` — the resource (object) or list (array).
- `meta` — always carries `request_id`; carries `pagination` for cursor-paginated collections.
- `links` — always carries `self`; carries `next` when more pages exist.

To stay concise, the per-endpoint examples below show the **`data` payload**; assume every response is wrapped in this envelope. A full wrapped example is shown in §3.2.

### 2.8 Request & correlation IDs
Clients may send `X-Request-Id` (or `X-Correlation-Id`); if absent, the server generates one. It is echoed in the `X-Request-Id` response header and in `meta.request_id` (and `error.request_id`), so any response can be traced to exactly one server-side log record.

### 2.9 Pagination — cursor-based
List endpoints that can grow large (currently `…/matches`) use **opaque cursor pagination**, which is stable under inserts and scales to deep pages (unlike offset).

Request params:

| Param | Type | Default | Constraints |
|---|---|---|---|
| `limit` | integer | `20` | `1`–`100` |
| `cursor` | string | — | Opaque token from a prior response. |

For the **first** page, send `limit` (+ any filters/sort). For **subsequent** pages, send only `cursor` (the original filters and sort are encoded in it) and optionally `limit`. Cursors are opaque — do not build or parse them. An unrecognized/expired cursor returns `400 INVALID_CURSOR`.

Collections return pagination metadata and a `next` link:

```json
{
  "meta": {
    "request_id": "…",
    "pagination": { "limit": 20, "has_more": true, "next_cursor": "Y3Vyc29yOnsic2NoIjoiMjAyNC0wMy0yOFQxNDowMDowMFoiLCJpZCI6M30" }
  },
  "links": {
    "self": "/v1/seasons/1/matches?limit=20",
    "next": "/v1/seasons/1/matches?cursor=Y3Vyc29yOnsic2NoIjoiMjAyNC0wMy0yOFQxNDowMDowMFoiLCJpZCI6M30&limit=20"
  }
}
```

> Small, bounded collections (`/seasons`, `/standings`, `/teams` — at most a handful of rows) are returned unpaginated by design; adding pagination there would be needless ceremony. Total counts are intentionally omitted from cursor-paginated lists (counting large sets per request is costly); use `has_more`.

### 2.10 Filtering, sorting, searching
Done via **query parameters**, never path segments.

- **Filter:** one param per filterable field, e.g. `?status=completed&team_id=1`.
- **Sort:** `?sort=field` ascending, `?sort=-field` descending. Only documented sort fields are allowed; others return `400 UNSUPPORTED_SORT_FIELD`. When `cursor` is supplied, `sort` is taken from the cursor.
- **Search:** `?q=` free-text where supported (e.g. team/player name). Not required by the current tabs; reserved.

Unknown query parameters are rejected with `400 VALIDATION_ERROR` (fail-fast beats silently ignoring a typo).

### 2.11 Field selection (sparse responses)
Clients may request a subset of top-level fields with `?fields=` (comma-separated) to shrink payloads, e.g. `?fields=id,match_no,status,scores`. `id` is always included. An unknown field returns `400 UNSUPPORTED_FIELD`. (Top-level only; nested objects are returned whole or omitted.)

### 2.12 Caching & conditional requests
Read responses carry an `ETag` and a `Cache-Control` tuned to the resource (e.g. completed matches and final standings cache longer; `live` matches cache briefly). Clients may send `If-None-Match: <etag>`; an unchanged resource returns `304 Not Modified` with no body. This is a safe, idempotent optimization and reduces payload/bandwidth.

### 2.13 Rate limiting
Every response includes:

```
X-RateLimit-Limit: 600
X-RateLimit-Remaining: 597
X-RateLimit-Reset: 1711120800
```

`X-RateLimit-Reset` is a UTC epoch second. Exceeding the limit returns `429 Too Many Requests` with a `Retry-After` header (seconds) and a `RATE_LIMITED` error. Anonymous clients are limited by IP; clients presenting an API key (§4) get a higher quota attributed to the key.

### 2.14 HTTP status codes

| Code | Meaning (this API) |
|---|---|
| `200 OK` | Successful read. |
| `304 Not Modified` | `If-None-Match` matched; cached copy is current. |
| `400 Bad Request` | Malformed or invalid request (bad enum value, out-of-range `limit`, unknown param, bad cursor/sort/field). |
| `404 Not Found` | A path resource does not exist. |
| `406 Not Acceptable` | Client cannot accept `application/json`. |
| `422 Unprocessable Entity` | Well-formed but semantically invalid input. (Primarily for write bodies — see Appendix A.) |
| `429 Too Many Requests` | Rate limit exceeded. |
| `500 Internal Server Error` | Unexpected server fault. |
| `503 Service Unavailable` | Dependency down / shedding load. |

(`201`, `202`, `204`, `401`, `403`, `409` belong to the write surface — Appendix A.)

### 2.15 Error format
**One** envelope for every error:

```json
{
  "error": {
    "code": "VALIDATION_ERROR",
    "message": "One or more query parameters are invalid.",
    "details": [
      { "field": "status", "issue": "must be one of: upcoming, live, completed" },
      { "field": "limit", "issue": "must be between 1 and 100" }
    ],
    "request_id": "3f9a1b2c-7d4e-4a1f-9c2b-8e5f6a7b8c9d"
  }
}
```

- `code` — stable, machine-readable; clients branch on this, not on `message`.
- `message` — human-readable, safe summary. **Never** contains stack traces, SQL, internal identifiers, or echoed-back sensitive input (see §4).
- `details` — optional array of field-level problems for validation errors.
- `request_id` — ties the client error to the full server-side log entry.

**Error catalog (read surface):**

| `code` | HTTP | When |
|---|---|---|
| `VALIDATION_ERROR` | 400 | Invalid/unknown query param or value. |
| `INVALID_CURSOR` | 400 | `cursor` is malformed or expired. |
| `UNSUPPORTED_SORT_FIELD` | 400 | `sort` references a non-sortable field. |
| `UNSUPPORTED_FIELD` | 400 | `fields` references an unknown field. |
| `RESOURCE_NOT_FOUND` | 404 | Unknown season/match/team in the path. |
| `NOT_ACCEPTABLE` | 406 | `Accept` excludes JSON. |
| `RATE_LIMITED` | 429 | Quota exceeded. |
| `INTERNAL_ERROR` | 500 | Unhandled server error. |
| `SERVICE_UNAVAILABLE` | 503 | Upstream/dependency unavailable. |

All inputs (path params, query params, headers) are **validated server-side** before any work is done; the client is never trusted.

### 2.16 Enumerated values
- `match_status`: `upcoming` \| `live` \| `completed`
- `result_type`: `decided` \| `tie` \| `no_result`
- `stage`: `league` \| `qualifier_1` \| `eliminator` \| `qualifier_2` \| `final`
- `primary_role`: `batter` \| `bowler` \| `all_rounder` \| `wicket_keeper`

---

## 3. Endpoints

Six endpoints cover all three tabs plus the shared season selector. Each does **one** thing.

| # | Method & Path | Powers |
|---|---|---|
| 1 | `GET /v1/seasons` | Season selector (all tabs) |
| 2 | `GET /v1/seasons/{seasonId}/matches` | Matches/Results tab |
| 3 | `GET /v1/matches/{matchId}` | Match detail |
| 4 | `GET /v1/seasons/{seasonId}/standings` | Points Table tab |
| 5 | `GET /v1/seasons/{seasonId}/teams` | Teams tab (grid) |
| 6 | `GET /v1/seasons/{seasonId}/teams/{teamId}` | Team profile + squad |

---

### 3.1 `GET /v1/seasons`

List all seasons, newest first. Drives the season dropdown shared by every tab. Unpaginated (bounded set).

**`200 OK`** (`data`)
```json
[
  { "id": 1, "year": 2024, "name": "IPL 2024", "start_date": "2024-03-22", "end_date": "2024-05-26" }
]
```

---

### 3.2 `GET /v1/seasons/{seasonId}/matches`

Cursor-paginated list of matches in a season — the Matches/Results tab. Default order: `scheduled_at` ascending.

**Path params**

| Param | Type | Description |
|---|---|---|
| `seasonId` | integer | Season id. |

**Query params**

| Param | Type | Required | Default | Notes |
|---|---|---|---|---|
| `status` | enum | no | — | Filter by `match_status`. |
| `stage` | enum | no | — | Filter by `stage`. |
| `team_id` | integer | no | — | Matches where this team played (home **or** away). |
| `sort` | string | no | `scheduled_at` | `scheduled_at` or `-scheduled_at`. |
| `fields` | string | no | — | Sparse fieldset (§2.11). |
| `limit` | integer | no | `20` | `1`–`100`. |
| `cursor` | string | no | — | Opaque page token (§2.9). |

`result` and `scores` are `null` for non-completed matches; the `result.summary` margin string is **computed by the server** from the innings (not stored). This is the one example shown **fully wrapped**:

**`200 OK`**
```json
{
  "data": [
    {
      "id": 1,
      "match_no": 1,
      "scheduled_at": "2024-03-22T14:00:00Z",
      "status": "completed",
      "stage": "league",
      "venue": { "id": 1, "name": "MA Chidambaram Stadium", "city": "Chennai" },
      "teams": {
        "home": { "id": 1, "short_name": "CSK", "name": "Chennai Super Kings", "logo_url": null },
        "away": { "id": 2, "short_name": "MI",  "name": "Mumbai Indians",      "logo_url": null }
      },
      "result": { "result_type": "decided", "winner_id": 1, "summary": "Chennai Super Kings won by 22 runs" },
      "scores": [
        { "team_id": 1, "short_name": "CSK", "runs": 176, "wickets": 4, "overs": "20.0" },
        { "team_id": 2, "short_name": "MI",  "runs": 154, "wickets": 8, "overs": "20.0" }
      ]
    },
    {
      "id": 3,
      "match_no": 3,
      "scheduled_at": "2024-03-28T14:00:00Z",
      "status": "completed",
      "stage": "league",
      "venue": { "id": 2, "name": "Wankhede Stadium", "city": "Mumbai" },
      "teams": {
        "home": { "id": 2, "short_name": "MI", "name": "Mumbai Indians", "logo_url": null },
        "away": { "id": 4, "short_name": "GT", "name": "Gujarat Titans", "logo_url": null }
      },
      "result": { "result_type": "no_result", "winner_id": null, "summary": "No result (abandoned)" },
      "scores": []
    },
    {
      "id": 5,
      "match_no": 5,
      "scheduled_at": "2024-04-05T14:00:00Z",
      "status": "upcoming",
      "stage": "league",
      "venue": { "id": 4, "name": "Narendra Modi Stadium", "city": "Ahmedabad" },
      "teams": {
        "home": { "id": 4, "short_name": "GT",  "name": "Gujarat Titans",              "logo_url": null },
        "away": { "id": 3, "short_name": "RCB", "name": "Royal Challengers Bengaluru", "logo_url": null }
      },
      "result": null,
      "scores": null
    }
  ],
  "meta": {
    "request_id": "3f9a1b2c-7d4e-4a1f-9c2b-8e5f6a7b8c9d",
    "pagination": { "limit": 20, "has_more": false, "next_cursor": null }
  },
  "links": { "self": "/v1/seasons/1/matches?limit=20", "next": null }
}
```

**Errors:** `400` (invalid `status`/`stage`/`sort`/`fields`/`limit`/`cursor`, or unknown param), `404` (season not found).

---

### 3.3 `GET /v1/matches/{matchId}`

Full detail for one match. Top-level (globally unique id).

**Path params**

| Param | Type | Description |
|---|---|---|
| `matchId` | integer | Match id. |

**`200 OK`** (`data`)
```json
{
  "id": 2,
  "match_no": 2,
  "season": { "id": 1, "year": 2024, "name": "IPL 2024" },
  "scheduled_at": "2024-03-25T14:00:00Z",
  "status": "completed",
  "stage": "league",
  "venue": { "id": 3, "name": "M Chinnaswamy Stadium", "city": "Bengaluru" },
  "teams": {
    "home": { "id": 3, "short_name": "RCB", "name": "Royal Challengers Bengaluru", "logo_url": null },
    "away": { "id": 1, "short_name": "CSK", "name": "Chennai Super Kings",          "logo_url": null }
  },
  "toss": { "winner_id": 3, "decision": "bat" },
  "result": { "result_type": "decided", "winner_id": 3, "summary": "Royal Challengers Bengaluru won by 20 runs" },
  "player_of_match": null,
  "innings": [
    { "innings_no": 1, "batting_team_id": 3, "short_name": "RCB", "runs": 200, "wickets": 3,  "overs": "20.0", "all_out": false },
    { "innings_no": 2, "batting_team_id": 1, "short_name": "CSK", "runs": 180, "wickets": 10, "overs": "18.0", "all_out": true }
  ],
  "lineups": {
    "3": [
      { "player_id": 21, "full_name": "Faf du Plessis", "role": "playing_xi", "batting_order": 1, "primary_role": "batter", "is_overseas": true }
    ],
    "1": [
      { "player_id": 1, "full_name": "MS Dhoni",        "role": "playing_xi",    "batting_order": 5, "primary_role": "wicket_keeper", "is_overseas": false },
      { "player_id": 6, "full_name": "Matheesha Pathirana", "role": "impact_player", "batting_order": null, "primary_role": "bowler", "is_overseas": true }
    ]
  }
}
```

`lineups` is keyed by team id; each entry is that team's matchday squad (playing XI, impact player, bench) ordered by `batting_order`. `is_overseas` is **derived** server-side from the player's nationality (it is not stored). `lineups` is empty/omitted for matches whose XIs have not been announced.

**Errors:** `404` (match not found).

---

### 3.4 `GET /v1/seasons/{seasonId}/standings`

The Points Table for a season, already ranked. Reflects **league-stage, completed** matches only. Singleton resource (unpaginated).

**`200 OK`** (`data`) — ordered by `position` (points desc, then NRR desc).
```json
{
  "season": { "id": 1, "year": 2024, "name": "IPL 2024" },
  "standings": [
    { "position": 1, "team": { "id": 4, "short_name": "GT",  "name": "Gujarat Titans",              "logo_url": null }, "played": 2, "won": 1, "lost": 0, "tied": 0, "no_result": 1, "points": 3, "net_run_rate": 0.250 },
    { "position": 2, "team": { "id": 3, "short_name": "RCB", "name": "Royal Challengers Bengaluru", "logo_url": null }, "played": 2, "won": 1, "lost": 1, "tied": 0, "no_result": 0, "points": 2, "net_run_rate": 0.375 },
    { "position": 3, "team": { "id": 1, "short_name": "CSK", "name": "Chennai Super Kings",          "logo_url": null }, "played": 2, "won": 1, "lost": 1, "tied": 0, "no_result": 0, "points": 2, "net_run_rate": 0.050 },
    { "position": 4, "team": { "id": 2, "short_name": "MI",  "name": "Mumbai Indians",              "logo_url": null }, "played": 2, "won": 0, "lost": 1, "tied": 0, "no_result": 1, "points": 1, "net_run_rate": -1.100 }
  ]
}
```

> `tied` is included for completeness; `played = won + lost + tied + no_result` always holds.

**Errors:** `404` (season not found).

---

### 3.5 `GET /v1/seasons/{seasonId}/teams`

All teams in a season — the Teams tab grid. Includes the season captain so cards render without N extra calls (avoids a chatty API). Unpaginated.

**`200 OK`** (`data`)
```json
[
  { "id": 1, "name": "Chennai Super Kings",          "short_name": "CSK", "home_city": "Chennai",   "logo_url": null, "captain": { "id": 1, "full_name": "MS Dhoni" } },
  { "id": 3, "name": "Royal Challengers Bengaluru",  "short_name": "RCB", "home_city": "Bengaluru", "logo_url": null, "captain": { "id": 3, "full_name": "Faf du Plessis" } }
]
```

**Errors:** `404` (season not found).

---

### 3.6 `GET /v1/seasons/{seasonId}/teams/{teamId}`

One team's profile **for the given season**, with full squad. Captain and squad are season-scoped, so this is nested under a season.

**Path params**

| Param | Type | Description |
|---|---|---|
| `seasonId` | integer | Season id. |
| `teamId` | integer | Team id. |

**`200 OK`** (`data`)
```json
{
  "season": { "id": 1, "year": 2024, "name": "IPL 2024" },
  "team": {
    "id": 1,
    "name": "Chennai Super Kings",
    "short_name": "CSK",
    "home_city": "Chennai",
    "logo_url": null,
    "home_venue": { "id": 1, "name": "MA Chidambaram Stadium", "city": "Chennai" },
    "captain": { "id": 1, "full_name": "MS Dhoni", "primary_role": "wicket_keeper" }
  },
  "squad": [
    { "player_id": 1, "full_name": "MS Dhoni",        "primary_role": "wicket_keeper", "jersey_number": 7, "is_overseas": false, "nationality": "India" },
    { "player_id": 5, "full_name": "Ravindra Jadeja", "primary_role": "all_rounder",   "jersey_number": 8, "is_overseas": false, "nationality": "India" }
  ]
}
```

`is_overseas` is **derived** server-side as `nationality <> 'India'`; it is not a stored column.

**Errors:** `404` (season not found, team not found, or team did not participate in that season).

---

## 4. Security, logging & compliance

**Scope note.** This API exposes only **public IPL sports data — no PHI and no personal/sensitive data.** **HIPAA does not apply here.** The standards below nonetheless follow **HIPAA-aligned hygiene** (audit controls, transmission security, minimum-necessary, no sensitive data in logs/errors) so the same service could be operated under a regulated regime without rework — and because they are simply good practice.

**Transport & access**
- **TLS 1.2+ required** for all traffic (aligns with HIPAA §164.312(e) transmission security). HSTS enabled.
- Read endpoints are **intentionally public and unauthenticated** (this is public data; requiring auth would violate least-surprise). An optional API key (`Authorization: Bearer <key>` or `X-API-Key`) raises rate limits and attributes usage.
- Any future state-changing/admin surface (Appendix A) **requires** authentication and scoped authorization (least-privilege; aligns with §164.312(a) access control).
- Standard hardening headers (`Strict-Transport-Security`, `X-Content-Type-Options: nosniff`, etc.).

**Standardized error handling**
- Clients receive only the safe envelope of §2.15 — `code`, a generic `message`, optional field-level `details`, and a `request_id`.
- Errors **never** expose stack traces, SQL, internal hostnames/IDs, library versions, or echo back raw input that could carry sensitive data. Full diagnostic context lives **only** in server logs, keyed by `request_id`.

**Standardized logging & audit**
- **Structured JSON logs**, one event per request: `timestamp` (UTC), `request_id`, `method`, `route` (templated path), `status`, `latency_ms`, `client_id` (if keyed), truncated/observability-safe client info, and `error.code` on failures.
- **Never logged:** API keys, bearer tokens, `Idempotency-Key` values, `Authorization` headers, or full request/response bodies. A redaction allowlist governs what may be written; everything else is dropped. (Maps to HIPAA minimum-necessary, §164.502(b).)
- **Audit trail:** access and (future) mutation events are written to an append-only, tamper-evident store for security review (aligns with HIPAA audit controls, §164.312(b)). Retention follows the operating environment's policy (e.g. ≥6 years where a HIPAA-style regime applies).
- `request_id` is the correlation key across application logs, audit logs, and traces, so any client-visible error maps to exactly one server record.

**Statelessness**
- The API is **stateless**: no server-side session. Any pagination state is carried in the opaque `cursor`, and identity (when used) in the bearer token — so requests are independently routable and horizontally scalable.

---

## 5. OpenAPI / documentation

This contract is **OpenAPI 3.1-ready**: resources, parameters, enums, the envelope, and the error schema map directly to an `openapi.yaml` (the recommended machine-readable artifact, suitable for Swagger UI and client-codegen). A standalone spec file is **omitted here only to honor the assignment's exactly-three-files constraint**; this `api.md` is the human-readable source of truth and can be mechanically lifted into OpenAPI.

---

## Appendix A — Future write surface (non-normative)

Not part of the current read-only deliverable. Specified to show the model **extends without breaking changes** and to satisfy create/update, idempotency, async, and method-semantics principles when ingestion is added. All write endpoints **require** auth (OAuth2 client-credentials, scoped e.g. `matches:write`) and run only over TLS.

**Method semantics**
- `POST /v1/seasons/{seasonId}/matches` — create. `201 Created` + `Location: /v1/matches/{id}`. **Not** naturally idempotent → supports an **`Idempotency-Key`** header: the first call is processed and its result cached for a dedup window (e.g. 24h); identical retries return the same `201` and never create a duplicate (`409`/`422` on key reuse with a different body).
- `PUT /v1/matches/{matchId}` — full replace (**idempotent**).
- `PATCH /v1/matches/{matchId}` — partial update / state transition (e.g. `upcoming → live → completed`), validated against the allowed state machine; repeating the same patch is a no-op.
- `DELETE /v1/matches/{matchId}` — `204 No Content` (idempotent; deleting an absent resource still yields `204`/`404` consistently).

**Separate request models**
- **Create** and **update** use distinct schemas. `MatchCreate` requires the fields needed to bring a match into existence (`match_no`, `scheduled_at`, `home_team_id`, `away_team_id`, `stage?`) and **forbids** server-managed fields (`id`, timestamps, computed `summary`). `MatchUpdate` makes every field optional for partial change. Server-managed and derived values are never client-settable.

**Long-running / bulk**
- `POST /v1/seasons/{seasonId}/imports` (bulk fixture/score ingest) returns **`202 Accepted`** + `Location` of a job resource; `GET /v1/imports/{jobId}` reports `pending|processing|completed|failed`. Keeps the request fast and the operation observable.

**Write status codes:** `201` (created), `202` (accepted/async), `204` (deleted), `401` (unauthenticated), `403` (unauthorized), `409` (conflict / idempotency reuse), `422` (semantically invalid body) — all using the §2.15 error envelope.

---

## Appendix B — Implementation mapping (non-normative)

For reviewers only; **not part of the contract** and not guaranteed stable.

| Endpoint | Backing objects in `schema.sql` |
|---|---|
| `GET /v1/seasons` | `seasons` |
| `GET /v1/seasons/{id}/matches` | `matches` ⋈ `teams` ⋈ `venues` ⋈ `innings` |
| `GET /v1/matches/{id}` | `matches` ⋈ `teams` ⋈ `venues` ⋈ `innings` ⋈ `players` ⋈ `match_lineups` |
| `GET /v1/seasons/{id}/standings` | `season_standings` (view) ⋈ `teams` |
| `GET /v1/seasons/{id}/teams` | `team_seasons` ⋈ `teams` ⋈ `players` (captain) |
| `GET /v1/seasons/{id}/teams/{teamId}` | `team_seasons` ⋈ `teams` ⋈ `venues` ⋈ `squad_members` ⋈ `players` |

Derivation rules (NRR, points, league-only standings, all-out quota, result margin) are implemented in the schema/view, keeping the API layer thin.
