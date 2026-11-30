-- v52: read-only RPCs, no copied cards, no changes to balances or commissions.
BEGIN;
CREATE OR REPLACE FUNCTION cln_admin_internal.resumen_rutas_v52()
RETURNS jsonb LANGUAGE plpgsql STABLE SECURITY DEFINER SET search_path='' AS $$
DECLARE resultado jsonb;
BEGIN
 IF auth.uid() IS NULL OR NOT EXISTS(SELECT 1 FROM public.inv_members WHERE user_id=auth.uid() AND rol IN ('admin','secretaria')) OR NOT EXISTS(SELECT 1 FROM auth.sessions WHERE user_id=auth.uid() AND id::text=auth.jwt()->>'session_id' AND (not_after IS NULL OR not_after>now())) THEN RAISE EXCEPTION 'No autorizado'; END IF;
 WITH fuente AS (
 SELECT a.hoja AS ruta, a.datos->>'estado' AS estado,
 CASE WHEN trim(a.datos->>'valor') ~ '^[0-9]{1,12}([.][0-9]{1,12})?$' THEN trim(a.datos->>'valor')::numeric END AS valor
 FROM cln_import_private.archive_snapshot_v43 a
 WHERE EXISTS(SELECT 1 FROM cln_import_private.archive_snapshot_status_v43 WHERE singleton AND finalizado_en IS NOT NULL)
 UNION ALL
 SELECT coalesce(nullif(trim(c.ruta),''),'Sin ruta'), 'nuevo', v.total
 FROM public.inv_contratos c JOIN public.inv_ventas v ON v.id=c.venta_id
 WHERE c.estado='confirmado' AND c.modalidad='credito' AND v.estado='registrada' AND v.anulada_en IS NULL
 ), agrupado AS (
 SELECT ruta, count(*) FILTER(WHERE estado='historica_activa') AS tarjetas_historicas_activas,
 count(*) FILTER(WHERE estado='nuevo') AS tarjetas_nuevas,
 count(*) FILTER(WHERE estado='cancelada') AS canceladas,
 count(*) FILTER(WHERE estado='archivo') AS archivo,
 coalesce(sum(valor) FILTER(WHERE estado='historica_activa'),0) AS ventas_historicas_activas,
 coalesce(sum(valor) FILTER(WHERE estado='nuevo'),0) AS ventas_nuevas,
 count(*) FILTER(WHERE estado='historica_activa' AND valor IS NULL) AS historicas_sin_valor
 FROM fuente GROUP BY ruta
 )
 SELECT coalesce(jsonb_agg(to_jsonb(agrupado) ORDER BY ruta),'[]'::jsonb) INTO resultado FROM agrupado;
 RETURN resultado;
END $$;
CREATE OR REPLACE FUNCTION public.cln_resumen_rutas_v52() RETURNS jsonb LANGUAGE sql STABLE SECURITY INVOKER SET search_path='' AS $$ SELECT cln_admin_internal.resumen_rutas_v52() $$;
REVOKE ALL ON FUNCTION cln_admin_internal.resumen_rutas_v52() FROM PUBLIC,anon;
REVOKE ALL ON FUNCTION public.cln_resumen_rutas_v52() FROM PUBLIC,anon;
GRANT EXECUTE ON FUNCTION cln_admin_internal.resumen_rutas_v52() TO authenticated;
GRANT EXECUTE ON FUNCTION public.cln_resumen_rutas_v52() TO authenticated;

CREATE OR REPLACE FUNCTION cln_admin_internal.datos_tarjeta_v52(p_contrato uuid)
RETURNS jsonb LANGUAGE plpgsql STABLE SECURITY DEFINER SET search_path='' AS $$
DECLARE resultado jsonb;
BEGIN
 IF auth.uid() IS NULL OR NOT EXISTS(SELECT 1 FROM public.inv_members WHERE user_id=auth.uid() AND rol IN ('admin','secretaria')) OR NOT EXISTS(SELECT 1 FROM auth.sessions WHERE user_id=auth.uid() AND id::text=auth.jwt()->>'session_id' AND (not_after IS NULL OR not_after>now())) THEN RAISE EXCEPTION 'No autorizado'; END IF;
 SELECT jsonb_build_object('cliente',cl.nombre,'dui',cl.dui,'telefono',cl.telefono,'direccion',coalesce(nullif(cc.direccion,''),cl.direccion),'vendedor',ve.nombre,'ruta',c.ruta,'fecha',c.fecha,'total',v.total,
 'articulo', (SELECT string_agg(d.cantidad::text||' × '||i.nombre_original,' + ' ORDER BY d.id) FROM public.inv_contrato_detalles d JOIN public.inv_items i ON i.id=d.item_id WHERE d.contrato_id=c.id),
 'prima_recibida',coalesce(p.recibida,0),'fecha_prima',p.fecha_recibida,
 'vencimiento',CASE WHEN greatest(0,v.total-coalesce(p.pactada,0))<1000000 THEN (c.fecha+make_interval(months=>floor(greatest(0,v.total-coalesce(p.pactada,0))/30)::integer))::date END)
 INTO resultado
 FROM public.inv_contratos c JOIN public.inv_ventas v ON v.id=c.venta_id JOIN public.inv_clientes cl ON cl.id=c.cliente_id
 LEFT JOIN public.inv_vendedores ve ON ve.id=c.vendedor_id LEFT JOIN cln_admin_internal.contract_contact_v47 cc ON cc.contrato_id=c.id
 LEFT JOIN LATERAL (SELECT sum(monto) pactada,sum(monto) FILTER(WHERE estado='recibida') recibida,min((fecha_recibida AT TIME ZONE 'America/El_Salvador')::date) FILTER(WHERE estado='recibida') fecha_recibida FROM public.inv_contrato_primas WHERE contrato_id=c.id) p ON true
 WHERE c.id=p_contrato AND c.estado='confirmado' AND c.modalidad='credito' AND v.estado='registrada' AND v.anulada_en IS NULL;
 IF resultado IS NULL THEN RAISE EXCEPTION 'Contrato no cobrable'; END IF;
 RETURN resultado;
END $$;
CREATE OR REPLACE FUNCTION public.cln_datos_tarjeta_v52(p_contrato uuid) RETURNS jsonb LANGUAGE sql STABLE SECURITY INVOKER SET search_path='' AS $$ SELECT cln_admin_internal.datos_tarjeta_v52(p_contrato) $$;
REVOKE ALL ON FUNCTION cln_admin_internal.datos_tarjeta_v52(uuid) FROM PUBLIC,anon;
REVOKE ALL ON FUNCTION public.cln_datos_tarjeta_v52(uuid) FROM PUBLIC,anon;
GRANT EXECUTE ON FUNCTION cln_admin_internal.datos_tarjeta_v52(uuid) TO authenticated;
GRANT EXECUTE ON FUNCTION public.cln_datos_tarjeta_v52(uuid) TO authenticated;
COMMIT;
