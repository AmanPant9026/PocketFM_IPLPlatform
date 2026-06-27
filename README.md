# IPL Platform Backend Spec

This repository is a specification, not a running server. It gives an AI coding agent everything needed to generate a working backend for three pages: Matches/Results, Points Table, and Teams & Squad. Read this file, then `schema.sql`, then `api.md`, and implement.

## Files

| File | Contents |
|------|----------|
| `schema.sql` | PostgreSQL DDL: enums, 9 tables, constraints, indexes, the `season_standings` view, and an `updated_at` trigger. Source of truth for data and all derivation logic. |
| `api.md` | REST contracts: conventions, six endpoints, one JSON example each. Source of truth for the HTTP surface. |
| `README.md` | This file: setup, the data model, normalization notes, the scheduling/points/NRR/squad algorithms, assumptions, and the definition of done. |

Where the schema and the API seem to differ, the schema wins on data meaning and `api.md` wins on response shape.

## Stack and setup

Target PostgreSQL 14 or newer (the schema uses identity columns, native enums, partial indexes, `FILTER` aggregates, and a windowed view). Build the server in either Python (FastAPI with asyncpg or psycopg, Pydantic, Uvicorn) or Go (Gin or net/http with pgx). Read `DATABASE_URL` from the environment, use a connection pool, parameterize every query, and select only the columns an endpoint returns.

```bash
# install PostgreSQL 14+ first (e.g. apt-get install postgresql, or brew install postgresql@16)
createdb ipl
psql -d ipl -f schema.sql
export DATABASE_URL="postgresql://localhost:5432/ipl"
# then generate and run the server, e.g. uvicorn app.main:app --reload
```

The schema has been run on PostgreSQL 16: it loads with no errors, the view reproduces the numbers in the Validation section, and every constraint rejects invalid rows. The `tools/` folder in this bundle has a `seed.sql` and a `validate.sh` that reproduce that check.

## Tables and relations

Nine tables plus one derived view. Every table has a surrogate `id` primary key.

| Table | Identifying key besides id | Foreign keys |
|-------|----------------------------|--------------|
| `seasons` | `year` | none |
| `venues` | `(name, city)` | none |
| `teams` | `name`, `short_name` | none |
| `players` | none | none |
| `team_seasons` | `(season_id, team_id)` | season, team, captain to players, home_venue to venues |
| `squad_members` | `(team_season_id, player_id)` | team_season, player |
| `matches` | `(season_id, match_no)` | season, venue, home_team, away_team, winner, toss_winner to teams, player_of_match to players |
| `innings` | `(match_id, innings_no)` | match, batting_team to teams |
| `match_lineups` | `(match_id, player_id)` | match, team, player |
| `season_standings` (view) | derived | reads matches and innings |

The two permanent identities are `teams` and `players`. Anything that changes between seasons hangs off `team_seasons` (the captain and home venue) and `squad_members` (the roster), never off `teams`. Scores live in `innings`, two rows per completed match. The points table is the `season_standings` view and is never stored.

Relationship summary: a season has many team_seasons and many matches; a team_season has many squad_members; a match has two innings and up to two matchday lineups. Three many-to-many relationships are resolved by join tables: teams to seasons through `team_seasons`, players to seasons through `squad_members`, and players to matches through `match_lineups`.

## Normalization

The schema is in third normal form, and in Boyce-Codd normal form except for one documented case below.

For each table, the only determinants are the primary key `id` and the listed alternate key, and every other column depends on the whole key and on nothing else. There are no partial dependencies (no attribute depends on part of a composite key) and no transitive dependencies (no non-key attribute depends on another non-key attribute). Two specific points are worth recording because they came out of the design review:

- `is_overseas` is not stored on `squad_members`. Overseas status depends on the player alone, not on the season membership, so storing it on the membership row would be a partial dependency. It is derived where needed as `nationality <> 'India'` from the `players` row.
- `venues.country` is the one BCNF exception. In reality a city determines its country, so `country` is transitively dependent on the key through `city`. It is kept on the row because venues are near-static reference data with no realistic update anomaly, and a separate country table would be over-normalization for this size. If strict BCNF is required, split into `venue(name, city)` and `city(country)`.

Lossless join: every relationship is a foreign key that points at the primary or candidate key of another table, so any join used to reconstruct a wider view joins on a key of one side. That is the standard condition for a lossless join, so no reconstruction produces spurious rows.

Dependency preserving: every functional dependency lives inside a single table. No dependency needs a join to check, so the design preserves all dependencies and each rule can be enforced locally by a key or a constraint.

## Algorithms

### Match scheduling

A season's league fixtures are a double round-robin: every pair of teams meets twice, once at each team's home venue. For N teams that is N(N-1) home-and-away pairings before any scheduling constraints are applied.

1. Read the participating teams for the season from `team_seasons`, with each team's `home_venue_id`.
2. For every ordered pair (home A, away B) with A not equal to B, create one match. The home team's `home_venue_id` is the default venue; it can be overridden for a neutral-venue game.
3. Sort the fixtures by date and assign `match_no` 1..M in order within the season. `(season_id, match_no)` is unique, so numbers never collide.
4. Set each match to `stage = 'league'`, `match_status = 'upcoming'`, with `scheduled_at` as the start time. `home_team_id` and `away_team_id` must differ (enforced by a check).
5. Playoffs are scheduled after the league phase from the final standings: ranks 1 and 2 play Qualifier 1, ranks 3 and 4 play the Eliminator, the Qualifier 1 loser plays the Eliminator winner in Qualifier 2, and the Qualifier 1 winner plays the Qualifier 2 winner in the Final. These rows carry the matching `stage` value and are left out of the points table.

Status lifecycle: a match begins `upcoming`, becomes `live` at start time, and becomes `completed` when the result is recorded, at which point `result_type` and (for a decided match) `winner_id` are set. The checks guarantee a completed match has a result and that any winner is one of the two sides.

### Points table

The points table is derived by the `season_standings` view, not stored. It counts only matches with `stage = 'league'` and `match_status = 'completed'`; playoffs and unfinished matches are ignored.

1. Expand each counted match into one row per participating team.
2. For a decided match the winner gets a win, the other side a loss. For a tie or a no-result both sides get that outcome.
3. Per team: `played` is the number of counted matches it appeared in (including no-results), and the points are `won * 2 + tied + no_result` (win 2, tie 1, no-result 1, loss 0).
4. Rank teams within the season by points descending, then net run rate descending. Teams level on both share a rank.

Stored versus derived: at roughly 70 to 90 matches per season the view recomputes in milliseconds, so a plain view is used. It is always consistent and never stale. If read volume grows, swap it for a materialized view refreshed when a match completes, or maintain a standings row incrementally. The API contract does not change in either case.

### Net run rate

Net run rate rewards scoring quickly and conceding slowly. For a team across a season:

```
NRR = runs_for / overs_for  -  runs_against / overs_against
```

where `runs_for` and `overs_for` are what the team scored and faced while batting, and `runs_against` and `overs_against` are what was scored against it and the overs it bowled.

1. Overs come from the integer ball count: `overs = balls / 6` as a true fraction (113 balls is 18.833 overs). Display uses the 18.5 cricket notation elsewhere, but the NRR math uses the fraction.
2. All-out rule: a side bowled out (wickets = 10) is charged its full quota, `overs_limit` (normally 20), no matter how many balls it actually faced. A team dismissed in 18 overs still counts as 20.
3. The bowling figures are the opponent's innings in the same match. The bowling side is not stored; it is the team not batting.
4. No-result matches are excluded from NRR. They still count toward played and points.
5. Round to three decimals.

Worked example from the sample data. CSK scored 176 in 20 overs and 180 all out (charged 20), so 356 runs in 40 overs, a rate of 8.90. It conceded 154 in 20 and 200 in 20, so 354 in 40, a rate of 8.85. NRR is 8.90 minus 8.85, which is +0.050.

### Squad assignment per match

There are two levels. The season squad in `squad_members` is the full roster a team registers for a season. The matchday squad in `match_lineups` is the subset named for one match: the playing XI, an optional impact player, and the bench.

To build a team's matchday squad for a match:

1. Start from that team's season squad for the match's season (join `squad_members` through `team_seasons`).
2. Pick eleven players as `playing_xi`, each with a `batting_order` from 1 to 11, optionally one `impact_player`, and leave the rest as `bench`.
3. Validate in the application layer, since SQL foreign keys cannot express these across tables: every chosen player is in that team's season squad; exactly eleven are in the XI; at most four overseas players are in the XI, where overseas is `nationality <> 'India'`; `batting_order` is unique within the XI. A player appears at most once per match, which the unique key on `(match_id, player_id)` enforces, and the team must be one of the match's two sides.

To read it back, load `match_lineups` for the match, group by team, order by `batting_order`, and derive overseas from nationality.

## API summary

Full contracts are in `api.md`. The six endpoints, all under `/v1`:

| Page | Method and path |
|------|-----------------|
| Season selector | `GET /v1/seasons` |
| Matches | `GET /v1/seasons/{seasonId}/matches` (cursor paginated; filters status, stage, team_id, sort, fields) |
| Match detail | `GET /v1/matches/{matchId}` (includes innings and per-match lineups) |
| Points Table | `GET /v1/seasons/{seasonId}/standings` |
| Teams | `GET /v1/seasons/{seasonId}/teams` |
| Team and squad | `GET /v1/seasons/{seasonId}/teams/{teamId}` |

Conventions the server must follow are in `api.md` section 2: HTTPS, `snake_case` JSON, UTC ISO 8601 timestamps, the `{ data, meta, links }` envelope, cursor pagination, field selection, one error envelope `{ error: { code, message, details, request_id } }`, rate-limit headers, and the status codes 200, 304, 400, 404, 406, 422, 429, 500, 503. All inputs are validated on the server. The security and logging rules, including the HIPAA-aligned handling for a no-PHI public dataset, are in section 4.

## Assumptions

The brief asks to make assumptions rather than ask. These are the ones made here.

1. PostgreSQL over MySQL, for native enums, partial indexes, and views.
2. Season is first-class. Squad and captain are scoped to `team_seasons` and `squad_members`, never to the permanent team row.
3. The points table is derived (`season_standings`), not stored. Scaling path: a materialized view or an incrementally maintained table if read volume demands it.
4. A player's role is intrinsic (`players.primary_role`), one role per player. Move it to `squad_members` only if a team must classify the same player differently across seasons.
5. `matches` references teams and season directly, not `team_seasons`. The stricter foreign key to `team_seasons` is treated as a data-quality concern instead.
6. A null `winner_id` means either not decided yet or no winner exists (tie or no-result). `match_status` plus `result_type` disambiguate, enforced by checks.
7. One captain per team per season. Mid-season changes would need a captaincy-history table; out of scope.
8. Ties are modelled (one point each) for completeness, though IPL usually settles them with a Super Over and records a decided result. A Super Over fits in `innings_no` 3 and 4 but is out of scope.
9. Timestamps are stored timezone-aware and served as UTC. The display date is derived.
10. Soft delete (`deleted_at`) on the mutable identities `teams` and `players`. Match facts are append-only.
11. Overseas status is derived from `nationality`, not stored.
12. The matchday squad is modelled in `match_lineups`. The three core pages need only the season squad; lineups support the match-detail page.
13. `ON DELETE CASCADE` only for true composition (`innings` to `matches`, `squad_members` to `team_seasons`, `match_lineups` to `matches`). Every other foreign key is `RESTRICT`, or `SET NULL` for the optional captain and venue.

## Validation

Loading the sample data in `tools/seed.sql` and querying `GET /v1/seasons/1/standings` must produce:

| Pos | Team | P | W | L | NR | Pts | NRR |
|-----|------|---|---|---|----|-----|-----|
| 1 | GT | 2 | 1 | 0 | 1 | 3 | +0.250 |
| 2 | RCB | 2 | 1 | 1 | 0 | 2 | +0.375 |
| 3 | CSK | 2 | 1 | 1 | 0 | 2 | +0.050 |
| 4 | MI | 2 | 0 | 1 | 1 | 1 | -1.100 |

This proves two things: RCB places above CSK on the NRR tiebreak at equal points, and CSK's all-out innings (180 in 108 balls) is charged the full 20 overs for NRR.

## Definition of done

1. `psql -d ipl -f schema.sql` runs with no errors on a clean PostgreSQL 14+ database.
2. All six endpoints exist at the paths in `api.md` and return the documented shapes and status codes.
3. `GET /v1/seasons/1/standings` on the sample data returns the table above, NRR to three decimals.
4. Overs display in cricket notation while NRR uses the balls/6 fraction.
5. No-result, upcoming, live, and non-league matches are excluded from the points table and from NRR.
6. Filtering and cursor pagination work and are validated; bad input returns 400 with the error envelope, unknown ids return 404.
7. Standings are read from the `season_standings` view, not recomputed in application code.
