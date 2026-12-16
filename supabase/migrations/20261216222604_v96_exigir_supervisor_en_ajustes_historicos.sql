-- Require a named supervisor for historical returns, write-offs and pickups.
-- NOT VALID preserves older historical closures while enforcing every new insert.
DO $migration$
BEGIN
  IF NOT EXISTS (
    SELECT 1
    FROM pg_constraint
    WHERE conrelid = 'cln_import_private.cierres_h_v78'::regclass
      AND conname = 'cierres_h_v78_supervisor_ajustes_obligatorio'
  ) THEN
    ALTER TABLE cln_import_private.cierres_h_v78
      ADD CONSTRAINT cierres_h_v78_supervisor_ajustes_obligatorio
      CHECK (
        tipo NOT IN ('devolucion','depurada','recogida')
        OR length(btrim(coalesce(datos->>'supervisor_nombre',''))) > 0
      ) NOT VALID;
  END IF;
END
$migration$;
