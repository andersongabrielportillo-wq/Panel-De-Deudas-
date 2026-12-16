CREATE OR REPLACE FUNCTION cln_admin_internal.buscar_cierre_v57(p_busqueda text)
RETURNS jsonb
LANGUAGE plpgsql
STABLE
SECURITY DEFINER
SET search_path=''
AS $function$
DECLARE q text:=trim(coalesce(p_busqueda,'')); resultado jsonb;
BEGIN
 PERFORM cln_admin_internal.autorizar_tarjeta_v54();
 IF length(q) NOT BETWEEN 2 AND 150 THEN RAISE EXCEPTION 'Escribe al menos dos caracteres';END IF;
 SELECT coalesce(jsonb_agg(to_jsonb(x)),'[]'::jsonb) INTO resultado FROM (
  SELECT c.id contrato_id,c.fecha,cl.nombre cliente,cl.dui,c.ruta,v.total,
   v.total-coalesce(pr.monto,0)-coalesce(a.monto,0)-cln_admin_internal.total_descuentos_v66(c.id) saldo,
   e.tipo cierre,
   vendedor.nombre vendedor,
   (SELECT string_agg(i.nombre_original||' × '||d.cantidad,', ' ORDER BY d.id)
    FROM public.inv_contrato_detalles d JOIN public.inv_items i ON i.id=d.item_id
    WHERE d.contrato_id=c.id) articulo
  FROM public.inv_contratos c
  JOIN public.inv_clientes cl ON cl.id=c.cliente_id
  JOIN public.inv_ventas v ON v.id=c.venta_id
  JOIN public.inv_vendedores vendedor ON vendedor.id=c.vendedor_id
  LEFT JOIN cln_admin_internal.cierres_comerciales_v57 e ON e.contrato_id=c.id
  LEFT JOIN LATERAL(SELECT sum(monto) monto FROM public.inv_contrato_primas WHERE contrato_id=c.id AND estado='recibida')pr ON true
  LEFT JOIN LATERAL(SELECT sum(monto) monto FROM public.cln_route_payments WHERE contrato_id=c.id)a ON true
  WHERE c.estado='confirmado' AND c.modalidad='credito' AND v.estado='registrada' AND v.anulada_en IS NULL
   AND (cln_admin_internal.coincide_nombre_v42(cl.nombre,q)
    OR (q ~ '^[0-9-]+$' AND regexp_replace(coalesce(cl.dui,''),'[^0-9]','','g')=regexp_replace(q,'[^0-9]','','g')))
  ORDER BY c.fecha DESC,c.id LIMIT 50
 )x;
 RETURN resultado;
END $function$;
CREATE OR REPLACE FUNCTION cln_admin_internal.cancelar_cuenta_v57(p_id uuid,p_fecha date,p_motivo text,p_op uuid)
RETURNS jsonb
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path=''
AS $function$
DECLARE
 u uuid:=cln_admin_internal.autorizar_tarjeta_v54();
 c public.inv_contratos%ROWTYPE;
 v public.inv_ventas%ROWTYPE;
 x cln_admin_internal.cierres_comerciales_v57%ROWTYPE;
 a numeric;pr numeric;ult date;ult_monto numeric;d jsonb;saldo numeric;
BEGIN
 IF p_id IS NULL OR p_op IS NULL OR p_fecha IS NULL
  OR p_fecha>(now() AT TIME ZONE 'America/El_Salvador')::date
  OR length(coalesce(trim(p_motivo),'')) NOT BETWEEN 3 AND 1000 THEN
  RAISE EXCEPTION 'Datos inválidos';
 END IF;
 PERFORM pg_advisory_xact_lock(hashtextextended(p_op::text,57));
 SELECT * INTO x FROM cln_admin_internal.cierres_comerciales_v57 WHERE op_id=p_op;
 IF FOUND THEN
  IF (x.contrato_id,x.fecha,x.motivo,x.actor,x.tipo)
   IS DISTINCT FROM (p_id,p_fecha,trim(p_motivo),u,'cancelada'::text) THEN
   RAISE EXCEPTION 'Operación ya utilizada';
  END IF;
  RETURN jsonb_build_object('guardado',true,'repetido',true);
 END IF;
 SELECT * INTO c FROM public.inv_contratos WHERE id=p_id FOR UPDATE;
 IF NOT FOUND OR c.estado<>'confirmado' OR c.modalidad<>'credito' THEN RAISE EXCEPTION 'Contrato no válido';END IF;
 SELECT * INTO v FROM public.inv_ventas WHERE id=c.venta_id FOR UPDATE;
 IF NOT FOUND OR v.estado<>'registrada' OR v.anulada_en IS NOT NULL THEN RAISE EXCEPTION 'Venta no vigente';END IF;
 IF EXISTS(SELECT 1 FROM cln_admin_internal.cierres_comerciales_v57 WHERE contrato_id=p_id) THEN RAISE EXCEPTION 'La cuenta ya tiene un cierre';END IF;
 IF EXISTS(SELECT 1 FROM public.inv_returns r JOIN public.inv_venta_detalles vd ON vd.id=r.venta_detalle_id WHERE vd.venta_id=v.id AND r.estado IN ('pendiente','aprobada')) THEN RAISE EXCEPTION 'Existe una devolución por conciliar';END IF;
 SELECT coalesce(sum(monto),0),max(fecha) INTO a,ult FROM public.cln_route_payments WHERE contrato_id=p_id;
 SELECT coalesce(sum(monto),0) INTO pr FROM public.inv_contrato_primas WHERE contrato_id=p_id AND estado='recibida';
 saldo:=v.total-pr-a-cln_admin_internal.total_descuentos_v66(p_id);
 IF saldo<0 THEN RAISE EXCEPTION 'El saldo calculado no es válido';END IF;
 IF p_fecha<(SELECT max(fecha) FROM cln_admin_internal.descuentos_v66 WHERE contrato_id=p_id) THEN RAISE EXCEPTION 'Fecha anterior al último descuento';END IF;
 IF p_fecha<greatest(c.fecha,ult,(SELECT max((fecha_recibida AT TIME ZONE 'America/El_Salvador')::date) FROM public.inv_contrato_primas WHERE contrato_id=p_id AND estado='recibida')) THEN RAISE EXCEPTION 'Fecha anterior al último pago';END IF;
 SELECT monto INTO ult_monto FROM public.cln_route_payments WHERE contrato_id=p_id ORDER BY fecha DESC,creado_en DESC,id DESC LIMIT 1;
 d:=cln_admin_internal.datos_tarjeta_v52(p_id)||jsonb_build_object('saldo_pendiente_al_cancelar',saldo,'cancelada_con_saldo',saldo>0);
 INSERT INTO cln_admin_internal.cierres_comerciales_v57(contrato_id,op_id,tipo,fecha,fecha_venta,valor,prima,abonos,descuentos,saldo,ultimo_abono,datos,motivo,actor)
 VALUES(p_id,p_op,'cancelada',p_fecha,c.fecha,v.total,pr,a,cln_admin_internal.total_descuentos_v66(p_id),saldo,coalesce(ult_monto,pr),d,trim(p_motivo),u);
 RETURN jsonb_build_object('guardado',true,'saldo_pendiente',saldo);
END $function$;
REVOKE ALL ON FUNCTION cln_admin_internal.buscar_cierre_v57(text) FROM PUBLIC,anon;
GRANT EXECUTE ON FUNCTION cln_admin_internal.buscar_cierre_v57(text) TO authenticated;
REVOKE ALL ON FUNCTION cln_admin_internal.cancelar_cuenta_v57(uuid,date,text,uuid) FROM PUBLIC,anon,authenticated;
GRANT EXECUTE ON FUNCTION cln_admin_internal.cancelar_cuenta_v57(uuid,date,text,uuid) TO authenticated;
