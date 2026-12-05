CREATE OR REPLACE FUNCTION cln_admin_internal.registrar_cierre_v57(p_id uuid, p_tipo text, p_fecha date, p_motivo text, p_datos jsonb, p_op uuid)
 RETURNS jsonb
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO ''
AS $function$
DECLARE u uuid:=cln_admin_internal.autorizar_tarjeta_v54(); c public.inv_contratos%ROWTYPE; v public.inv_ventas%ROWTYPE; e cln_admin_internal.cierres_comerciales_v57%ROWTYPE; sup cln_admin_internal.supervision_v50%ROWTYPE; persona uuid; pr numeric; a numeric; saldo numeric; ultima date; ultimo numeric; prod numeric; bono numeric; reversible numeric; pagada boolean; d jsonb; line record; solicitudes jsonb:='[]'::jsonb; solicitud uuid; costo numeric; deprec numeric; cobro_com numeric;
BEGIN
 IF p_tipo IS NULL OR p_tipo NOT IN ('devolucion','depurada') OR p_id IS NULL OR p_op IS NULL OR p_fecha IS NULL OR p_fecha>(now() AT TIME ZONE 'America/El_Salvador')::date OR length(coalesce(trim(p_motivo),'')) NOT BETWEEN 3 AND 1000 OR jsonb_typeof(p_datos) IS DISTINCT FROM 'object' OR octet_length(p_datos::text)>10000 THEN RAISE EXCEPTION 'Datos inválidos';END IF;
 IF EXISTS(SELECT 1 FROM jsonb_object_keys(p_datos) k WHERE k NOT IN ('estado_mercaderia','costo','depreciacion')) THEN RAISE EXCEPTION 'Campo no permitido';END IF;
 IF p_tipo='devolucion' AND length(coalesce(trim(p_datos->>'estado_mercaderia'),'')) NOT BETWEEN 2 AND 500 THEN RAISE EXCEPTION 'Indique el estado de la mercadería';END IF;
 IF p_tipo='depurada' THEN
 IF coalesce(p_datos->>'costo','') !~ '^[0-9]{1,10}([.][0-9]{1,2})?$' OR coalesce(p_datos->>'depreciacion','') !~ '^[0-9]{1,10}([.][0-9]{1,2})?$' THEN RAISE EXCEPTION 'Costo y depreciación requeridos';END IF;
 costo:=(p_datos->>'costo')::numeric;deprec:=(p_datos->>'depreciacion')::numeric;
 IF deprec>costo THEN RAISE EXCEPTION 'Depreciación supera costo';END IF;
 END IF;
 PERFORM pg_advisory_xact_lock(hashtextextended(p_op::text,57));
 SELECT * INTO e FROM cln_admin_internal.cierres_comerciales_v57 WHERE op_id=p_op;
 IF FOUND THEN
 IF (e.contrato_id,e.tipo,e.fecha,e.motivo,e.actor,e.datos->'captura') IS DISTINCT FROM (p_id,p_tipo,p_fecha,trim(p_motivo),u,p_datos) THEN RAISE EXCEPTION 'Operación repetida con otros datos';END IF;
 RETURN jsonb_build_object('guardado',true,'repetido',true);
 END IF;
 SELECT * INTO c FROM public.inv_contratos WHERE id=p_id FOR UPDATE;
 IF NOT FOUND OR c.estado<>'confirmado' OR c.modalidad<>'credito' THEN RAISE EXCEPTION 'Contrato no válido';END IF;
 SELECT * INTO v FROM public.inv_ventas WHERE id=c.venta_id FOR UPDATE;
 IF NOT FOUND OR v.estado<>'registrada' OR v.anulada_en IS NOT NULL THEN RAISE EXCEPTION 'Venta no vigente';END IF;
 IF EXISTS(SELECT 1 FROM cln_admin_internal.cierres_comerciales_v57 WHERE contrato_id=p_id) THEN RAISE EXCEPTION 'Cuenta ya cerrada';END IF;
 IF EXISTS(SELECT 1 FROM public.inv_returns rr JOIN public.inv_venta_detalles vd ON vd.id=rr.venta_detalle_id WHERE vd.venta_id=v.id AND rr.estado IN ('pendiente','aprobada')) THEN RAISE EXCEPTION 'Existe devolución de inventario previa; requiere conciliación';END IF;
 SELECT coalesce(sum(monto),0),max(fecha),coalesce(sum(comision_cobro),0) INTO a,ultima,cobro_com FROM public.cln_route_payments WHERE contrato_id=p_id;
 SELECT coalesce(sum(monto),0) INTO pr FROM public.inv_contrato_primas WHERE contrato_id=p_id AND estado='recibida';
 saldo:=v.total-pr-a;
 IF saldo<0 OR (p_tipo='depurada' AND saldo=0) THEN RAISE EXCEPTION 'Saldo no válido para este cierre';END IF;
 IF p_fecha<greatest(c.fecha,ultima,(SELECT max((fecha_recibida AT TIME ZONE 'America/El_Salvador')::date) FROM public.inv_contrato_primas WHERE contrato_id=p_id AND estado='recibida')) THEN RAISE EXCEPTION 'Fecha anterior a venta o último abono';END IF;
 SELECT monto INTO ultimo FROM public.cln_route_payments WHERE contrato_id=p_id ORDER BY fecha DESC,creado_en DESC,id DESC LIMIT 1;
 SELECT id INTO persona FROM public.cln_payroll_people WHERE vendedor_id=c.vendedor_id;
 IF persona IS NULL THEN RAISE EXCEPTION 'Vendedor sin planilla vinculada';END IF;
 SELECT coalesce(pp.bono,0),coalesce(bb.bono,0) INTO prod,bono FROM cln_admin_internal.contract_productivity_v39 pp LEFT JOIN cln_admin_internal.contract_battery_bonus_v39 bb USING(contrato_id) WHERE pp.contrato_id=p_id;
 IF NOT FOUND OR c.comision_total<prod THEN RAISE EXCEPTION 'Comisión requiere conciliación';END IF;
 reversible:=c.comision_total-prod;
 pagada:=c.comision_estado='pagada';
 IF pagada IS DISTINCT FROM EXISTS(SELECT 1 FROM cln_admin_internal.commission_payments WHERE contrato_id=p_id) THEN RAISE EXCEPTION 'Pago de comisión requiere conciliación';END IF;
 SELECT * INTO sup FROM cln_admin_internal.supervision_v50 WHERE contrato_id=p_id;
 IF sup.revertido_en IS NOT NULL THEN RAISE EXCEPTION 'Supervisión ya revertida';END IF;
 d:=cln_admin_internal.datos_tarjeta_v52(p_id)||jsonb_build_object('captura',p_datos,'total_abonado',pr+a,'comision_vendedor_original',c.comision_total,'comision_vendedor_base_y_bateria',reversible,'bono_bateria',bono,'bono_productividad',prod,'comision_cobrador_registrada',cobro_com,'comision_vendedor_pagada',coalesce((SELECT sum(cp.monto) FROM cln_admin_internal.commission_payments cp WHERE cp.contrato_id=p_id AND cp.fecha_pago<=p_fecha),0),'comision_supervisor',coalesce(sup.comision,0),'costo',costo,'depreciacion',deprec);
 IF p_tipo='devolucion' THEN
 FOR line IN SELECT id,cantidad FROM public.inv_venta_detalles WHERE venta_id=v.id ORDER BY id LOOP
  solicitud:=public.inv_solicitar_devolucion_venta(line.id,line.cantidad,trim(p_motivo)||' · '||trim(p_datos->>'estado_mercaderia'));
  solicitudes:=solicitudes||jsonb_build_array(solicitud);
 END LOOP;
 IF jsonb_array_length(solicitudes)=0 THEN RAISE EXCEPTION 'Venta sin artículos';END IF;
 d:=d||jsonb_build_object('solicitudes_inventario',solicitudes,'detalle_comision_anterior',(SELECT jsonb_agg(jsonb_build_object('id',id,'comision',comision_linea)) FROM public.inv_contrato_detalles WHERE contrato_id=p_id));
 END IF;
 INSERT INTO cln_admin_internal.cierres_comerciales_v57(contrato_id,op_id,tipo,fecha,fecha_venta,valor,prima,abonos,saldo,ultimo_abono,datos,motivo,actor)
 VALUES(p_id,p_op,p_tipo,p_fecha,c.fecha,v.total,pr,a,saldo,coalesce(ultimo,pr),d,trim(p_motivo),u);
 IF p_tipo='devolucion' THEN
 INSERT INTO cln_admin_internal.reversiones_devolucion_v57 VALUES(p_id,persona,'vendedor',p_fecha,reversible,CASE WHEN pagada THEN 'descuento_planilla' ELSE 'pendiente_revertida' END,jsonb_build_object('comision_original',c.comision_total,'bateria',bono,'productividad',prod));
 IF NOT pagada THEN
 UPDATE public.inv_contrato_detalles SET comision_linea=0 WHERE contrato_id=p_id;
 UPDATE public.inv_contratos SET comision_total=prod,actualizado_en=clock_timestamp() WHERE id=p_id;
 END IF;
 -- Regla confirmada por el usuario: revertir el 1 % de la supervisión efectivamente registrada.
 IF sup.contrato_id IS NOT NULL THEN
 INSERT INTO cln_admin_internal.reversiones_devolucion_v57(contrato_id,persona_id,concepto,fecha,monto,modalidad,datos)
 VALUES(p_id,sup.persona_id,'supervisor',p_fecha,sup.comision,'descuento_planilla',jsonb_build_object('total_supervisado',sup.total));
 END IF;
 END IF;
 RETURN jsonb_build_object('guardado',true);
END $function$
;
