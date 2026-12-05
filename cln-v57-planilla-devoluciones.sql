
CREATE OR REPLACE FUNCTION cln_admin_internal.supervision_persona_v57(p_persona uuid,p_desde date,p_hasta date)
RETURNS jsonb LANGUAGE plpgsql STABLE SECURITY DEFINER SET search_path='' AS $$
BEGIN
 PERFORM cln_admin_internal.autorizar_tarjeta_v54();
 IF NOT EXISTS(SELECT 1 FROM public.inv_members WHERE user_id=auth.uid() AND rol='admin') THEN RAISE EXCEPTION 'No autorizado';END IF;
 RETURN (SELECT jsonb_build_object('ingresos_centavos',coalesce(sum(comision*100) FILTER(WHERE fecha BETWEEN p_desde AND p_hasta),0),'anulaciones_centavos',coalesce(sum(comision*100) FILTER(WHERE (revertido_en AT TIME ZONE 'America/El_Salvador')::date BETWEEN p_desde AND p_hasta),0)) FROM cln_admin_internal.supervision_v50 WHERE persona_id=p_persona);
END $$;
REVOKE ALL ON FUNCTION cln_admin_internal.supervision_persona_v57(uuid,date,date) FROM PUBLIC,anon;
GRANT EXECUTE ON FUNCTION cln_admin_internal.supervision_persona_v57(uuid,date,date) TO authenticated;
CREATE OR REPLACE FUNCTION public.cln_planilla_detalle_v57(p_persona uuid,p_desde date,p_hasta date,p_tipo text,p_datos jsonb,p_revision integer)
RETURNS jsonb LANGUAGE plpgsql SECURITY INVOKER SET search_path='' AS $$
DECLARE d jsonb;s jsonb;r jsonb;
BEGIN
 d:=cln_admin_internal.descuentos_devolucion_v57(p_persona,p_desde,p_hasta);
 s:=cln_admin_internal.supervision_persona_v57(p_persona,p_desde,p_hasta);
 r:=public.cln_planilla_detalle_v52(p_persona,p_desde,p_hasta,p_tipo,p_datos,p_revision);
 RETURN r||jsonb_build_object('devoluciones_centavos',d->'descuentos_centavos','comisiones_revertidas_centavos',d->'revertidas_centavos','devoluciones_filas',d->'filas','supervision_centavos',s->'ingresos_centavos','supervision_anulaciones_centavos',s->'anulaciones_centavos');
END $$;
REVOKE ALL ON FUNCTION public.cln_planilla_detalle_v57(uuid,date,date,text,jsonb,integer) FROM PUBLIC,anon;
GRANT EXECUTE ON FUNCTION public.cln_planilla_detalle_v57(uuid,date,date,text,jsonb,integer) TO authenticated;
