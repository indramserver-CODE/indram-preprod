-- session_id is a per-charger counter (1, 2, 3… on every charger), so it is unique only
-- together with charger_id. Non-destructive version of 001 for databases with real data
-- (preprod / prod): no TRUNCATE, nothing deleted. Safe to re-run — already-fixed
-- databases are left as they are.
--
-- Why it matters: session inserts use ON CONFLICT DO NOTHING, so while UNIQUE (session_id)
-- exists, a second charger's session 42 is silently dropped and never billed.
BEGIN;

-- 1. Stop if two sessions share (charger_id, session_id) — the new constraint would fail.
--    Nothing is changed; resolve the duplicates first.
DO $$
DECLARE dupes int;
BEGIN
    SELECT count(*) INTO dupes FROM (
        SELECT 1 FROM charging_sessions GROUP BY charger_id, session_id HAVING count(*) > 1
    ) d;
    IF dupes > 0 THEN
        RAISE EXCEPTION '% (charger_id, session_id) pairs appear more than once — fix them before this migration', dupes;
    END IF;
END $$;

-- 2. Remove uniqueness on session_id alone, whatever it was named. CASCADE also drops
--    foreign keys that pointed at it (heartbeats → charging_sessions(session_id)).
DO $$
DECLARE r record;
BEGIN
    FOR r IN
        SELECT conname FROM pg_constraint
        WHERE  conrelid = 'charging_sessions'::regclass AND contype = 'u'
          AND  pg_get_constraintdef(oid) = 'UNIQUE (session_id)'
    LOOP
        EXECUTE format('ALTER TABLE charging_sessions DROP CONSTRAINT %I CASCADE', r.conname);
        RAISE NOTICE 'Dropped constraint %', r.conname;
    END LOOP;

    FOR r IN   -- a bare unique index (not backed by a constraint)
        SELECT i.indexrelid::regclass AS idx FROM pg_index i
        WHERE  i.indrelid = 'charging_sessions'::regclass AND i.indisunique AND NOT i.indisprimary
          AND  i.indnatts = 1
          AND  (SELECT attname FROM pg_attribute WHERE attrelid = i.indrelid AND attnum = i.indkey[0]) = 'session_id'
    LOOP
        EXECUTE format('DROP INDEX %s', r.idx);
        RAISE NOTICE 'Dropped index %', r.idx;
    END LOOP;
END $$;

ALTER TABLE heartbeats DROP CONSTRAINT IF EXISTS heartbeats_session_id_fkey;

-- 3. Unique per charger.
DO $$
BEGIN
    IF NOT EXISTS (SELECT 1 FROM pg_constraint WHERE conrelid = 'charging_sessions'::regclass
                                                  AND conname = 'uq_charging_sessions_charger_session') THEN
        ALTER TABLE charging_sessions
            ADD CONSTRAINT uq_charging_sessions_charger_session UNIQUE (charger_id, session_id);
    END IF;
END $$;

-- 4. Heartbeats point at the session by (charger_id, session_id). NOT VALID: enforced for new
--    rows straight away; existing heartbeats are not checked, so old ones can't block the
--    migration. To check them later:  ALTER TABLE heartbeats VALIDATE CONSTRAINT heartbeats_charger_session_fkey;
DO $$
BEGIN
    IF NOT EXISTS (SELECT 1 FROM pg_constraint WHERE conrelid = 'heartbeats'::regclass
                                                  AND conname = 'heartbeats_charger_session_fkey') THEN
        ALTER TABLE heartbeats
            ADD CONSTRAINT heartbeats_charger_session_fkey
            FOREIGN KEY (charger_id, session_id)
            REFERENCES charging_sessions (charger_id, session_id) ON DELETE CASCADE NOT VALID;
    END IF;
END $$;

COMMIT;
