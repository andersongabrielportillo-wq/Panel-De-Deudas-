-- Independent advance ledger. Draft payroll only; no final settlement or carry-forward.
CREATE TABLE IF NOT EXISTS cln_admin_internal.anticipos_v52 (
 id uuid PRIMARY KEY DEFAULT gen_random_uuid(),
 op_id uuid NOT NULL UNIQUE,
 persona_id uuid NOT NULL REFERENCES public.cln_payroll_people(id),
 fecha date NOT NULL,
 monto numeric(12,2) NOT NULL CHECK(monto>0),
 motivo text NOT NULL CHECK(length(trim(motivo)) BETWEEN 1 AND 200),
 registrado_por uuid NOT NULL,
 registrado_en timestamptz NOT NULL DEFAULT now(),
 anulado_por uuid,
 anulado_en timestamptz,
 motivo_anulacion text,
 CHECK ((anulado_en IS NULL AND anulado_por IS NULL AND motivo_anulacion IS NULL) OR
 (anulado_en IS NOT NULL AND anulado_por IS NOT NULL AND length(trim(motivo_anulacion)) BETWEEN 1 AND 200))
);
ALTER TABLE cln_admin_internal.anticipos_v52 ENABLE ROW LEVEL SECURITY;
REVOKE ALL ON TABLE cln_admin_internal.anticipos_v52 FROM PUBLIC,anon,authenticated;
CREATE INDEX IF NOT EXISTS anticipos_v52_persona_fecha_idx ON cln_admin_internal.anticipos_v52(persona_id,fecha);
CREATE OR REPLACE FUNCTION cln_admin_internal.anticipos_v52_rpc(p_persona uuid,p_desde date,p_hasta date,p_accion text,p_op uuid,p_fecha date,p_monto numeric,p_motivo text,p_id uuid)
RETURNS jsonb LANGUAGE plpgsql SECURITY DEFINER SET search_path='' AS $$
DECLARE actor uuid:=auth.uid(); prev cln_admin_internal.anticipos_v52%ROWTYPE; rows jsonb; total numeric; cantidad bigint;
BEGIN
 IF actor IS NULL OR NOT EXISTS(SELECT 1 FROM public.inv_members WHERE user_id=actor AND rol='admin') OR NOT EXISTS(SELECT 1 FROM auth.sessions WHERE user_id=actor AND id::text=auth.jwt()->>'session_id' AND (not_after IS NULL OR not_after>now())) THEN RAISE EXCEPTION 'No autorizado'; END IF;
 IF p_persona IS NULL OR p_desde IS NULL OR p_hasta IS NULL OR p_hasta<p_desde OR p_hasta-p_desde>366 OR p_accion IS NULL OR p_accion NOT IN ('listar','registrar','anular') OR NOT EXISTS(SELECT 1 FROM public.cln_payroll_people WHERE id=p_persona) THEN RAISE EXCEPTION 'Consulta inválida'; END IF;
 PERFORM pg_catalog.pg_advisory_xact_lock(pg_catalog.hashtextextended('cln-cobros-planilla-v35:'||p_persona::text,0));
 IF p_accion='registrar' THEN
 IF p_op IS NULL OR p_fecha IS NULL OR p_fecha NOT BETWEEN p_desde AND p_hasta OR p_fecha>(now() AT TIME ZONE 'America/El_Salvador')::date OR p_monto IS NULL OR p_monto<=0 OR p_monto>9999999999.99 OR p_monto<>round(p_monto,2) OR length(coalesce(trim(p_motivo),'')) NOT BETWEEN 1 AND 200 THEN RAISE EXCEPTION 'Anticipo inválido'; END IF;
 IF NOT EXISTS(SELECT 1 FROM public.cln_payroll_people WHERE id=p_persona AND estado_laboral='actual') THEN RAISE EXCEPTION 'Trabajador no activo'; END IF;
 INSERT INTO cln_admin_internal.anticipos_v52(op_id,persona_id,fecha,monto,motivo,registrado_por)
 VALUES(p_op,p_persona,p_fecha,p_monto,trim(p_motivo),actor) ON CONFLICT(op_id) DO NOTHING;
 SELECT * INTO prev FROM cln_admin_internal.anticipos_v52 WHERE op_id=p_op;
 IF prev.persona_id IS DISTINCT FROM p_persona OR prev.fecha IS DISTINCT FROM p_fecha OR prev.monto IS DISTINCT FROM p_monto OR prev.motivo IS DISTINCT FROM trim(p_motivo) THEN RAISE EXCEPTION 'Operación duplicada con otros datos'; END IF;
 ELSIF p_accion='anular' THEN
 IF p_id IS NULL OR length(coalesce(trim(p_motivo),'')) NOT BETWEEN 1 AND 200 THEN RAISE EXCEPTION 'Motivo obligatorio'; END IF;
 SELECT * INTO prev FROM cln_admin_internal.anticipos_v52 WHERE id=p_id AND persona_id=p_persona AND fecha BETWEEN p_desde AND p_hasta FOR UPDATE;
 IF NOT FOUND THEN RAISE EXCEPTION 'Anticipo no encontrado'; END IF;
 IF prev.anulado_en IS NULL THEN
 UPDATE cln_admin_internal.anticipos_v52 SET anulado_en=clock_timestamp(),anulado_por=actor,motivo_anulacion=trim(p_motivo) WHERE id=p_id;
 ELSIF prev.motivo_anulacion IS DISTINCT FROM trim(p_motivo) THEN RAISE EXCEPTION 'Anticipo ya anulado'; END IF;
 END IF;
 SELECT count(*),coalesce(sum(monto*100) FILTER(WHERE anulado_en IS NULL),0) INTO cantidad,total FROM cln_admin_internal.anticipos_v52 WHERE persona_id=p_persona AND fecha BETWEEN p_desde AND p_hasta;
 IF cantidad>1000 THEN RAISE EXCEPTION 'Seleccione un período menor'; END IF;
 SELECT coalesce(jsonb_agg(jsonb_build_object('id',id,'fecha',fecha,'monto',monto,'motivo',motivo,'registrado_en',registrado_en,'registrado_por',registrado_por,'anulado_en',anulado_en,'motivo_anulacion',motivo_anulacion) ORDER BY fecha,registrado_en,id),'[]'::jsonb) INTO rows FROM cln_admin_internal.anticipos_v52 WHERE persona_id=p_persona AND fecha BETWEEN p_desde AND p_hasta;
 RETURN jsonb_build_object('filas',rows,'total_centavos',total);
END $$;
CREATE OR REPLACE FUNCTION public.cln_anticipos_v52(p_persona uuid,p_desde date,p_hasta date,p_accion text,p_op uuid DEFAULT NULL,p_fecha date DEFAULT NULL,p_monto numeric DEFAULT NULL,p_motivo text DEFAULT NULL,p_id uuid DEFAULT NULL)
RETURNS jsonb LANGUAGE sql SECURITY INVOKER SET search_path='' AS $$ SELECT cln_admin_internal.anticipos_v52_rpc(p_persona,p_desde,p_hasta,p_accion,p_op,p_fecha,p_monto,p_motivo,p_id) $$;
REVOKE ALL ON FUNCTION cln_admin_internal.anticipos_v52_rpc(uuid,date,date,text,uuid,date,numeric,text,uuid) FROM PUBLIC,anon;
REVOKE ALL ON FUNCTION public.cln_anticipos_v52(uuid,date,date,text,uuid,date,numeric,text,uuid) FROM PUBLIC,anon;
GRANT EXECUTE ON FUNCTION cln_admin_internal.anticipos_v52_rpc(uuid,date,date,text,uuid,date,numeric,text,uuid) TO authenticated;
GRANT EXECUTE ON FUNCTION public.cln_anticipos_v52(uuid,date,date,text,uuid,date,numeric,text,uuid) TO authenticated;

CREATE OR REPLACE FUNCTION public.cln_planilla_detalle_v52(p_persona uuid,p_desde date,p_hasta date,p_tipo text,p_datos jsonb,p_revision integer)
RETURNS jsonb LANGUAGE plpgsql SECURITY INVOKER SET search_path='' AS $$
DECLARE anticipos jsonb; resultado jsonb;
BEGIN
 anticipos:=public.cln_anticipos_v52(p_persona,p_desde,p_hasta,'listar');
 IF p_datos IS NOT NULL AND coalesce(p_datos->'secciones'->'anticipos','[]'::jsonb)<>'[]'::jsonb THEN RAISE EXCEPTION 'Registre anticipos en el libro independiente, no como filas manuales'; END IF;
 resultado:=public.cln_planilla_detalle(p_persona,p_desde,p_hasta,p_tipo,p_datos,p_revision);
 IF coalesce(resultado->'datos'->'secciones'->'anticipos','[]'::jsonb)<>'[]'::jsonb THEN RAISE EXCEPTION 'Existen anticipos manuales en un borrador anterior; requieren conciliación antes de usar v52'; END IF;
 RETURN resultado||jsonb_build_object('anticipos_centavos',anticipos->'total_centavos','anticipos_filas',anticipos->'filas');
END $$;
REVOKE ALL ON FUNCTION public.cln_planilla_detalle_v52(uuid,date,date,text,jsonb,integer) FROM PUBLIC,anon;
GRANT EXECUTE ON FUNCTION public.cln_planilla_detalle_v52(uuid,date,date,text,jsonb,integer) TO authenticated;
