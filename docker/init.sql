-- Initialisation de la base "traffic" (1er boot uniquement).
-- PostGIS : dimension spatiale (segments). TimescaleDB : historique vitesses.

CREATE EXTENSION IF NOT EXISTS postgis;
CREATE EXTENSION IF NOT EXISTS timescaledb;

-- Dimension : segments routiers et leur limite légale résolue (OSM/OTC).
CREATE TABLE IF NOT EXISTS segments (
  id            BIGINT PRIMARY KEY,            -- osm_id ou hash géométrie TomTom
  geom          geometry(LineString, 4326) NOT NULL,
  name          TEXT,
  highway       TEXT,
  maxspeed      SMALLINT,                      -- limite résolue
  maxspeed_src  TEXT,                          -- 'otc'|'osm'|'default'
  current_speed SMALLINT,                      -- dernier relevé trafic (dédup)
  observed_at   TIMESTAMPTZ
);
CREATE INDEX IF NOT EXISTS segments_geom_idx ON segments USING gist (geom);
CREATE INDEX IF NOT EXISTS segments_highway_idx ON segments (highway);

-- Historique : relevés trafic, insérés uniquement sur changement de vitesse.
CREATE TABLE IF NOT EXISTS traffic_history (
  segment_id  BIGINT      NOT NULL REFERENCES segments(id),
  observed_at TIMESTAMPTZ NOT NULL,
  speed_kmh   SMALLINT    NOT NULL
);
SELECT create_hypertable('traffic_history', 'observed_at',
       if_not_exists => TRUE, migrate_data => TRUE);
CREATE INDEX IF NOT EXISTS traffic_history_seg_idx
  ON traffic_history (segment_id, observed_at DESC);

-- Compression des chunks > 7 jours, segmentée par segment (requêtes par segment).
ALTER TABLE traffic_history SET (
  timescaledb.compress,
  timescaledb.compress_segmentby = 'segment_id'
);
SELECT add_compression_policy('traffic_history', INTERVAL '7 days',
       if_not_exists => TRUE);
SELECT add_retention_policy('traffic_history', INTERVAL '24 months',
       if_not_exists => TRUE);

-- Vue continue : profil horaire par segment, rafraîchie toutes les 5 min.
DO $$
BEGIN
  IF NOT EXISTS (
    SELECT 1 FROM timescaledb_information.continuous_aggregates
    WHERE view_name = 'traffic_hourly'
  ) THEN
    EXECUTE $mvw$
      CREATE MATERIALIZED VIEW traffic_hourly
      WITH (timescaledb.continuous) AS
      SELECT segment_id,
             time_bucket('1 hour', observed_at) AS hour,
             avg(speed_kmh)::real AS avg_speed,
             min(speed_kmh)       AS min_speed,
             count(*)             AS samples
      FROM traffic_history
      GROUP BY segment_id, hour
      WITH NO DATA
    $mvw$;
  END IF;
END $$;
SELECT add_continuous_aggregate_policy('traffic_hourly',
       start_offset      => INTERVAL '3 hours',
       end_offset        => INTERVAL '10 minutes',
       schedule_interval => INTERVAL '5 minutes',
       if_not_exists     => TRUE);
