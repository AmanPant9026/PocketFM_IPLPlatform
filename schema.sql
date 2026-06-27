-- =============================================================================
-- IPL Platform — RDBMS Schema (PostgreSQL 14+)
-- =============================================================================
-- Powers three product surfaces: Matches/Results, Points Table, Teams & Squad.
--
-- Design principles applied:
--   * One entity per table, surrogate PK on every table.
--   * Season is a first-class entity. Anything that changes year-to-year
--     (squad, captain, standings) is scoped to a season, never to the
--     permanent franchise row.
--   * Derived data is NOT stored. The points table (played/won/lost/NR/
--     points/NRR) is a VIEW computed from match facts. See season_standings.
--   * Match facts (matches, innings) are append-only history. Reference
--     entities (teams, players) use soft delete.
--   * Constraints encode the rules (a winner must be a participant, a
--     completed match must have a result, etc.) so bad data cannot land.
--   * Indexes target real access patterns, not individual columns.
--   * ON DELETE CASCADE is used ONLY for true composition (innings->match,
--     squad->team_season). Everything else is RESTRICT to avoid accidental
--     mass deletes.
--
-- Run order is dependency-safe: enums -> parent tables -> child tables ->
-- indexes -> trigger -> view.
-- =============================================================================


-- -----------------------------------------------------------------------------
-- 0. Enumerated types (low-cardinality, stable value sets)
-- -----------------------------------------------------------------------------
CREATE TYPE match_status AS ENUM ('upcoming', 'live', 'completed');

-- 'decided'    -> exactly one winner (includes Super Over results)
-- 'tie'        -> scores level and not resolved (1 point each) — rare in IPL
-- 'no_result'  -> abandoned/washed out (1 point each)
CREATE TYPE result_type AS ENUM ('decided', 'tie', 'no_result');

CREATE TYPE match_stage AS ENUM
    ('league', 'qualifier_1', 'eliminator', 'qualifier_2', 'final');

CREATE TYPE player_role AS ENUM
    ('batter', 'bowler', 'all_rounder', 'wicket_keeper');

CREATE TYPE toss_decision AS ENUM ('bat', 'bowl');

-- a player's status in a single match's matchday squad (IPL Impact Player era)
CREATE TYPE lineup_role AS ENUM ('playing_xi', 'impact_player', 'bench');


-- -----------------------------------------------------------------------------
-- 1. seasons — one IPL edition (e.g. IPL 2024)
-- -----------------------------------------------------------------------------
CREATE TABLE seasons (
    id          BIGINT       GENERATED ALWAYS AS IDENTITY,
    year        SMALLINT     NOT NULL,
    name        VARCHAR(100) NOT NULL,
    start_date  DATE,                       -- NULL = not yet announced
    end_date    DATE,
    created_at  TIMESTAMPTZ  NOT NULL DEFAULT now(),
    updated_at  TIMESTAMPTZ  NOT NULL DEFAULT now(),

    CONSTRAINT pk_seasons PRIMARY KEY (id),
    CONSTRAINT uq_seasons_year UNIQUE (year),
    CONSTRAINT chk_seasons_dates CHECK (end_date IS NULL OR start_date IS NULL OR end_date >= start_date)
);


-- -----------------------------------------------------------------------------
-- 2. venues — physical grounds
-- -----------------------------------------------------------------------------
CREATE TABLE venues (
    id         BIGINT GENERATED ALWAYS AS IDENTITY,
    name       VARCHAR(150) NOT NULL,
    city       VARCHAR(100) NOT NULL,
    country    VARCHAR(100) NOT NULL DEFAULT 'India',
    capacity   INTEGER,                     -- NULL = unknown
    created_at TIMESTAMPTZ  NOT NULL DEFAULT now(),
    updated_at TIMESTAMPTZ  NOT NULL DEFAULT now(),

    CONSTRAINT pk_venues PRIMARY KEY (id),
    CONSTRAINT uq_venues_name_city UNIQUE (name, city),
    CONSTRAINT chk_venues_capacity CHECK (capacity IS NULL OR capacity > 0)
);


-- -----------------------------------------------------------------------------
-- 3. teams — the permanent franchise identity (CSK, MI, ...)
--    Season-varying attributes (captain, squad) live elsewhere.
-- -----------------------------------------------------------------------------
CREATE TABLE teams (
    id           BIGINT GENERATED ALWAYS AS IDENTITY,
    name         VARCHAR(120) NOT NULL,
    short_name   VARCHAR(5)   NOT NULL,     -- 'CSK', 'MI'
    home_city    VARCHAR(100) NOT NULL,
    logo_url     TEXT,                      -- NULL = no asset uploaded yet
    founded_year SMALLINT,
    deleted_at   TIMESTAMPTZ,               -- soft delete; NULL = active
    created_at   TIMESTAMPTZ  NOT NULL DEFAULT now(),
    updated_at   TIMESTAMPTZ  NOT NULL DEFAULT now(),

    CONSTRAINT pk_teams PRIMARY KEY (id),
    CONSTRAINT uq_teams_name UNIQUE (name),
    CONSTRAINT uq_teams_short_name UNIQUE (short_name)
);


-- -----------------------------------------------------------------------------
-- 4. players — the permanent player identity
--    primary_role is modelled as an intrinsic player attribute (a player has
--    one role). See README "Assumptions" for the alternative (role per squad).
-- -----------------------------------------------------------------------------
CREATE TABLE players (
    id            BIGINT GENERATED ALWAYS AS IDENTITY,
    full_name     VARCHAR(150) NOT NULL,
    primary_role  player_role  NOT NULL,
    date_of_birth DATE,
    batting_style VARCHAR(60),              -- 'Right-hand bat'
    bowling_style VARCHAR(60),              -- 'Right-arm offbreak'
    nationality   VARCHAR(80),
    deleted_at    TIMESTAMPTZ,              -- soft delete
    created_at    TIMESTAMPTZ  NOT NULL DEFAULT now(),
    updated_at    TIMESTAMPTZ  NOT NULL DEFAULT now(),

    CONSTRAINT pk_players PRIMARY KEY (id)
);


-- -----------------------------------------------------------------------------
-- 5. team_seasons — a team's participation in ONE season.
--    This bridge is what makes captain (and optionally home venue)
--    season-scoped. It is also the parent of squad_members.
-- -----------------------------------------------------------------------------
CREATE TABLE team_seasons (
    id            BIGINT GENERATED ALWAYS AS IDENTITY,
    season_id     BIGINT NOT NULL,
    team_id       BIGINT NOT NULL,
    captain_id    BIGINT,                   -- NULL = TBD/unknown for this season
    home_venue_id BIGINT,                   -- season home ground (optional)
    created_at    TIMESTAMPTZ NOT NULL DEFAULT now(),
    updated_at    TIMESTAMPTZ NOT NULL DEFAULT now(),

    CONSTRAINT pk_team_seasons PRIMARY KEY (id),
    CONSTRAINT uq_team_seasons UNIQUE (season_id, team_id),
    CONSTRAINT fk_team_seasons_season
        FOREIGN KEY (season_id) REFERENCES seasons (id) ON DELETE RESTRICT,
    CONSTRAINT fk_team_seasons_team
        FOREIGN KEY (team_id) REFERENCES teams (id) ON DELETE RESTRICT,
    CONSTRAINT fk_team_seasons_captain
        FOREIGN KEY (captain_id) REFERENCES players (id) ON DELETE SET NULL,
    CONSTRAINT fk_team_seasons_venue
        FOREIGN KEY (home_venue_id) REFERENCES venues (id) ON DELETE SET NULL
);


-- -----------------------------------------------------------------------------
-- 6. squad_members — a player on a team's roster for one season.
--    Resolves the players <-> team_seasons many-to-many.
--    NOTE: overseas status is NOT stored here. It is a property of the player,
--    derived as (players.nationality <> 'India'). Storing it per membership
--    would be a partial dependency (it depends on player_id alone, not on the
--    whole key), so it is left to the players table.
-- -----------------------------------------------------------------------------
CREATE TABLE squad_members (
    id             BIGINT GENERATED ALWAYS AS IDENTITY,
    team_season_id BIGINT  NOT NULL,
    player_id      BIGINT  NOT NULL,
    jersey_number  SMALLINT,
    created_at     TIMESTAMPTZ NOT NULL DEFAULT now(),
    updated_at     TIMESTAMPTZ NOT NULL DEFAULT now(),

    CONSTRAINT pk_squad_members PRIMARY KEY (id),
    CONSTRAINT uq_squad_member UNIQUE (team_season_id, player_id),
    CONSTRAINT fk_squad_team_season
        FOREIGN KEY (team_season_id) REFERENCES team_seasons (id) ON DELETE CASCADE,
    CONSTRAINT fk_squad_player
        FOREIGN KEY (player_id) REFERENCES players (id) ON DELETE RESTRICT,
    CONSTRAINT chk_squad_jersey CHECK (jersey_number IS NULL OR jersey_number BETWEEN 0 AND 999)
);


-- -----------------------------------------------------------------------------
-- 7. matches — one scheduled/played fixture. Append-only history.
--    winner_id is NULL for non-completed matches AND for tie/no_result;
--    the two cases are disambiguated by match_status + result_type, so the
--    NULL is never ambiguous.
-- -----------------------------------------------------------------------------
CREATE TABLE matches (
    id                 BIGINT GENERATED ALWAYS AS IDENTITY,
    season_id          BIGINT       NOT NULL,
    match_no           SMALLINT     NOT NULL,    -- sequential within a season
    scheduled_at       TIMESTAMPTZ  NOT NULL,    -- start time (timezone-aware)
    venue_id           BIGINT,                   -- NULL = TBD
    home_team_id       BIGINT       NOT NULL,
    away_team_id       BIGINT       NOT NULL,
    stage              match_stage  NOT NULL DEFAULT 'league',
    match_status       match_status NOT NULL DEFAULT 'upcoming',
    result_type        result_type,              -- set iff completed
    winner_id          BIGINT,                   -- set iff result_type='decided'
    toss_winner_id     BIGINT,
    toss_decision      toss_decision,
    player_of_match_id BIGINT,
    created_at         TIMESTAMPTZ  NOT NULL DEFAULT now(),
    updated_at         TIMESTAMPTZ  NOT NULL DEFAULT now(),

    CONSTRAINT pk_matches PRIMARY KEY (id),
    CONSTRAINT uq_matches_season_no UNIQUE (season_id, match_no),

    CONSTRAINT fk_matches_season
        FOREIGN KEY (season_id) REFERENCES seasons (id) ON DELETE RESTRICT,
    CONSTRAINT fk_matches_venue
        FOREIGN KEY (venue_id) REFERENCES venues (id) ON DELETE RESTRICT,
    CONSTRAINT fk_matches_home_team
        FOREIGN KEY (home_team_id) REFERENCES teams (id) ON DELETE RESTRICT,
    CONSTRAINT fk_matches_away_team
        FOREIGN KEY (away_team_id) REFERENCES teams (id) ON DELETE RESTRICT,
    CONSTRAINT fk_matches_winner
        FOREIGN KEY (winner_id) REFERENCES teams (id) ON DELETE RESTRICT,
    CONSTRAINT fk_matches_toss_winner
        FOREIGN KEY (toss_winner_id) REFERENCES teams (id) ON DELETE RESTRICT,
    CONSTRAINT fk_matches_potm
        FOREIGN KEY (player_of_match_id) REFERENCES players (id) ON DELETE RESTRICT,

    -- the two sides must be different teams
    CONSTRAINT chk_matches_distinct_teams CHECK (home_team_id <> away_team_id),

    -- result_type is present exactly when the match is completed
    CONSTRAINT chk_matches_result_completed CHECK (
        (match_status = 'completed' AND result_type IS NOT NULL)
        OR (match_status <> 'completed' AND result_type IS NULL)
    ),

    -- decided => a winner; tie/no_result => no winner; pre-completion => no winner
    CONSTRAINT chk_matches_winner_consistency CHECK (
        (result_type = 'decided'  AND winner_id IS NOT NULL)
        OR (result_type IN ('tie', 'no_result') AND winner_id IS NULL)
        OR (result_type IS NULL AND winner_id IS NULL)
    ),

    -- a winner / toss winner must be one of the two participants
    CONSTRAINT chk_matches_winner_participant CHECK (
        winner_id IS NULL OR winner_id IN (home_team_id, away_team_id)
    ),
    CONSTRAINT chk_matches_toss_participant CHECK (
        toss_winner_id IS NULL OR toss_winner_id IN (home_team_id, away_team_id)
    )
);


-- -----------------------------------------------------------------------------
-- 8. innings — one batting innings of a match. Two per standard match.
--    Scores live here (not as columns on matches) so each team's line is a
--    row and NRR has runs + balls to work from.
--
--    `balls` is the count of LEGAL deliveries faced (integer). Overs are
--    derived for display as balls/6 (completed) and balls%6 (balls in the
--    current over) — overs are NEVER stored as a decimal, because cricket
--    "18.2 overs" is 18 overs + 2 balls, not the number 18.2, and decimals
--    cannot be summed correctly.
-- -----------------------------------------------------------------------------
CREATE TABLE innings (
    id              BIGINT GENERATED ALWAYS AS IDENTITY,
    match_id        BIGINT   NOT NULL,
    innings_no      SMALLINT NOT NULL,        -- 1 or 2 (3/4 reserved for Super Over)
    batting_team_id BIGINT   NOT NULL,
    runs            INTEGER  NOT NULL DEFAULT 0,
    wickets         SMALLINT NOT NULL DEFAULT 0,   -- 10 = all out -> full-quota NRR rule
    balls           INTEGER  NOT NULL DEFAULT 0,   -- legal deliveries faced
    overs_limit     SMALLINT NOT NULL DEFAULT 20,  -- quota (supports rain-reduced games)
    created_at      TIMESTAMPTZ NOT NULL DEFAULT now(),
    updated_at      TIMESTAMPTZ NOT NULL DEFAULT now(),

    CONSTRAINT pk_innings PRIMARY KEY (id),
    CONSTRAINT uq_innings_match_no UNIQUE (match_id, innings_no),
    CONSTRAINT fk_innings_match
        FOREIGN KEY (match_id) REFERENCES matches (id) ON DELETE CASCADE,
    CONSTRAINT fk_innings_batting_team
        FOREIGN KEY (batting_team_id) REFERENCES teams (id) ON DELETE RESTRICT,

    CONSTRAINT chk_innings_runs    CHECK (runs >= 0),
    CONSTRAINT chk_innings_wickets CHECK (wickets BETWEEN 0 AND 10),
    CONSTRAINT chk_innings_balls   CHECK (balls >= 0),
    CONSTRAINT chk_innings_limit   CHECK (overs_limit BETWEEN 1 AND 50),
    CONSTRAINT chk_innings_no      CHECK (innings_no BETWEEN 1 AND 4)
);


-- -----------------------------------------------------------------------------
-- 9. match_lineups — a team's matchday squad for ONE match: the playing XI,
--    the impact player, and the bench. Powers the per-match lineup on a match
--    page. The season-long roster lives in squad_members; this is the subset
--    actually named for a given match.
--
--    Key is (match_id, player_id): a player appears at most once in a match.
--    team_id is the side the player turns out for (one of the match's two
--    teams). A player must belong to that team's season squad — an inter-table
--    rule enforced in the application layer (documented in README), since SQL
--    FKs cannot express it directly.
-- -----------------------------------------------------------------------------
CREATE TABLE match_lineups (
    id            BIGINT GENERATED ALWAYS AS IDENTITY,
    match_id      BIGINT      NOT NULL,
    team_id       BIGINT      NOT NULL,
    player_id     BIGINT      NOT NULL,
    role          lineup_role NOT NULL DEFAULT 'playing_xi',
    batting_order SMALLINT,                  -- 1..11 for the XI; NULL otherwise
    created_at    TIMESTAMPTZ NOT NULL DEFAULT now(),
    updated_at    TIMESTAMPTZ NOT NULL DEFAULT now(),

    CONSTRAINT pk_match_lineups PRIMARY KEY (id),
    CONSTRAINT uq_match_lineup_player UNIQUE (match_id, player_id),
    CONSTRAINT fk_lineup_match
        FOREIGN KEY (match_id) REFERENCES matches (id) ON DELETE CASCADE,
    CONSTRAINT fk_lineup_team
        FOREIGN KEY (team_id) REFERENCES teams (id) ON DELETE RESTRICT,
    CONSTRAINT fk_lineup_player
        FOREIGN KEY (player_id) REFERENCES players (id) ON DELETE RESTRICT,
    CONSTRAINT chk_lineup_batting_order
        CHECK (batting_order IS NULL OR batting_order BETWEEN 1 AND 11)
);


-- =============================================================================
-- INDEXES — built for the documented access patterns (api.md), not per-column.
-- =============================================================================

-- Matches tab: "list matches in a season, optionally filtered by status,
-- ordered chronologically". Composite covers the filter + sort in one index.
CREATE INDEX idx_matches_season_status_time
    ON matches (season_id, match_status, scheduled_at);

-- "All matches for a team in a season" hits either side, so index both FKs.
CREATE INDEX idx_matches_home_team ON matches (home_team_id);
CREATE INDEX idx_matches_away_team ON matches (away_team_id);

-- Match page -> per-team lineup; reverse lookup of a player's appearances.
CREATE INDEX idx_lineups_match_team ON match_lineups (match_id, team_id);
CREATE INDEX idx_lineups_player     ON match_lineups (player_id);

-- Join/lookup support for FKs used by the standings view and detail endpoints.
CREATE INDEX idx_matches_venue   ON matches (venue_id);
CREATE INDEX idx_matches_winner  ON matches (winner_id);

-- Match detail -> innings, and the standings view's per-team aggregation.
CREATE INDEX idx_innings_batting_team ON innings (batting_team_id);
-- (match_id, innings_no) is already covered by uq_innings_match_no.

-- Squad lookups: by team_season (the squad endpoint) and reverse (player history).
CREATE INDEX idx_squad_player ON squad_members (player_id);
-- (team_season_id, player_id) is covered by uq_squad_member.

-- team_seasons joins.
CREATE INDEX idx_team_seasons_team    ON team_seasons (team_id);
CREATE INDEX idx_team_seasons_captain ON team_seasons (captain_id);

-- Active-row filters skip soft-deleted records cheaply.
CREATE INDEX idx_teams_active   ON teams (id)   WHERE deleted_at IS NULL;
CREATE INDEX idx_players_active ON players (id) WHERE deleted_at IS NULL;


-- =============================================================================
-- updated_at maintenance — single trigger function, attached to every table.
-- =============================================================================
CREATE OR REPLACE FUNCTION set_updated_at()
RETURNS TRIGGER AS $$
BEGIN
    NEW.updated_at = now();
    RETURN NEW;
END;
$$ LANGUAGE plpgsql;

CREATE TRIGGER trg_seasons_updated_at       BEFORE UPDATE ON seasons       FOR EACH ROW EXECUTE FUNCTION set_updated_at();
CREATE TRIGGER trg_venues_updated_at        BEFORE UPDATE ON venues        FOR EACH ROW EXECUTE FUNCTION set_updated_at();
CREATE TRIGGER trg_teams_updated_at         BEFORE UPDATE ON teams         FOR EACH ROW EXECUTE FUNCTION set_updated_at();
CREATE TRIGGER trg_players_updated_at       BEFORE UPDATE ON players       FOR EACH ROW EXECUTE FUNCTION set_updated_at();
CREATE TRIGGER trg_team_seasons_updated_at  BEFORE UPDATE ON team_seasons  FOR EACH ROW EXECUTE FUNCTION set_updated_at();
CREATE TRIGGER trg_squad_members_updated_at BEFORE UPDATE ON squad_members FOR EACH ROW EXECUTE FUNCTION set_updated_at();
CREATE TRIGGER trg_matches_updated_at       BEFORE UPDATE ON matches       FOR EACH ROW EXECUTE FUNCTION set_updated_at();
CREATE TRIGGER trg_innings_updated_at       BEFORE UPDATE ON innings       FOR EACH ROW EXECUTE FUNCTION set_updated_at();
CREATE TRIGGER trg_match_lineups_updated_at  BEFORE UPDATE ON match_lineups FOR EACH ROW EXECUTE FUNCTION set_updated_at();


-- =============================================================================
-- DERIVED: season_standings — the Points Table, computed (NOT stored).
-- =============================================================================
-- One row per (season, team) with played / won / lost / tied / no_result /
-- points / net_run_rate / position, already ranked.
--
-- Rules encoded here:
--   * Only LEAGUE-stage, COMPLETED matches count (playoffs excluded).
--   * Points: win = 2, tie = 1, no_result = 1, loss = 0.
--   * NRR  = (runs scored / overs faced) - (runs conceded / overs bowled),
--           where overs = balls / 6.
--   * Only matches that produced a result (decided/tie) feed NRR; no_result
--           matches count toward played/points but NOT toward NRR.
--   * All-out rule: a side bowled out (wickets = 10) is charged its FULL
--           overs_limit quota for NRR, regardless of balls actually faced.
--   * The bowling team is DERIVED from the match (the side not batting),
--           so it is not stored on innings.
--
-- Production note (see README): swap this for a MATERIALIZED VIEW refreshed
-- after each match, or an incrementally-maintained standings table, once
-- read volume justifies it. The logic below is the source of truth either way.
-- =============================================================================
CREATE VIEW season_standings AS
WITH completed_league AS (
    SELECT *
    FROM matches
    WHERE stage = 'league'
      AND match_status = 'completed'
),
-- explode each match into one row per participating team
team_results AS (
    SELECT season_id, home_team_id AS team_id, result_type, winner_id, home_team_id AS self_id
    FROM completed_league
    UNION ALL
    SELECT season_id, away_team_id AS team_id, result_type, winner_id, away_team_id AS self_id
    FROM completed_league
),
result_agg AS (
    SELECT
        season_id,
        team_id,
        COUNT(*)::int                                                          AS played,
        COUNT(*) FILTER (WHERE result_type = 'decided' AND winner_id = self_id)::int AS won,
        COUNT(*) FILTER (WHERE result_type = 'decided' AND winner_id <> self_id)::int AS lost,
        COUNT(*) FILTER (WHERE result_type = 'tie')::int                       AS tied,
        COUNT(*) FILTER (WHERE result_type = 'no_result')::int                 AS no_result,
        (COUNT(*) FILTER (WHERE result_type = 'decided' AND winner_id = self_id) * 2
         + COUNT(*) FILTER (WHERE result_type = 'tie')
         + COUNT(*) FILTER (WHERE result_type = 'no_result'))::int             AS points
    FROM team_results
    GROUP BY season_id, team_id
),
-- attach the derived bowling side and the NRR-charged ball count to each innings.
-- Only matches with a real result (decided/tie) contribute to NRR.
innings_expanded AS (
    SELECT
        cl.season_id,
        i.batting_team_id,
        CASE WHEN i.batting_team_id = cl.home_team_id
             THEN cl.away_team_id ELSE cl.home_team_id END AS bowling_team_id,
        i.runs,
        CASE WHEN i.wickets >= 10 THEN i.overs_limit * 6 ELSE i.balls END AS balls_charged
    FROM innings i
    JOIN completed_league cl ON cl.id = i.match_id
    WHERE cl.result_type IN ('decided', 'tie')
),
batting_agg AS (
    SELECT season_id, batting_team_id AS team_id,
           SUM(runs) AS runs_scored, SUM(balls_charged) AS balls_faced
    FROM innings_expanded
    GROUP BY season_id, batting_team_id
),
bowling_agg AS (
    SELECT season_id, bowling_team_id AS team_id,
           SUM(runs) AS runs_conceded, SUM(balls_charged) AS balls_bowled
    FROM innings_expanded
    GROUP BY season_id, bowling_team_id
),
final_calc AS (
    SELECT
        r.season_id,
        r.team_id,
        r.played, r.won, r.lost, r.tied, r.no_result, r.points,
        ROUND(
            COALESCE(b.runs_scored::numeric  / NULLIF(b.balls_faced, 0) * 6, 0)
          - COALESCE(w.runs_conceded::numeric / NULLIF(w.balls_bowled, 0) * 6, 0)
        , 3) AS net_run_rate
    FROM result_agg r
    LEFT JOIN batting_agg b ON b.season_id = r.season_id AND b.team_id = r.team_id
    LEFT JOIN bowling_agg w ON w.season_id = r.season_id AND w.team_id = r.team_id
)
SELECT
    season_id,
    team_id,
    played,
    won,
    lost,
    tied,
    no_result,
    points,
    net_run_rate,
    RANK() OVER (
        PARTITION BY season_id
        ORDER BY points DESC, net_run_rate DESC
    )::int AS position
FROM final_calc;


-- =============================================================================
-- In-database documentation (helps agents/tools introspect intent).
-- =============================================================================
COMMENT ON TABLE  team_seasons         IS 'A team''s participation in one season; carries season-scoped captain and home venue.';
COMMENT ON TABLE  squad_members        IS 'Roster of a team for one season (resolves players <-> team_seasons).';
COMMENT ON TABLE  match_lineups         IS 'Per-match matchday squad (playing XI / impact player / bench), drawn from the season roster.';
COMMENT ON COLUMN matches.winner_id    IS 'NULL when not completed OR when tie/no_result; disambiguate via match_status + result_type.';
COMMENT ON COLUMN innings.balls        IS 'Count of legal deliveries faced (integer). Overs are derived (balls/6), never stored as decimal.';
COMMENT ON COLUMN innings.overs_limit  IS 'Over quota for the innings (default 20). All-out innings are charged the full quota for NRR.';
COMMENT ON VIEW   season_standings     IS 'Derived points table: league+completed matches only. Win=2, tie/NR=1. NRR uses full-quota rule for all-out sides; no_result excluded from NRR.';
