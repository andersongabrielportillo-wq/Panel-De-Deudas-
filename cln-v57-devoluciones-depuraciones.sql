
CREATE TABLE cln_admin_internal.reversiones_devolucion_v57(
 contrato_id uuid NOT NULL REFERENCES cln_admin_internal.cierres_comerciales_v57(contrato_id),
 persona_id uuid NOT NULL REFERENCES public.cln_payroll_people(id),
 concepto text NOT NULL CHECK(concepto IN ('vendedor','supervisor')),
 fecha date NOT NULL,monto numeric NOT NULL CHECK(monto>=0),
 modalidad text NOT NULL CHECK(modalidad IN ('pendiente_revertida','descuento_planilla')),
 datos jsonb NOT NULL, PRIMARY KEY(contrato_id,concepto)
);
ALTER TABLE cln_admin_internal.reversiones_devolucion_v57 ENABLE ROW LEVEL SECURITY;
REVOKE ALL ON cln_admin_internal.reversiones_devolucion_v57 FROM PUBLIC,anon,authenticated;
CREATE OR REPLACE FUNCTION cln_admin_internal.registrar_cierre_v57(p_id uuid,p_tipo text,p_fecha date,p_motivo text,p_datos jsonb,p_op uuid)
RETURNS jsonb LANGUAGE plpgsql SECURITY DEFINER SET search_path='' AS $$
DECLARE u uuid:=cln_admin_internal.autorizar_tarjeta_v54(); c public.inv_contratos%ROWTYPE; v public.inv_ventas%ROWTYPE; e cln_admin_internal.cierres_comerciales_v57%ROWTYPE; sup cln_admin_internal.supervision_v50%ROWTYPE; persona uuid; pr numeric; a numeric; saldo numeric; ultima date; ultimo numeric; prod numeric; bono numeric; reversible numeric; pagada boolean; d jsonb; line record; solicitudes jsonb:='[]'::jsonb; solicitud uuid; costo numeric; deprec numeric; cobro_com numeric; abonado_cliente numeric; descuento_vendedor numeric;
BEGIN
 IF p_tipo IS NULL OR p_tipo NOT IN ('devolucion','depurada') OR p_id IS NULL OR p_op IS NULL OR p_fecha IS NULL OR p_fecha>(now() AT TIME ZONE 'America/El_Salvador')::date OR length(coalesce(trim(p_motivo),'')) NOT BETWEEN 3 AND 1000 OR jsonb_typeof(p_datos) IS DISTINCT FROM 'object' OR octet_length(p_datos::text)>10000 THEN RAISE EXCEPTION 'Datos inválidos';END IF;
 IF EXISTS(SELECT 1 FROM jsonb_object_keys(p_datos) k WHERE k NOT IN ('estado_mercaderia','costo','depreciacion','total_abonado_cliente')) THEN RAISE EXCEPTION 'Campo no permitido';END IF;
 IF p_tipo='devolucion' AND length(coalesce(trim(p_datos->>'estado_mercaderia'),'')) NOT BETWEEN 2 AND 500 THEN RAISE EXCEPTION 'Indique el estado de la mercadería';END IF;
 IF coalesce(p_datos->>'total_abonado_cliente','') !~ '^[0-9]{1,10}([.][0-9]{1,2})?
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
 abonado_cliente:=(p_datos->>'total_abonado_cliente')::numeric; IF abonado_cliente>v.total THEN RAISE EXCEPTION 'El monto cancelado no puede superar el valor de la venta';END IF;
 IF saldo<0 OR (p_tipo='depurada' AND saldo=0) THEN RAISE EXCEPTION 'Saldo no válido para este cierre';END IF;
 IF p_fecha<greatest(c.fecha,ultima,(SELECT max((fecha_recibida AT TIME ZONE 'America/El_Salvador')::date) FROM public.inv_contrato_primas WHERE contrato_id=p_id AND estado='recibida')) THEN RAISE EXCEPTION 'Fecha anterior a venta o último abono';END IF;
 SELECT monto INTO ultimo FROM public.cln_route_payments WHERE contrato_id=p_id ORDER BY fecha DESC,creado_en DESC,id DESC LIMIT 1;
 SELECT id INTO persona FROM public.cln_payroll_people WHERE vendedor_id=c.vendedor_id;
 IF persona IS NULL THEN RAISE EXCEPTION 'Vendedor sin planilla vinculada';END IF;
 SELECT coalesce(pp.bono,0),coalesce(bb.bono,0) INTO prod,bono FROM cln_admin_internal.contract_productivity_v39 pp LEFT JOIN cln_admin_internal.contract_battery_bonus_v39 bb USING(contrato_id) WHERE pp.contrato_id=p_id;
 IF NOT FOUND OR c.comision_total<prod THEN RAISE EXCEPTION 'Comisión requiere conciliación';END IF;
 reversible:=c.comision_total-prod;
 abonado_cliente:=coalesce(abonado_cliente,0);
 pagada:=c.comision_estado='pagada';
 IF pagada IS DISTINCT FROM EXISTS(SELECT 1 FROM cln_admin_internal.commission_payments WHERE contrato_id=p_id) THEN RAISE EXCEPTION 'Pago de comisión requiere conciliación';END IF;
 SELECT * INTO sup FROM cln_admin_internal.supervision_v50 WHERE contrato_id=p_id;
 IF sup.revertido_en IS NOT NULL THEN RAISE EXCEPTION 'Supervisión ya revertida';END IF;
 d:=cln_admin_internal.datos_tarjeta_v52(p_id)||jsonb_build_object('captura',p_datos,'total_abonado',pr+a,'total_abonado_cliente_capturado',abonado_cliente,'comision_vendedor_original',c.comision_total,'comision_vendedor_base_y_bateria',reversible,'bono_bateria',bono,'bono_productividad',prod,'comision_cobrador_registrada',cobro_com,'comision_supervisor',coalesce(sup.comision,0),'costo',costo,'depreciacion',deprec);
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
 descuento_vendedor:=greatest(reversible-abonado_cliente,0);
 INSERT INTO cln_admin_internal.reversiones_devolucion_v57 VALUES(p_id,persona,'vendedor',p_fecha,descuento_vendedor,'descuento_planilla',jsonb_build_object('comision_original',c.comision_total,'comision_reversible',reversible,'monto_cancelado',abonado_cliente,'descuento_calculado',descuento_vendedor,'bateria',bono,'productividad',prod));
 IF NOT pagada THEN
 UPDATE public.inv_contrato_detalles SET comision_linea=0 WHERE contrato_id=p_id;
 UPDATE public.inv_contratos SET comision_total=prod,actualizado_en=clock_timestamp() WHERE id=p_id;
 END IF;
 IF sup.contrato_id IS NOT NULL THEN
 INSERT INTO cln_admin_internal.reversiones_devolucion_v57 VALUES(p_id,sup.persona_id,'supervisor',p_fecha,round(v.total*0.01,2),'descuento_planilla',jsonb_build_object('total_supervisado',v.total,'porcentaje',1));
 END IF;
 RETURN jsonb_build_object('guardado',true);
END $$;
CREATE OR REPLACE FUNCTION public.cln_registrar_cierre_v57(p_id uuid,p_tipo text,p_fecha date,p_motivo text,p_datos jsonb,p_op uuid)
RETURNS jsonb LANGUAGE sql SECURITY INVOKER SET search_path='' AS $$SELECT cln_admin_internal.registrar_cierre_v57(p_id,p_tipo,p_fecha,p_motivo,p_datos,p_op)$$;
REVOKE ALL ON FUNCTION cln_admin_internal.registrar_cierre_v57(uuid,text,date,text,jsonb,uuid) FROM PUBLIC,anon;
REVOKE ALL ON FUNCTION public.cln_registrar_cierre_v57(uuid,text,date,text,jsonb,uuid) FROM PUBLIC,anon;
GRANT EXECUTE ON FUNCTION cln_admin_internal.registrar_cierre_v57(uuid,text,date,text,jsonb,uuid) TO authenticated;
GRANT EXECUTE ON FUNCTION public.cln_registrar_cierre_v57(uuid,text,date,text,jsonb,uuid) TO authenticated;
-- Prevent later voids from creating a second reversal.
CREATE OR REPLACE FUNCTION cln_admin_internal.proteger_cierre_v57()
RETURNS trigger LANGUAGE plpgsql SECURITY DEFINER SET search_path='' AS $$
BEGIN
 IF OLD.estado IS DISTINCT FROM NEW.estado AND EXISTS(SELECT 1 FROM public.inv_contratos c JOIN cln_admin_internal.cierres_comerciales_v57 e ON e.contrato_id=c.id WHERE c.venta_id=OLD.id) THEN RAISE EXCEPTION 'Venta con cierre comercial; requiere conciliación';END IF;
 RETURN NEW;
END $$;
REVOKE ALL ON FUNCTION cln_admin_internal.proteger_cierre_v57() FROM PUBLIC,anon,authenticated;
CREATE TRIGGER cln_proteger_cierre_v57 BEFORE UPDATE OF estado ON public.inv_ventas FOR EACH ROW EXECUTE FUNCTION cln_admin_internal.proteger_cierre_v57();
CREATE OR REPLACE FUNCTION cln_admin_internal.descuentos_devolucion_v57(p_persona uuid,p_desde date,p_hasta date)
RETURNS jsonb LANGUAGE plpgsql STABLE SECURITY DEFINER SET search_path='' AS $$
BEGIN
 PERFORM cln_admin_internal.autorizar_tarjeta_v54();
 IF NOT EXISTS(SELECT 1 FROM public.inv_members WHERE user_id=auth.uid() AND rol='admin') THEN RAISE EXCEPTION 'Planillas: acceso reservado al administrador';END IF;
 IF p_persona IS NULL OR p_desde IS NULL OR p_hasta IS NULL OR p_hasta<p_desde OR p_hasta-p_desde>366 THEN RAISE EXCEPTION 'Período inválido';END IF;
 RETURN (SELECT jsonb_build_object('descuentos_centavos',coalesce(sum(r.monto*100) FILTER(WHERE modalidad='descuento_planilla'),0),'revertidas_centavos',coalesce(sum(r.monto*100) FILTER(WHERE modalidad='pendiente_revertida'),0),'filas',coalesce(jsonb_agg(jsonb_build_object('fecha',r.fecha,'concepto',r.concepto,'monto',r.monto,'modalidad',r.modalidad,'cliente',c.datos->>'cliente','articulo',c.datos->>'articulo') ORDER BY r.fecha,r.contrato_id,r.concepto),'[]'::jsonb)) FROM cln_admin_internal.reversiones_devolucion_v57 r JOIN cln_admin_internal.cierres_comerciales_v57 c USING(contrato_id) WHERE r.persona_id=p_persona AND r.fecha BETWEEN p_desde AND p_hasta);
END $$;
CREATE OR REPLACE FUNCTION public.cln_descuentos_devolucion_v57(p_persona uuid,p_desde date,p_hasta date)
RETURNS jsonb LANGUAGE sql SECURITY INVOKER SET search_path='' AS $$SELECT cln_admin_internal.descuentos_devolucion_v57(p_persona,p_desde,p_hasta)$$;
REVOKE ALL ON FUNCTION cln_admin_internal.descuentos_devolucion_v57(uuid,date,date) FROM PUBLIC,anon;
REVOKE ALL ON FUNCTION public.cln_descuentos_devolucion_v57(uuid,date,date) FROM PUBLIC,anon;
GRANT EXECUTE ON FUNCTION cln_admin_internal.descuentos_devolucion_v57(uuid,date,date) TO authenticated;
GRANT EXECUTE ON FUNCTION public.cln_descuentos_devolucion_v57(uuid,date,date) TO authenticated;
CREATE OR REPLACE FUNCTION cln_admin_internal.comisiones_desglose_v39(p_persona uuid, p_desde date, p_hasta date, p_pagina integer)
 RETURNS jsonb
 LANGUAGE plpgsql
 STABLE SECURITY DEFINER
 SET search_path TO ''
AS $function$
DECLARE b jsonb; r jsonb; totals jsonb;
BEGIN
 PERFORM cln_admin_internal.autorizar_cartera_v37();
 b:=cln_admin_internal.consultar_comisiones_planilla(p_persona,p_desde,p_hasta,p_pagina);
 IF b->>'vinculado'<>'true' THEN RETURN b; END IF;
 SELECT coalesce(jsonb_agg(x||jsonb_build_object('bono_baterias',coalesce(s.bono,0),'unidades_bateria',coalesce(s.unidades,0),'bono_productividad',coalesce(p.bono,0),'numero_venta_quincena',p.numero_venta,'inicio_quincena',p.inicio_quincena,'comision_base',(x->>'comision')::numeric-coalesce(s.bono,0)-coalesce(p.bono,0)) ORDER BY ord),'[]'::jsonb) INTO r
 FROM jsonb_array_elements(b->'filas') WITH ORDINALITY z(x,ord) LEFT JOIN cln_admin_internal.contract_battery_bonus_v39 s ON s.contrato_id=(x->>'contrato_id')::uuid AND NOT EXISTS(SELECT 1 FROM cln_admin_internal.reversiones_devolucion_v57 rv WHERE rv.contrato_id=s.contrato_id AND rv.concepto='vendedor' AND rv.modalidad='pendiente_revertida') LEFT JOIN cln_admin_internal.contract_productivity_v39 p ON p.contrato_id=(x->>'contrato_id')::uuid;
 SELECT jsonb_build_object('base_periodo',coalesce(sum(c.comision_total-coalesce(s.bono,0)-coalesce(p.bono,0)) FILTER(WHERE c.fecha BETWEEN p_desde AND p_hasta),0),'bono_periodo',coalesce(sum(s.bono) FILTER(WHERE c.fecha BETWEEN p_desde AND p_hasta),0),'productividad_periodo',coalesce(sum(p.bono) FILTER(WHERE c.fecha BETWEEN p_desde AND p_hasta),0),'ventas_periodo',count(*) FILTER(WHERE c.fecha BETWEEN p_desde AND p_hasta),'productividad_pendiente',coalesce(sum(p.bono) FILTER(WHERE c.comision_estado='pendiente' AND c.fecha<=p_hasta),0),'unidades_periodo',coalesce(sum(s.unidades) FILTER(WHERE c.fecha BETWEEN p_desde AND p_hasta),0),'bono_pendiente',coalesce(sum(s.bono) FILTER(WHERE c.comision_estado='pendiente' AND c.fecha<=p_hasta),0),'base_pendiente',coalesce(sum(c.comision_total-coalesce(s.bono,0)-coalesce(p.bono,0)) FILTER(WHERE c.comision_estado='pendiente' AND c.fecha<=p_hasta),0))
 INTO totals FROM public.inv_contratos c JOIN public.inv_ventas v ON v.id=c.venta_id JOIN public.cln_payroll_people w ON w.vendedor_id=c.vendedor_id LEFT JOIN cln_admin_internal.contract_battery_bonus_v39 s ON s.contrato_id=c.id AND NOT EXISTS(SELECT 1 FROM cln_admin_internal.reversiones_devolucion_v57 rv WHERE rv.contrato_id=s.contrato_id AND rv.concepto='vendedor' AND rv.modalidad='pendiente_revertida') LEFT JOIN cln_admin_internal.contract_productivity_v39 p ON p.contrato_id=c.id
 WHERE w.id=p_persona AND c.estado='confirmado' AND v.estado='registrada' AND v.anulada_en IS NULL;
 RETURN b||totals||jsonb_build_object('filas',r);
END $function$
;
CREATE OR REPLACE FUNCTION cln_admin_internal.supervision_report_v50(p_desde date, p_hasta date, p_pagina integer)
 RETURNS jsonb
 LANGUAGE plpgsql
 STABLE SECURITY DEFINER
 SET search_path TO ''
AS $function$
DECLARE n int; rows jsonb; credits numeric; debits numeric;
BEGIN
 PERFORM cln_admin_internal.autorizar_cartera_v37();
 IF p_desde IS NULL OR p_hasta IS NULL OR p_hasta<p_desde OR p_hasta-p_desde>366 OR p_pagina IS NULL OR p_pagina NOT BETWEEN 0 AND 10000 THEN RAISE EXCEPTION 'Período inválido';END IF;
 WITH events AS (
  SELECT s.contrato_id,s.fecha,'Supervisión'::text tipo,s.comision monto,s.total,cl.nombre cliente,v.nombre vendedor,p.nombre_operativo supervisor,NULL::text motivo FROM cln_admin_internal.supervision_v50 s JOIN public.inv_contratos c ON c.id=s.contrato_id JOIN public.inv_clientes cl ON cl.id=c.cliente_id JOIN public.inv_vendedores v ON v.id=c.vendedor_id JOIN public.cln_payroll_people p ON p.id=s.persona_id
  UNION ALL
  SELECT s.contrato_id,(s.revertido_en AT TIME ZONE 'America/El_Salvador')::date,'Anulación',-s.comision,s.total,cl.nombre,v.nombre,p.nombre_operativo,s.motivo_reversion FROM cln_admin_internal.supervision_v50 s JOIN public.inv_contratos c ON c.id=s.contrato_id JOIN public.inv_clientes cl ON cl.id=c.cliente_id JOIN public.inv_vendedores v ON v.id=c.vendedor_id JOIN public.cln_payroll_people p ON p.id=s.persona_id WHERE s.revertido_en IS NOT NULL
  UNION ALL
  SELECT rv.contrato_id,rv.fecha,'Devolución',-rv.monto,s.total,cl.nombre,v.nombre,p.nombre_operativo,e.motivo FROM cln_admin_internal.reversiones_devolucion_v57 rv JOIN cln_admin_internal.cierres_comerciales_v57 e USING(contrato_id) JOIN cln_admin_internal.supervision_v50 s USING(contrato_id) JOIN public.inv_contratos c ON c.id=rv.contrato_id JOIN public.inv_clientes cl ON cl.id=c.cliente_id JOIN public.inv_vendedores v ON v.id=c.vendedor_id JOIN public.cln_payroll_people p ON p.id=rv.persona_id WHERE rv.concepto='supervisor'
 ),base AS (SELECT * FROM events WHERE fecha BETWEEN p_desde AND p_hasta),pag AS (SELECT * FROM base ORDER BY fecha DESC,contrato_id,tipo LIMIT 50 OFFSET p_pagina*50)
 SELECT (SELECT count(*) FROM base),(SELECT coalesce(sum(monto),0) FROM base WHERE tipo='Supervisión'),(SELECT coalesce(sum(monto),0) FROM base WHERE tipo IN ('Anulación','Devolución')),(SELECT coalesce(jsonb_agg(to_jsonb(pag) ORDER BY fecha DESC,contrato_id,tipo),'[]'::jsonb) FROM pag) INTO n,credits,debits,rows;
 RETURN jsonb_build_object('filas',rows,'total',n,'hay_mas',n>(p_pagina+1)*50,'supervision',credits,'reversiones',debits,'neto',credits+debits);
END $function$
;
CREATE OR REPLACE FUNCTION cln_admin_internal.calcular_libro_v57(p_desde date, p_hasta date)
 RETURNS jsonb
 LANGUAGE sql
 STABLE
 SET search_path TO ''
AS $function$
WITH ventas AS (
 SELECT v.id,v.total,v.modalidad FROM public.inv_ventas v
 WHERE v.fecha BETWEEN p_desde AND p_hasta AND v.estado='registrada' AND v.anulada_en IS NULL
 AND NOT EXISTS(SELECT 1 FROM public.inv_contratos c JOIN cln_admin_internal.cierres_comerciales_v57 e ON e.contrato_id=c.id WHERE c.venta_id=v.id AND e.fecha<=p_hasta)
), cierres AS (
 SELECT * FROM cln_admin_internal.cierres_comerciales_v57 WHERE fecha BETWEEN p_desde AND p_hasta
), clases AS (
 SELECT 'ventas' tipo,count(*) cantidad,coalesce(sum(total),0) monto,0::numeric prima,0::numeric abonos,0::numeric saldo FROM ventas
 UNION ALL SELECT k.tipo,count(c.contrato_id),coalesce(sum(c.valor),0),coalesce(sum(c.prima),0),coalesce(sum(c.abonos),0),coalesce(sum(c.saldo),0)
 FROM (VALUES('cancelada'),('devolucion'),('depurada')) k(tipo) LEFT JOIN cierres c USING(tipo) GROUP BY k.tipo
)
SELECT jsonb_build_object('totales',(SELECT jsonb_object_agg(tipo,to_jsonb(clases)-'tipo') FROM clases),
'credito',(SELECT jsonb_build_object('cantidad',count(*),'monto',coalesce(sum(total),0)) FROM ventas WHERE modalidad='credito'),
'contado',(SELECT jsonb_build_object('cantidad',count(*),'monto',coalesce(sum(total),0)) FROM ventas WHERE modalidad='contado'),
'cierres',(SELECT coalesce(jsonb_agg(jsonb_build_object('tipo',tipo,'fecha',fecha,'fecha_venta',fecha_venta,'valor',valor,'prima',prima,'abonos',abonos,'saldo',saldo,'ultimo_abono',ultimo_abono,'cliente',datos->>'cliente','articulo',datos->>'articulo','ruta',datos->>'ruta','vendedor',datos->>'vendedor','dui',datos->>'dui','direccion',datos->>'direccion','motivo',motivo,'total_abonado',prima+abonos,'costo',datos->'costo','depreciacion',datos->'depreciacion','comision_cobrador',datos->'comision_cobrador_registrada','comision_vendedor',datos->'comision_vendedor_base_y_bateria','comision_supervisor',datos->'comision_supervisor','estado_mercaderia',datos->'captura'->>'estado_mercaderia') ORDER BY fecha DESC,contrato_id),'[]'::jsonb) FROM cierres),
'desde',p_desde,'hasta',p_hasta,'alcance','Registros operativos CL Nexus; cierres históricos del Excel pendientes de importar')
$function$
;
 THEN RAISE EXCEPTION 'Indique el total abonado por el cliente (prima y todos los abonos)';END IF;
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
 d:=cln_admin_internal.datos_tarjeta_v52(p_id)||jsonb_build_object('captura',p_datos,'total_abonado',pr+a,'comision_vendedor_original',c.comision_total,'comision_vendedor_base_y_bateria',reversible,'bono_bateria',bono,'bono_productividad',prod,'comision_cobrador_registrada',cobro_com,'comision_supervisor',coalesce(sup.comision,0),'costo',costo,'depreciacion',deprec);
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
 IF sup.contrato_id IS NOT NULL THEN
 INSERT INTO cln_admin_internal.reversiones_devolucion_v57 VALUES(p_id,sup.persona_id,'supervisor',p_fecha,sup.comision,'descuento_planilla',jsonb_build_object('total_supervisado',sup.total));
 END IF;
 END IF;
 RETURN jsonb_build_object('guardado',true);
END $$;
CREATE OR REPLACE FUNCTION public.cln_registrar_cierre_v57(p_id uuid,p_tipo text,p_fecha date,p_motivo text,p_datos jsonb,p_op uuid)
RETURNS jsonb LANGUAGE sql SECURITY INVOKER SET search_path='' AS $$SELECT cln_admin_internal.registrar_cierre_v57(p_id,p_tipo,p_fecha,p_motivo,p_datos,p_op)$$;
REVOKE ALL ON FUNCTION cln_admin_internal.registrar_cierre_v57(uuid,text,date,text,jsonb,uuid) FROM PUBLIC,anon;
REVOKE ALL ON FUNCTION public.cln_registrar_cierre_v57(uuid,text,date,text,jsonb,uuid) FROM PUBLIC,anon;
GRANT EXECUTE ON FUNCTION cln_admin_internal.registrar_cierre_v57(uuid,text,date,text,jsonb,uuid) TO authenticated;
GRANT EXECUTE ON FUNCTION public.cln_registrar_cierre_v57(uuid,text,date,text,jsonb,uuid) TO authenticated;
-- Prevent later voids from creating a second reversal.
CREATE OR REPLACE FUNCTION cln_admin_internal.proteger_cierre_v57()
RETURNS trigger LANGUAGE plpgsql SECURITY DEFINER SET search_path='' AS $$
BEGIN
 IF OLD.estado IS DISTINCT FROM NEW.estado AND EXISTS(SELECT 1 FROM public.inv_contratos c JOIN cln_admin_internal.cierres_comerciales_v57 e ON e.contrato_id=c.id WHERE c.venta_id=OLD.id) THEN RAISE EXCEPTION 'Venta con cierre comercial; requiere conciliación';END IF;
 RETURN NEW;
END $$;
REVOKE ALL ON FUNCTION cln_admin_internal.proteger_cierre_v57() FROM PUBLIC,anon,authenticated;
CREATE TRIGGER cln_proteger_cierre_v57 BEFORE UPDATE OF estado ON public.inv_ventas FOR EACH ROW EXECUTE FUNCTION cln_admin_internal.proteger_cierre_v57();
CREATE OR REPLACE FUNCTION cln_admin_internal.descuentos_devolucion_v57(p_persona uuid,p_desde date,p_hasta date)
RETURNS jsonb LANGUAGE plpgsql STABLE SECURITY DEFINER SET search_path='' AS $$
BEGIN
 PERFORM cln_admin_internal.autorizar_tarjeta_v54();
 IF NOT EXISTS(SELECT 1 FROM public.inv_members WHERE user_id=auth.uid() AND rol='admin') THEN RAISE EXCEPTION 'Planillas: acceso reservado al administrador';END IF;
 IF p_persona IS NULL OR p_desde IS NULL OR p_hasta IS NULL OR p_hasta<p_desde OR p_hasta-p_desde>366 THEN RAISE EXCEPTION 'Período inválido';END IF;
 RETURN (SELECT jsonb_build_object('descuentos_centavos',coalesce(sum(r.monto*100) FILTER(WHERE modalidad='descuento_planilla'),0),'revertidas_centavos',coalesce(sum(r.monto*100) FILTER(WHERE modalidad='pendiente_revertida'),0),'filas',coalesce(jsonb_agg(jsonb_build_object('fecha',r.fecha,'concepto',r.concepto,'monto',r.monto,'modalidad',r.modalidad,'cliente',c.datos->>'cliente','articulo',c.datos->>'articulo') ORDER BY r.fecha,r.contrato_id,r.concepto),'[]'::jsonb)) FROM cln_admin_internal.reversiones_devolucion_v57 r JOIN cln_admin_internal.cierres_comerciales_v57 c USING(contrato_id) WHERE r.persona_id=p_persona AND r.fecha BETWEEN p_desde AND p_hasta);
END $$;
CREATE OR REPLACE FUNCTION public.cln_descuentos_devolucion_v57(p_persona uuid,p_desde date,p_hasta date)
RETURNS jsonb LANGUAGE sql SECURITY INVOKER SET search_path='' AS $$SELECT cln_admin_internal.descuentos_devolucion_v57(p_persona,p_desde,p_hasta)$$;
REVOKE ALL ON FUNCTION cln_admin_internal.descuentos_devolucion_v57(uuid,date,date) FROM PUBLIC,anon;
REVOKE ALL ON FUNCTION public.cln_descuentos_devolucion_v57(uuid,date,date) FROM PUBLIC,anon;
GRANT EXECUTE ON FUNCTION cln_admin_internal.descuentos_devolucion_v57(uuid,date,date) TO authenticated;
GRANT EXECUTE ON FUNCTION public.cln_descuentos_devolucion_v57(uuid,date,date) TO authenticated;
CREATE OR REPLACE FUNCTION cln_admin_internal.comisiones_desglose_v39(p_persona uuid, p_desde date, p_hasta date, p_pagina integer)
 RETURNS jsonb
 LANGUAGE plpgsql
 STABLE SECURITY DEFINER
 SET search_path TO ''
AS $function$
DECLARE b jsonb; r jsonb; totals jsonb;
BEGIN
 PERFORM cln_admin_internal.autorizar_cartera_v37();
 b:=cln_admin_internal.consultar_comisiones_planilla(p_persona,p_desde,p_hasta,p_pagina);
 IF b->>'vinculado'<>'true' THEN RETURN b; END IF;
 SELECT coalesce(jsonb_agg(x||jsonb_build_object('bono_baterias',coalesce(s.bono,0),'unidades_bateria',coalesce(s.unidades,0),'bono_productividad',coalesce(p.bono,0),'numero_venta_quincena',p.numero_venta,'inicio_quincena',p.inicio_quincena,'comision_base',(x->>'comision')::numeric-coalesce(s.bono,0)-coalesce(p.bono,0)) ORDER BY ord),'[]'::jsonb) INTO r
 FROM jsonb_array_elements(b->'filas') WITH ORDINALITY z(x,ord) LEFT JOIN cln_admin_internal.contract_battery_bonus_v39 s ON s.contrato_id=(x->>'contrato_id')::uuid AND NOT EXISTS(SELECT 1 FROM cln_admin_internal.reversiones_devolucion_v57 rv WHERE rv.contrato_id=s.contrato_id AND rv.concepto='vendedor' AND rv.modalidad='pendiente_revertida') LEFT JOIN cln_admin_internal.contract_productivity_v39 p ON p.contrato_id=(x->>'contrato_id')::uuid;
 SELECT jsonb_build_object('base_periodo',coalesce(sum(c.comision_total-coalesce(s.bono,0)-coalesce(p.bono,0)) FILTER(WHERE c.fecha BETWEEN p_desde AND p_hasta),0),'bono_periodo',coalesce(sum(s.bono) FILTER(WHERE c.fecha BETWEEN p_desde AND p_hasta),0),'productividad_periodo',coalesce(sum(p.bono) FILTER(WHERE c.fecha BETWEEN p_desde AND p_hasta),0),'ventas_periodo',count(*) FILTER(WHERE c.fecha BETWEEN p_desde AND p_hasta),'productividad_pendiente',coalesce(sum(p.bono) FILTER(WHERE c.comision_estado='pendiente' AND c.fecha<=p_hasta),0),'unidades_periodo',coalesce(sum(s.unidades) FILTER(WHERE c.fecha BETWEEN p_desde AND p_hasta),0),'bono_pendiente',coalesce(sum(s.bono) FILTER(WHERE c.comision_estado='pendiente' AND c.fecha<=p_hasta),0),'base_pendiente',coalesce(sum(c.comision_total-coalesce(s.bono,0)-coalesce(p.bono,0)) FILTER(WHERE c.comision_estado='pendiente' AND c.fecha<=p_hasta),0))
 INTO totals FROM public.inv_contratos c JOIN public.inv_ventas v ON v.id=c.venta_id JOIN public.cln_payroll_people w ON w.vendedor_id=c.vendedor_id LEFT JOIN cln_admin_internal.contract_battery_bonus_v39 s ON s.contrato_id=c.id AND NOT EXISTS(SELECT 1 FROM cln_admin_internal.reversiones_devolucion_v57 rv WHERE rv.contrato_id=s.contrato_id AND rv.concepto='vendedor' AND rv.modalidad='pendiente_revertida') LEFT JOIN cln_admin_internal.contract_productivity_v39 p ON p.contrato_id=c.id
 WHERE w.id=p_persona AND c.estado='confirmado' AND v.estado='registrada' AND v.anulada_en IS NULL;
 RETURN b||totals||jsonb_build_object('filas',r);
END $function$
;
CREATE OR REPLACE FUNCTION cln_admin_internal.supervision_report_v50(p_desde date, p_hasta date, p_pagina integer)
 RETURNS jsonb
 LANGUAGE plpgsql
 STABLE SECURITY DEFINER
 SET search_path TO ''
AS $function$
DECLARE n int; rows jsonb; credits numeric; debits numeric;
BEGIN
 PERFORM cln_admin_internal.autorizar_cartera_v37();
 IF p_desde IS NULL OR p_hasta IS NULL OR p_hasta<p_desde OR p_hasta-p_desde>366 OR p_pagina IS NULL OR p_pagina NOT BETWEEN 0 AND 10000 THEN RAISE EXCEPTION 'Período inválido';END IF;
 WITH events AS (
  SELECT s.contrato_id,s.fecha,'Supervisión'::text tipo,s.comision monto,s.total,cl.nombre cliente,v.nombre vendedor,p.nombre_operativo supervisor,NULL::text motivo FROM cln_admin_internal.supervision_v50 s JOIN public.inv_contratos c ON c.id=s.contrato_id JOIN public.inv_clientes cl ON cl.id=c.cliente_id JOIN public.inv_vendedores v ON v.id=c.vendedor_id JOIN public.cln_payroll_people p ON p.id=s.persona_id
  UNION ALL
  SELECT s.contrato_id,(s.revertido_en AT TIME ZONE 'America/El_Salvador')::date,'Anulación',-s.comision,s.total,cl.nombre,v.nombre,p.nombre_operativo,s.motivo_reversion FROM cln_admin_internal.supervision_v50 s JOIN public.inv_contratos c ON c.id=s.contrato_id JOIN public.inv_clientes cl ON cl.id=c.cliente_id JOIN public.inv_vendedores v ON v.id=c.vendedor_id JOIN public.cln_payroll_people p ON p.id=s.persona_id WHERE s.revertido_en IS NOT NULL
  UNION ALL
  SELECT rv.contrato_id,rv.fecha,'Devolución',-rv.monto,s.total,cl.nombre,v.nombre,p.nombre_operativo,e.motivo FROM cln_admin_internal.reversiones_devolucion_v57 rv JOIN cln_admin_internal.cierres_comerciales_v57 e USING(contrato_id) JOIN cln_admin_internal.supervision_v50 s USING(contrato_id) JOIN public.inv_contratos c ON c.id=rv.contrato_id JOIN public.inv_clientes cl ON cl.id=c.cliente_id JOIN public.inv_vendedores v ON v.id=c.vendedor_id JOIN public.cln_payroll_people p ON p.id=rv.persona_id WHERE rv.concepto='supervisor'
 ),base AS (SELECT * FROM events WHERE fecha BETWEEN p_desde AND p_hasta),pag AS (SELECT * FROM base ORDER BY fecha DESC,contrato_id,tipo LIMIT 50 OFFSET p_pagina*50)
 SELECT (SELECT count(*) FROM base),(SELECT coalesce(sum(monto),0) FROM base WHERE tipo='Supervisión'),(SELECT coalesce(sum(monto),0) FROM base WHERE tipo IN ('Anulación','Devolución')),(SELECT coalesce(jsonb_agg(to_jsonb(pag) ORDER BY fecha DESC,contrato_id,tipo),'[]'::jsonb) FROM pag) INTO n,credits,debits,rows;
 RETURN jsonb_build_object('filas',rows,'total',n,'hay_mas',n>(p_pagina+1)*50,'supervision',credits,'reversiones',debits,'neto',credits+debits);
END $function$
;
CREATE OR REPLACE FUNCTION cln_admin_internal.calcular_libro_v57(p_desde date, p_hasta date)
 RETURNS jsonb
 LANGUAGE sql
 STABLE
 SET search_path TO ''
AS $function$
WITH ventas AS (
 SELECT v.id,v.total,v.modalidad FROM public.inv_ventas v
 WHERE v.fecha BETWEEN p_desde AND p_hasta AND v.estado='registrada' AND v.anulada_en IS NULL
 AND NOT EXISTS(SELECT 1 FROM public.inv_contratos c JOIN cln_admin_internal.cierres_comerciales_v57 e ON e.contrato_id=c.id WHERE c.venta_id=v.id AND e.fecha<=p_hasta)
), cierres AS (
 SELECT * FROM cln_admin_internal.cierres_comerciales_v57 WHERE fecha BETWEEN p_desde AND p_hasta
), clases AS (
 SELECT 'ventas' tipo,count(*) cantidad,coalesce(sum(total),0) monto,0::numeric prima,0::numeric abonos,0::numeric saldo FROM ventas
 UNION ALL SELECT k.tipo,count(c.contrato_id),coalesce(sum(c.valor),0),coalesce(sum(c.prima),0),coalesce(sum(c.abonos),0),coalesce(sum(c.saldo),0)
 FROM (VALUES('cancelada'),('devolucion'),('depurada')) k(tipo) LEFT JOIN cierres c USING(tipo) GROUP BY k.tipo
)
SELECT jsonb_build_object('totales',(SELECT jsonb_object_agg(tipo,to_jsonb(clases)-'tipo') FROM clases),
'credito',(SELECT jsonb_build_object('cantidad',count(*),'monto',coalesce(sum(total),0)) FROM ventas WHERE modalidad='credito'),
'contado',(SELECT jsonb_build_object('cantidad',count(*),'monto',coalesce(sum(total),0)) FROM ventas WHERE modalidad='contado'),
'cierres',(SELECT coalesce(jsonb_agg(jsonb_build_object('tipo',tipo,'fecha',fecha,'fecha_venta',fecha_venta,'valor',valor,'prima',prima,'abonos',abonos,'saldo',saldo,'ultimo_abono',ultimo_abono,'cliente',datos->>'cliente','articulo',datos->>'articulo','ruta',datos->>'ruta','vendedor',datos->>'vendedor','dui',datos->>'dui','direccion',datos->>'direccion','motivo',motivo,'total_abonado',prima+abonos,'costo',datos->'costo','depreciacion',datos->'depreciacion','comision_cobrador',datos->'comision_cobrador_registrada','comision_vendedor',datos->'comision_vendedor_base_y_bateria','comision_supervisor',datos->'comision_supervisor','estado_mercaderia',datos->'captura'->>'estado_mercaderia') ORDER BY fecha DESC,contrato_id),'[]'::jsonb) FROM cierres),
'desde',p_desde,'hasta',p_hasta,'alcance','Registros operativos CL Nexus; cierres históricos del Excel pendientes de importar')
$function$
;
 THEN RAISE EXCEPTION 'Indique el monto cancelado';END IF;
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
 IF p_tipo='devolucion' THEN abonado_cliente:=(p_datos->>'total_abonado_cliente')::numeric; IF abonado_cliente>v.total THEN RAISE EXCEPTION 'El total abonado no puede superar el valor de la venta';END IF; END IF;
 IF saldo<0 OR (p_tipo='depurada' AND saldo=0) THEN RAISE EXCEPTION 'Saldo no válido para este cierre';END IF;
 IF p_fecha<greatest(c.fecha,ultima,(SELECT max((fecha_recibida AT TIME ZONE 'America/El_Salvador')::date) FROM public.inv_contrato_primas WHERE contrato_id=p_id AND estado='recibida')) THEN RAISE EXCEPTION 'Fecha anterior a venta o último abono';END IF;
 SELECT monto INTO ultimo FROM public.cln_route_payments WHERE contrato_id=p_id ORDER BY fecha DESC,creado_en DESC,id DESC LIMIT 1;
 SELECT id INTO persona FROM public.cln_payroll_people WHERE vendedor_id=c.vendedor_id;
 IF persona IS NULL THEN RAISE EXCEPTION 'Vendedor sin planilla vinculada';END IF;
 SELECT coalesce(pp.bono,0),coalesce(bb.bono,0) INTO prod,bono FROM cln_admin_internal.contract_productivity_v39 pp LEFT JOIN cln_admin_internal.contract_battery_bonus_v39 bb USING(contrato_id) WHERE pp.contrato_id=p_id;
 IF NOT FOUND OR c.comision_total<prod THEN RAISE EXCEPTION 'Comisión requiere conciliación';END IF;
 reversible:=c.comision_total-prod;
 abonado_cliente:=coalesce(abonado_cliente,0);
 pagada:=c.comision_estado='pagada';
 IF pagada IS DISTINCT FROM EXISTS(SELECT 1 FROM cln_admin_internal.commission_payments WHERE contrato_id=p_id) THEN RAISE EXCEPTION 'Pago de comisión requiere conciliación';END IF;
 SELECT * INTO sup FROM cln_admin_internal.supervision_v50 WHERE contrato_id=p_id;
 IF sup.revertido_en IS NOT NULL THEN RAISE EXCEPTION 'Supervisión ya revertida';END IF;
 d:=cln_admin_internal.datos_tarjeta_v52(p_id)||jsonb_build_object('captura',p_datos,'total_abonado',pr+a,'total_abonado_cliente_capturado',abonado_cliente,'comision_vendedor_original',c.comision_total,'comision_vendedor_base_y_bateria',reversible,'bono_bateria',bono,'bono_productividad',prod,'comision_cobrador_registrada',cobro_com,'comision_supervisor',coalesce(sup.comision,0),'costo',costo,'depreciacion',deprec);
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
 descuento_vendedor:=CASE WHEN pagada THEN greatest(reversible-abonado_cliente,0) ELSE reversible END;
 INSERT INTO cln_admin_internal.reversiones_devolucion_v57 VALUES(p_id,persona,'vendedor',p_fecha,descuento_vendedor,CASE WHEN pagada THEN 'descuento_planilla' ELSE 'pendiente_revertida' END,jsonb_build_object('comision_original',c.comision_total,'comision_reversible',reversible,'total_abonado_cliente',abonado_cliente,'descuento_calculado',descuento_vendedor,'bateria',bono,'productividad',prod));
 IF NOT pagada THEN
 UPDATE public.inv_contrato_detalles SET comision_linea=0 WHERE contrato_id=p_id;
 UPDATE public.inv_contratos SET comision_total=prod,actualizado_en=clock_timestamp() WHERE id=p_id;
 END IF;
 IF sup.contrato_id IS NOT NULL THEN
 INSERT INTO cln_admin_internal.reversiones_devolucion_v57 VALUES(p_id,sup.persona_id,'supervisor',p_fecha,sup.comision,'descuento_planilla',jsonb_build_object('total_supervisado',sup.total));
 END IF;
 END IF;
 RETURN jsonb_build_object('guardado',true);
END $$;
CREATE OR REPLACE FUNCTION public.cln_registrar_cierre_v57(p_id uuid,p_tipo text,p_fecha date,p_motivo text,p_datos jsonb,p_op uuid)
RETURNS jsonb LANGUAGE sql SECURITY INVOKER SET search_path='' AS $$SELECT cln_admin_internal.registrar_cierre_v57(p_id,p_tipo,p_fecha,p_motivo,p_datos,p_op)$$;
REVOKE ALL ON FUNCTION cln_admin_internal.registrar_cierre_v57(uuid,text,date,text,jsonb,uuid) FROM PUBLIC,anon;
REVOKE ALL ON FUNCTION public.cln_registrar_cierre_v57(uuid,text,date,text,jsonb,uuid) FROM PUBLIC,anon;
GRANT EXECUTE ON FUNCTION cln_admin_internal.registrar_cierre_v57(uuid,text,date,text,jsonb,uuid) TO authenticated;
GRANT EXECUTE ON FUNCTION public.cln_registrar_cierre_v57(uuid,text,date,text,jsonb,uuid) TO authenticated;
-- Prevent later voids from creating a second reversal.
CREATE OR REPLACE FUNCTION cln_admin_internal.proteger_cierre_v57()
RETURNS trigger LANGUAGE plpgsql SECURITY DEFINER SET search_path='' AS $$
BEGIN
 IF OLD.estado IS DISTINCT FROM NEW.estado AND EXISTS(SELECT 1 FROM public.inv_contratos c JOIN cln_admin_internal.cierres_comerciales_v57 e ON e.contrato_id=c.id WHERE c.venta_id=OLD.id) THEN RAISE EXCEPTION 'Venta con cierre comercial; requiere conciliación';END IF;
 RETURN NEW;
END $$;
REVOKE ALL ON FUNCTION cln_admin_internal.proteger_cierre_v57() FROM PUBLIC,anon,authenticated;
CREATE TRIGGER cln_proteger_cierre_v57 BEFORE UPDATE OF estado ON public.inv_ventas FOR EACH ROW EXECUTE FUNCTION cln_admin_internal.proteger_cierre_v57();
CREATE OR REPLACE FUNCTION cln_admin_internal.descuentos_devolucion_v57(p_persona uuid,p_desde date,p_hasta date)
RETURNS jsonb LANGUAGE plpgsql STABLE SECURITY DEFINER SET search_path='' AS $$
BEGIN
 PERFORM cln_admin_internal.autorizar_tarjeta_v54();
 IF NOT EXISTS(SELECT 1 FROM public.inv_members WHERE user_id=auth.uid() AND rol='admin') THEN RAISE EXCEPTION 'Planillas: acceso reservado al administrador';END IF;
 IF p_persona IS NULL OR p_desde IS NULL OR p_hasta IS NULL OR p_hasta<p_desde OR p_hasta-p_desde>366 THEN RAISE EXCEPTION 'Período inválido';END IF;
 RETURN (SELECT jsonb_build_object('descuentos_centavos',coalesce(sum(r.monto*100) FILTER(WHERE modalidad='descuento_planilla'),0),'revertidas_centavos',coalesce(sum(r.monto*100) FILTER(WHERE modalidad='pendiente_revertida'),0),'filas',coalesce(jsonb_agg(jsonb_build_object('fecha',r.fecha,'concepto',r.concepto,'monto',r.monto,'modalidad',r.modalidad,'cliente',c.datos->>'cliente','articulo',c.datos->>'articulo') ORDER BY r.fecha,r.contrato_id,r.concepto),'[]'::jsonb)) FROM cln_admin_internal.reversiones_devolucion_v57 r JOIN cln_admin_internal.cierres_comerciales_v57 c USING(contrato_id) WHERE r.persona_id=p_persona AND r.fecha BETWEEN p_desde AND p_hasta);
END $$;
CREATE OR REPLACE FUNCTION public.cln_descuentos_devolucion_v57(p_persona uuid,p_desde date,p_hasta date)
RETURNS jsonb LANGUAGE sql SECURITY INVOKER SET search_path='' AS $$SELECT cln_admin_internal.descuentos_devolucion_v57(p_persona,p_desde,p_hasta)$$;
REVOKE ALL ON FUNCTION cln_admin_internal.descuentos_devolucion_v57(uuid,date,date) FROM PUBLIC,anon;
REVOKE ALL ON FUNCTION public.cln_descuentos_devolucion_v57(uuid,date,date) FROM PUBLIC,anon;
GRANT EXECUTE ON FUNCTION cln_admin_internal.descuentos_devolucion_v57(uuid,date,date) TO authenticated;
GRANT EXECUTE ON FUNCTION public.cln_descuentos_devolucion_v57(uuid,date,date) TO authenticated;
CREATE OR REPLACE FUNCTION cln_admin_internal.comisiones_desglose_v39(p_persona uuid, p_desde date, p_hasta date, p_pagina integer)
 RETURNS jsonb
 LANGUAGE plpgsql
 STABLE SECURITY DEFINER
 SET search_path TO ''
AS $function$
DECLARE b jsonb; r jsonb; totals jsonb;
BEGIN
 PERFORM cln_admin_internal.autorizar_cartera_v37();
 b:=cln_admin_internal.consultar_comisiones_planilla(p_persona,p_desde,p_hasta,p_pagina);
 IF b->>'vinculado'<>'true' THEN RETURN b; END IF;
 SELECT coalesce(jsonb_agg(x||jsonb_build_object('bono_baterias',coalesce(s.bono,0),'unidades_bateria',coalesce(s.unidades,0),'bono_productividad',coalesce(p.bono,0),'numero_venta_quincena',p.numero_venta,'inicio_quincena',p.inicio_quincena,'comision_base',(x->>'comision')::numeric-coalesce(s.bono,0)-coalesce(p.bono,0)) ORDER BY ord),'[]'::jsonb) INTO r
 FROM jsonb_array_elements(b->'filas') WITH ORDINALITY z(x,ord) LEFT JOIN cln_admin_internal.contract_battery_bonus_v39 s ON s.contrato_id=(x->>'contrato_id')::uuid AND NOT EXISTS(SELECT 1 FROM cln_admin_internal.reversiones_devolucion_v57 rv WHERE rv.contrato_id=s.contrato_id AND rv.concepto='vendedor' AND rv.modalidad='pendiente_revertida') LEFT JOIN cln_admin_internal.contract_productivity_v39 p ON p.contrato_id=(x->>'contrato_id')::uuid;
 SELECT jsonb_build_object('base_periodo',coalesce(sum(c.comision_total-coalesce(s.bono,0)-coalesce(p.bono,0)) FILTER(WHERE c.fecha BETWEEN p_desde AND p_hasta),0),'bono_periodo',coalesce(sum(s.bono) FILTER(WHERE c.fecha BETWEEN p_desde AND p_hasta),0),'productividad_periodo',coalesce(sum(p.bono) FILTER(WHERE c.fecha BETWEEN p_desde AND p_hasta),0),'ventas_periodo',count(*) FILTER(WHERE c.fecha BETWEEN p_desde AND p_hasta),'productividad_pendiente',coalesce(sum(p.bono) FILTER(WHERE c.comision_estado='pendiente' AND c.fecha<=p_hasta),0),'unidades_periodo',coalesce(sum(s.unidades) FILTER(WHERE c.fecha BETWEEN p_desde AND p_hasta),0),'bono_pendiente',coalesce(sum(s.bono) FILTER(WHERE c.comision_estado='pendiente' AND c.fecha<=p_hasta),0),'base_pendiente',coalesce(sum(c.comision_total-coalesce(s.bono,0)-coalesce(p.bono,0)) FILTER(WHERE c.comision_estado='pendiente' AND c.fecha<=p_hasta),0))
 INTO totals FROM public.inv_contratos c JOIN public.inv_ventas v ON v.id=c.venta_id JOIN public.cln_payroll_people w ON w.vendedor_id=c.vendedor_id LEFT JOIN cln_admin_internal.contract_battery_bonus_v39 s ON s.contrato_id=c.id AND NOT EXISTS(SELECT 1 FROM cln_admin_internal.reversiones_devolucion_v57 rv WHERE rv.contrato_id=s.contrato_id AND rv.concepto='vendedor' AND rv.modalidad='pendiente_revertida') LEFT JOIN cln_admin_internal.contract_productivity_v39 p ON p.contrato_id=c.id
 WHERE w.id=p_persona AND c.estado='confirmado' AND v.estado='registrada' AND v.anulada_en IS NULL;
 RETURN b||totals||jsonb_build_object('filas',r);
END $function$
;
CREATE OR REPLACE FUNCTION cln_admin_internal.supervision_report_v50(p_desde date, p_hasta date, p_pagina integer)
 RETURNS jsonb
 LANGUAGE plpgsql
 STABLE SECURITY DEFINER
 SET search_path TO ''
AS $function$
DECLARE n int; rows jsonb; credits numeric; debits numeric;
BEGIN
 PERFORM cln_admin_internal.autorizar_cartera_v37();
 IF p_desde IS NULL OR p_hasta IS NULL OR p_hasta<p_desde OR p_hasta-p_desde>366 OR p_pagina IS NULL OR p_pagina NOT BETWEEN 0 AND 10000 THEN RAISE EXCEPTION 'Período inválido';END IF;
 WITH events AS (
  SELECT s.contrato_id,s.fecha,'Supervisión'::text tipo,s.comision monto,s.total,cl.nombre cliente,v.nombre vendedor,p.nombre_operativo supervisor,NULL::text motivo FROM cln_admin_internal.supervision_v50 s JOIN public.inv_contratos c ON c.id=s.contrato_id JOIN public.inv_clientes cl ON cl.id=c.cliente_id JOIN public.inv_vendedores v ON v.id=c.vendedor_id JOIN public.cln_payroll_people p ON p.id=s.persona_id
  UNION ALL
  SELECT s.contrato_id,(s.revertido_en AT TIME ZONE 'America/El_Salvador')::date,'Anulación',-s.comision,s.total,cl.nombre,v.nombre,p.nombre_operativo,s.motivo_reversion FROM cln_admin_internal.supervision_v50 s JOIN public.inv_contratos c ON c.id=s.contrato_id JOIN public.inv_clientes cl ON cl.id=c.cliente_id JOIN public.inv_vendedores v ON v.id=c.vendedor_id JOIN public.cln_payroll_people p ON p.id=s.persona_id WHERE s.revertido_en IS NOT NULL
  UNION ALL
  SELECT rv.contrato_id,rv.fecha,'Devolución',-rv.monto,s.total,cl.nombre,v.nombre,p.nombre_operativo,e.motivo FROM cln_admin_internal.reversiones_devolucion_v57 rv JOIN cln_admin_internal.cierres_comerciales_v57 e USING(contrato_id) JOIN cln_admin_internal.supervision_v50 s USING(contrato_id) JOIN public.inv_contratos c ON c.id=rv.contrato_id JOIN public.inv_clientes cl ON cl.id=c.cliente_id JOIN public.inv_vendedores v ON v.id=c.vendedor_id JOIN public.cln_payroll_people p ON p.id=rv.persona_id WHERE rv.concepto='supervisor'
 ),base AS (SELECT * FROM events WHERE fecha BETWEEN p_desde AND p_hasta),pag AS (SELECT * FROM base ORDER BY fecha DESC,contrato_id,tipo LIMIT 50 OFFSET p_pagina*50)
 SELECT (SELECT count(*) FROM base),(SELECT coalesce(sum(monto),0) FROM base WHERE tipo='Supervisión'),(SELECT coalesce(sum(monto),0) FROM base WHERE tipo IN ('Anulación','Devolución')),(SELECT coalesce(jsonb_agg(to_jsonb(pag) ORDER BY fecha DESC,contrato_id,tipo),'[]'::jsonb) FROM pag) INTO n,credits,debits,rows;
 RETURN jsonb_build_object('filas',rows,'total',n,'hay_mas',n>(p_pagina+1)*50,'supervision',credits,'reversiones',debits,'neto',credits+debits);
END $function$
;
CREATE OR REPLACE FUNCTION cln_admin_internal.calcular_libro_v57(p_desde date, p_hasta date)
 RETURNS jsonb
 LANGUAGE sql
 STABLE
 SET search_path TO ''
AS $function$
WITH ventas AS (
 SELECT v.id,v.total,v.modalidad FROM public.inv_ventas v
 WHERE v.fecha BETWEEN p_desde AND p_hasta AND v.estado='registrada' AND v.anulada_en IS NULL
 AND NOT EXISTS(SELECT 1 FROM public.inv_contratos c JOIN cln_admin_internal.cierres_comerciales_v57 e ON e.contrato_id=c.id WHERE c.venta_id=v.id AND e.fecha<=p_hasta)
), cierres AS (
 SELECT * FROM cln_admin_internal.cierres_comerciales_v57 WHERE fecha BETWEEN p_desde AND p_hasta
), clases AS (
 SELECT 'ventas' tipo,count(*) cantidad,coalesce(sum(total),0) monto,0::numeric prima,0::numeric abonos,0::numeric saldo FROM ventas
 UNION ALL SELECT k.tipo,count(c.contrato_id),coalesce(sum(c.valor),0),coalesce(sum(c.prima),0),coalesce(sum(c.abonos),0),coalesce(sum(c.saldo),0)
 FROM (VALUES('cancelada'),('devolucion'),('depurada')) k(tipo) LEFT JOIN cierres c USING(tipo) GROUP BY k.tipo
)
SELECT jsonb_build_object('totales',(SELECT jsonb_object_agg(tipo,to_jsonb(clases)-'tipo') FROM clases),
'credito',(SELECT jsonb_build_object('cantidad',count(*),'monto',coalesce(sum(total),0)) FROM ventas WHERE modalidad='credito'),
'contado',(SELECT jsonb_build_object('cantidad',count(*),'monto',coalesce(sum(total),0)) FROM ventas WHERE modalidad='contado'),
'cierres',(SELECT coalesce(jsonb_agg(jsonb_build_object('tipo',tipo,'fecha',fecha,'fecha_venta',fecha_venta,'valor',valor,'prima',prima,'abonos',abonos,'saldo',saldo,'ultimo_abono',ultimo_abono,'cliente',datos->>'cliente','articulo',datos->>'articulo','ruta',datos->>'ruta','vendedor',datos->>'vendedor','dui',datos->>'dui','direccion',datos->>'direccion','motivo',motivo,'total_abonado',prima+abonos,'costo',datos->'costo','depreciacion',datos->'depreciacion','comision_cobrador',datos->'comision_cobrador_registrada','comision_vendedor',datos->'comision_vendedor_base_y_bateria','comision_supervisor',datos->'comision_supervisor','estado_mercaderia',datos->'captura'->>'estado_mercaderia') ORDER BY fecha DESC,contrato_id),'[]'::jsonb) FROM cierres),
'desde',p_desde,'hasta',p_hasta,'alcance','Registros operativos CL Nexus; cierres históricos del Excel pendientes de importar')
$function$
;
 THEN RAISE EXCEPTION 'Indique el total abonado por el cliente (prima y todos los abonos)';END IF;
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
 d:=cln_admin_internal.datos_tarjeta_v52(p_id)||jsonb_build_object('captura',p_datos,'total_abonado',pr+a,'comision_vendedor_original',c.comision_total,'comision_vendedor_base_y_bateria',reversible,'bono_bateria',bono,'bono_productividad',prod,'comision_cobrador_registrada',cobro_com,'comision_supervisor',coalesce(sup.comision,0),'costo',costo,'depreciacion',deprec);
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
 IF sup.contrato_id IS NOT NULL THEN
 INSERT INTO cln_admin_internal.reversiones_devolucion_v57 VALUES(p_id,sup.persona_id,'supervisor',p_fecha,sup.comision,'descuento_planilla',jsonb_build_object('total_supervisado',sup.total));
 END IF;
 END IF;
 RETURN jsonb_build_object('guardado',true);
END $$;
CREATE OR REPLACE FUNCTION public.cln_registrar_cierre_v57(p_id uuid,p_tipo text,p_fecha date,p_motivo text,p_datos jsonb,p_op uuid)
RETURNS jsonb LANGUAGE sql SECURITY INVOKER SET search_path='' AS $$SELECT cln_admin_internal.registrar_cierre_v57(p_id,p_tipo,p_fecha,p_motivo,p_datos,p_op)$$;
REVOKE ALL ON FUNCTION cln_admin_internal.registrar_cierre_v57(uuid,text,date,text,jsonb,uuid) FROM PUBLIC,anon;
REVOKE ALL ON FUNCTION public.cln_registrar_cierre_v57(uuid,text,date,text,jsonb,uuid) FROM PUBLIC,anon;
GRANT EXECUTE ON FUNCTION cln_admin_internal.registrar_cierre_v57(uuid,text,date,text,jsonb,uuid) TO authenticated;
GRANT EXECUTE ON FUNCTION public.cln_registrar_cierre_v57(uuid,text,date,text,jsonb,uuid) TO authenticated;
-- Prevent later voids from creating a second reversal.
CREATE OR REPLACE FUNCTION cln_admin_internal.proteger_cierre_v57()
RETURNS trigger LANGUAGE plpgsql SECURITY DEFINER SET search_path='' AS $$
BEGIN
 IF OLD.estado IS DISTINCT FROM NEW.estado AND EXISTS(SELECT 1 FROM public.inv_contratos c JOIN cln_admin_internal.cierres_comerciales_v57 e ON e.contrato_id=c.id WHERE c.venta_id=OLD.id) THEN RAISE EXCEPTION 'Venta con cierre comercial; requiere conciliación';END IF;
 RETURN NEW;
END $$;
REVOKE ALL ON FUNCTION cln_admin_internal.proteger_cierre_v57() FROM PUBLIC,anon,authenticated;
CREATE TRIGGER cln_proteger_cierre_v57 BEFORE UPDATE OF estado ON public.inv_ventas FOR EACH ROW EXECUTE FUNCTION cln_admin_internal.proteger_cierre_v57();
CREATE OR REPLACE FUNCTION cln_admin_internal.descuentos_devolucion_v57(p_persona uuid,p_desde date,p_hasta date)
RETURNS jsonb LANGUAGE plpgsql STABLE SECURITY DEFINER SET search_path='' AS $$
BEGIN
 PERFORM cln_admin_internal.autorizar_tarjeta_v54();
 IF NOT EXISTS(SELECT 1 FROM public.inv_members WHERE user_id=auth.uid() AND rol='admin') THEN RAISE EXCEPTION 'Planillas: acceso reservado al administrador';END IF;
 IF p_persona IS NULL OR p_desde IS NULL OR p_hasta IS NULL OR p_hasta<p_desde OR p_hasta-p_desde>366 THEN RAISE EXCEPTION 'Período inválido';END IF;
 RETURN (SELECT jsonb_build_object('descuentos_centavos',coalesce(sum(r.monto*100) FILTER(WHERE modalidad='descuento_planilla'),0),'revertidas_centavos',coalesce(sum(r.monto*100) FILTER(WHERE modalidad='pendiente_revertida'),0),'filas',coalesce(jsonb_agg(jsonb_build_object('fecha',r.fecha,'concepto',r.concepto,'monto',r.monto,'modalidad',r.modalidad,'cliente',c.datos->>'cliente','articulo',c.datos->>'articulo') ORDER BY r.fecha,r.contrato_id,r.concepto),'[]'::jsonb)) FROM cln_admin_internal.reversiones_devolucion_v57 r JOIN cln_admin_internal.cierres_comerciales_v57 c USING(contrato_id) WHERE r.persona_id=p_persona AND r.fecha BETWEEN p_desde AND p_hasta);
END $$;
CREATE OR REPLACE FUNCTION public.cln_descuentos_devolucion_v57(p_persona uuid,p_desde date,p_hasta date)
RETURNS jsonb LANGUAGE sql SECURITY INVOKER SET search_path='' AS $$SELECT cln_admin_internal.descuentos_devolucion_v57(p_persona,p_desde,p_hasta)$$;
REVOKE ALL ON FUNCTION cln_admin_internal.descuentos_devolucion_v57(uuid,date,date) FROM PUBLIC,anon;
REVOKE ALL ON FUNCTION public.cln_descuentos_devolucion_v57(uuid,date,date) FROM PUBLIC,anon;
GRANT EXECUTE ON FUNCTION cln_admin_internal.descuentos_devolucion_v57(uuid,date,date) TO authenticated;
GRANT EXECUTE ON FUNCTION public.cln_descuentos_devolucion_v57(uuid,date,date) TO authenticated;
CREATE OR REPLACE FUNCTION cln_admin_internal.comisiones_desglose_v39(p_persona uuid, p_desde date, p_hasta date, p_pagina integer)
 RETURNS jsonb
 LANGUAGE plpgsql
 STABLE SECURITY DEFINER
 SET search_path TO ''
AS $function$
DECLARE b jsonb; r jsonb; totals jsonb;
BEGIN
 PERFORM cln_admin_internal.autorizar_cartera_v37();
 b:=cln_admin_internal.consultar_comisiones_planilla(p_persona,p_desde,p_hasta,p_pagina);
 IF b->>'vinculado'<>'true' THEN RETURN b; END IF;
 SELECT coalesce(jsonb_agg(x||jsonb_build_object('bono_baterias',coalesce(s.bono,0),'unidades_bateria',coalesce(s.unidades,0),'bono_productividad',coalesce(p.bono,0),'numero_venta_quincena',p.numero_venta,'inicio_quincena',p.inicio_quincena,'comision_base',(x->>'comision')::numeric-coalesce(s.bono,0)-coalesce(p.bono,0)) ORDER BY ord),'[]'::jsonb) INTO r
 FROM jsonb_array_elements(b->'filas') WITH ORDINALITY z(x,ord) LEFT JOIN cln_admin_internal.contract_battery_bonus_v39 s ON s.contrato_id=(x->>'contrato_id')::uuid AND NOT EXISTS(SELECT 1 FROM cln_admin_internal.reversiones_devolucion_v57 rv WHERE rv.contrato_id=s.contrato_id AND rv.concepto='vendedor' AND rv.modalidad='pendiente_revertida') LEFT JOIN cln_admin_internal.contract_productivity_v39 p ON p.contrato_id=(x->>'contrato_id')::uuid;
 SELECT jsonb_build_object('base_periodo',coalesce(sum(c.comision_total-coalesce(s.bono,0)-coalesce(p.bono,0)) FILTER(WHERE c.fecha BETWEEN p_desde AND p_hasta),0),'bono_periodo',coalesce(sum(s.bono) FILTER(WHERE c.fecha BETWEEN p_desde AND p_hasta),0),'productividad_periodo',coalesce(sum(p.bono) FILTER(WHERE c.fecha BETWEEN p_desde AND p_hasta),0),'ventas_periodo',count(*) FILTER(WHERE c.fecha BETWEEN p_desde AND p_hasta),'productividad_pendiente',coalesce(sum(p.bono) FILTER(WHERE c.comision_estado='pendiente' AND c.fecha<=p_hasta),0),'unidades_periodo',coalesce(sum(s.unidades) FILTER(WHERE c.fecha BETWEEN p_desde AND p_hasta),0),'bono_pendiente',coalesce(sum(s.bono) FILTER(WHERE c.comision_estado='pendiente' AND c.fecha<=p_hasta),0),'base_pendiente',coalesce(sum(c.comision_total-coalesce(s.bono,0)-coalesce(p.bono,0)) FILTER(WHERE c.comision_estado='pendiente' AND c.fecha<=p_hasta),0))
 INTO totals FROM public.inv_contratos c JOIN public.inv_ventas v ON v.id=c.venta_id JOIN public.cln_payroll_people w ON w.vendedor_id=c.vendedor_id LEFT JOIN cln_admin_internal.contract_battery_bonus_v39 s ON s.contrato_id=c.id AND NOT EXISTS(SELECT 1 FROM cln_admin_internal.reversiones_devolucion_v57 rv WHERE rv.contrato_id=s.contrato_id AND rv.concepto='vendedor' AND rv.modalidad='pendiente_revertida') LEFT JOIN cln_admin_internal.contract_productivity_v39 p ON p.contrato_id=c.id
 WHERE w.id=p_persona AND c.estado='confirmado' AND v.estado='registrada' AND v.anulada_en IS NULL;
 RETURN b||totals||jsonb_build_object('filas',r);
END $function$
;
CREATE OR REPLACE FUNCTION cln_admin_internal.supervision_report_v50(p_desde date, p_hasta date, p_pagina integer)
 RETURNS jsonb
 LANGUAGE plpgsql
 STABLE SECURITY DEFINER
 SET search_path TO ''
AS $function$
DECLARE n int; rows jsonb; credits numeric; debits numeric;
BEGIN
 PERFORM cln_admin_internal.autorizar_cartera_v37();
 IF p_desde IS NULL OR p_hasta IS NULL OR p_hasta<p_desde OR p_hasta-p_desde>366 OR p_pagina IS NULL OR p_pagina NOT BETWEEN 0 AND 10000 THEN RAISE EXCEPTION 'Período inválido';END IF;
 WITH events AS (
  SELECT s.contrato_id,s.fecha,'Supervisión'::text tipo,s.comision monto,s.total,cl.nombre cliente,v.nombre vendedor,p.nombre_operativo supervisor,NULL::text motivo FROM cln_admin_internal.supervision_v50 s JOIN public.inv_contratos c ON c.id=s.contrato_id JOIN public.inv_clientes cl ON cl.id=c.cliente_id JOIN public.inv_vendedores v ON v.id=c.vendedor_id JOIN public.cln_payroll_people p ON p.id=s.persona_id
  UNION ALL
  SELECT s.contrato_id,(s.revertido_en AT TIME ZONE 'America/El_Salvador')::date,'Anulación',-s.comision,s.total,cl.nombre,v.nombre,p.nombre_operativo,s.motivo_reversion FROM cln_admin_internal.supervision_v50 s JOIN public.inv_contratos c ON c.id=s.contrato_id JOIN public.inv_clientes cl ON cl.id=c.cliente_id JOIN public.inv_vendedores v ON v.id=c.vendedor_id JOIN public.cln_payroll_people p ON p.id=s.persona_id WHERE s.revertido_en IS NOT NULL
  UNION ALL
  SELECT rv.contrato_id,rv.fecha,'Devolución',-rv.monto,s.total,cl.nombre,v.nombre,p.nombre_operativo,e.motivo FROM cln_admin_internal.reversiones_devolucion_v57 rv JOIN cln_admin_internal.cierres_comerciales_v57 e USING(contrato_id) JOIN cln_admin_internal.supervision_v50 s USING(contrato_id) JOIN public.inv_contratos c ON c.id=rv.contrato_id JOIN public.inv_clientes cl ON cl.id=c.cliente_id JOIN public.inv_vendedores v ON v.id=c.vendedor_id JOIN public.cln_payroll_people p ON p.id=rv.persona_id WHERE rv.concepto='supervisor'
 ),base AS (SELECT * FROM events WHERE fecha BETWEEN p_desde AND p_hasta),pag AS (SELECT * FROM base ORDER BY fecha DESC,contrato_id,tipo LIMIT 50 OFFSET p_pagina*50)
 SELECT (SELECT count(*) FROM base),(SELECT coalesce(sum(monto),0) FROM base WHERE tipo='Supervisión'),(SELECT coalesce(sum(monto),0) FROM base WHERE tipo IN ('Anulación','Devolución')),(SELECT coalesce(jsonb_agg(to_jsonb(pag) ORDER BY fecha DESC,contrato_id,tipo),'[]'::jsonb) FROM pag) INTO n,credits,debits,rows;
 RETURN jsonb_build_object('filas',rows,'total',n,'hay_mas',n>(p_pagina+1)*50,'supervision',credits,'reversiones',debits,'neto',credits+debits);
END $function$
;
CREATE OR REPLACE FUNCTION cln_admin_internal.calcular_libro_v57(p_desde date, p_hasta date)
 RETURNS jsonb
 LANGUAGE sql
 STABLE
 SET search_path TO ''
AS $function$
WITH ventas AS (
 SELECT v.id,v.total,v.modalidad FROM public.inv_ventas v
 WHERE v.fecha BETWEEN p_desde AND p_hasta AND v.estado='registrada' AND v.anulada_en IS NULL
 AND NOT EXISTS(SELECT 1 FROM public.inv_contratos c JOIN cln_admin_internal.cierres_comerciales_v57 e ON e.contrato_id=c.id WHERE c.venta_id=v.id AND e.fecha<=p_hasta)
), cierres AS (
 SELECT * FROM cln_admin_internal.cierres_comerciales_v57 WHERE fecha BETWEEN p_desde AND p_hasta
), clases AS (
 SELECT 'ventas' tipo,count(*) cantidad,coalesce(sum(total),0) monto,0::numeric prima,0::numeric abonos,0::numeric saldo FROM ventas
 UNION ALL SELECT k.tipo,count(c.contrato_id),coalesce(sum(c.valor),0),coalesce(sum(c.prima),0),coalesce(sum(c.abonos),0),coalesce(sum(c.saldo),0)
 FROM (VALUES('cancelada'),('devolucion'),('depurada')) k(tipo) LEFT JOIN cierres c USING(tipo) GROUP BY k.tipo
)
SELECT jsonb_build_object('totales',(SELECT jsonb_object_agg(tipo,to_jsonb(clases)-'tipo') FROM clases),
'credito',(SELECT jsonb_build_object('cantidad',count(*),'monto',coalesce(sum(total),0)) FROM ventas WHERE modalidad='credito'),
'contado',(SELECT jsonb_build_object('cantidad',count(*),'monto',coalesce(sum(total),0)) FROM ventas WHERE modalidad='contado'),
'cierres',(SELECT coalesce(jsonb_agg(jsonb_build_object('tipo',tipo,'fecha',fecha,'fecha_venta',fecha_venta,'valor',valor,'prima',prima,'abonos',abonos,'saldo',saldo,'ultimo_abono',ultimo_abono,'cliente',datos->>'cliente','articulo',datos->>'articulo','ruta',datos->>'ruta','vendedor',datos->>'vendedor','dui',datos->>'dui','direccion',datos->>'direccion','motivo',motivo,'total_abonado',prima+abonos,'costo',datos->'costo','depreciacion',datos->'depreciacion','comision_cobrador',datos->'comision_cobrador_registrada','comision_vendedor',datos->'comision_vendedor_base_y_bateria','comision_supervisor',datos->'comision_supervisor','estado_mercaderia',datos->'captura'->>'estado_mercaderia') ORDER BY fecha DESC,contrato_id),'[]'::jsonb) FROM cierres),
'desde',p_desde,'hasta',p_hasta,'alcance','Registros operativos CL Nexus; cierres históricos del Excel pendientes de importar')
$function$
;
 THEN RAISE EXCEPTION 'Indique el monto cancelado';END IF;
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
 abonado_cliente:=(p_datos->>'total_abonado_cliente')::numeric; IF abonado_cliente>v.total THEN RAISE EXCEPTION 'El monto cancelado no puede superar el valor de la venta';END IF;
 IF saldo<0 OR (p_tipo='depurada' AND saldo=0) THEN RAISE EXCEPTION 'Saldo no válido para este cierre';END IF;
 IF p_fecha<greatest(c.fecha,ultima,(SELECT max((fecha_recibida AT TIME ZONE 'America/El_Salvador')::date) FROM public.inv_contrato_primas WHERE contrato_id=p_id AND estado='recibida')) THEN RAISE EXCEPTION 'Fecha anterior a venta o último abono';END IF;
 SELECT monto INTO ultimo FROM public.cln_route_payments WHERE contrato_id=p_id ORDER BY fecha DESC,creado_en DESC,id DESC LIMIT 1;
 SELECT id INTO persona FROM public.cln_payroll_people WHERE vendedor_id=c.vendedor_id;
 IF persona IS NULL THEN RAISE EXCEPTION 'Vendedor sin planilla vinculada';END IF;
 SELECT coalesce(pp.bono,0),coalesce(bb.bono,0) INTO prod,bono FROM cln_admin_internal.contract_productivity_v39 pp LEFT JOIN cln_admin_internal.contract_battery_bonus_v39 bb USING(contrato_id) WHERE pp.contrato_id=p_id;
 IF NOT FOUND OR c.comision_total<prod THEN RAISE EXCEPTION 'Comisión requiere conciliación';END IF;
 reversible:=c.comision_total-prod;
 abonado_cliente:=coalesce(abonado_cliente,0);
 pagada:=c.comision_estado='pagada';
 IF pagada IS DISTINCT FROM EXISTS(SELECT 1 FROM cln_admin_internal.commission_payments WHERE contrato_id=p_id) THEN RAISE EXCEPTION 'Pago de comisión requiere conciliación';END IF;
 SELECT * INTO sup FROM cln_admin_internal.supervision_v50 WHERE contrato_id=p_id;
 IF sup.revertido_en IS NOT NULL THEN RAISE EXCEPTION 'Supervisión ya revertida';END IF;
 d:=cln_admin_internal.datos_tarjeta_v52(p_id)||jsonb_build_object('captura',p_datos,'total_abonado',pr+a,'total_abonado_cliente_capturado',abonado_cliente,'comision_vendedor_original',c.comision_total,'comision_vendedor_base_y_bateria',reversible,'bono_bateria',bono,'bono_productividad',prod,'comision_cobrador_registrada',cobro_com,'comision_supervisor',coalesce(sup.comision,0),'costo',costo,'depreciacion',deprec);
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
 descuento_vendedor:=greatest(reversible-abonado_cliente,0);
 INSERT INTO cln_admin_internal.reversiones_devolucion_v57 VALUES(p_id,persona,'vendedor',p_fecha,descuento_vendedor,'descuento_planilla',jsonb_build_object('comision_original',c.comision_total,'comision_reversible',reversible,'monto_cancelado',abonado_cliente,'descuento_calculado',descuento_vendedor,'bateria',bono,'productividad',prod));
 IF NOT pagada THEN
 UPDATE public.inv_contrato_detalles SET comision_linea=0 WHERE contrato_id=p_id;
 UPDATE public.inv_contratos SET comision_total=prod,actualizado_en=clock_timestamp() WHERE id=p_id;
 END IF;
 IF sup.contrato_id IS NOT NULL THEN
 INSERT INTO cln_admin_internal.reversiones_devolucion_v57 VALUES(p_id,sup.persona_id,'supervisor',p_fecha,round(v.total*0.01,2),'descuento_planilla',jsonb_build_object('total_supervisado',v.total,'porcentaje',1));
 END IF;
 RETURN jsonb_build_object('guardado',true);
END $$;
CREATE OR REPLACE FUNCTION public.cln_registrar_cierre_v57(p_id uuid,p_tipo text,p_fecha date,p_motivo text,p_datos jsonb,p_op uuid)
RETURNS jsonb LANGUAGE sql SECURITY INVOKER SET search_path='' AS $$SELECT cln_admin_internal.registrar_cierre_v57(p_id,p_tipo,p_fecha,p_motivo,p_datos,p_op)$$;
REVOKE ALL ON FUNCTION cln_admin_internal.registrar_cierre_v57(uuid,text,date,text,jsonb,uuid) FROM PUBLIC,anon;
REVOKE ALL ON FUNCTION public.cln_registrar_cierre_v57(uuid,text,date,text,jsonb,uuid) FROM PUBLIC,anon;
GRANT EXECUTE ON FUNCTION cln_admin_internal.registrar_cierre_v57(uuid,text,date,text,jsonb,uuid) TO authenticated;
GRANT EXECUTE ON FUNCTION public.cln_registrar_cierre_v57(uuid,text,date,text,jsonb,uuid) TO authenticated;
-- Prevent later voids from creating a second reversal.
CREATE OR REPLACE FUNCTION cln_admin_internal.proteger_cierre_v57()
RETURNS trigger LANGUAGE plpgsql SECURITY DEFINER SET search_path='' AS $$
BEGIN
 IF OLD.estado IS DISTINCT FROM NEW.estado AND EXISTS(SELECT 1 FROM public.inv_contratos c JOIN cln_admin_internal.cierres_comerciales_v57 e ON e.contrato_id=c.id WHERE c.venta_id=OLD.id) THEN RAISE EXCEPTION 'Venta con cierre comercial; requiere conciliación';END IF;
 RETURN NEW;
END $$;
REVOKE ALL ON FUNCTION cln_admin_internal.proteger_cierre_v57() FROM PUBLIC,anon,authenticated;
CREATE TRIGGER cln_proteger_cierre_v57 BEFORE UPDATE OF estado ON public.inv_ventas FOR EACH ROW EXECUTE FUNCTION cln_admin_internal.proteger_cierre_v57();
CREATE OR REPLACE FUNCTION cln_admin_internal.descuentos_devolucion_v57(p_persona uuid,p_desde date,p_hasta date)
RETURNS jsonb LANGUAGE plpgsql STABLE SECURITY DEFINER SET search_path='' AS $$
BEGIN
 PERFORM cln_admin_internal.autorizar_tarjeta_v54();
 IF NOT EXISTS(SELECT 1 FROM public.inv_members WHERE user_id=auth.uid() AND rol='admin') THEN RAISE EXCEPTION 'Planillas: acceso reservado al administrador';END IF;
 IF p_persona IS NULL OR p_desde IS NULL OR p_hasta IS NULL OR p_hasta<p_desde OR p_hasta-p_desde>366 THEN RAISE EXCEPTION 'Período inválido';END IF;
 RETURN (SELECT jsonb_build_object('descuentos_centavos',coalesce(sum(r.monto*100) FILTER(WHERE modalidad='descuento_planilla'),0),'revertidas_centavos',coalesce(sum(r.monto*100) FILTER(WHERE modalidad='pendiente_revertida'),0),'filas',coalesce(jsonb_agg(jsonb_build_object('fecha',r.fecha,'concepto',r.concepto,'monto',r.monto,'modalidad',r.modalidad,'cliente',c.datos->>'cliente','articulo',c.datos->>'articulo') ORDER BY r.fecha,r.contrato_id,r.concepto),'[]'::jsonb)) FROM cln_admin_internal.reversiones_devolucion_v57 r JOIN cln_admin_internal.cierres_comerciales_v57 c USING(contrato_id) WHERE r.persona_id=p_persona AND r.fecha BETWEEN p_desde AND p_hasta);
END $$;
CREATE OR REPLACE FUNCTION public.cln_descuentos_devolucion_v57(p_persona uuid,p_desde date,p_hasta date)
RETURNS jsonb LANGUAGE sql SECURITY INVOKER SET search_path='' AS $$SELECT cln_admin_internal.descuentos_devolucion_v57(p_persona,p_desde,p_hasta)$$;
REVOKE ALL ON FUNCTION cln_admin_internal.descuentos_devolucion_v57(uuid,date,date) FROM PUBLIC,anon;
REVOKE ALL ON FUNCTION public.cln_descuentos_devolucion_v57(uuid,date,date) FROM PUBLIC,anon;
GRANT EXECUTE ON FUNCTION cln_admin_internal.descuentos_devolucion_v57(uuid,date,date) TO authenticated;
GRANT EXECUTE ON FUNCTION public.cln_descuentos_devolucion_v57(uuid,date,date) TO authenticated;
CREATE OR REPLACE FUNCTION cln_admin_internal.comisiones_desglose_v39(p_persona uuid, p_desde date, p_hasta date, p_pagina integer)
 RETURNS jsonb
 LANGUAGE plpgsql
 STABLE SECURITY DEFINER
 SET search_path TO ''
AS $function$
DECLARE b jsonb; r jsonb; totals jsonb;
BEGIN
 PERFORM cln_admin_internal.autorizar_cartera_v37();
 b:=cln_admin_internal.consultar_comisiones_planilla(p_persona,p_desde,p_hasta,p_pagina);
 IF b->>'vinculado'<>'true' THEN RETURN b; END IF;
 SELECT coalesce(jsonb_agg(x||jsonb_build_object('bono_baterias',coalesce(s.bono,0),'unidades_bateria',coalesce(s.unidades,0),'bono_productividad',coalesce(p.bono,0),'numero_venta_quincena',p.numero_venta,'inicio_quincena',p.inicio_quincena,'comision_base',(x->>'comision')::numeric-coalesce(s.bono,0)-coalesce(p.bono,0)) ORDER BY ord),'[]'::jsonb) INTO r
 FROM jsonb_array_elements(b->'filas') WITH ORDINALITY z(x,ord) LEFT JOIN cln_admin_internal.contract_battery_bonus_v39 s ON s.contrato_id=(x->>'contrato_id')::uuid AND NOT EXISTS(SELECT 1 FROM cln_admin_internal.reversiones_devolucion_v57 rv WHERE rv.contrato_id=s.contrato_id AND rv.concepto='vendedor' AND rv.modalidad='pendiente_revertida') LEFT JOIN cln_admin_internal.contract_productivity_v39 p ON p.contrato_id=(x->>'contrato_id')::uuid;
 SELECT jsonb_build_object('base_periodo',coalesce(sum(c.comision_total-coalesce(s.bono,0)-coalesce(p.bono,0)) FILTER(WHERE c.fecha BETWEEN p_desde AND p_hasta),0),'bono_periodo',coalesce(sum(s.bono) FILTER(WHERE c.fecha BETWEEN p_desde AND p_hasta),0),'productividad_periodo',coalesce(sum(p.bono) FILTER(WHERE c.fecha BETWEEN p_desde AND p_hasta),0),'ventas_periodo',count(*) FILTER(WHERE c.fecha BETWEEN p_desde AND p_hasta),'productividad_pendiente',coalesce(sum(p.bono) FILTER(WHERE c.comision_estado='pendiente' AND c.fecha<=p_hasta),0),'unidades_periodo',coalesce(sum(s.unidades) FILTER(WHERE c.fecha BETWEEN p_desde AND p_hasta),0),'bono_pendiente',coalesce(sum(s.bono) FILTER(WHERE c.comision_estado='pendiente' AND c.fecha<=p_hasta),0),'base_pendiente',coalesce(sum(c.comision_total-coalesce(s.bono,0)-coalesce(p.bono,0)) FILTER(WHERE c.comision_estado='pendiente' AND c.fecha<=p_hasta),0))
 INTO totals FROM public.inv_contratos c JOIN public.inv_ventas v ON v.id=c.venta_id JOIN public.cln_payroll_people w ON w.vendedor_id=c.vendedor_id LEFT JOIN cln_admin_internal.contract_battery_bonus_v39 s ON s.contrato_id=c.id AND NOT EXISTS(SELECT 1 FROM cln_admin_internal.reversiones_devolucion_v57 rv WHERE rv.contrato_id=s.contrato_id AND rv.concepto='vendedor' AND rv.modalidad='pendiente_revertida') LEFT JOIN cln_admin_internal.contract_productivity_v39 p ON p.contrato_id=c.id
 WHERE w.id=p_persona AND c.estado='confirmado' AND v.estado='registrada' AND v.anulada_en IS NULL;
 RETURN b||totals||jsonb_build_object('filas',r);
END $function$
;
CREATE OR REPLACE FUNCTION cln_admin_internal.supervision_report_v50(p_desde date, p_hasta date, p_pagina integer)
 RETURNS jsonb
 LANGUAGE plpgsql
 STABLE SECURITY DEFINER
 SET search_path TO ''
AS $function$
DECLARE n int; rows jsonb; credits numeric; debits numeric;
BEGIN
 PERFORM cln_admin_internal.autorizar_cartera_v37();
 IF p_desde IS NULL OR p_hasta IS NULL OR p_hasta<p_desde OR p_hasta-p_desde>366 OR p_pagina IS NULL OR p_pagina NOT BETWEEN 0 AND 10000 THEN RAISE EXCEPTION 'Período inválido';END IF;
 WITH events AS (
  SELECT s.contrato_id,s.fecha,'Supervisión'::text tipo,s.comision monto,s.total,cl.nombre cliente,v.nombre vendedor,p.nombre_operativo supervisor,NULL::text motivo FROM cln_admin_internal.supervision_v50 s JOIN public.inv_contratos c ON c.id=s.contrato_id JOIN public.inv_clientes cl ON cl.id=c.cliente_id JOIN public.inv_vendedores v ON v.id=c.vendedor_id JOIN public.cln_payroll_people p ON p.id=s.persona_id
  UNION ALL
  SELECT s.contrato_id,(s.revertido_en AT TIME ZONE 'America/El_Salvador')::date,'Anulación',-s.comision,s.total,cl.nombre,v.nombre,p.nombre_operativo,s.motivo_reversion FROM cln_admin_internal.supervision_v50 s JOIN public.inv_contratos c ON c.id=s.contrato_id JOIN public.inv_clientes cl ON cl.id=c.cliente_id JOIN public.inv_vendedores v ON v.id=c.vendedor_id JOIN public.cln_payroll_people p ON p.id=s.persona_id WHERE s.revertido_en IS NOT NULL
  UNION ALL
  SELECT rv.contrato_id,rv.fecha,'Devolución',-rv.monto,s.total,cl.nombre,v.nombre,p.nombre_operativo,e.motivo FROM cln_admin_internal.reversiones_devolucion_v57 rv JOIN cln_admin_internal.cierres_comerciales_v57 e USING(contrato_id) JOIN cln_admin_internal.supervision_v50 s USING(contrato_id) JOIN public.inv_contratos c ON c.id=rv.contrato_id JOIN public.inv_clientes cl ON cl.id=c.cliente_id JOIN public.inv_vendedores v ON v.id=c.vendedor_id JOIN public.cln_payroll_people p ON p.id=rv.persona_id WHERE rv.concepto='supervisor'
 ),base AS (SELECT * FROM events WHERE fecha BETWEEN p_desde AND p_hasta),pag AS (SELECT * FROM base ORDER BY fecha DESC,contrato_id,tipo LIMIT 50 OFFSET p_pagina*50)
 SELECT (SELECT count(*) FROM base),(SELECT coalesce(sum(monto),0) FROM base WHERE tipo='Supervisión'),(SELECT coalesce(sum(monto),0) FROM base WHERE tipo IN ('Anulación','Devolución')),(SELECT coalesce(jsonb_agg(to_jsonb(pag) ORDER BY fecha DESC,contrato_id,tipo),'[]'::jsonb) FROM pag) INTO n,credits,debits,rows;
 RETURN jsonb_build_object('filas',rows,'total',n,'hay_mas',n>(p_pagina+1)*50,'supervision',credits,'reversiones',debits,'neto',credits+debits);
END $function$
;
CREATE OR REPLACE FUNCTION cln_admin_internal.calcular_libro_v57(p_desde date, p_hasta date)
 RETURNS jsonb
 LANGUAGE sql
 STABLE
 SET search_path TO ''
AS $function$
WITH ventas AS (
 SELECT v.id,v.total,v.modalidad FROM public.inv_ventas v
 WHERE v.fecha BETWEEN p_desde AND p_hasta AND v.estado='registrada' AND v.anulada_en IS NULL
 AND NOT EXISTS(SELECT 1 FROM public.inv_contratos c JOIN cln_admin_internal.cierres_comerciales_v57 e ON e.contrato_id=c.id WHERE c.venta_id=v.id AND e.fecha<=p_hasta)
), cierres AS (
 SELECT * FROM cln_admin_internal.cierres_comerciales_v57 WHERE fecha BETWEEN p_desde AND p_hasta
), clases AS (
 SELECT 'ventas' tipo,count(*) cantidad,coalesce(sum(total),0) monto,0::numeric prima,0::numeric abonos,0::numeric saldo FROM ventas
 UNION ALL SELECT k.tipo,count(c.contrato_id),coalesce(sum(c.valor),0),coalesce(sum(c.prima),0),coalesce(sum(c.abonos),0),coalesce(sum(c.saldo),0)
 FROM (VALUES('cancelada'),('devolucion'),('depurada')) k(tipo) LEFT JOIN cierres c USING(tipo) GROUP BY k.tipo
)
SELECT jsonb_build_object('totales',(SELECT jsonb_object_agg(tipo,to_jsonb(clases)-'tipo') FROM clases),
'credito',(SELECT jsonb_build_object('cantidad',count(*),'monto',coalesce(sum(total),0)) FROM ventas WHERE modalidad='credito'),
'contado',(SELECT jsonb_build_object('cantidad',count(*),'monto',coalesce(sum(total),0)) FROM ventas WHERE modalidad='contado'),
'cierres',(SELECT coalesce(jsonb_agg(jsonb_build_object('tipo',tipo,'fecha',fecha,'fecha_venta',fecha_venta,'valor',valor,'prima',prima,'abonos',abonos,'saldo',saldo,'ultimo_abono',ultimo_abono,'cliente',datos->>'cliente','articulo',datos->>'articulo','ruta',datos->>'ruta','vendedor',datos->>'vendedor','dui',datos->>'dui','direccion',datos->>'direccion','motivo',motivo,'total_abonado',prima+abonos,'costo',datos->'costo','depreciacion',datos->'depreciacion','comision_cobrador',datos->'comision_cobrador_registrada','comision_vendedor',datos->'comision_vendedor_base_y_bateria','comision_supervisor',datos->'comision_supervisor','estado_mercaderia',datos->'captura'->>'estado_mercaderia') ORDER BY fecha DESC,contrato_id),'[]'::jsonb) FROM cierres),
'desde',p_desde,'hasta',p_hasta,'alcance','Registros operativos CL Nexus; cierres históricos del Excel pendientes de importar')
$function$
;
 THEN RAISE EXCEPTION 'Indique el total abonado por el cliente (prima y todos los abonos)';END IF;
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
 d:=cln_admin_internal.datos_tarjeta_v52(p_id)||jsonb_build_object('captura',p_datos,'total_abonado',pr+a,'comision_vendedor_original',c.comision_total,'comision_vendedor_base_y_bateria',reversible,'bono_bateria',bono,'bono_productividad',prod,'comision_cobrador_registrada',cobro_com,'comision_supervisor',coalesce(sup.comision,0),'costo',costo,'depreciacion',deprec);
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
 IF sup.contrato_id IS NOT NULL THEN
 INSERT INTO cln_admin_internal.reversiones_devolucion_v57 VALUES(p_id,sup.persona_id,'supervisor',p_fecha,sup.comision,'descuento_planilla',jsonb_build_object('total_supervisado',sup.total));
 END IF;
 END IF;
 RETURN jsonb_build_object('guardado',true);
END $$;
CREATE OR REPLACE FUNCTION public.cln_registrar_cierre_v57(p_id uuid,p_tipo text,p_fecha date,p_motivo text,p_datos jsonb,p_op uuid)
RETURNS jsonb LANGUAGE sql SECURITY INVOKER SET search_path='' AS $$SELECT cln_admin_internal.registrar_cierre_v57(p_id,p_tipo,p_fecha,p_motivo,p_datos,p_op)$$;
REVOKE ALL ON FUNCTION cln_admin_internal.registrar_cierre_v57(uuid,text,date,text,jsonb,uuid) FROM PUBLIC,anon;
REVOKE ALL ON FUNCTION public.cln_registrar_cierre_v57(uuid,text,date,text,jsonb,uuid) FROM PUBLIC,anon;
GRANT EXECUTE ON FUNCTION cln_admin_internal.registrar_cierre_v57(uuid,text,date,text,jsonb,uuid) TO authenticated;
GRANT EXECUTE ON FUNCTION public.cln_registrar_cierre_v57(uuid,text,date,text,jsonb,uuid) TO authenticated;
-- Prevent later voids from creating a second reversal.
CREATE OR REPLACE FUNCTION cln_admin_internal.proteger_cierre_v57()
RETURNS trigger LANGUAGE plpgsql SECURITY DEFINER SET search_path='' AS $$
BEGIN
 IF OLD.estado IS DISTINCT FROM NEW.estado AND EXISTS(SELECT 1 FROM public.inv_contratos c JOIN cln_admin_internal.cierres_comerciales_v57 e ON e.contrato_id=c.id WHERE c.venta_id=OLD.id) THEN RAISE EXCEPTION 'Venta con cierre comercial; requiere conciliación';END IF;
 RETURN NEW;
END $$;
REVOKE ALL ON FUNCTION cln_admin_internal.proteger_cierre_v57() FROM PUBLIC,anon,authenticated;
CREATE TRIGGER cln_proteger_cierre_v57 BEFORE UPDATE OF estado ON public.inv_ventas FOR EACH ROW EXECUTE FUNCTION cln_admin_internal.proteger_cierre_v57();
CREATE OR REPLACE FUNCTION cln_admin_internal.descuentos_devolucion_v57(p_persona uuid,p_desde date,p_hasta date)
RETURNS jsonb LANGUAGE plpgsql STABLE SECURITY DEFINER SET search_path='' AS $$
BEGIN
 PERFORM cln_admin_internal.autorizar_tarjeta_v54();
 IF NOT EXISTS(SELECT 1 FROM public.inv_members WHERE user_id=auth.uid() AND rol='admin') THEN RAISE EXCEPTION 'Planillas: acceso reservado al administrador';END IF;
 IF p_persona IS NULL OR p_desde IS NULL OR p_hasta IS NULL OR p_hasta<p_desde OR p_hasta-p_desde>366 THEN RAISE EXCEPTION 'Período inválido';END IF;
 RETURN (SELECT jsonb_build_object('descuentos_centavos',coalesce(sum(r.monto*100) FILTER(WHERE modalidad='descuento_planilla'),0),'revertidas_centavos',coalesce(sum(r.monto*100) FILTER(WHERE modalidad='pendiente_revertida'),0),'filas',coalesce(jsonb_agg(jsonb_build_object('fecha',r.fecha,'concepto',r.concepto,'monto',r.monto,'modalidad',r.modalidad,'cliente',c.datos->>'cliente','articulo',c.datos->>'articulo') ORDER BY r.fecha,r.contrato_id,r.concepto),'[]'::jsonb)) FROM cln_admin_internal.reversiones_devolucion_v57 r JOIN cln_admin_internal.cierres_comerciales_v57 c USING(contrato_id) WHERE r.persona_id=p_persona AND r.fecha BETWEEN p_desde AND p_hasta);
END $$;
CREATE OR REPLACE FUNCTION public.cln_descuentos_devolucion_v57(p_persona uuid,p_desde date,p_hasta date)
RETURNS jsonb LANGUAGE sql SECURITY INVOKER SET search_path='' AS $$SELECT cln_admin_internal.descuentos_devolucion_v57(p_persona,p_desde,p_hasta)$$;
REVOKE ALL ON FUNCTION cln_admin_internal.descuentos_devolucion_v57(uuid,date,date) FROM PUBLIC,anon;
REVOKE ALL ON FUNCTION public.cln_descuentos_devolucion_v57(uuid,date,date) FROM PUBLIC,anon;
GRANT EXECUTE ON FUNCTION cln_admin_internal.descuentos_devolucion_v57(uuid,date,date) TO authenticated;
GRANT EXECUTE ON FUNCTION public.cln_descuentos_devolucion_v57(uuid,date,date) TO authenticated;
CREATE OR REPLACE FUNCTION cln_admin_internal.comisiones_desglose_v39(p_persona uuid, p_desde date, p_hasta date, p_pagina integer)
 RETURNS jsonb
 LANGUAGE plpgsql
 STABLE SECURITY DEFINER
 SET search_path TO ''
AS $function$
DECLARE b jsonb; r jsonb; totals jsonb;
BEGIN
 PERFORM cln_admin_internal.autorizar_cartera_v37();
 b:=cln_admin_internal.consultar_comisiones_planilla(p_persona,p_desde,p_hasta,p_pagina);
 IF b->>'vinculado'<>'true' THEN RETURN b; END IF;
 SELECT coalesce(jsonb_agg(x||jsonb_build_object('bono_baterias',coalesce(s.bono,0),'unidades_bateria',coalesce(s.unidades,0),'bono_productividad',coalesce(p.bono,0),'numero_venta_quincena',p.numero_venta,'inicio_quincena',p.inicio_quincena,'comision_base',(x->>'comision')::numeric-coalesce(s.bono,0)-coalesce(p.bono,0)) ORDER BY ord),'[]'::jsonb) INTO r
 FROM jsonb_array_elements(b->'filas') WITH ORDINALITY z(x,ord) LEFT JOIN cln_admin_internal.contract_battery_bonus_v39 s ON s.contrato_id=(x->>'contrato_id')::uuid AND NOT EXISTS(SELECT 1 FROM cln_admin_internal.reversiones_devolucion_v57 rv WHERE rv.contrato_id=s.contrato_id AND rv.concepto='vendedor' AND rv.modalidad='pendiente_revertida') LEFT JOIN cln_admin_internal.contract_productivity_v39 p ON p.contrato_id=(x->>'contrato_id')::uuid;
 SELECT jsonb_build_object('base_periodo',coalesce(sum(c.comision_total-coalesce(s.bono,0)-coalesce(p.bono,0)) FILTER(WHERE c.fecha BETWEEN p_desde AND p_hasta),0),'bono_periodo',coalesce(sum(s.bono) FILTER(WHERE c.fecha BETWEEN p_desde AND p_hasta),0),'productividad_periodo',coalesce(sum(p.bono) FILTER(WHERE c.fecha BETWEEN p_desde AND p_hasta),0),'ventas_periodo',count(*) FILTER(WHERE c.fecha BETWEEN p_desde AND p_hasta),'productividad_pendiente',coalesce(sum(p.bono) FILTER(WHERE c.comision_estado='pendiente' AND c.fecha<=p_hasta),0),'unidades_periodo',coalesce(sum(s.unidades) FILTER(WHERE c.fecha BETWEEN p_desde AND p_hasta),0),'bono_pendiente',coalesce(sum(s.bono) FILTER(WHERE c.comision_estado='pendiente' AND c.fecha<=p_hasta),0),'base_pendiente',coalesce(sum(c.comision_total-coalesce(s.bono,0)-coalesce(p.bono,0)) FILTER(WHERE c.comision_estado='pendiente' AND c.fecha<=p_hasta),0))
 INTO totals FROM public.inv_contratos c JOIN public.inv_ventas v ON v.id=c.venta_id JOIN public.cln_payroll_people w ON w.vendedor_id=c.vendedor_id LEFT JOIN cln_admin_internal.contract_battery_bonus_v39 s ON s.contrato_id=c.id AND NOT EXISTS(SELECT 1 FROM cln_admin_internal.reversiones_devolucion_v57 rv WHERE rv.contrato_id=s.contrato_id AND rv.concepto='vendedor' AND rv.modalidad='pendiente_revertida') LEFT JOIN cln_admin_internal.contract_productivity_v39 p ON p.contrato_id=c.id
 WHERE w.id=p_persona AND c.estado='confirmado' AND v.estado='registrada' AND v.anulada_en IS NULL;
 RETURN b||totals||jsonb_build_object('filas',r);
END $function$
;
CREATE OR REPLACE FUNCTION cln_admin_internal.supervision_report_v50(p_desde date, p_hasta date, p_pagina integer)
 RETURNS jsonb
 LANGUAGE plpgsql
 STABLE SECURITY DEFINER
 SET search_path TO ''
AS $function$
DECLARE n int; rows jsonb; credits numeric; debits numeric;
BEGIN
 PERFORM cln_admin_internal.autorizar_cartera_v37();
 IF p_desde IS NULL OR p_hasta IS NULL OR p_hasta<p_desde OR p_hasta-p_desde>366 OR p_pagina IS NULL OR p_pagina NOT BETWEEN 0 AND 10000 THEN RAISE EXCEPTION 'Período inválido';END IF;
 WITH events AS (
  SELECT s.contrato_id,s.fecha,'Supervisión'::text tipo,s.comision monto,s.total,cl.nombre cliente,v.nombre vendedor,p.nombre_operativo supervisor,NULL::text motivo FROM cln_admin_internal.supervision_v50 s JOIN public.inv_contratos c ON c.id=s.contrato_id JOIN public.inv_clientes cl ON cl.id=c.cliente_id JOIN public.inv_vendedores v ON v.id=c.vendedor_id JOIN public.cln_payroll_people p ON p.id=s.persona_id
  UNION ALL
  SELECT s.contrato_id,(s.revertido_en AT TIME ZONE 'America/El_Salvador')::date,'Anulación',-s.comision,s.total,cl.nombre,v.nombre,p.nombre_operativo,s.motivo_reversion FROM cln_admin_internal.supervision_v50 s JOIN public.inv_contratos c ON c.id=s.contrato_id JOIN public.inv_clientes cl ON cl.id=c.cliente_id JOIN public.inv_vendedores v ON v.id=c.vendedor_id JOIN public.cln_payroll_people p ON p.id=s.persona_id WHERE s.revertido_en IS NOT NULL
  UNION ALL
  SELECT rv.contrato_id,rv.fecha,'Devolución',-rv.monto,s.total,cl.nombre,v.nombre,p.nombre_operativo,e.motivo FROM cln_admin_internal.reversiones_devolucion_v57 rv JOIN cln_admin_internal.cierres_comerciales_v57 e USING(contrato_id) JOIN cln_admin_internal.supervision_v50 s USING(contrato_id) JOIN public.inv_contratos c ON c.id=rv.contrato_id JOIN public.inv_clientes cl ON cl.id=c.cliente_id JOIN public.inv_vendedores v ON v.id=c.vendedor_id JOIN public.cln_payroll_people p ON p.id=rv.persona_id WHERE rv.concepto='supervisor'
 ),base AS (SELECT * FROM events WHERE fecha BETWEEN p_desde AND p_hasta),pag AS (SELECT * FROM base ORDER BY fecha DESC,contrato_id,tipo LIMIT 50 OFFSET p_pagina*50)
 SELECT (SELECT count(*) FROM base),(SELECT coalesce(sum(monto),0) FROM base WHERE tipo='Supervisión'),(SELECT coalesce(sum(monto),0) FROM base WHERE tipo IN ('Anulación','Devolución')),(SELECT coalesce(jsonb_agg(to_jsonb(pag) ORDER BY fecha DESC,contrato_id,tipo),'[]'::jsonb) FROM pag) INTO n,credits,debits,rows;
 RETURN jsonb_build_object('filas',rows,'total',n,'hay_mas',n>(p_pagina+1)*50,'supervision',credits,'reversiones',debits,'neto',credits+debits);
END $function$
;
CREATE OR REPLACE FUNCTION cln_admin_internal.calcular_libro_v57(p_desde date, p_hasta date)
 RETURNS jsonb
 LANGUAGE sql
 STABLE
 SET search_path TO ''
AS $function$
WITH ventas AS (
 SELECT v.id,v.total,v.modalidad FROM public.inv_ventas v
 WHERE v.fecha BETWEEN p_desde AND p_hasta AND v.estado='registrada' AND v.anulada_en IS NULL
 AND NOT EXISTS(SELECT 1 FROM public.inv_contratos c JOIN cln_admin_internal.cierres_comerciales_v57 e ON e.contrato_id=c.id WHERE c.venta_id=v.id AND e.fecha<=p_hasta)
), cierres AS (
 SELECT * FROM cln_admin_internal.cierres_comerciales_v57 WHERE fecha BETWEEN p_desde AND p_hasta
), clases AS (
 SELECT 'ventas' tipo,count(*) cantidad,coalesce(sum(total),0) monto,0::numeric prima,0::numeric abonos,0::numeric saldo FROM ventas
 UNION ALL SELECT k.tipo,count(c.contrato_id),coalesce(sum(c.valor),0),coalesce(sum(c.prima),0),coalesce(sum(c.abonos),0),coalesce(sum(c.saldo),0)
 FROM (VALUES('cancelada'),('devolucion'),('depurada')) k(tipo) LEFT JOIN cierres c USING(tipo) GROUP BY k.tipo
)
SELECT jsonb_build_object('totales',(SELECT jsonb_object_agg(tipo,to_jsonb(clases)-'tipo') FROM clases),
'credito',(SELECT jsonb_build_object('cantidad',count(*),'monto',coalesce(sum(total),0)) FROM ventas WHERE modalidad='credito'),
'contado',(SELECT jsonb_build_object('cantidad',count(*),'monto',coalesce(sum(total),0)) FROM ventas WHERE modalidad='contado'),
'cierres',(SELECT coalesce(jsonb_agg(jsonb_build_object('tipo',tipo,'fecha',fecha,'fecha_venta',fecha_venta,'valor',valor,'prima',prima,'abonos',abonos,'saldo',saldo,'ultimo_abono',ultimo_abono,'cliente',datos->>'cliente','articulo',datos->>'articulo','ruta',datos->>'ruta','vendedor',datos->>'vendedor','dui',datos->>'dui','direccion',datos->>'direccion','motivo',motivo,'total_abonado',prima+abonos,'costo',datos->'costo','depreciacion',datos->'depreciacion','comision_cobrador',datos->'comision_cobrador_registrada','comision_vendedor',datos->'comision_vendedor_base_y_bateria','comision_supervisor',datos->'comision_supervisor','estado_mercaderia',datos->'captura'->>'estado_mercaderia') ORDER BY fecha DESC,contrato_id),'[]'::jsonb) FROM cierres),
'desde',p_desde,'hasta',p_hasta,'alcance','Registros operativos CL Nexus; cierres históricos del Excel pendientes de importar')
$function$
;
 THEN RAISE EXCEPTION 'Indique el monto cancelado';END IF;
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
 abonado_cliente:=(p_datos->>'total_abonado_cliente')::numeric; IF abonado_cliente>v.total THEN RAISE EXCEPTION 'El monto cancelado no puede superar el valor original de la venta';END IF;
 IF saldo<0 OR (p_tipo='depurada' AND saldo=0) THEN RAISE EXCEPTION 'Saldo no válido para este cierre';END IF;
 IF p_fecha<greatest(c.fecha,ultima,(SELECT max((fecha_recibida AT TIME ZONE 'America/El_Salvador')::date) FROM public.inv_contrato_primas WHERE contrato_id=p_id AND estado='recibida')) THEN RAISE EXCEPTION 'Fecha anterior a venta o último abono';END IF;
 SELECT monto INTO ultimo FROM public.cln_route_payments WHERE contrato_id=p_id ORDER BY fecha DESC,creado_en DESC,id DESC LIMIT 1;
 SELECT id INTO persona FROM public.cln_payroll_people WHERE vendedor_id=c.vendedor_id;
 IF persona IS NULL THEN RAISE EXCEPTION 'Vendedor sin planilla vinculada';END IF;
 SELECT coalesce(pp.bono,0),coalesce(bb.bono,0) INTO prod,bono FROM cln_admin_internal.contract_productivity_v39 pp LEFT JOIN cln_admin_internal.contract_battery_bonus_v39 bb USING(contrato_id) WHERE pp.contrato_id=p_id;
 IF NOT FOUND OR c.comision_total<prod THEN RAISE EXCEPTION 'Comisión requiere conciliación';END IF;
 reversible:=c.comision_total-prod;
 abonado_cliente:=coalesce(abonado_cliente,0);
 pagada:=c.comision_estado='pagada';
 IF pagada IS DISTINCT FROM EXISTS(SELECT 1 FROM cln_admin_internal.commission_payments WHERE contrato_id=p_id) THEN RAISE EXCEPTION 'Pago de comisión requiere conciliación';END IF;
 SELECT * INTO sup FROM cln_admin_internal.supervision_v50 WHERE contrato_id=p_id;
 IF sup.revertido_en IS NOT NULL THEN RAISE EXCEPTION 'Supervisión ya revertida';END IF;
 d:=cln_admin_internal.datos_tarjeta_v52(p_id)||jsonb_build_object('captura',p_datos,'total_abonado',pr+a,'total_abonado_cliente_capturado',abonado_cliente,'comision_vendedor_original',c.comision_total,'comision_vendedor_base_y_bateria',reversible,'bono_bateria',bono,'bono_productividad',prod,'comision_cobrador_registrada',cobro_com,'comision_supervisor',coalesce(sup.comision,0),'costo',costo,'depreciacion',deprec);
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
 IF p_tipo IN ('devolucion','depurada') THEN
 descuento_vendedor:=greatest(reversible-abonado_cliente,0);
 INSERT INTO cln_admin_internal.reversiones_devolucion_v57 VALUES(p_id,persona,'vendedor',p_fecha,descuento_vendedor,'descuento_planilla',jsonb_build_object('comision_original',c.comision_total,'comision_reversible',reversible,'total_abonado_cliente',abonado_cliente,'descuento_calculado',descuento_vendedor,'bateria',bono,'productividad',prod));
 IF NOT pagada THEN
 UPDATE public.inv_contrato_detalles SET comision_linea=0 WHERE contrato_id=p_id;
 UPDATE public.inv_contratos SET comision_total=prod,actualizado_en=clock_timestamp() WHERE id=p_id;
 END IF;
 IF sup.contrato_id IS NOT NULL THEN
 INSERT INTO cln_admin_internal.reversiones_devolucion_v57 VALUES(p_id,sup.persona_id,'supervisor',p_fecha,sup.comision,'descuento_planilla',jsonb_build_object('total_supervisado',sup.total));
 END IF;
 END IF;
 RETURN jsonb_build_object('guardado',true);
END $$;
CREATE OR REPLACE FUNCTION public.cln_registrar_cierre_v57(p_id uuid,p_tipo text,p_fecha date,p_motivo text,p_datos jsonb,p_op uuid)
RETURNS jsonb LANGUAGE sql SECURITY INVOKER SET search_path='' AS $$SELECT cln_admin_internal.registrar_cierre_v57(p_id,p_tipo,p_fecha,p_motivo,p_datos,p_op)$$;
REVOKE ALL ON FUNCTION cln_admin_internal.registrar_cierre_v57(uuid,text,date,text,jsonb,uuid) FROM PUBLIC,anon;
REVOKE ALL ON FUNCTION public.cln_registrar_cierre_v57(uuid,text,date,text,jsonb,uuid) FROM PUBLIC,anon;
GRANT EXECUTE ON FUNCTION cln_admin_internal.registrar_cierre_v57(uuid,text,date,text,jsonb,uuid) TO authenticated;
GRANT EXECUTE ON FUNCTION public.cln_registrar_cierre_v57(uuid,text,date,text,jsonb,uuid) TO authenticated;
-- Prevent later voids from creating a second reversal.
CREATE OR REPLACE FUNCTION cln_admin_internal.proteger_cierre_v57()
RETURNS trigger LANGUAGE plpgsql SECURITY DEFINER SET search_path='' AS $$
BEGIN
 IF OLD.estado IS DISTINCT FROM NEW.estado AND EXISTS(SELECT 1 FROM public.inv_contratos c JOIN cln_admin_internal.cierres_comerciales_v57 e ON e.contrato_id=c.id WHERE c.venta_id=OLD.id) THEN RAISE EXCEPTION 'Venta con cierre comercial; requiere conciliación';END IF;
 RETURN NEW;
END $$;
REVOKE ALL ON FUNCTION cln_admin_internal.proteger_cierre_v57() FROM PUBLIC,anon,authenticated;
CREATE TRIGGER cln_proteger_cierre_v57 BEFORE UPDATE OF estado ON public.inv_ventas FOR EACH ROW EXECUTE FUNCTION cln_admin_internal.proteger_cierre_v57();
CREATE OR REPLACE FUNCTION cln_admin_internal.descuentos_devolucion_v57(p_persona uuid,p_desde date,p_hasta date)
RETURNS jsonb LANGUAGE plpgsql STABLE SECURITY DEFINER SET search_path='' AS $$
BEGIN
 PERFORM cln_admin_internal.autorizar_tarjeta_v54();
 IF NOT EXISTS(SELECT 1 FROM public.inv_members WHERE user_id=auth.uid() AND rol='admin') THEN RAISE EXCEPTION 'Planillas: acceso reservado al administrador';END IF;
 IF p_persona IS NULL OR p_desde IS NULL OR p_hasta IS NULL OR p_hasta<p_desde OR p_hasta-p_desde>366 THEN RAISE EXCEPTION 'Período inválido';END IF;
 RETURN (SELECT jsonb_build_object('descuentos_centavos',coalesce(sum(r.monto*100) FILTER(WHERE modalidad='descuento_planilla'),0),'revertidas_centavos',coalesce(sum(r.monto*100) FILTER(WHERE modalidad='pendiente_revertida'),0),'filas',coalesce(jsonb_agg(jsonb_build_object('fecha',r.fecha,'concepto',r.concepto,'monto',r.monto,'modalidad',r.modalidad,'cliente',c.datos->>'cliente','articulo',c.datos->>'articulo') ORDER BY r.fecha,r.contrato_id,r.concepto),'[]'::jsonb)) FROM cln_admin_internal.reversiones_devolucion_v57 r JOIN cln_admin_internal.cierres_comerciales_v57 c USING(contrato_id) WHERE r.persona_id=p_persona AND r.fecha BETWEEN p_desde AND p_hasta);
END $$;
CREATE OR REPLACE FUNCTION public.cln_descuentos_devolucion_v57(p_persona uuid,p_desde date,p_hasta date)
RETURNS jsonb LANGUAGE sql SECURITY INVOKER SET search_path='' AS $$SELECT cln_admin_internal.descuentos_devolucion_v57(p_persona,p_desde,p_hasta)$$;
REVOKE ALL ON FUNCTION cln_admin_internal.descuentos_devolucion_v57(uuid,date,date) FROM PUBLIC,anon;
REVOKE ALL ON FUNCTION public.cln_descuentos_devolucion_v57(uuid,date,date) FROM PUBLIC,anon;
GRANT EXECUTE ON FUNCTION cln_admin_internal.descuentos_devolucion_v57(uuid,date,date) TO authenticated;
GRANT EXECUTE ON FUNCTION public.cln_descuentos_devolucion_v57(uuid,date,date) TO authenticated;
CREATE OR REPLACE FUNCTION cln_admin_internal.comisiones_desglose_v39(p_persona uuid, p_desde date, p_hasta date, p_pagina integer)
 RETURNS jsonb
 LANGUAGE plpgsql
 STABLE SECURITY DEFINER
 SET search_path TO ''
AS $function$
DECLARE b jsonb; r jsonb; totals jsonb;
BEGIN
 PERFORM cln_admin_internal.autorizar_cartera_v37();
 b:=cln_admin_internal.consultar_comisiones_planilla(p_persona,p_desde,p_hasta,p_pagina);
 IF b->>'vinculado'<>'true' THEN RETURN b; END IF;
 SELECT coalesce(jsonb_agg(x||jsonb_build_object('bono_baterias',coalesce(s.bono,0),'unidades_bateria',coalesce(s.unidades,0),'bono_productividad',coalesce(p.bono,0),'numero_venta_quincena',p.numero_venta,'inicio_quincena',p.inicio_quincena,'comision_base',(x->>'comision')::numeric-coalesce(s.bono,0)-coalesce(p.bono,0)) ORDER BY ord),'[]'::jsonb) INTO r
 FROM jsonb_array_elements(b->'filas') WITH ORDINALITY z(x,ord) LEFT JOIN cln_admin_internal.contract_battery_bonus_v39 s ON s.contrato_id=(x->>'contrato_id')::uuid AND NOT EXISTS(SELECT 1 FROM cln_admin_internal.reversiones_devolucion_v57 rv WHERE rv.contrato_id=s.contrato_id AND rv.concepto='vendedor' AND rv.modalidad='pendiente_revertida') LEFT JOIN cln_admin_internal.contract_productivity_v39 p ON p.contrato_id=(x->>'contrato_id')::uuid;
 SELECT jsonb_build_object('base_periodo',coalesce(sum(c.comision_total-coalesce(s.bono,0)-coalesce(p.bono,0)) FILTER(WHERE c.fecha BETWEEN p_desde AND p_hasta),0),'bono_periodo',coalesce(sum(s.bono) FILTER(WHERE c.fecha BETWEEN p_desde AND p_hasta),0),'productividad_periodo',coalesce(sum(p.bono) FILTER(WHERE c.fecha BETWEEN p_desde AND p_hasta),0),'ventas_periodo',count(*) FILTER(WHERE c.fecha BETWEEN p_desde AND p_hasta),'productividad_pendiente',coalesce(sum(p.bono) FILTER(WHERE c.comision_estado='pendiente' AND c.fecha<=p_hasta),0),'unidades_periodo',coalesce(sum(s.unidades) FILTER(WHERE c.fecha BETWEEN p_desde AND p_hasta),0),'bono_pendiente',coalesce(sum(s.bono) FILTER(WHERE c.comision_estado='pendiente' AND c.fecha<=p_hasta),0),'base_pendiente',coalesce(sum(c.comision_total-coalesce(s.bono,0)-coalesce(p.bono,0)) FILTER(WHERE c.comision_estado='pendiente' AND c.fecha<=p_hasta),0))
 INTO totals FROM public.inv_contratos c JOIN public.inv_ventas v ON v.id=c.venta_id JOIN public.cln_payroll_people w ON w.vendedor_id=c.vendedor_id LEFT JOIN cln_admin_internal.contract_battery_bonus_v39 s ON s.contrato_id=c.id AND NOT EXISTS(SELECT 1 FROM cln_admin_internal.reversiones_devolucion_v57 rv WHERE rv.contrato_id=s.contrato_id AND rv.concepto='vendedor' AND rv.modalidad='pendiente_revertida') LEFT JOIN cln_admin_internal.contract_productivity_v39 p ON p.contrato_id=c.id
 WHERE w.id=p_persona AND c.estado='confirmado' AND v.estado='registrada' AND v.anulada_en IS NULL;
 RETURN b||totals||jsonb_build_object('filas',r);
END $function$
;
CREATE OR REPLACE FUNCTION cln_admin_internal.supervision_report_v50(p_desde date, p_hasta date, p_pagina integer)
 RETURNS jsonb
 LANGUAGE plpgsql
 STABLE SECURITY DEFINER
 SET search_path TO ''
AS $function$
DECLARE n int; rows jsonb; credits numeric; debits numeric;
BEGIN
 PERFORM cln_admin_internal.autorizar_cartera_v37();
 IF p_desde IS NULL OR p_hasta IS NULL OR p_hasta<p_desde OR p_hasta-p_desde>366 OR p_pagina IS NULL OR p_pagina NOT BETWEEN 0 AND 10000 THEN RAISE EXCEPTION 'Período inválido';END IF;
 WITH events AS (
  SELECT s.contrato_id,s.fecha,'Supervisión'::text tipo,s.comision monto,s.total,cl.nombre cliente,v.nombre vendedor,p.nombre_operativo supervisor,NULL::text motivo FROM cln_admin_internal.supervision_v50 s JOIN public.inv_contratos c ON c.id=s.contrato_id JOIN public.inv_clientes cl ON cl.id=c.cliente_id JOIN public.inv_vendedores v ON v.id=c.vendedor_id JOIN public.cln_payroll_people p ON p.id=s.persona_id
  UNION ALL
  SELECT s.contrato_id,(s.revertido_en AT TIME ZONE 'America/El_Salvador')::date,'Anulación',-s.comision,s.total,cl.nombre,v.nombre,p.nombre_operativo,s.motivo_reversion FROM cln_admin_internal.supervision_v50 s JOIN public.inv_contratos c ON c.id=s.contrato_id JOIN public.inv_clientes cl ON cl.id=c.cliente_id JOIN public.inv_vendedores v ON v.id=c.vendedor_id JOIN public.cln_payroll_people p ON p.id=s.persona_id WHERE s.revertido_en IS NOT NULL
  UNION ALL
  SELECT rv.contrato_id,rv.fecha,'Devolución',-rv.monto,s.total,cl.nombre,v.nombre,p.nombre_operativo,e.motivo FROM cln_admin_internal.reversiones_devolucion_v57 rv JOIN cln_admin_internal.cierres_comerciales_v57 e USING(contrato_id) JOIN cln_admin_internal.supervision_v50 s USING(contrato_id) JOIN public.inv_contratos c ON c.id=rv.contrato_id JOIN public.inv_clientes cl ON cl.id=c.cliente_id JOIN public.inv_vendedores v ON v.id=c.vendedor_id JOIN public.cln_payroll_people p ON p.id=rv.persona_id WHERE rv.concepto='supervisor'
 ),base AS (SELECT * FROM events WHERE fecha BETWEEN p_desde AND p_hasta),pag AS (SELECT * FROM base ORDER BY fecha DESC,contrato_id,tipo LIMIT 50 OFFSET p_pagina*50)
 SELECT (SELECT count(*) FROM base),(SELECT coalesce(sum(monto),0) FROM base WHERE tipo='Supervisión'),(SELECT coalesce(sum(monto),0) FROM base WHERE tipo IN ('Anulación','Devolución')),(SELECT coalesce(jsonb_agg(to_jsonb(pag) ORDER BY fecha DESC,contrato_id,tipo),'[]'::jsonb) FROM pag) INTO n,credits,debits,rows;
 RETURN jsonb_build_object('filas',rows,'total',n,'hay_mas',n>(p_pagina+1)*50,'supervision',credits,'reversiones',debits,'neto',credits+debits);
END $function$
;
CREATE OR REPLACE FUNCTION cln_admin_internal.calcular_libro_v57(p_desde date, p_hasta date)
 RETURNS jsonb
 LANGUAGE sql
 STABLE
 SET search_path TO ''
AS $function$
WITH ventas AS (
 SELECT v.id,v.total,v.modalidad FROM public.inv_ventas v
 WHERE v.fecha BETWEEN p_desde AND p_hasta AND v.estado='registrada' AND v.anulada_en IS NULL
 AND NOT EXISTS(SELECT 1 FROM public.inv_contratos c JOIN cln_admin_internal.cierres_comerciales_v57 e ON e.contrato_id=c.id WHERE c.venta_id=v.id AND e.fecha<=p_hasta)
), cierres AS (
 SELECT * FROM cln_admin_internal.cierres_comerciales_v57 WHERE fecha BETWEEN p_desde AND p_hasta
), clases AS (
 SELECT 'ventas' tipo,count(*) cantidad,coalesce(sum(total),0) monto,0::numeric prima,0::numeric abonos,0::numeric saldo FROM ventas
 UNION ALL SELECT k.tipo,count(c.contrato_id),coalesce(sum(c.valor),0),coalesce(sum(c.prima),0),coalesce(sum(c.abonos),0),coalesce(sum(c.saldo),0)
 FROM (VALUES('cancelada'),('devolucion'),('depurada')) k(tipo) LEFT JOIN cierres c USING(tipo) GROUP BY k.tipo
)
SELECT jsonb_build_object('totales',(SELECT jsonb_object_agg(tipo,to_jsonb(clases)-'tipo') FROM clases),
'credito',(SELECT jsonb_build_object('cantidad',count(*),'monto',coalesce(sum(total),0)) FROM ventas WHERE modalidad='credito'),
'contado',(SELECT jsonb_build_object('cantidad',count(*),'monto',coalesce(sum(total),0)) FROM ventas WHERE modalidad='contado'),
'cierres',(SELECT coalesce(jsonb_agg(jsonb_build_object('tipo',tipo,'fecha',fecha,'fecha_venta',fecha_venta,'valor',valor,'prima',prima,'abonos',abonos,'saldo',saldo,'ultimo_abono',ultimo_abono,'cliente',datos->>'cliente','articulo',datos->>'articulo','ruta',datos->>'ruta','vendedor',datos->>'vendedor','dui',datos->>'dui','direccion',datos->>'direccion','motivo',motivo,'total_abonado',prima+abonos,'costo',datos->'costo','depreciacion',datos->'depreciacion','comision_cobrador',datos->'comision_cobrador_registrada','comision_vendedor',datos->'comision_vendedor_base_y_bateria','comision_supervisor',datos->'comision_supervisor','estado_mercaderia',datos->'captura'->>'estado_mercaderia') ORDER BY fecha DESC,contrato_id),'[]'::jsonb) FROM cierres),
'desde',p_desde,'hasta',p_hasta,'alcance','Registros operativos CL Nexus; cierres históricos del Excel pendientes de importar')
$function$
;
 THEN RAISE EXCEPTION 'Indique el total abonado por el cliente (prima y todos los abonos)';END IF;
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
 d:=cln_admin_internal.datos_tarjeta_v52(p_id)||jsonb_build_object('captura',p_datos,'total_abonado',pr+a,'comision_vendedor_original',c.comision_total,'comision_vendedor_base_y_bateria',reversible,'bono_bateria',bono,'bono_productividad',prod,'comision_cobrador_registrada',cobro_com,'comision_supervisor',coalesce(sup.comision,0),'costo',costo,'depreciacion',deprec);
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
 IF sup.contrato_id IS NOT NULL THEN
 INSERT INTO cln_admin_internal.reversiones_devolucion_v57 VALUES(p_id,sup.persona_id,'supervisor',p_fecha,round(v.total*0.01,2),'descuento_planilla',jsonb_build_object('total_original_venta',v.total,'porcentaje',1,'descuento_calculado',round(v.total*0.01,2)));
 END IF;
 END IF;
 RETURN jsonb_build_object('guardado',true);
END $$;
CREATE OR REPLACE FUNCTION public.cln_registrar_cierre_v57(p_id uuid,p_tipo text,p_fecha date,p_motivo text,p_datos jsonb,p_op uuid)
RETURNS jsonb LANGUAGE sql SECURITY INVOKER SET search_path='' AS $$SELECT cln_admin_internal.registrar_cierre_v57(p_id,p_tipo,p_fecha,p_motivo,p_datos,p_op)$$;
REVOKE ALL ON FUNCTION cln_admin_internal.registrar_cierre_v57(uuid,text,date,text,jsonb,uuid) FROM PUBLIC,anon;
REVOKE ALL ON FUNCTION public.cln_registrar_cierre_v57(uuid,text,date,text,jsonb,uuid) FROM PUBLIC,anon;
GRANT EXECUTE ON FUNCTION cln_admin_internal.registrar_cierre_v57(uuid,text,date,text,jsonb,uuid) TO authenticated;
GRANT EXECUTE ON FUNCTION public.cln_registrar_cierre_v57(uuid,text,date,text,jsonb,uuid) TO authenticated;
-- Prevent later voids from creating a second reversal.
CREATE OR REPLACE FUNCTION cln_admin_internal.proteger_cierre_v57()
RETURNS trigger LANGUAGE plpgsql SECURITY DEFINER SET search_path='' AS $$
BEGIN
 IF OLD.estado IS DISTINCT FROM NEW.estado AND EXISTS(SELECT 1 FROM public.inv_contratos c JOIN cln_admin_internal.cierres_comerciales_v57 e ON e.contrato_id=c.id WHERE c.venta_id=OLD.id) THEN RAISE EXCEPTION 'Venta con cierre comercial; requiere conciliación';END IF;
 RETURN NEW;
END $$;
REVOKE ALL ON FUNCTION cln_admin_internal.proteger_cierre_v57() FROM PUBLIC,anon,authenticated;
CREATE TRIGGER cln_proteger_cierre_v57 BEFORE UPDATE OF estado ON public.inv_ventas FOR EACH ROW EXECUTE FUNCTION cln_admin_internal.proteger_cierre_v57();
CREATE OR REPLACE FUNCTION cln_admin_internal.descuentos_devolucion_v57(p_persona uuid,p_desde date,p_hasta date)
RETURNS jsonb LANGUAGE plpgsql STABLE SECURITY DEFINER SET search_path='' AS $$
BEGIN
 PERFORM cln_admin_internal.autorizar_tarjeta_v54();
 IF NOT EXISTS(SELECT 1 FROM public.inv_members WHERE user_id=auth.uid() AND rol='admin') THEN RAISE EXCEPTION 'Planillas: acceso reservado al administrador';END IF;
 IF p_persona IS NULL OR p_desde IS NULL OR p_hasta IS NULL OR p_hasta<p_desde OR p_hasta-p_desde>366 THEN RAISE EXCEPTION 'Período inválido';END IF;
 RETURN (SELECT jsonb_build_object('descuentos_centavos',coalesce(sum(r.monto*100) FILTER(WHERE modalidad='descuento_planilla'),0),'revertidas_centavos',coalesce(sum(r.monto*100) FILTER(WHERE modalidad='pendiente_revertida'),0),'filas',coalesce(jsonb_agg(jsonb_build_object('fecha',r.fecha,'concepto',r.concepto,'monto',r.monto,'modalidad',r.modalidad,'cliente',c.datos->>'cliente','articulo',c.datos->>'articulo') ORDER BY r.fecha,r.contrato_id,r.concepto),'[]'::jsonb)) FROM cln_admin_internal.reversiones_devolucion_v57 r JOIN cln_admin_internal.cierres_comerciales_v57 c USING(contrato_id) WHERE r.persona_id=p_persona AND r.fecha BETWEEN p_desde AND p_hasta);
END $$;
CREATE OR REPLACE FUNCTION public.cln_descuentos_devolucion_v57(p_persona uuid,p_desde date,p_hasta date)
RETURNS jsonb LANGUAGE sql SECURITY INVOKER SET search_path='' AS $$SELECT cln_admin_internal.descuentos_devolucion_v57(p_persona,p_desde,p_hasta)$$;
REVOKE ALL ON FUNCTION cln_admin_internal.descuentos_devolucion_v57(uuid,date,date) FROM PUBLIC,anon;
REVOKE ALL ON FUNCTION public.cln_descuentos_devolucion_v57(uuid,date,date) FROM PUBLIC,anon;
GRANT EXECUTE ON FUNCTION cln_admin_internal.descuentos_devolucion_v57(uuid,date,date) TO authenticated;
GRANT EXECUTE ON FUNCTION public.cln_descuentos_devolucion_v57(uuid,date,date) TO authenticated;
CREATE OR REPLACE FUNCTION cln_admin_internal.comisiones_desglose_v39(p_persona uuid, p_desde date, p_hasta date, p_pagina integer)
 RETURNS jsonb
 LANGUAGE plpgsql
 STABLE SECURITY DEFINER
 SET search_path TO ''
AS $function$
DECLARE b jsonb; r jsonb; totals jsonb;
BEGIN
 PERFORM cln_admin_internal.autorizar_cartera_v37();
 b:=cln_admin_internal.consultar_comisiones_planilla(p_persona,p_desde,p_hasta,p_pagina);
 IF b->>'vinculado'<>'true' THEN RETURN b; END IF;
 SELECT coalesce(jsonb_agg(x||jsonb_build_object('bono_baterias',coalesce(s.bono,0),'unidades_bateria',coalesce(s.unidades,0),'bono_productividad',coalesce(p.bono,0),'numero_venta_quincena',p.numero_venta,'inicio_quincena',p.inicio_quincena,'comision_base',(x->>'comision')::numeric-coalesce(s.bono,0)-coalesce(p.bono,0)) ORDER BY ord),'[]'::jsonb) INTO r
 FROM jsonb_array_elements(b->'filas') WITH ORDINALITY z(x,ord) LEFT JOIN cln_admin_internal.contract_battery_bonus_v39 s ON s.contrato_id=(x->>'contrato_id')::uuid AND NOT EXISTS(SELECT 1 FROM cln_admin_internal.reversiones_devolucion_v57 rv WHERE rv.contrato_id=s.contrato_id AND rv.concepto='vendedor' AND rv.modalidad='pendiente_revertida') LEFT JOIN cln_admin_internal.contract_productivity_v39 p ON p.contrato_id=(x->>'contrato_id')::uuid;
 SELECT jsonb_build_object('base_periodo',coalesce(sum(c.comision_total-coalesce(s.bono,0)-coalesce(p.bono,0)) FILTER(WHERE c.fecha BETWEEN p_desde AND p_hasta),0),'bono_periodo',coalesce(sum(s.bono) FILTER(WHERE c.fecha BETWEEN p_desde AND p_hasta),0),'productividad_periodo',coalesce(sum(p.bono) FILTER(WHERE c.fecha BETWEEN p_desde AND p_hasta),0),'ventas_periodo',count(*) FILTER(WHERE c.fecha BETWEEN p_desde AND p_hasta),'productividad_pendiente',coalesce(sum(p.bono) FILTER(WHERE c.comision_estado='pendiente' AND c.fecha<=p_hasta),0),'unidades_periodo',coalesce(sum(s.unidades) FILTER(WHERE c.fecha BETWEEN p_desde AND p_hasta),0),'bono_pendiente',coalesce(sum(s.bono) FILTER(WHERE c.comision_estado='pendiente' AND c.fecha<=p_hasta),0),'base_pendiente',coalesce(sum(c.comision_total-coalesce(s.bono,0)-coalesce(p.bono,0)) FILTER(WHERE c.comision_estado='pendiente' AND c.fecha<=p_hasta),0))
 INTO totals FROM public.inv_contratos c JOIN public.inv_ventas v ON v.id=c.venta_id JOIN public.cln_payroll_people w ON w.vendedor_id=c.vendedor_id LEFT JOIN cln_admin_internal.contract_battery_bonus_v39 s ON s.contrato_id=c.id AND NOT EXISTS(SELECT 1 FROM cln_admin_internal.reversiones_devolucion_v57 rv WHERE rv.contrato_id=s.contrato_id AND rv.concepto='vendedor' AND rv.modalidad='pendiente_revertida') LEFT JOIN cln_admin_internal.contract_productivity_v39 p ON p.contrato_id=c.id
 WHERE w.id=p_persona AND c.estado='confirmado' AND v.estado='registrada' AND v.anulada_en IS NULL;
 RETURN b||totals||jsonb_build_object('filas',r);
END $function$
;
CREATE OR REPLACE FUNCTION cln_admin_internal.supervision_report_v50(p_desde date, p_hasta date, p_pagina integer)
 RETURNS jsonb
 LANGUAGE plpgsql
 STABLE SECURITY DEFINER
 SET search_path TO ''
AS $function$
DECLARE n int; rows jsonb; credits numeric; debits numeric;
BEGIN
 PERFORM cln_admin_internal.autorizar_cartera_v37();
 IF p_desde IS NULL OR p_hasta IS NULL OR p_hasta<p_desde OR p_hasta-p_desde>366 OR p_pagina IS NULL OR p_pagina NOT BETWEEN 0 AND 10000 THEN RAISE EXCEPTION 'Período inválido';END IF;
 WITH events AS (
  SELECT s.contrato_id,s.fecha,'Supervisión'::text tipo,s.comision monto,s.total,cl.nombre cliente,v.nombre vendedor,p.nombre_operativo supervisor,NULL::text motivo FROM cln_admin_internal.supervision_v50 s JOIN public.inv_contratos c ON c.id=s.contrato_id JOIN public.inv_clientes cl ON cl.id=c.cliente_id JOIN public.inv_vendedores v ON v.id=c.vendedor_id JOIN public.cln_payroll_people p ON p.id=s.persona_id
  UNION ALL
  SELECT s.contrato_id,(s.revertido_en AT TIME ZONE 'America/El_Salvador')::date,'Anulación',-s.comision,s.total,cl.nombre,v.nombre,p.nombre_operativo,s.motivo_reversion FROM cln_admin_internal.supervision_v50 s JOIN public.inv_contratos c ON c.id=s.contrato_id JOIN public.inv_clientes cl ON cl.id=c.cliente_id JOIN public.inv_vendedores v ON v.id=c.vendedor_id JOIN public.cln_payroll_people p ON p.id=s.persona_id WHERE s.revertido_en IS NOT NULL
  UNION ALL
  SELECT rv.contrato_id,rv.fecha,'Devolución',-rv.monto,s.total,cl.nombre,v.nombre,p.nombre_operativo,e.motivo FROM cln_admin_internal.reversiones_devolucion_v57 rv JOIN cln_admin_internal.cierres_comerciales_v57 e USING(contrato_id) JOIN cln_admin_internal.supervision_v50 s USING(contrato_id) JOIN public.inv_contratos c ON c.id=rv.contrato_id JOIN public.inv_clientes cl ON cl.id=c.cliente_id JOIN public.inv_vendedores v ON v.id=c.vendedor_id JOIN public.cln_payroll_people p ON p.id=rv.persona_id WHERE rv.concepto='supervisor'
 ),base AS (SELECT * FROM events WHERE fecha BETWEEN p_desde AND p_hasta),pag AS (SELECT * FROM base ORDER BY fecha DESC,contrato_id,tipo LIMIT 50 OFFSET p_pagina*50)
 SELECT (SELECT count(*) FROM base),(SELECT coalesce(sum(monto),0) FROM base WHERE tipo='Supervisión'),(SELECT coalesce(sum(monto),0) FROM base WHERE tipo IN ('Anulación','Devolución')),(SELECT coalesce(jsonb_agg(to_jsonb(pag) ORDER BY fecha DESC,contrato_id,tipo),'[]'::jsonb) FROM pag) INTO n,credits,debits,rows;
 RETURN jsonb_build_object('filas',rows,'total',n,'hay_mas',n>(p_pagina+1)*50,'supervision',credits,'reversiones',debits,'neto',credits+debits);
END $function$
;
CREATE OR REPLACE FUNCTION cln_admin_internal.calcular_libro_v57(p_desde date, p_hasta date)
 RETURNS jsonb
 LANGUAGE sql
 STABLE
 SET search_path TO ''
AS $function$
WITH ventas AS (
 SELECT v.id,v.total,v.modalidad FROM public.inv_ventas v
 WHERE v.fecha BETWEEN p_desde AND p_hasta AND v.estado='registrada' AND v.anulada_en IS NULL
 AND NOT EXISTS(SELECT 1 FROM public.inv_contratos c JOIN cln_admin_internal.cierres_comerciales_v57 e ON e.contrato_id=c.id WHERE c.venta_id=v.id AND e.fecha<=p_hasta)
), cierres AS (
 SELECT * FROM cln_admin_internal.cierres_comerciales_v57 WHERE fecha BETWEEN p_desde AND p_hasta
), clases AS (
 SELECT 'ventas' tipo,count(*) cantidad,coalesce(sum(total),0) monto,0::numeric prima,0::numeric abonos,0::numeric saldo FROM ventas
 UNION ALL SELECT k.tipo,count(c.contrato_id),coalesce(sum(c.valor),0),coalesce(sum(c.prima),0),coalesce(sum(c.abonos),0),coalesce(sum(c.saldo),0)
 FROM (VALUES('cancelada'),('devolucion'),('depurada')) k(tipo) LEFT JOIN cierres c USING(tipo) GROUP BY k.tipo
)
SELECT jsonb_build_object('totales',(SELECT jsonb_object_agg(tipo,to_jsonb(clases)-'tipo') FROM clases),
'credito',(SELECT jsonb_build_object('cantidad',count(*),'monto',coalesce(sum(total),0)) FROM ventas WHERE modalidad='credito'),
'contado',(SELECT jsonb_build_object('cantidad',count(*),'monto',coalesce(sum(total),0)) FROM ventas WHERE modalidad='contado'),
'cierres',(SELECT coalesce(jsonb_agg(jsonb_build_object('tipo',tipo,'fecha',fecha,'fecha_venta',fecha_venta,'valor',valor,'prima',prima,'abonos',abonos,'saldo',saldo,'ultimo_abono',ultimo_abono,'cliente',datos->>'cliente','articulo',datos->>'articulo','ruta',datos->>'ruta','vendedor',datos->>'vendedor','dui',datos->>'dui','direccion',datos->>'direccion','motivo',motivo,'total_abonado',prima+abonos,'costo',datos->'costo','depreciacion',datos->'depreciacion','comision_cobrador',datos->'comision_cobrador_registrada','comision_vendedor',datos->'comision_vendedor_base_y_bateria','comision_supervisor',datos->'comision_supervisor','estado_mercaderia',datos->'captura'->>'estado_mercaderia') ORDER BY fecha DESC,contrato_id),'[]'::jsonb) FROM cierres),
'desde',p_desde,'hasta',p_hasta,'alcance','Registros operativos CL Nexus; cierres históricos del Excel pendientes de importar')
$function$
;
 THEN RAISE EXCEPTION 'Indique el monto cancelado';END IF;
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
 abonado_cliente:=(p_datos->>'total_abonado_cliente')::numeric; IF abonado_cliente>v.total THEN RAISE EXCEPTION 'El monto cancelado no puede superar el valor de la venta';END IF;
 IF saldo<0 OR (p_tipo='depurada' AND saldo=0) THEN RAISE EXCEPTION 'Saldo no válido para este cierre';END IF;
 IF p_fecha<greatest(c.fecha,ultima,(SELECT max((fecha_recibida AT TIME ZONE 'America/El_Salvador')::date) FROM public.inv_contrato_primas WHERE contrato_id=p_id AND estado='recibida')) THEN RAISE EXCEPTION 'Fecha anterior a venta o último abono';END IF;
 SELECT monto INTO ultimo FROM public.cln_route_payments WHERE contrato_id=p_id ORDER BY fecha DESC,creado_en DESC,id DESC LIMIT 1;
 SELECT id INTO persona FROM public.cln_payroll_people WHERE vendedor_id=c.vendedor_id;
 IF persona IS NULL THEN RAISE EXCEPTION 'Vendedor sin planilla vinculada';END IF;
 SELECT coalesce(pp.bono,0),coalesce(bb.bono,0) INTO prod,bono FROM cln_admin_internal.contract_productivity_v39 pp LEFT JOIN cln_admin_internal.contract_battery_bonus_v39 bb USING(contrato_id) WHERE pp.contrato_id=p_id;
 IF NOT FOUND OR c.comision_total<prod THEN RAISE EXCEPTION 'Comisión requiere conciliación';END IF;
 reversible:=c.comision_total-prod;
 abonado_cliente:=coalesce(abonado_cliente,0);
 pagada:=c.comision_estado='pagada';
 IF pagada IS DISTINCT FROM EXISTS(SELECT 1 FROM cln_admin_internal.commission_payments WHERE contrato_id=p_id) THEN RAISE EXCEPTION 'Pago de comisión requiere conciliación';END IF;
 SELECT * INTO sup FROM cln_admin_internal.supervision_v50 WHERE contrato_id=p_id;
 IF sup.revertido_en IS NOT NULL THEN RAISE EXCEPTION 'Supervisión ya revertida';END IF;
 d:=cln_admin_internal.datos_tarjeta_v52(p_id)||jsonb_build_object('captura',p_datos,'total_abonado',pr+a,'total_abonado_cliente_capturado',abonado_cliente,'comision_vendedor_original',c.comision_total,'comision_vendedor_base_y_bateria',reversible,'bono_bateria',bono,'bono_productividad',prod,'comision_cobrador_registrada',cobro_com,'comision_supervisor',coalesce(sup.comision,0),'costo',costo,'depreciacion',deprec);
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
 descuento_vendedor:=greatest(reversible-abonado_cliente,0);
 INSERT INTO cln_admin_internal.reversiones_devolucion_v57 VALUES(p_id,persona,'vendedor',p_fecha,descuento_vendedor,'descuento_planilla',jsonb_build_object('comision_original',c.comision_total,'comision_reversible',reversible,'monto_cancelado',abonado_cliente,'descuento_calculado',descuento_vendedor,'bateria',bono,'productividad',prod));
 IF NOT pagada THEN
 UPDATE public.inv_contrato_detalles SET comision_linea=0 WHERE contrato_id=p_id;
 UPDATE public.inv_contratos SET comision_total=prod,actualizado_en=clock_timestamp() WHERE id=p_id;
 END IF;
 IF sup.contrato_id IS NOT NULL THEN
 INSERT INTO cln_admin_internal.reversiones_devolucion_v57 VALUES(p_id,sup.persona_id,'supervisor',p_fecha,round(v.total*0.01,2),'descuento_planilla',jsonb_build_object('total_supervisado',v.total,'porcentaje',1));
 END IF;
 RETURN jsonb_build_object('guardado',true);
END $$;
CREATE OR REPLACE FUNCTION public.cln_registrar_cierre_v57(p_id uuid,p_tipo text,p_fecha date,p_motivo text,p_datos jsonb,p_op uuid)
RETURNS jsonb LANGUAGE sql SECURITY INVOKER SET search_path='' AS $$SELECT cln_admin_internal.registrar_cierre_v57(p_id,p_tipo,p_fecha,p_motivo,p_datos,p_op)$$;
REVOKE ALL ON FUNCTION cln_admin_internal.registrar_cierre_v57(uuid,text,date,text,jsonb,uuid) FROM PUBLIC,anon;
REVOKE ALL ON FUNCTION public.cln_registrar_cierre_v57(uuid,text,date,text,jsonb,uuid) FROM PUBLIC,anon;
GRANT EXECUTE ON FUNCTION cln_admin_internal.registrar_cierre_v57(uuid,text,date,text,jsonb,uuid) TO authenticated;
GRANT EXECUTE ON FUNCTION public.cln_registrar_cierre_v57(uuid,text,date,text,jsonb,uuid) TO authenticated;
-- Prevent later voids from creating a second reversal.
CREATE OR REPLACE FUNCTION cln_admin_internal.proteger_cierre_v57()
RETURNS trigger LANGUAGE plpgsql SECURITY DEFINER SET search_path='' AS $$
BEGIN
 IF OLD.estado IS DISTINCT FROM NEW.estado AND EXISTS(SELECT 1 FROM public.inv_contratos c JOIN cln_admin_internal.cierres_comerciales_v57 e ON e.contrato_id=c.id WHERE c.venta_id=OLD.id) THEN RAISE EXCEPTION 'Venta con cierre comercial; requiere conciliación';END IF;
 RETURN NEW;
END $$;
REVOKE ALL ON FUNCTION cln_admin_internal.proteger_cierre_v57() FROM PUBLIC,anon,authenticated;
CREATE TRIGGER cln_proteger_cierre_v57 BEFORE UPDATE OF estado ON public.inv_ventas FOR EACH ROW EXECUTE FUNCTION cln_admin_internal.proteger_cierre_v57();
CREATE OR REPLACE FUNCTION cln_admin_internal.descuentos_devolucion_v57(p_persona uuid,p_desde date,p_hasta date)
RETURNS jsonb LANGUAGE plpgsql STABLE SECURITY DEFINER SET search_path='' AS $$
BEGIN
 PERFORM cln_admin_internal.autorizar_tarjeta_v54();
 IF NOT EXISTS(SELECT 1 FROM public.inv_members WHERE user_id=auth.uid() AND rol='admin') THEN RAISE EXCEPTION 'Planillas: acceso reservado al administrador';END IF;
 IF p_persona IS NULL OR p_desde IS NULL OR p_hasta IS NULL OR p_hasta<p_desde OR p_hasta-p_desde>366 THEN RAISE EXCEPTION 'Período inválido';END IF;
 RETURN (SELECT jsonb_build_object('descuentos_centavos',coalesce(sum(r.monto*100) FILTER(WHERE modalidad='descuento_planilla'),0),'revertidas_centavos',coalesce(sum(r.monto*100) FILTER(WHERE modalidad='pendiente_revertida'),0),'filas',coalesce(jsonb_agg(jsonb_build_object('fecha',r.fecha,'concepto',r.concepto,'monto',r.monto,'modalidad',r.modalidad,'cliente',c.datos->>'cliente','articulo',c.datos->>'articulo') ORDER BY r.fecha,r.contrato_id,r.concepto),'[]'::jsonb)) FROM cln_admin_internal.reversiones_devolucion_v57 r JOIN cln_admin_internal.cierres_comerciales_v57 c USING(contrato_id) WHERE r.persona_id=p_persona AND r.fecha BETWEEN p_desde AND p_hasta);
END $$;
CREATE OR REPLACE FUNCTION public.cln_descuentos_devolucion_v57(p_persona uuid,p_desde date,p_hasta date)
RETURNS jsonb LANGUAGE sql SECURITY INVOKER SET search_path='' AS $$SELECT cln_admin_internal.descuentos_devolucion_v57(p_persona,p_desde,p_hasta)$$;
REVOKE ALL ON FUNCTION cln_admin_internal.descuentos_devolucion_v57(uuid,date,date) FROM PUBLIC,anon;
REVOKE ALL ON FUNCTION public.cln_descuentos_devolucion_v57(uuid,date,date) FROM PUBLIC,anon;
GRANT EXECUTE ON FUNCTION cln_admin_internal.descuentos_devolucion_v57(uuid,date,date) TO authenticated;
GRANT EXECUTE ON FUNCTION public.cln_descuentos_devolucion_v57(uuid,date,date) TO authenticated;
CREATE OR REPLACE FUNCTION cln_admin_internal.comisiones_desglose_v39(p_persona uuid, p_desde date, p_hasta date, p_pagina integer)
 RETURNS jsonb
 LANGUAGE plpgsql
 STABLE SECURITY DEFINER
 SET search_path TO ''
AS $function$
DECLARE b jsonb; r jsonb; totals jsonb;
BEGIN
 PERFORM cln_admin_internal.autorizar_cartera_v37();
 b:=cln_admin_internal.consultar_comisiones_planilla(p_persona,p_desde,p_hasta,p_pagina);
 IF b->>'vinculado'<>'true' THEN RETURN b; END IF;
 SELECT coalesce(jsonb_agg(x||jsonb_build_object('bono_baterias',coalesce(s.bono,0),'unidades_bateria',coalesce(s.unidades,0),'bono_productividad',coalesce(p.bono,0),'numero_venta_quincena',p.numero_venta,'inicio_quincena',p.inicio_quincena,'comision_base',(x->>'comision')::numeric-coalesce(s.bono,0)-coalesce(p.bono,0)) ORDER BY ord),'[]'::jsonb) INTO r
 FROM jsonb_array_elements(b->'filas') WITH ORDINALITY z(x,ord) LEFT JOIN cln_admin_internal.contract_battery_bonus_v39 s ON s.contrato_id=(x->>'contrato_id')::uuid AND NOT EXISTS(SELECT 1 FROM cln_admin_internal.reversiones_devolucion_v57 rv WHERE rv.contrato_id=s.contrato_id AND rv.concepto='vendedor' AND rv.modalidad='pendiente_revertida') LEFT JOIN cln_admin_internal.contract_productivity_v39 p ON p.contrato_id=(x->>'contrato_id')::uuid;
 SELECT jsonb_build_object('base_periodo',coalesce(sum(c.comision_total-coalesce(s.bono,0)-coalesce(p.bono,0)) FILTER(WHERE c.fecha BETWEEN p_desde AND p_hasta),0),'bono_periodo',coalesce(sum(s.bono) FILTER(WHERE c.fecha BETWEEN p_desde AND p_hasta),0),'productividad_periodo',coalesce(sum(p.bono) FILTER(WHERE c.fecha BETWEEN p_desde AND p_hasta),0),'ventas_periodo',count(*) FILTER(WHERE c.fecha BETWEEN p_desde AND p_hasta),'productividad_pendiente',coalesce(sum(p.bono) FILTER(WHERE c.comision_estado='pendiente' AND c.fecha<=p_hasta),0),'unidades_periodo',coalesce(sum(s.unidades) FILTER(WHERE c.fecha BETWEEN p_desde AND p_hasta),0),'bono_pendiente',coalesce(sum(s.bono) FILTER(WHERE c.comision_estado='pendiente' AND c.fecha<=p_hasta),0),'base_pendiente',coalesce(sum(c.comision_total-coalesce(s.bono,0)-coalesce(p.bono,0)) FILTER(WHERE c.comision_estado='pendiente' AND c.fecha<=p_hasta),0))
 INTO totals FROM public.inv_contratos c JOIN public.inv_ventas v ON v.id=c.venta_id JOIN public.cln_payroll_people w ON w.vendedor_id=c.vendedor_id LEFT JOIN cln_admin_internal.contract_battery_bonus_v39 s ON s.contrato_id=c.id AND NOT EXISTS(SELECT 1 FROM cln_admin_internal.reversiones_devolucion_v57 rv WHERE rv.contrato_id=s.contrato_id AND rv.concepto='vendedor' AND rv.modalidad='pendiente_revertida') LEFT JOIN cln_admin_internal.contract_productivity_v39 p ON p.contrato_id=c.id
 WHERE w.id=p_persona AND c.estado='confirmado' AND v.estado='registrada' AND v.anulada_en IS NULL;
 RETURN b||totals||jsonb_build_object('filas',r);
END $function$
;
CREATE OR REPLACE FUNCTION cln_admin_internal.supervision_report_v50(p_desde date, p_hasta date, p_pagina integer)
 RETURNS jsonb
 LANGUAGE plpgsql
 STABLE SECURITY DEFINER
 SET search_path TO ''
AS $function$
DECLARE n int; rows jsonb; credits numeric; debits numeric;
BEGIN
 PERFORM cln_admin_internal.autorizar_cartera_v37();
 IF p_desde IS NULL OR p_hasta IS NULL OR p_hasta<p_desde OR p_hasta-p_desde>366 OR p_pagina IS NULL OR p_pagina NOT BETWEEN 0 AND 10000 THEN RAISE EXCEPTION 'Período inválido';END IF;
 WITH events AS (
  SELECT s.contrato_id,s.fecha,'Supervisión'::text tipo,s.comision monto,s.total,cl.nombre cliente,v.nombre vendedor,p.nombre_operativo supervisor,NULL::text motivo FROM cln_admin_internal.supervision_v50 s JOIN public.inv_contratos c ON c.id=s.contrato_id JOIN public.inv_clientes cl ON cl.id=c.cliente_id JOIN public.inv_vendedores v ON v.id=c.vendedor_id JOIN public.cln_payroll_people p ON p.id=s.persona_id
  UNION ALL
  SELECT s.contrato_id,(s.revertido_en AT TIME ZONE 'America/El_Salvador')::date,'Anulación',-s.comision,s.total,cl.nombre,v.nombre,p.nombre_operativo,s.motivo_reversion FROM cln_admin_internal.supervision_v50 s JOIN public.inv_contratos c ON c.id=s.contrato_id JOIN public.inv_clientes cl ON cl.id=c.cliente_id JOIN public.inv_vendedores v ON v.id=c.vendedor_id JOIN public.cln_payroll_people p ON p.id=s.persona_id WHERE s.revertido_en IS NOT NULL
  UNION ALL
  SELECT rv.contrato_id,rv.fecha,'Devolución',-rv.monto,s.total,cl.nombre,v.nombre,p.nombre_operativo,e.motivo FROM cln_admin_internal.reversiones_devolucion_v57 rv JOIN cln_admin_internal.cierres_comerciales_v57 e USING(contrato_id) JOIN cln_admin_internal.supervision_v50 s USING(contrato_id) JOIN public.inv_contratos c ON c.id=rv.contrato_id JOIN public.inv_clientes cl ON cl.id=c.cliente_id JOIN public.inv_vendedores v ON v.id=c.vendedor_id JOIN public.cln_payroll_people p ON p.id=rv.persona_id WHERE rv.concepto='supervisor'
 ),base AS (SELECT * FROM events WHERE fecha BETWEEN p_desde AND p_hasta),pag AS (SELECT * FROM base ORDER BY fecha DESC,contrato_id,tipo LIMIT 50 OFFSET p_pagina*50)
 SELECT (SELECT count(*) FROM base),(SELECT coalesce(sum(monto),0) FROM base WHERE tipo='Supervisión'),(SELECT coalesce(sum(monto),0) FROM base WHERE tipo IN ('Anulación','Devolución')),(SELECT coalesce(jsonb_agg(to_jsonb(pag) ORDER BY fecha DESC,contrato_id,tipo),'[]'::jsonb) FROM pag) INTO n,credits,debits,rows;
 RETURN jsonb_build_object('filas',rows,'total',n,'hay_mas',n>(p_pagina+1)*50,'supervision',credits,'reversiones',debits,'neto',credits+debits);
END $function$
;
CREATE OR REPLACE FUNCTION cln_admin_internal.calcular_libro_v57(p_desde date, p_hasta date)
 RETURNS jsonb
 LANGUAGE sql
 STABLE
 SET search_path TO ''
AS $function$
WITH ventas AS (
 SELECT v.id,v.total,v.modalidad FROM public.inv_ventas v
 WHERE v.fecha BETWEEN p_desde AND p_hasta AND v.estado='registrada' AND v.anulada_en IS NULL
 AND NOT EXISTS(SELECT 1 FROM public.inv_contratos c JOIN cln_admin_internal.cierres_comerciales_v57 e ON e.contrato_id=c.id WHERE c.venta_id=v.id AND e.fecha<=p_hasta)
), cierres AS (
 SELECT * FROM cln_admin_internal.cierres_comerciales_v57 WHERE fecha BETWEEN p_desde AND p_hasta
), clases AS (
 SELECT 'ventas' tipo,count(*) cantidad,coalesce(sum(total),0) monto,0::numeric prima,0::numeric abonos,0::numeric saldo FROM ventas
 UNION ALL SELECT k.tipo,count(c.contrato_id),coalesce(sum(c.valor),0),coalesce(sum(c.prima),0),coalesce(sum(c.abonos),0),coalesce(sum(c.saldo),0)
 FROM (VALUES('cancelada'),('devolucion'),('depurada')) k(tipo) LEFT JOIN cierres c USING(tipo) GROUP BY k.tipo
)
SELECT jsonb_build_object('totales',(SELECT jsonb_object_agg(tipo,to_jsonb(clases)-'tipo') FROM clases),
'credito',(SELECT jsonb_build_object('cantidad',count(*),'monto',coalesce(sum(total),0)) FROM ventas WHERE modalidad='credito'),
'contado',(SELECT jsonb_build_object('cantidad',count(*),'monto',coalesce(sum(total),0)) FROM ventas WHERE modalidad='contado'),
'cierres',(SELECT coalesce(jsonb_agg(jsonb_build_object('tipo',tipo,'fecha',fecha,'fecha_venta',fecha_venta,'valor',valor,'prima',prima,'abonos',abonos,'saldo',saldo,'ultimo_abono',ultimo_abono,'cliente',datos->>'cliente','articulo',datos->>'articulo','ruta',datos->>'ruta','vendedor',datos->>'vendedor','dui',datos->>'dui','direccion',datos->>'direccion','motivo',motivo,'total_abonado',prima+abonos,'costo',datos->'costo','depreciacion',datos->'depreciacion','comision_cobrador',datos->'comision_cobrador_registrada','comision_vendedor',datos->'comision_vendedor_base_y_bateria','comision_supervisor',datos->'comision_supervisor','estado_mercaderia',datos->'captura'->>'estado_mercaderia') ORDER BY fecha DESC,contrato_id),'[]'::jsonb) FROM cierres),
'desde',p_desde,'hasta',p_hasta,'alcance','Registros operativos CL Nexus; cierres históricos del Excel pendientes de importar')
$function$
;
 THEN RAISE EXCEPTION 'Indique el total abonado por el cliente (prima y todos los abonos)';END IF;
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
 d:=cln_admin_internal.datos_tarjeta_v52(p_id)||jsonb_build_object('captura',p_datos,'total_abonado',pr+a,'comision_vendedor_original',c.comision_total,'comision_vendedor_base_y_bateria',reversible,'bono_bateria',bono,'bono_productividad',prod,'comision_cobrador_registrada',cobro_com,'comision_supervisor',coalesce(sup.comision,0),'costo',costo,'depreciacion',deprec);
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
 IF sup.contrato_id IS NOT NULL THEN
 INSERT INTO cln_admin_internal.reversiones_devolucion_v57 VALUES(p_id,sup.persona_id,'supervisor',p_fecha,sup.comision,'descuento_planilla',jsonb_build_object('total_supervisado',sup.total));
 END IF;
 END IF;
 RETURN jsonb_build_object('guardado',true);
END $$;
CREATE OR REPLACE FUNCTION public.cln_registrar_cierre_v57(p_id uuid,p_tipo text,p_fecha date,p_motivo text,p_datos jsonb,p_op uuid)
RETURNS jsonb LANGUAGE sql SECURITY INVOKER SET search_path='' AS $$SELECT cln_admin_internal.registrar_cierre_v57(p_id,p_tipo,p_fecha,p_motivo,p_datos,p_op)$$;
REVOKE ALL ON FUNCTION cln_admin_internal.registrar_cierre_v57(uuid,text,date,text,jsonb,uuid) FROM PUBLIC,anon;
REVOKE ALL ON FUNCTION public.cln_registrar_cierre_v57(uuid,text,date,text,jsonb,uuid) FROM PUBLIC,anon;
GRANT EXECUTE ON FUNCTION cln_admin_internal.registrar_cierre_v57(uuid,text,date,text,jsonb,uuid) TO authenticated;
GRANT EXECUTE ON FUNCTION public.cln_registrar_cierre_v57(uuid,text,date,text,jsonb,uuid) TO authenticated;
-- Prevent later voids from creating a second reversal.
CREATE OR REPLACE FUNCTION cln_admin_internal.proteger_cierre_v57()
RETURNS trigger LANGUAGE plpgsql SECURITY DEFINER SET search_path='' AS $$
BEGIN
 IF OLD.estado IS DISTINCT FROM NEW.estado AND EXISTS(SELECT 1 FROM public.inv_contratos c JOIN cln_admin_internal.cierres_comerciales_v57 e ON e.contrato_id=c.id WHERE c.venta_id=OLD.id) THEN RAISE EXCEPTION 'Venta con cierre comercial; requiere conciliación';END IF;
 RETURN NEW;
END $$;
REVOKE ALL ON FUNCTION cln_admin_internal.proteger_cierre_v57() FROM PUBLIC,anon,authenticated;
CREATE TRIGGER cln_proteger_cierre_v57 BEFORE UPDATE OF estado ON public.inv_ventas FOR EACH ROW EXECUTE FUNCTION cln_admin_internal.proteger_cierre_v57();
CREATE OR REPLACE FUNCTION cln_admin_internal.descuentos_devolucion_v57(p_persona uuid,p_desde date,p_hasta date)
RETURNS jsonb LANGUAGE plpgsql STABLE SECURITY DEFINER SET search_path='' AS $$
BEGIN
 PERFORM cln_admin_internal.autorizar_tarjeta_v54();
 IF NOT EXISTS(SELECT 1 FROM public.inv_members WHERE user_id=auth.uid() AND rol='admin') THEN RAISE EXCEPTION 'Planillas: acceso reservado al administrador';END IF;
 IF p_persona IS NULL OR p_desde IS NULL OR p_hasta IS NULL OR p_hasta<p_desde OR p_hasta-p_desde>366 THEN RAISE EXCEPTION 'Período inválido';END IF;
 RETURN (SELECT jsonb_build_object('descuentos_centavos',coalesce(sum(r.monto*100) FILTER(WHERE modalidad='descuento_planilla'),0),'revertidas_centavos',coalesce(sum(r.monto*100) FILTER(WHERE modalidad='pendiente_revertida'),0),'filas',coalesce(jsonb_agg(jsonb_build_object('fecha',r.fecha,'concepto',r.concepto,'monto',r.monto,'modalidad',r.modalidad,'cliente',c.datos->>'cliente','articulo',c.datos->>'articulo') ORDER BY r.fecha,r.contrato_id,r.concepto),'[]'::jsonb)) FROM cln_admin_internal.reversiones_devolucion_v57 r JOIN cln_admin_internal.cierres_comerciales_v57 c USING(contrato_id) WHERE r.persona_id=p_persona AND r.fecha BETWEEN p_desde AND p_hasta);
END $$;
CREATE OR REPLACE FUNCTION public.cln_descuentos_devolucion_v57(p_persona uuid,p_desde date,p_hasta date)
RETURNS jsonb LANGUAGE sql SECURITY INVOKER SET search_path='' AS $$SELECT cln_admin_internal.descuentos_devolucion_v57(p_persona,p_desde,p_hasta)$$;
REVOKE ALL ON FUNCTION cln_admin_internal.descuentos_devolucion_v57(uuid,date,date) FROM PUBLIC,anon;
REVOKE ALL ON FUNCTION public.cln_descuentos_devolucion_v57(uuid,date,date) FROM PUBLIC,anon;
GRANT EXECUTE ON FUNCTION cln_admin_internal.descuentos_devolucion_v57(uuid,date,date) TO authenticated;
GRANT EXECUTE ON FUNCTION public.cln_descuentos_devolucion_v57(uuid,date,date) TO authenticated;
CREATE OR REPLACE FUNCTION cln_admin_internal.comisiones_desglose_v39(p_persona uuid, p_desde date, p_hasta date, p_pagina integer)
 RETURNS jsonb
 LANGUAGE plpgsql
 STABLE SECURITY DEFINER
 SET search_path TO ''
AS $function$
DECLARE b jsonb; r jsonb; totals jsonb;
BEGIN
 PERFORM cln_admin_internal.autorizar_cartera_v37();
 b:=cln_admin_internal.consultar_comisiones_planilla(p_persona,p_desde,p_hasta,p_pagina);
 IF b->>'vinculado'<>'true' THEN RETURN b; END IF;
 SELECT coalesce(jsonb_agg(x||jsonb_build_object('bono_baterias',coalesce(s.bono,0),'unidades_bateria',coalesce(s.unidades,0),'bono_productividad',coalesce(p.bono,0),'numero_venta_quincena',p.numero_venta,'inicio_quincena',p.inicio_quincena,'comision_base',(x->>'comision')::numeric-coalesce(s.bono,0)-coalesce(p.bono,0)) ORDER BY ord),'[]'::jsonb) INTO r
 FROM jsonb_array_elements(b->'filas') WITH ORDINALITY z(x,ord) LEFT JOIN cln_admin_internal.contract_battery_bonus_v39 s ON s.contrato_id=(x->>'contrato_id')::uuid AND NOT EXISTS(SELECT 1 FROM cln_admin_internal.reversiones_devolucion_v57 rv WHERE rv.contrato_id=s.contrato_id AND rv.concepto='vendedor' AND rv.modalidad='pendiente_revertida') LEFT JOIN cln_admin_internal.contract_productivity_v39 p ON p.contrato_id=(x->>'contrato_id')::uuid;
 SELECT jsonb_build_object('base_periodo',coalesce(sum(c.comision_total-coalesce(s.bono,0)-coalesce(p.bono,0)) FILTER(WHERE c.fecha BETWEEN p_desde AND p_hasta),0),'bono_periodo',coalesce(sum(s.bono) FILTER(WHERE c.fecha BETWEEN p_desde AND p_hasta),0),'productividad_periodo',coalesce(sum(p.bono) FILTER(WHERE c.fecha BETWEEN p_desde AND p_hasta),0),'ventas_periodo',count(*) FILTER(WHERE c.fecha BETWEEN p_desde AND p_hasta),'productividad_pendiente',coalesce(sum(p.bono) FILTER(WHERE c.comision_estado='pendiente' AND c.fecha<=p_hasta),0),'unidades_periodo',coalesce(sum(s.unidades) FILTER(WHERE c.fecha BETWEEN p_desde AND p_hasta),0),'bono_pendiente',coalesce(sum(s.bono) FILTER(WHERE c.comision_estado='pendiente' AND c.fecha<=p_hasta),0),'base_pendiente',coalesce(sum(c.comision_total-coalesce(s.bono,0)-coalesce(p.bono,0)) FILTER(WHERE c.comision_estado='pendiente' AND c.fecha<=p_hasta),0))
 INTO totals FROM public.inv_contratos c JOIN public.inv_ventas v ON v.id=c.venta_id JOIN public.cln_payroll_people w ON w.vendedor_id=c.vendedor_id LEFT JOIN cln_admin_internal.contract_battery_bonus_v39 s ON s.contrato_id=c.id AND NOT EXISTS(SELECT 1 FROM cln_admin_internal.reversiones_devolucion_v57 rv WHERE rv.contrato_id=s.contrato_id AND rv.concepto='vendedor' AND rv.modalidad='pendiente_revertida') LEFT JOIN cln_admin_internal.contract_productivity_v39 p ON p.contrato_id=c.id
 WHERE w.id=p_persona AND c.estado='confirmado' AND v.estado='registrada' AND v.anulada_en IS NULL;
 RETURN b||totals||jsonb_build_object('filas',r);
END $function$
;
CREATE OR REPLACE FUNCTION cln_admin_internal.supervision_report_v50(p_desde date, p_hasta date, p_pagina integer)
 RETURNS jsonb
 LANGUAGE plpgsql
 STABLE SECURITY DEFINER
 SET search_path TO ''
AS $function$
DECLARE n int; rows jsonb; credits numeric; debits numeric;
BEGIN
 PERFORM cln_admin_internal.autorizar_cartera_v37();
 IF p_desde IS NULL OR p_hasta IS NULL OR p_hasta<p_desde OR p_hasta-p_desde>366 OR p_pagina IS NULL OR p_pagina NOT BETWEEN 0 AND 10000 THEN RAISE EXCEPTION 'Período inválido';END IF;
 WITH events AS (
  SELECT s.contrato_id,s.fecha,'Supervisión'::text tipo,s.comision monto,s.total,cl.nombre cliente,v.nombre vendedor,p.nombre_operativo supervisor,NULL::text motivo FROM cln_admin_internal.supervision_v50 s JOIN public.inv_contratos c ON c.id=s.contrato_id JOIN public.inv_clientes cl ON cl.id=c.cliente_id JOIN public.inv_vendedores v ON v.id=c.vendedor_id JOIN public.cln_payroll_people p ON p.id=s.persona_id
  UNION ALL
  SELECT s.contrato_id,(s.revertido_en AT TIME ZONE 'America/El_Salvador')::date,'Anulación',-s.comision,s.total,cl.nombre,v.nombre,p.nombre_operativo,s.motivo_reversion FROM cln_admin_internal.supervision_v50 s JOIN public.inv_contratos c ON c.id=s.contrato_id JOIN public.inv_clientes cl ON cl.id=c.cliente_id JOIN public.inv_vendedores v ON v.id=c.vendedor_id JOIN public.cln_payroll_people p ON p.id=s.persona_id WHERE s.revertido_en IS NOT NULL
  UNION ALL
  SELECT rv.contrato_id,rv.fecha,'Devolución',-rv.monto,s.total,cl.nombre,v.nombre,p.nombre_operativo,e.motivo FROM cln_admin_internal.reversiones_devolucion_v57 rv JOIN cln_admin_internal.cierres_comerciales_v57 e USING(contrato_id) JOIN cln_admin_internal.supervision_v50 s USING(contrato_id) JOIN public.inv_contratos c ON c.id=rv.contrato_id JOIN public.inv_clientes cl ON cl.id=c.cliente_id JOIN public.inv_vendedores v ON v.id=c.vendedor_id JOIN public.cln_payroll_people p ON p.id=rv.persona_id WHERE rv.concepto='supervisor'
 ),base AS (SELECT * FROM events WHERE fecha BETWEEN p_desde AND p_hasta),pag AS (SELECT * FROM base ORDER BY fecha DESC,contrato_id,tipo LIMIT 50 OFFSET p_pagina*50)
 SELECT (SELECT count(*) FROM base),(SELECT coalesce(sum(monto),0) FROM base WHERE tipo='Supervisión'),(SELECT coalesce(sum(monto),0) FROM base WHERE tipo IN ('Anulación','Devolución')),(SELECT coalesce(jsonb_agg(to_jsonb(pag) ORDER BY fecha DESC,contrato_id,tipo),'[]'::jsonb) FROM pag) INTO n,credits,debits,rows;
 RETURN jsonb_build_object('filas',rows,'total',n,'hay_mas',n>(p_pagina+1)*50,'supervision',credits,'reversiones',debits,'neto',credits+debits);
END $function$
;
CREATE OR REPLACE FUNCTION cln_admin_internal.calcular_libro_v57(p_desde date, p_hasta date)
 RETURNS jsonb
 LANGUAGE sql
 STABLE
 SET search_path TO ''
AS $function$
WITH ventas AS (
 SELECT v.id,v.total,v.modalidad FROM public.inv_ventas v
 WHERE v.fecha BETWEEN p_desde AND p_hasta AND v.estado='registrada' AND v.anulada_en IS NULL
 AND NOT EXISTS(SELECT 1 FROM public.inv_contratos c JOIN cln_admin_internal.cierres_comerciales_v57 e ON e.contrato_id=c.id WHERE c.venta_id=v.id AND e.fecha<=p_hasta)
), cierres AS (
 SELECT * FROM cln_admin_internal.cierres_comerciales_v57 WHERE fecha BETWEEN p_desde AND p_hasta
), clases AS (
 SELECT 'ventas' tipo,count(*) cantidad,coalesce(sum(total),0) monto,0::numeric prima,0::numeric abonos,0::numeric saldo FROM ventas
 UNION ALL SELECT k.tipo,count(c.contrato_id),coalesce(sum(c.valor),0),coalesce(sum(c.prima),0),coalesce(sum(c.abonos),0),coalesce(sum(c.saldo),0)
 FROM (VALUES('cancelada'),('devolucion'),('depurada')) k(tipo) LEFT JOIN cierres c USING(tipo) GROUP BY k.tipo
)
SELECT jsonb_build_object('totales',(SELECT jsonb_object_agg(tipo,to_jsonb(clases)-'tipo') FROM clases),
'credito',(SELECT jsonb_build_object('cantidad',count(*),'monto',coalesce(sum(total),0)) FROM ventas WHERE modalidad='credito'),
'contado',(SELECT jsonb_build_object('cantidad',count(*),'monto',coalesce(sum(total),0)) FROM ventas WHERE modalidad='contado'),
'cierres',(SELECT coalesce(jsonb_agg(jsonb_build_object('tipo',tipo,'fecha',fecha,'fecha_venta',fecha_venta,'valor',valor,'prima',prima,'abonos',abonos,'saldo',saldo,'ultimo_abono',ultimo_abono,'cliente',datos->>'cliente','articulo',datos->>'articulo','ruta',datos->>'ruta','vendedor',datos->>'vendedor','dui',datos->>'dui','direccion',datos->>'direccion','motivo',motivo,'total_abonado',prima+abonos,'costo',datos->'costo','depreciacion',datos->'depreciacion','comision_cobrador',datos->'comision_cobrador_registrada','comision_vendedor',datos->'comision_vendedor_base_y_bateria','comision_supervisor',datos->'comision_supervisor','estado_mercaderia',datos->'captura'->>'estado_mercaderia') ORDER BY fecha DESC,contrato_id),'[]'::jsonb) FROM cierres),
'desde',p_desde,'hasta',p_hasta,'alcance','Registros operativos CL Nexus; cierres históricos del Excel pendientes de importar')
$function$
;
 THEN RAISE EXCEPTION 'Indique el monto cancelado';END IF;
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
 IF p_tipo='devolucion' THEN abonado_cliente:=(p_datos->>'total_abonado_cliente')::numeric; IF abonado_cliente>v.total THEN RAISE EXCEPTION 'El total abonado no puede superar el valor de la venta';END IF; END IF;
 IF saldo<0 OR (p_tipo='depurada' AND saldo=0) THEN RAISE EXCEPTION 'Saldo no válido para este cierre';END IF;
 IF p_fecha<greatest(c.fecha,ultima,(SELECT max((fecha_recibida AT TIME ZONE 'America/El_Salvador')::date) FROM public.inv_contrato_primas WHERE contrato_id=p_id AND estado='recibida')) THEN RAISE EXCEPTION 'Fecha anterior a venta o último abono';END IF;
 SELECT monto INTO ultimo FROM public.cln_route_payments WHERE contrato_id=p_id ORDER BY fecha DESC,creado_en DESC,id DESC LIMIT 1;
 SELECT id INTO persona FROM public.cln_payroll_people WHERE vendedor_id=c.vendedor_id;
 IF persona IS NULL THEN RAISE EXCEPTION 'Vendedor sin planilla vinculada';END IF;
 SELECT coalesce(pp.bono,0),coalesce(bb.bono,0) INTO prod,bono FROM cln_admin_internal.contract_productivity_v39 pp LEFT JOIN cln_admin_internal.contract_battery_bonus_v39 bb USING(contrato_id) WHERE pp.contrato_id=p_id;
 IF NOT FOUND OR c.comision_total<prod THEN RAISE EXCEPTION 'Comisión requiere conciliación';END IF;
 reversible:=c.comision_total-prod;
 abonado_cliente:=coalesce(abonado_cliente,0);
 pagada:=c.comision_estado='pagada';
 IF pagada IS DISTINCT FROM EXISTS(SELECT 1 FROM cln_admin_internal.commission_payments WHERE contrato_id=p_id) THEN RAISE EXCEPTION 'Pago de comisión requiere conciliación';END IF;
 SELECT * INTO sup FROM cln_admin_internal.supervision_v50 WHERE contrato_id=p_id;
 IF sup.revertido_en IS NOT NULL THEN RAISE EXCEPTION 'Supervisión ya revertida';END IF;
 d:=cln_admin_internal.datos_tarjeta_v52(p_id)||jsonb_build_object('captura',p_datos,'total_abonado',pr+a,'total_abonado_cliente_capturado',abonado_cliente,'comision_vendedor_original',c.comision_total,'comision_vendedor_base_y_bateria',reversible,'bono_bateria',bono,'bono_productividad',prod,'comision_cobrador_registrada',cobro_com,'comision_supervisor',coalesce(sup.comision,0),'costo',costo,'depreciacion',deprec);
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
 descuento_vendedor:=CASE WHEN pagada THEN greatest(reversible-abonado_cliente,0) ELSE reversible END;
 INSERT INTO cln_admin_internal.reversiones_devolucion_v57 VALUES(p_id,persona,'vendedor',p_fecha,descuento_vendedor,CASE WHEN pagada THEN 'descuento_planilla' ELSE 'pendiente_revertida' END,jsonb_build_object('comision_original',c.comision_total,'comision_reversible',reversible,'total_abonado_cliente',abonado_cliente,'descuento_calculado',descuento_vendedor,'bateria',bono,'productividad',prod));
 IF NOT pagada THEN
 UPDATE public.inv_contrato_detalles SET comision_linea=0 WHERE contrato_id=p_id;
 UPDATE public.inv_contratos SET comision_total=prod,actualizado_en=clock_timestamp() WHERE id=p_id;
 END IF;
 IF sup.contrato_id IS NOT NULL THEN
 INSERT INTO cln_admin_internal.reversiones_devolucion_v57 VALUES(p_id,sup.persona_id,'supervisor',p_fecha,sup.comision,'descuento_planilla',jsonb_build_object('total_supervisado',sup.total));
 END IF;
 END IF;
 RETURN jsonb_build_object('guardado',true);
END $$;
CREATE OR REPLACE FUNCTION public.cln_registrar_cierre_v57(p_id uuid,p_tipo text,p_fecha date,p_motivo text,p_datos jsonb,p_op uuid)
RETURNS jsonb LANGUAGE sql SECURITY INVOKER SET search_path='' AS $$SELECT cln_admin_internal.registrar_cierre_v57(p_id,p_tipo,p_fecha,p_motivo,p_datos,p_op)$$;
REVOKE ALL ON FUNCTION cln_admin_internal.registrar_cierre_v57(uuid,text,date,text,jsonb,uuid) FROM PUBLIC,anon;
REVOKE ALL ON FUNCTION public.cln_registrar_cierre_v57(uuid,text,date,text,jsonb,uuid) FROM PUBLIC,anon;
GRANT EXECUTE ON FUNCTION cln_admin_internal.registrar_cierre_v57(uuid,text,date,text,jsonb,uuid) TO authenticated;
GRANT EXECUTE ON FUNCTION public.cln_registrar_cierre_v57(uuid,text,date,text,jsonb,uuid) TO authenticated;
-- Prevent later voids from creating a second reversal.
CREATE OR REPLACE FUNCTION cln_admin_internal.proteger_cierre_v57()
RETURNS trigger LANGUAGE plpgsql SECURITY DEFINER SET search_path='' AS $$
BEGIN
 IF OLD.estado IS DISTINCT FROM NEW.estado AND EXISTS(SELECT 1 FROM public.inv_contratos c JOIN cln_admin_internal.cierres_comerciales_v57 e ON e.contrato_id=c.id WHERE c.venta_id=OLD.id) THEN RAISE EXCEPTION 'Venta con cierre comercial; requiere conciliación';END IF;
 RETURN NEW;
END $$;
REVOKE ALL ON FUNCTION cln_admin_internal.proteger_cierre_v57() FROM PUBLIC,anon,authenticated;
CREATE TRIGGER cln_proteger_cierre_v57 BEFORE UPDATE OF estado ON public.inv_ventas FOR EACH ROW EXECUTE FUNCTION cln_admin_internal.proteger_cierre_v57();
CREATE OR REPLACE FUNCTION cln_admin_internal.descuentos_devolucion_v57(p_persona uuid,p_desde date,p_hasta date)
RETURNS jsonb LANGUAGE plpgsql STABLE SECURITY DEFINER SET search_path='' AS $$
BEGIN
 PERFORM cln_admin_internal.autorizar_tarjeta_v54();
 IF NOT EXISTS(SELECT 1 FROM public.inv_members WHERE user_id=auth.uid() AND rol='admin') THEN RAISE EXCEPTION 'Planillas: acceso reservado al administrador';END IF;
 IF p_persona IS NULL OR p_desde IS NULL OR p_hasta IS NULL OR p_hasta<p_desde OR p_hasta-p_desde>366 THEN RAISE EXCEPTION 'Período inválido';END IF;
 RETURN (SELECT jsonb_build_object('descuentos_centavos',coalesce(sum(r.monto*100) FILTER(WHERE modalidad='descuento_planilla'),0),'revertidas_centavos',coalesce(sum(r.monto*100) FILTER(WHERE modalidad='pendiente_revertida'),0),'filas',coalesce(jsonb_agg(jsonb_build_object('fecha',r.fecha,'concepto',r.concepto,'monto',r.monto,'modalidad',r.modalidad,'cliente',c.datos->>'cliente','articulo',c.datos->>'articulo') ORDER BY r.fecha,r.contrato_id,r.concepto),'[]'::jsonb)) FROM cln_admin_internal.reversiones_devolucion_v57 r JOIN cln_admin_internal.cierres_comerciales_v57 c USING(contrato_id) WHERE r.persona_id=p_persona AND r.fecha BETWEEN p_desde AND p_hasta);
END $$;
CREATE OR REPLACE FUNCTION public.cln_descuentos_devolucion_v57(p_persona uuid,p_desde date,p_hasta date)
RETURNS jsonb LANGUAGE sql SECURITY INVOKER SET search_path='' AS $$SELECT cln_admin_internal.descuentos_devolucion_v57(p_persona,p_desde,p_hasta)$$;
REVOKE ALL ON FUNCTION cln_admin_internal.descuentos_devolucion_v57(uuid,date,date) FROM PUBLIC,anon;
REVOKE ALL ON FUNCTION public.cln_descuentos_devolucion_v57(uuid,date,date) FROM PUBLIC,anon;
GRANT EXECUTE ON FUNCTION cln_admin_internal.descuentos_devolucion_v57(uuid,date,date) TO authenticated;
GRANT EXECUTE ON FUNCTION public.cln_descuentos_devolucion_v57(uuid,date,date) TO authenticated;
CREATE OR REPLACE FUNCTION cln_admin_internal.comisiones_desglose_v39(p_persona uuid, p_desde date, p_hasta date, p_pagina integer)
 RETURNS jsonb
 LANGUAGE plpgsql
 STABLE SECURITY DEFINER
 SET search_path TO ''
AS $function$
DECLARE b jsonb; r jsonb; totals jsonb;
BEGIN
 PERFORM cln_admin_internal.autorizar_cartera_v37();
 b:=cln_admin_internal.consultar_comisiones_planilla(p_persona,p_desde,p_hasta,p_pagina);
 IF b->>'vinculado'<>'true' THEN RETURN b; END IF;
 SELECT coalesce(jsonb_agg(x||jsonb_build_object('bono_baterias',coalesce(s.bono,0),'unidades_bateria',coalesce(s.unidades,0),'bono_productividad',coalesce(p.bono,0),'numero_venta_quincena',p.numero_venta,'inicio_quincena',p.inicio_quincena,'comision_base',(x->>'comision')::numeric-coalesce(s.bono,0)-coalesce(p.bono,0)) ORDER BY ord),'[]'::jsonb) INTO r
 FROM jsonb_array_elements(b->'filas') WITH ORDINALITY z(x,ord) LEFT JOIN cln_admin_internal.contract_battery_bonus_v39 s ON s.contrato_id=(x->>'contrato_id')::uuid AND NOT EXISTS(SELECT 1 FROM cln_admin_internal.reversiones_devolucion_v57 rv WHERE rv.contrato_id=s.contrato_id AND rv.concepto='vendedor' AND rv.modalidad='pendiente_revertida') LEFT JOIN cln_admin_internal.contract_productivity_v39 p ON p.contrato_id=(x->>'contrato_id')::uuid;
 SELECT jsonb_build_object('base_periodo',coalesce(sum(c.comision_total-coalesce(s.bono,0)-coalesce(p.bono,0)) FILTER(WHERE c.fecha BETWEEN p_desde AND p_hasta),0),'bono_periodo',coalesce(sum(s.bono) FILTER(WHERE c.fecha BETWEEN p_desde AND p_hasta),0),'productividad_periodo',coalesce(sum(p.bono) FILTER(WHERE c.fecha BETWEEN p_desde AND p_hasta),0),'ventas_periodo',count(*) FILTER(WHERE c.fecha BETWEEN p_desde AND p_hasta),'productividad_pendiente',coalesce(sum(p.bono) FILTER(WHERE c.comision_estado='pendiente' AND c.fecha<=p_hasta),0),'unidades_periodo',coalesce(sum(s.unidades) FILTER(WHERE c.fecha BETWEEN p_desde AND p_hasta),0),'bono_pendiente',coalesce(sum(s.bono) FILTER(WHERE c.comision_estado='pendiente' AND c.fecha<=p_hasta),0),'base_pendiente',coalesce(sum(c.comision_total-coalesce(s.bono,0)-coalesce(p.bono,0)) FILTER(WHERE c.comision_estado='pendiente' AND c.fecha<=p_hasta),0))
 INTO totals FROM public.inv_contratos c JOIN public.inv_ventas v ON v.id=c.venta_id JOIN public.cln_payroll_people w ON w.vendedor_id=c.vendedor_id LEFT JOIN cln_admin_internal.contract_battery_bonus_v39 s ON s.contrato_id=c.id AND NOT EXISTS(SELECT 1 FROM cln_admin_internal.reversiones_devolucion_v57 rv WHERE rv.contrato_id=s.contrato_id AND rv.concepto='vendedor' AND rv.modalidad='pendiente_revertida') LEFT JOIN cln_admin_internal.contract_productivity_v39 p ON p.contrato_id=c.id
 WHERE w.id=p_persona AND c.estado='confirmado' AND v.estado='registrada' AND v.anulada_en IS NULL;
 RETURN b||totals||jsonb_build_object('filas',r);
END $function$
;
CREATE OR REPLACE FUNCTION cln_admin_internal.supervision_report_v50(p_desde date, p_hasta date, p_pagina integer)
 RETURNS jsonb
 LANGUAGE plpgsql
 STABLE SECURITY DEFINER
 SET search_path TO ''
AS $function$
DECLARE n int; rows jsonb; credits numeric; debits numeric;
BEGIN
 PERFORM cln_admin_internal.autorizar_cartera_v37();
 IF p_desde IS NULL OR p_hasta IS NULL OR p_hasta<p_desde OR p_hasta-p_desde>366 OR p_pagina IS NULL OR p_pagina NOT BETWEEN 0 AND 10000 THEN RAISE EXCEPTION 'Período inválido';END IF;
 WITH events AS (
  SELECT s.contrato_id,s.fecha,'Supervisión'::text tipo,s.comision monto,s.total,cl.nombre cliente,v.nombre vendedor,p.nombre_operativo supervisor,NULL::text motivo FROM cln_admin_internal.supervision_v50 s JOIN public.inv_contratos c ON c.id=s.contrato_id JOIN public.inv_clientes cl ON cl.id=c.cliente_id JOIN public.inv_vendedores v ON v.id=c.vendedor_id JOIN public.cln_payroll_people p ON p.id=s.persona_id
  UNION ALL
  SELECT s.contrato_id,(s.revertido_en AT TIME ZONE 'America/El_Salvador')::date,'Anulación',-s.comision,s.total,cl.nombre,v.nombre,p.nombre_operativo,s.motivo_reversion FROM cln_admin_internal.supervision_v50 s JOIN public.inv_contratos c ON c.id=s.contrato_id JOIN public.inv_clientes cl ON cl.id=c.cliente_id JOIN public.inv_vendedores v ON v.id=c.vendedor_id JOIN public.cln_payroll_people p ON p.id=s.persona_id WHERE s.revertido_en IS NOT NULL
  UNION ALL
  SELECT rv.contrato_id,rv.fecha,'Devolución',-rv.monto,s.total,cl.nombre,v.nombre,p.nombre_operativo,e.motivo FROM cln_admin_internal.reversiones_devolucion_v57 rv JOIN cln_admin_internal.cierres_comerciales_v57 e USING(contrato_id) JOIN cln_admin_internal.supervision_v50 s USING(contrato_id) JOIN public.inv_contratos c ON c.id=rv.contrato_id JOIN public.inv_clientes cl ON cl.id=c.cliente_id JOIN public.inv_vendedores v ON v.id=c.vendedor_id JOIN public.cln_payroll_people p ON p.id=rv.persona_id WHERE rv.concepto='supervisor'
 ),base AS (SELECT * FROM events WHERE fecha BETWEEN p_desde AND p_hasta),pag AS (SELECT * FROM base ORDER BY fecha DESC,contrato_id,tipo LIMIT 50 OFFSET p_pagina*50)
 SELECT (SELECT count(*) FROM base),(SELECT coalesce(sum(monto),0) FROM base WHERE tipo='Supervisión'),(SELECT coalesce(sum(monto),0) FROM base WHERE tipo IN ('Anulación','Devolución')),(SELECT coalesce(jsonb_agg(to_jsonb(pag) ORDER BY fecha DESC,contrato_id,tipo),'[]'::jsonb) FROM pag) INTO n,credits,debits,rows;
 RETURN jsonb_build_object('filas',rows,'total',n,'hay_mas',n>(p_pagina+1)*50,'supervision',credits,'reversiones',debits,'neto',credits+debits);
END $function$
;
CREATE OR REPLACE FUNCTION cln_admin_internal.calcular_libro_v57(p_desde date, p_hasta date)
 RETURNS jsonb
 LANGUAGE sql
 STABLE
 SET search_path TO ''
AS $function$
WITH ventas AS (
 SELECT v.id,v.total,v.modalidad FROM public.inv_ventas v
 WHERE v.fecha BETWEEN p_desde AND p_hasta AND v.estado='registrada' AND v.anulada_en IS NULL
 AND NOT EXISTS(SELECT 1 FROM public.inv_contratos c JOIN cln_admin_internal.cierres_comerciales_v57 e ON e.contrato_id=c.id WHERE c.venta_id=v.id AND e.fecha<=p_hasta)
), cierres AS (
 SELECT * FROM cln_admin_internal.cierres_comerciales_v57 WHERE fecha BETWEEN p_desde AND p_hasta
), clases AS (
 SELECT 'ventas' tipo,count(*) cantidad,coalesce(sum(total),0) monto,0::numeric prima,0::numeric abonos,0::numeric saldo FROM ventas
 UNION ALL SELECT k.tipo,count(c.contrato_id),coalesce(sum(c.valor),0),coalesce(sum(c.prima),0),coalesce(sum(c.abonos),0),coalesce(sum(c.saldo),0)
 FROM (VALUES('cancelada'),('devolucion'),('depurada')) k(tipo) LEFT JOIN cierres c USING(tipo) GROUP BY k.tipo
)
SELECT jsonb_build_object('totales',(SELECT jsonb_object_agg(tipo,to_jsonb(clases)-'tipo') FROM clases),
'credito',(SELECT jsonb_build_object('cantidad',count(*),'monto',coalesce(sum(total),0)) FROM ventas WHERE modalidad='credito'),
'contado',(SELECT jsonb_build_object('cantidad',count(*),'monto',coalesce(sum(total),0)) FROM ventas WHERE modalidad='contado'),
'cierres',(SELECT coalesce(jsonb_agg(jsonb_build_object('tipo',tipo,'fecha',fecha,'fecha_venta',fecha_venta,'valor',valor,'prima',prima,'abonos',abonos,'saldo',saldo,'ultimo_abono',ultimo_abono,'cliente',datos->>'cliente','articulo',datos->>'articulo','ruta',datos->>'ruta','vendedor',datos->>'vendedor','dui',datos->>'dui','direccion',datos->>'direccion','motivo',motivo,'total_abonado',prima+abonos,'costo',datos->'costo','depreciacion',datos->'depreciacion','comision_cobrador',datos->'comision_cobrador_registrada','comision_vendedor',datos->'comision_vendedor_base_y_bateria','comision_supervisor',datos->'comision_supervisor','estado_mercaderia',datos->'captura'->>'estado_mercaderia') ORDER BY fecha DESC,contrato_id),'[]'::jsonb) FROM cierres),
'desde',p_desde,'hasta',p_hasta,'alcance','Registros operativos CL Nexus; cierres históricos del Excel pendientes de importar')
$function$
;
 THEN RAISE EXCEPTION 'Indique el total abonado por el cliente (prima y todos los abonos)';END IF;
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
 d:=cln_admin_internal.datos_tarjeta_v52(p_id)||jsonb_build_object('captura',p_datos,'total_abonado',pr+a,'comision_vendedor_original',c.comision_total,'comision_vendedor_base_y_bateria',reversible,'bono_bateria',bono,'bono_productividad',prod,'comision_cobrador_registrada',cobro_com,'comision_supervisor',coalesce(sup.comision,0),'costo',costo,'depreciacion',deprec);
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
 IF sup.contrato_id IS NOT NULL THEN
 INSERT INTO cln_admin_internal.reversiones_devolucion_v57 VALUES(p_id,sup.persona_id,'supervisor',p_fecha,sup.comision,'descuento_planilla',jsonb_build_object('total_supervisado',sup.total));
 END IF;
 END IF;
 RETURN jsonb_build_object('guardado',true);
END $$;
CREATE OR REPLACE FUNCTION public.cln_registrar_cierre_v57(p_id uuid,p_tipo text,p_fecha date,p_motivo text,p_datos jsonb,p_op uuid)
RETURNS jsonb LANGUAGE sql SECURITY INVOKER SET search_path='' AS $$SELECT cln_admin_internal.registrar_cierre_v57(p_id,p_tipo,p_fecha,p_motivo,p_datos,p_op)$$;
REVOKE ALL ON FUNCTION cln_admin_internal.registrar_cierre_v57(uuid,text,date,text,jsonb,uuid) FROM PUBLIC,anon;
REVOKE ALL ON FUNCTION public.cln_registrar_cierre_v57(uuid,text,date,text,jsonb,uuid) FROM PUBLIC,anon;
GRANT EXECUTE ON FUNCTION cln_admin_internal.registrar_cierre_v57(uuid,text,date,text,jsonb,uuid) TO authenticated;
GRANT EXECUTE ON FUNCTION public.cln_registrar_cierre_v57(uuid,text,date,text,jsonb,uuid) TO authenticated;
-- Prevent later voids from creating a second reversal.
CREATE OR REPLACE FUNCTION cln_admin_internal.proteger_cierre_v57()
RETURNS trigger LANGUAGE plpgsql SECURITY DEFINER SET search_path='' AS $$
BEGIN
 IF OLD.estado IS DISTINCT FROM NEW.estado AND EXISTS(SELECT 1 FROM public.inv_contratos c JOIN cln_admin_internal.cierres_comerciales_v57 e ON e.contrato_id=c.id WHERE c.venta_id=OLD.id) THEN RAISE EXCEPTION 'Venta con cierre comercial; requiere conciliación';END IF;
 RETURN NEW;
END $$;
REVOKE ALL ON FUNCTION cln_admin_internal.proteger_cierre_v57() FROM PUBLIC,anon,authenticated;
CREATE TRIGGER cln_proteger_cierre_v57 BEFORE UPDATE OF estado ON public.inv_ventas FOR EACH ROW EXECUTE FUNCTION cln_admin_internal.proteger_cierre_v57();
CREATE OR REPLACE FUNCTION cln_admin_internal.descuentos_devolucion_v57(p_persona uuid,p_desde date,p_hasta date)
RETURNS jsonb LANGUAGE plpgsql STABLE SECURITY DEFINER SET search_path='' AS $$
BEGIN
 PERFORM cln_admin_internal.autorizar_tarjeta_v54();
 IF NOT EXISTS(SELECT 1 FROM public.inv_members WHERE user_id=auth.uid() AND rol='admin') THEN RAISE EXCEPTION 'Planillas: acceso reservado al administrador';END IF;
 IF p_persona IS NULL OR p_desde IS NULL OR p_hasta IS NULL OR p_hasta<p_desde OR p_hasta-p_desde>366 THEN RAISE EXCEPTION 'Período inválido';END IF;
 RETURN (SELECT jsonb_build_object('descuentos_centavos',coalesce(sum(r.monto*100) FILTER(WHERE modalidad='descuento_planilla'),0),'revertidas_centavos',coalesce(sum(r.monto*100) FILTER(WHERE modalidad='pendiente_revertida'),0),'filas',coalesce(jsonb_agg(jsonb_build_object('fecha',r.fecha,'concepto',r.concepto,'monto',r.monto,'modalidad',r.modalidad,'cliente',c.datos->>'cliente','articulo',c.datos->>'articulo') ORDER BY r.fecha,r.contrato_id,r.concepto),'[]'::jsonb)) FROM cln_admin_internal.reversiones_devolucion_v57 r JOIN cln_admin_internal.cierres_comerciales_v57 c USING(contrato_id) WHERE r.persona_id=p_persona AND r.fecha BETWEEN p_desde AND p_hasta);
END $$;
CREATE OR REPLACE FUNCTION public.cln_descuentos_devolucion_v57(p_persona uuid,p_desde date,p_hasta date)
RETURNS jsonb LANGUAGE sql SECURITY INVOKER SET search_path='' AS $$SELECT cln_admin_internal.descuentos_devolucion_v57(p_persona,p_desde,p_hasta)$$;
REVOKE ALL ON FUNCTION cln_admin_internal.descuentos_devolucion_v57(uuid,date,date) FROM PUBLIC,anon;
REVOKE ALL ON FUNCTION public.cln_descuentos_devolucion_v57(uuid,date,date) FROM PUBLIC,anon;
GRANT EXECUTE ON FUNCTION cln_admin_internal.descuentos_devolucion_v57(uuid,date,date) TO authenticated;
GRANT EXECUTE ON FUNCTION public.cln_descuentos_devolucion_v57(uuid,date,date) TO authenticated;
CREATE OR REPLACE FUNCTION cln_admin_internal.comisiones_desglose_v39(p_persona uuid, p_desde date, p_hasta date, p_pagina integer)
 RETURNS jsonb
 LANGUAGE plpgsql
 STABLE SECURITY DEFINER
 SET search_path TO ''
AS $function$
DECLARE b jsonb; r jsonb; totals jsonb;
BEGIN
 PERFORM cln_admin_internal.autorizar_cartera_v37();
 b:=cln_admin_internal.consultar_comisiones_planilla(p_persona,p_desde,p_hasta,p_pagina);
 IF b->>'vinculado'<>'true' THEN RETURN b; END IF;
 SELECT coalesce(jsonb_agg(x||jsonb_build_object('bono_baterias',coalesce(s.bono,0),'unidades_bateria',coalesce(s.unidades,0),'bono_productividad',coalesce(p.bono,0),'numero_venta_quincena',p.numero_venta,'inicio_quincena',p.inicio_quincena,'comision_base',(x->>'comision')::numeric-coalesce(s.bono,0)-coalesce(p.bono,0)) ORDER BY ord),'[]'::jsonb) INTO r
 FROM jsonb_array_elements(b->'filas') WITH ORDINALITY z(x,ord) LEFT JOIN cln_admin_internal.contract_battery_bonus_v39 s ON s.contrato_id=(x->>'contrato_id')::uuid AND NOT EXISTS(SELECT 1 FROM cln_admin_internal.reversiones_devolucion_v57 rv WHERE rv.contrato_id=s.contrato_id AND rv.concepto='vendedor' AND rv.modalidad='pendiente_revertida') LEFT JOIN cln_admin_internal.contract_productivity_v39 p ON p.contrato_id=(x->>'contrato_id')::uuid;
 SELECT jsonb_build_object('base_periodo',coalesce(sum(c.comision_total-coalesce(s.bono,0)-coalesce(p.bono,0)) FILTER(WHERE c.fecha BETWEEN p_desde AND p_hasta),0),'bono_periodo',coalesce(sum(s.bono) FILTER(WHERE c.fecha BETWEEN p_desde AND p_hasta),0),'productividad_periodo',coalesce(sum(p.bono) FILTER(WHERE c.fecha BETWEEN p_desde AND p_hasta),0),'ventas_periodo',count(*) FILTER(WHERE c.fecha BETWEEN p_desde AND p_hasta),'productividad_pendiente',coalesce(sum(p.bono) FILTER(WHERE c.comision_estado='pendiente' AND c.fecha<=p_hasta),0),'unidades_periodo',coalesce(sum(s.unidades) FILTER(WHERE c.fecha BETWEEN p_desde AND p_hasta),0),'bono_pendiente',coalesce(sum(s.bono) FILTER(WHERE c.comision_estado='pendiente' AND c.fecha<=p_hasta),0),'base_pendiente',coalesce(sum(c.comision_total-coalesce(s.bono,0)-coalesce(p.bono,0)) FILTER(WHERE c.comision_estado='pendiente' AND c.fecha<=p_hasta),0))
 INTO totals FROM public.inv_contratos c JOIN public.inv_ventas v ON v.id=c.venta_id JOIN public.cln_payroll_people w ON w.vendedor_id=c.vendedor_id LEFT JOIN cln_admin_internal.contract_battery_bonus_v39 s ON s.contrato_id=c.id AND NOT EXISTS(SELECT 1 FROM cln_admin_internal.reversiones_devolucion_v57 rv WHERE rv.contrato_id=s.contrato_id AND rv.concepto='vendedor' AND rv.modalidad='pendiente_revertida') LEFT JOIN cln_admin_internal.contract_productivity_v39 p ON p.contrato_id=c.id
 WHERE w.id=p_persona AND c.estado='confirmado' AND v.estado='registrada' AND v.anulada_en IS NULL;
 RETURN b||totals||jsonb_build_object('filas',r);
END $function$
;
CREATE OR REPLACE FUNCTION cln_admin_internal.supervision_report_v50(p_desde date, p_hasta date, p_pagina integer)
 RETURNS jsonb
 LANGUAGE plpgsql
 STABLE SECURITY DEFINER
 SET search_path TO ''
AS $function$
DECLARE n int; rows jsonb; credits numeric; debits numeric;
BEGIN
 PERFORM cln_admin_internal.autorizar_cartera_v37();
 IF p_desde IS NULL OR p_hasta IS NULL OR p_hasta<p_desde OR p_hasta-p_desde>366 OR p_pagina IS NULL OR p_pagina NOT BETWEEN 0 AND 10000 THEN RAISE EXCEPTION 'Período inválido';END IF;
 WITH events AS (
  SELECT s.contrato_id,s.fecha,'Supervisión'::text tipo,s.comision monto,s.total,cl.nombre cliente,v.nombre vendedor,p.nombre_operativo supervisor,NULL::text motivo FROM cln_admin_internal.supervision_v50 s JOIN public.inv_contratos c ON c.id=s.contrato_id JOIN public.inv_clientes cl ON cl.id=c.cliente_id JOIN public.inv_vendedores v ON v.id=c.vendedor_id JOIN public.cln_payroll_people p ON p.id=s.persona_id
  UNION ALL
  SELECT s.contrato_id,(s.revertido_en AT TIME ZONE 'America/El_Salvador')::date,'Anulación',-s.comision,s.total,cl.nombre,v.nombre,p.nombre_operativo,s.motivo_reversion FROM cln_admin_internal.supervision_v50 s JOIN public.inv_contratos c ON c.id=s.contrato_id JOIN public.inv_clientes cl ON cl.id=c.cliente_id JOIN public.inv_vendedores v ON v.id=c.vendedor_id JOIN public.cln_payroll_people p ON p.id=s.persona_id WHERE s.revertido_en IS NOT NULL
  UNION ALL
  SELECT rv.contrato_id,rv.fecha,'Devolución',-rv.monto,s.total,cl.nombre,v.nombre,p.nombre_operativo,e.motivo FROM cln_admin_internal.reversiones_devolucion_v57 rv JOIN cln_admin_internal.cierres_comerciales_v57 e USING(contrato_id) JOIN cln_admin_internal.supervision_v50 s USING(contrato_id) JOIN public.inv_contratos c ON c.id=rv.contrato_id JOIN public.inv_clientes cl ON cl.id=c.cliente_id JOIN public.inv_vendedores v ON v.id=c.vendedor_id JOIN public.cln_payroll_people p ON p.id=rv.persona_id WHERE rv.concepto='supervisor'
 ),base AS (SELECT * FROM events WHERE fecha BETWEEN p_desde AND p_hasta),pag AS (SELECT * FROM base ORDER BY fecha DESC,contrato_id,tipo LIMIT 50 OFFSET p_pagina*50)
 SELECT (SELECT count(*) FROM base),(SELECT coalesce(sum(monto),0) FROM base WHERE tipo='Supervisión'),(SELECT coalesce(sum(monto),0) FROM base WHERE tipo IN ('Anulación','Devolución')),(SELECT coalesce(jsonb_agg(to_jsonb(pag) ORDER BY fecha DESC,contrato_id,tipo),'[]'::jsonb) FROM pag) INTO n,credits,debits,rows;
 RETURN jsonb_build_object('filas',rows,'total',n,'hay_mas',n>(p_pagina+1)*50,'supervision',credits,'reversiones',debits,'neto',credits+debits);
END $function$
;
CREATE OR REPLACE FUNCTION cln_admin_internal.calcular_libro_v57(p_desde date, p_hasta date)
 RETURNS jsonb
 LANGUAGE sql
 STABLE
 SET search_path TO ''
AS $function$
WITH ventas AS (
 SELECT v.id,v.total,v.modalidad FROM public.inv_ventas v
 WHERE v.fecha BETWEEN p_desde AND p_hasta AND v.estado='registrada' AND v.anulada_en IS NULL
 AND NOT EXISTS(SELECT 1 FROM public.inv_contratos c JOIN cln_admin_internal.cierres_comerciales_v57 e ON e.contrato_id=c.id WHERE c.venta_id=v.id AND e.fecha<=p_hasta)
), cierres AS (
 SELECT * FROM cln_admin_internal.cierres_comerciales_v57 WHERE fecha BETWEEN p_desde AND p_hasta
), clases AS (
 SELECT 'ventas' tipo,count(*) cantidad,coalesce(sum(total),0) monto,0::numeric prima,0::numeric abonos,0::numeric saldo FROM ventas
 UNION ALL SELECT k.tipo,count(c.contrato_id),coalesce(sum(c.valor),0),coalesce(sum(c.prima),0),coalesce(sum(c.abonos),0),coalesce(sum(c.saldo),0)
 FROM (VALUES('cancelada'),('devolucion'),('depurada')) k(tipo) LEFT JOIN cierres c USING(tipo) GROUP BY k.tipo
)
SELECT jsonb_build_object('totales',(SELECT jsonb_object_agg(tipo,to_jsonb(clases)-'tipo') FROM clases),
'credito',(SELECT jsonb_build_object('cantidad',count(*),'monto',coalesce(sum(total),0)) FROM ventas WHERE modalidad='credito'),
'contado',(SELECT jsonb_build_object('cantidad',count(*),'monto',coalesce(sum(total),0)) FROM ventas WHERE modalidad='contado'),
'cierres',(SELECT coalesce(jsonb_agg(jsonb_build_object('tipo',tipo,'fecha',fecha,'fecha_venta',fecha_venta,'valor',valor,'prima',prima,'abonos',abonos,'saldo',saldo,'ultimo_abono',ultimo_abono,'cliente',datos->>'cliente','articulo',datos->>'articulo','ruta',datos->>'ruta','vendedor',datos->>'vendedor','dui',datos->>'dui','direccion',datos->>'direccion','motivo',motivo,'total_abonado',prima+abonos,'costo',datos->'costo','depreciacion',datos->'depreciacion','comision_cobrador',datos->'comision_cobrador_registrada','comision_vendedor',datos->'comision_vendedor_base_y_bateria','comision_supervisor',datos->'comision_supervisor','estado_mercaderia',datos->'captura'->>'estado_mercaderia') ORDER BY fecha DESC,contrato_id),'[]'::jsonb) FROM cierres),
'desde',p_desde,'hasta',p_hasta,'alcance','Registros operativos CL Nexus; cierres históricos del Excel pendientes de importar')
$function$
;
 THEN RAISE EXCEPTION 'Indique el monto cancelado';END IF;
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
 abonado_cliente:=(p_datos->>'total_abonado_cliente')::numeric; IF abonado_cliente>v.total THEN RAISE EXCEPTION 'El monto cancelado no puede superar el valor de la venta';END IF;
 IF saldo<0 OR (p_tipo='depurada' AND saldo=0) THEN RAISE EXCEPTION 'Saldo no válido para este cierre';END IF;
 IF p_fecha<greatest(c.fecha,ultima,(SELECT max((fecha_recibida AT TIME ZONE 'America/El_Salvador')::date) FROM public.inv_contrato_primas WHERE contrato_id=p_id AND estado='recibida')) THEN RAISE EXCEPTION 'Fecha anterior a venta o último abono';END IF;
 SELECT monto INTO ultimo FROM public.cln_route_payments WHERE contrato_id=p_id ORDER BY fecha DESC,creado_en DESC,id DESC LIMIT 1;
 SELECT id INTO persona FROM public.cln_payroll_people WHERE vendedor_id=c.vendedor_id;
 IF persona IS NULL THEN RAISE EXCEPTION 'Vendedor sin planilla vinculada';END IF;
 SELECT coalesce(pp.bono,0),coalesce(bb.bono,0) INTO prod,bono FROM cln_admin_internal.contract_productivity_v39 pp LEFT JOIN cln_admin_internal.contract_battery_bonus_v39 bb USING(contrato_id) WHERE pp.contrato_id=p_id;
 IF NOT FOUND OR c.comision_total<prod THEN RAISE EXCEPTION 'Comisión requiere conciliación';END IF;
 reversible:=c.comision_total-prod;
 abonado_cliente:=coalesce(abonado_cliente,0);
 pagada:=c.comision_estado='pagada';
 IF pagada IS DISTINCT FROM EXISTS(SELECT 1 FROM cln_admin_internal.commission_payments WHERE contrato_id=p_id) THEN RAISE EXCEPTION 'Pago de comisión requiere conciliación';END IF;
 SELECT * INTO sup FROM cln_admin_internal.supervision_v50 WHERE contrato_id=p_id;
 IF sup.revertido_en IS NOT NULL THEN RAISE EXCEPTION 'Supervisión ya revertida';END IF;
 d:=cln_admin_internal.datos_tarjeta_v52(p_id)||jsonb_build_object('captura',p_datos,'total_abonado',pr+a,'total_abonado_cliente_capturado',abonado_cliente,'comision_vendedor_original',c.comision_total,'comision_vendedor_base_y_bateria',reversible,'bono_bateria',bono,'bono_productividad',prod,'comision_cobrador_registrada',cobro_com,'comision_supervisor',coalesce(sup.comision,0),'costo',costo,'depreciacion',deprec);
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
 descuento_vendedor:=greatest(reversible-abonado_cliente,0);
 INSERT INTO cln_admin_internal.reversiones_devolucion_v57 VALUES(p_id,persona,'vendedor',p_fecha,descuento_vendedor,'descuento_planilla',jsonb_build_object('comision_original',c.comision_total,'comision_reversible',reversible,'monto_cancelado',abonado_cliente,'descuento_calculado',descuento_vendedor,'bateria',bono,'productividad',prod));
 IF NOT pagada THEN
 UPDATE public.inv_contrato_detalles SET comision_linea=0 WHERE contrato_id=p_id;
 UPDATE public.inv_contratos SET comision_total=prod,actualizado_en=clock_timestamp() WHERE id=p_id;
 END IF;
 IF sup.contrato_id IS NOT NULL THEN
 INSERT INTO cln_admin_internal.reversiones_devolucion_v57 VALUES(p_id,sup.persona_id,'supervisor',p_fecha,round(v.total*0.01,2),'descuento_planilla',jsonb_build_object('total_supervisado',v.total,'porcentaje',1));
 END IF;
 RETURN jsonb_build_object('guardado',true);
END $$;
CREATE OR REPLACE FUNCTION public.cln_registrar_cierre_v57(p_id uuid,p_tipo text,p_fecha date,p_motivo text,p_datos jsonb,p_op uuid)
RETURNS jsonb LANGUAGE sql SECURITY INVOKER SET search_path='' AS $$SELECT cln_admin_internal.registrar_cierre_v57(p_id,p_tipo,p_fecha,p_motivo,p_datos,p_op)$$;
REVOKE ALL ON FUNCTION cln_admin_internal.registrar_cierre_v57(uuid,text,date,text,jsonb,uuid) FROM PUBLIC,anon;
REVOKE ALL ON FUNCTION public.cln_registrar_cierre_v57(uuid,text,date,text,jsonb,uuid) FROM PUBLIC,anon;
GRANT EXECUTE ON FUNCTION cln_admin_internal.registrar_cierre_v57(uuid,text,date,text,jsonb,uuid) TO authenticated;
GRANT EXECUTE ON FUNCTION public.cln_registrar_cierre_v57(uuid,text,date,text,jsonb,uuid) TO authenticated;
-- Prevent later voids from creating a second reversal.
CREATE OR REPLACE FUNCTION cln_admin_internal.proteger_cierre_v57()
RETURNS trigger LANGUAGE plpgsql SECURITY DEFINER SET search_path='' AS $$
BEGIN
 IF OLD.estado IS DISTINCT FROM NEW.estado AND EXISTS(SELECT 1 FROM public.inv_contratos c JOIN cln_admin_internal.cierres_comerciales_v57 e ON e.contrato_id=c.id WHERE c.venta_id=OLD.id) THEN RAISE EXCEPTION 'Venta con cierre comercial; requiere conciliación';END IF;
 RETURN NEW;
END $$;
REVOKE ALL ON FUNCTION cln_admin_internal.proteger_cierre_v57() FROM PUBLIC,anon,authenticated;
CREATE TRIGGER cln_proteger_cierre_v57 BEFORE UPDATE OF estado ON public.inv_ventas FOR EACH ROW EXECUTE FUNCTION cln_admin_internal.proteger_cierre_v57();
CREATE OR REPLACE FUNCTION cln_admin_internal.descuentos_devolucion_v57(p_persona uuid,p_desde date,p_hasta date)
RETURNS jsonb LANGUAGE plpgsql STABLE SECURITY DEFINER SET search_path='' AS $$
BEGIN
 PERFORM cln_admin_internal.autorizar_tarjeta_v54();
 IF NOT EXISTS(SELECT 1 FROM public.inv_members WHERE user_id=auth.uid() AND rol='admin') THEN RAISE EXCEPTION 'Planillas: acceso reservado al administrador';END IF;
 IF p_persona IS NULL OR p_desde IS NULL OR p_hasta IS NULL OR p_hasta<p_desde OR p_hasta-p_desde>366 THEN RAISE EXCEPTION 'Período inválido';END IF;
 RETURN (SELECT jsonb_build_object('descuentos_centavos',coalesce(sum(r.monto*100) FILTER(WHERE modalidad='descuento_planilla'),0),'revertidas_centavos',coalesce(sum(r.monto*100) FILTER(WHERE modalidad='pendiente_revertida'),0),'filas',coalesce(jsonb_agg(jsonb_build_object('fecha',r.fecha,'concepto',r.concepto,'monto',r.monto,'modalidad',r.modalidad,'cliente',c.datos->>'cliente','articulo',c.datos->>'articulo') ORDER BY r.fecha,r.contrato_id,r.concepto),'[]'::jsonb)) FROM cln_admin_internal.reversiones_devolucion_v57 r JOIN cln_admin_internal.cierres_comerciales_v57 c USING(contrato_id) WHERE r.persona_id=p_persona AND r.fecha BETWEEN p_desde AND p_hasta);
END $$;
CREATE OR REPLACE FUNCTION public.cln_descuentos_devolucion_v57(p_persona uuid,p_desde date,p_hasta date)
RETURNS jsonb LANGUAGE sql SECURITY INVOKER SET search_path='' AS $$SELECT cln_admin_internal.descuentos_devolucion_v57(p_persona,p_desde,p_hasta)$$;
REVOKE ALL ON FUNCTION cln_admin_internal.descuentos_devolucion_v57(uuid,date,date) FROM PUBLIC,anon;
REVOKE ALL ON FUNCTION public.cln_descuentos_devolucion_v57(uuid,date,date) FROM PUBLIC,anon;
GRANT EXECUTE ON FUNCTION cln_admin_internal.descuentos_devolucion_v57(uuid,date,date) TO authenticated;
GRANT EXECUTE ON FUNCTION public.cln_descuentos_devolucion_v57(uuid,date,date) TO authenticated;
CREATE OR REPLACE FUNCTION cln_admin_internal.comisiones_desglose_v39(p_persona uuid, p_desde date, p_hasta date, p_pagina integer)
 RETURNS jsonb
 LANGUAGE plpgsql
 STABLE SECURITY DEFINER
 SET search_path TO ''
AS $function$
DECLARE b jsonb; r jsonb; totals jsonb;
BEGIN
 PERFORM cln_admin_internal.autorizar_cartera_v37();
 b:=cln_admin_internal.consultar_comisiones_planilla(p_persona,p_desde,p_hasta,p_pagina);
 IF b->>'vinculado'<>'true' THEN RETURN b; END IF;
 SELECT coalesce(jsonb_agg(x||jsonb_build_object('bono_baterias',coalesce(s.bono,0),'unidades_bateria',coalesce(s.unidades,0),'bono_productividad',coalesce(p.bono,0),'numero_venta_quincena',p.numero_venta,'inicio_quincena',p.inicio_quincena,'comision_base',(x->>'comision')::numeric-coalesce(s.bono,0)-coalesce(p.bono,0)) ORDER BY ord),'[]'::jsonb) INTO r
 FROM jsonb_array_elements(b->'filas') WITH ORDINALITY z(x,ord) LEFT JOIN cln_admin_internal.contract_battery_bonus_v39 s ON s.contrato_id=(x->>'contrato_id')::uuid AND NOT EXISTS(SELECT 1 FROM cln_admin_internal.reversiones_devolucion_v57 rv WHERE rv.contrato_id=s.contrato_id AND rv.concepto='vendedor' AND rv.modalidad='pendiente_revertida') LEFT JOIN cln_admin_internal.contract_productivity_v39 p ON p.contrato_id=(x->>'contrato_id')::uuid;
 SELECT jsonb_build_object('base_periodo',coalesce(sum(c.comision_total-coalesce(s.bono,0)-coalesce(p.bono,0)) FILTER(WHERE c.fecha BETWEEN p_desde AND p_hasta),0),'bono_periodo',coalesce(sum(s.bono) FILTER(WHERE c.fecha BETWEEN p_desde AND p_hasta),0),'productividad_periodo',coalesce(sum(p.bono) FILTER(WHERE c.fecha BETWEEN p_desde AND p_hasta),0),'ventas_periodo',count(*) FILTER(WHERE c.fecha BETWEEN p_desde AND p_hasta),'productividad_pendiente',coalesce(sum(p.bono) FILTER(WHERE c.comision_estado='pendiente' AND c.fecha<=p_hasta),0),'unidades_periodo',coalesce(sum(s.unidades) FILTER(WHERE c.fecha BETWEEN p_desde AND p_hasta),0),'bono_pendiente',coalesce(sum(s.bono) FILTER(WHERE c.comision_estado='pendiente' AND c.fecha<=p_hasta),0),'base_pendiente',coalesce(sum(c.comision_total-coalesce(s.bono,0)-coalesce(p.bono,0)) FILTER(WHERE c.comision_estado='pendiente' AND c.fecha<=p_hasta),0))
 INTO totals FROM public.inv_contratos c JOIN public.inv_ventas v ON v.id=c.venta_id JOIN public.cln_payroll_people w ON w.vendedor_id=c.vendedor_id LEFT JOIN cln_admin_internal.contract_battery_bonus_v39 s ON s.contrato_id=c.id AND NOT EXISTS(SELECT 1 FROM cln_admin_internal.reversiones_devolucion_v57 rv WHERE rv.contrato_id=s.contrato_id AND rv.concepto='vendedor' AND rv.modalidad='pendiente_revertida') LEFT JOIN cln_admin_internal.contract_productivity_v39 p ON p.contrato_id=c.id
 WHERE w.id=p_persona AND c.estado='confirmado' AND v.estado='registrada' AND v.anulada_en IS NULL;
 RETURN b||totals||jsonb_build_object('filas',r);
END $function$
;
CREATE OR REPLACE FUNCTION cln_admin_internal.supervision_report_v50(p_desde date, p_hasta date, p_pagina integer)
 RETURNS jsonb
 LANGUAGE plpgsql
 STABLE SECURITY DEFINER
 SET search_path TO ''
AS $function$
DECLARE n int; rows jsonb; credits numeric; debits numeric;
BEGIN
 PERFORM cln_admin_internal.autorizar_cartera_v37();
 IF p_desde IS NULL OR p_hasta IS NULL OR p_hasta<p_desde OR p_hasta-p_desde>366 OR p_pagina IS NULL OR p_pagina NOT BETWEEN 0 AND 10000 THEN RAISE EXCEPTION 'Período inválido';END IF;
 WITH events AS (
  SELECT s.contrato_id,s.fecha,'Supervisión'::text tipo,s.comision monto,s.total,cl.nombre cliente,v.nombre vendedor,p.nombre_operativo supervisor,NULL::text motivo FROM cln_admin_internal.supervision_v50 s JOIN public.inv_contratos c ON c.id=s.contrato_id JOIN public.inv_clientes cl ON cl.id=c.cliente_id JOIN public.inv_vendedores v ON v.id=c.vendedor_id JOIN public.cln_payroll_people p ON p.id=s.persona_id
  UNION ALL
  SELECT s.contrato_id,(s.revertido_en AT TIME ZONE 'America/El_Salvador')::date,'Anulación',-s.comision,s.total,cl.nombre,v.nombre,p.nombre_operativo,s.motivo_reversion FROM cln_admin_internal.supervision_v50 s JOIN public.inv_contratos c ON c.id=s.contrato_id JOIN public.inv_clientes cl ON cl.id=c.cliente_id JOIN public.inv_vendedores v ON v.id=c.vendedor_id JOIN public.cln_payroll_people p ON p.id=s.persona_id WHERE s.revertido_en IS NOT NULL
  UNION ALL
  SELECT rv.contrato_id,rv.fecha,'Devolución',-rv.monto,s.total,cl.nombre,v.nombre,p.nombre_operativo,e.motivo FROM cln_admin_internal.reversiones_devolucion_v57 rv JOIN cln_admin_internal.cierres_comerciales_v57 e USING(contrato_id) JOIN cln_admin_internal.supervision_v50 s USING(contrato_id) JOIN public.inv_contratos c ON c.id=rv.contrato_id JOIN public.inv_clientes cl ON cl.id=c.cliente_id JOIN public.inv_vendedores v ON v.id=c.vendedor_id JOIN public.cln_payroll_people p ON p.id=rv.persona_id WHERE rv.concepto='supervisor'
 ),base AS (SELECT * FROM events WHERE fecha BETWEEN p_desde AND p_hasta),pag AS (SELECT * FROM base ORDER BY fecha DESC,contrato_id,tipo LIMIT 50 OFFSET p_pagina*50)
 SELECT (SELECT count(*) FROM base),(SELECT coalesce(sum(monto),0) FROM base WHERE tipo='Supervisión'),(SELECT coalesce(sum(monto),0) FROM base WHERE tipo IN ('Anulación','Devolución')),(SELECT coalesce(jsonb_agg(to_jsonb(pag) ORDER BY fecha DESC,contrato_id,tipo),'[]'::jsonb) FROM pag) INTO n,credits,debits,rows;
 RETURN jsonb_build_object('filas',rows,'total',n,'hay_mas',n>(p_pagina+1)*50,'supervision',credits,'reversiones',debits,'neto',credits+debits);
END $function$
;
CREATE OR REPLACE FUNCTION cln_admin_internal.calcular_libro_v57(p_desde date, p_hasta date)
 RETURNS jsonb
 LANGUAGE sql
 STABLE
 SET search_path TO ''
AS $function$
WITH ventas AS (
 SELECT v.id,v.total,v.modalidad FROM public.inv_ventas v
 WHERE v.fecha BETWEEN p_desde AND p_hasta AND v.estado='registrada' AND v.anulada_en IS NULL
 AND NOT EXISTS(SELECT 1 FROM public.inv_contratos c JOIN cln_admin_internal.cierres_comerciales_v57 e ON e.contrato_id=c.id WHERE c.venta_id=v.id AND e.fecha<=p_hasta)
), cierres AS (
 SELECT * FROM cln_admin_internal.cierres_comerciales_v57 WHERE fecha BETWEEN p_desde AND p_hasta
), clases AS (
 SELECT 'ventas' tipo,count(*) cantidad,coalesce(sum(total),0) monto,0::numeric prima,0::numeric abonos,0::numeric saldo FROM ventas
 UNION ALL SELECT k.tipo,count(c.contrato_id),coalesce(sum(c.valor),0),coalesce(sum(c.prima),0),coalesce(sum(c.abonos),0),coalesce(sum(c.saldo),0)
 FROM (VALUES('cancelada'),('devolucion'),('depurada')) k(tipo) LEFT JOIN cierres c USING(tipo) GROUP BY k.tipo
)
SELECT jsonb_build_object('totales',(SELECT jsonb_object_agg(tipo,to_jsonb(clases)-'tipo') FROM clases),
'credito',(SELECT jsonb_build_object('cantidad',count(*),'monto',coalesce(sum(total),0)) FROM ventas WHERE modalidad='credito'),
'contado',(SELECT jsonb_build_object('cantidad',count(*),'monto',coalesce(sum(total),0)) FROM ventas WHERE modalidad='contado'),
'cierres',(SELECT coalesce(jsonb_agg(jsonb_build_object('tipo',tipo,'fecha',fecha,'fecha_venta',fecha_venta,'valor',valor,'prima',prima,'abonos',abonos,'saldo',saldo,'ultimo_abono',ultimo_abono,'cliente',datos->>'cliente','articulo',datos->>'articulo','ruta',datos->>'ruta','vendedor',datos->>'vendedor','dui',datos->>'dui','direccion',datos->>'direccion','motivo',motivo,'total_abonado',prima+abonos,'costo',datos->'costo','depreciacion',datos->'depreciacion','comision_cobrador',datos->'comision_cobrador_registrada','comision_vendedor',datos->'comision_vendedor_base_y_bateria','comision_supervisor',datos->'comision_supervisor','estado_mercaderia',datos->'captura'->>'estado_mercaderia') ORDER BY fecha DESC,contrato_id),'[]'::jsonb) FROM cierres),
'desde',p_desde,'hasta',p_hasta,'alcance','Registros operativos CL Nexus; cierres históricos del Excel pendientes de importar')
$function$
;
 THEN RAISE EXCEPTION 'Indique el total abonado por el cliente (prima y todos los abonos)';END IF;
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
 d:=cln_admin_internal.datos_tarjeta_v52(p_id)||jsonb_build_object('captura',p_datos,'total_abonado',pr+a,'comision_vendedor_original',c.comision_total,'comision_vendedor_base_y_bateria',reversible,'bono_bateria',bono,'bono_productividad',prod,'comision_cobrador_registrada',cobro_com,'comision_supervisor',coalesce(sup.comision,0),'costo',costo,'depreciacion',deprec);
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
 IF sup.contrato_id IS NOT NULL THEN
 INSERT INTO cln_admin_internal.reversiones_devolucion_v57 VALUES(p_id,sup.persona_id,'supervisor',p_fecha,sup.comision,'descuento_planilla',jsonb_build_object('total_supervisado',sup.total));
 END IF;
 END IF;
 RETURN jsonb_build_object('guardado',true);
END $$;
CREATE OR REPLACE FUNCTION public.cln_registrar_cierre_v57(p_id uuid,p_tipo text,p_fecha date,p_motivo text,p_datos jsonb,p_op uuid)
RETURNS jsonb LANGUAGE sql SECURITY INVOKER SET search_path='' AS $$SELECT cln_admin_internal.registrar_cierre_v57(p_id,p_tipo,p_fecha,p_motivo,p_datos,p_op)$$;
REVOKE ALL ON FUNCTION cln_admin_internal.registrar_cierre_v57(uuid,text,date,text,jsonb,uuid) FROM PUBLIC,anon;
REVOKE ALL ON FUNCTION public.cln_registrar_cierre_v57(uuid,text,date,text,jsonb,uuid) FROM PUBLIC,anon;
GRANT EXECUTE ON FUNCTION cln_admin_internal.registrar_cierre_v57(uuid,text,date,text,jsonb,uuid) TO authenticated;
GRANT EXECUTE ON FUNCTION public.cln_registrar_cierre_v57(uuid,text,date,text,jsonb,uuid) TO authenticated;
-- Prevent later voids from creating a second reversal.
CREATE OR REPLACE FUNCTION cln_admin_internal.proteger_cierre_v57()
RETURNS trigger LANGUAGE plpgsql SECURITY DEFINER SET search_path='' AS $$
BEGIN
 IF OLD.estado IS DISTINCT FROM NEW.estado AND EXISTS(SELECT 1 FROM public.inv_contratos c JOIN cln_admin_internal.cierres_comerciales_v57 e ON e.contrato_id=c.id WHERE c.venta_id=OLD.id) THEN RAISE EXCEPTION 'Venta con cierre comercial; requiere conciliación';END IF;
 RETURN NEW;
END $$;
REVOKE ALL ON FUNCTION cln_admin_internal.proteger_cierre_v57() FROM PUBLIC,anon,authenticated;
CREATE TRIGGER cln_proteger_cierre_v57 BEFORE UPDATE OF estado ON public.inv_ventas FOR EACH ROW EXECUTE FUNCTION cln_admin_internal.proteger_cierre_v57();
CREATE OR REPLACE FUNCTION cln_admin_internal.descuentos_devolucion_v57(p_persona uuid,p_desde date,p_hasta date)
RETURNS jsonb LANGUAGE plpgsql STABLE SECURITY DEFINER SET search_path='' AS $$
BEGIN
 PERFORM cln_admin_internal.autorizar_tarjeta_v54();
 IF NOT EXISTS(SELECT 1 FROM public.inv_members WHERE user_id=auth.uid() AND rol='admin') THEN RAISE EXCEPTION 'Planillas: acceso reservado al administrador';END IF;
 IF p_persona IS NULL OR p_desde IS NULL OR p_hasta IS NULL OR p_hasta<p_desde OR p_hasta-p_desde>366 THEN RAISE EXCEPTION 'Período inválido';END IF;
 RETURN (SELECT jsonb_build_object('descuentos_centavos',coalesce(sum(r.monto*100) FILTER(WHERE modalidad='descuento_planilla'),0),'revertidas_centavos',coalesce(sum(r.monto*100) FILTER(WHERE modalidad='pendiente_revertida'),0),'filas',coalesce(jsonb_agg(jsonb_build_object('fecha',r.fecha,'concepto',r.concepto,'monto',r.monto,'modalidad',r.modalidad,'cliente',c.datos->>'cliente','articulo',c.datos->>'articulo') ORDER BY r.fecha,r.contrato_id,r.concepto),'[]'::jsonb)) FROM cln_admin_internal.reversiones_devolucion_v57 r JOIN cln_admin_internal.cierres_comerciales_v57 c USING(contrato_id) WHERE r.persona_id=p_persona AND r.fecha BETWEEN p_desde AND p_hasta);
END $$;
CREATE OR REPLACE FUNCTION public.cln_descuentos_devolucion_v57(p_persona uuid,p_desde date,p_hasta date)
RETURNS jsonb LANGUAGE sql SECURITY INVOKER SET search_path='' AS $$SELECT cln_admin_internal.descuentos_devolucion_v57(p_persona,p_desde,p_hasta)$$;
REVOKE ALL ON FUNCTION cln_admin_internal.descuentos_devolucion_v57(uuid,date,date) FROM PUBLIC,anon;
REVOKE ALL ON FUNCTION public.cln_descuentos_devolucion_v57(uuid,date,date) FROM PUBLIC,anon;
GRANT EXECUTE ON FUNCTION cln_admin_internal.descuentos_devolucion_v57(uuid,date,date) TO authenticated;
GRANT EXECUTE ON FUNCTION public.cln_descuentos_devolucion_v57(uuid,date,date) TO authenticated;
CREATE OR REPLACE FUNCTION cln_admin_internal.comisiones_desglose_v39(p_persona uuid, p_desde date, p_hasta date, p_pagina integer)
 RETURNS jsonb
 LANGUAGE plpgsql
 STABLE SECURITY DEFINER
 SET search_path TO ''
AS $function$
DECLARE b jsonb; r jsonb; totals jsonb;
BEGIN
 PERFORM cln_admin_internal.autorizar_cartera_v37();
 b:=cln_admin_internal.consultar_comisiones_planilla(p_persona,p_desde,p_hasta,p_pagina);
 IF b->>'vinculado'<>'true' THEN RETURN b; END IF;
 SELECT coalesce(jsonb_agg(x||jsonb_build_object('bono_baterias',coalesce(s.bono,0),'unidades_bateria',coalesce(s.unidades,0),'bono_productividad',coalesce(p.bono,0),'numero_venta_quincena',p.numero_venta,'inicio_quincena',p.inicio_quincena,'comision_base',(x->>'comision')::numeric-coalesce(s.bono,0)-coalesce(p.bono,0)) ORDER BY ord),'[]'::jsonb) INTO r
 FROM jsonb_array_elements(b->'filas') WITH ORDINALITY z(x,ord) LEFT JOIN cln_admin_internal.contract_battery_bonus_v39 s ON s.contrato_id=(x->>'contrato_id')::uuid AND NOT EXISTS(SELECT 1 FROM cln_admin_internal.reversiones_devolucion_v57 rv WHERE rv.contrato_id=s.contrato_id AND rv.concepto='vendedor' AND rv.modalidad='pendiente_revertida') LEFT JOIN cln_admin_internal.contract_productivity_v39 p ON p.contrato_id=(x->>'contrato_id')::uuid;
 SELECT jsonb_build_object('base_periodo',coalesce(sum(c.comision_total-coalesce(s.bono,0)-coalesce(p.bono,0)) FILTER(WHERE c.fecha BETWEEN p_desde AND p_hasta),0),'bono_periodo',coalesce(sum(s.bono) FILTER(WHERE c.fecha BETWEEN p_desde AND p_hasta),0),'productividad_periodo',coalesce(sum(p.bono) FILTER(WHERE c.fecha BETWEEN p_desde AND p_hasta),0),'ventas_periodo',count(*) FILTER(WHERE c.fecha BETWEEN p_desde AND p_hasta),'productividad_pendiente',coalesce(sum(p.bono) FILTER(WHERE c.comision_estado='pendiente' AND c.fecha<=p_hasta),0),'unidades_periodo',coalesce(sum(s.unidades) FILTER(WHERE c.fecha BETWEEN p_desde AND p_hasta),0),'bono_pendiente',coalesce(sum(s.bono) FILTER(WHERE c.comision_estado='pendiente' AND c.fecha<=p_hasta),0),'base_pendiente',coalesce(sum(c.comision_total-coalesce(s.bono,0)-coalesce(p.bono,0)) FILTER(WHERE c.comision_estado='pendiente' AND c.fecha<=p_hasta),0))
 INTO totals FROM public.inv_contratos c JOIN public.inv_ventas v ON v.id=c.venta_id JOIN public.cln_payroll_people w ON w.vendedor_id=c.vendedor_id LEFT JOIN cln_admin_internal.contract_battery_bonus_v39 s ON s.contrato_id=c.id AND NOT EXISTS(SELECT 1 FROM cln_admin_internal.reversiones_devolucion_v57 rv WHERE rv.contrato_id=s.contrato_id AND rv.concepto='vendedor' AND rv.modalidad='pendiente_revertida') LEFT JOIN cln_admin_internal.contract_productivity_v39 p ON p.contrato_id=c.id
 WHERE w.id=p_persona AND c.estado='confirmado' AND v.estado='registrada' AND v.anulada_en IS NULL;
 RETURN b||totals||jsonb_build_object('filas',r);
END $function$
;
CREATE OR REPLACE FUNCTION cln_admin_internal.supervision_report_v50(p_desde date, p_hasta date, p_pagina integer)
 RETURNS jsonb
 LANGUAGE plpgsql
 STABLE SECURITY DEFINER
 SET search_path TO ''
AS $function$
DECLARE n int; rows jsonb; credits numeric; debits numeric;
BEGIN
 PERFORM cln_admin_internal.autorizar_cartera_v37();
 IF p_desde IS NULL OR p_hasta IS NULL OR p_hasta<p_desde OR p_hasta-p_desde>366 OR p_pagina IS NULL OR p_pagina NOT BETWEEN 0 AND 10000 THEN RAISE EXCEPTION 'Período inválido';END IF;
 WITH events AS (
  SELECT s.contrato_id,s.fecha,'Supervisión'::text tipo,s.comision monto,s.total,cl.nombre cliente,v.nombre vendedor,p.nombre_operativo supervisor,NULL::text motivo FROM cln_admin_internal.supervision_v50 s JOIN public.inv_contratos c ON c.id=s.contrato_id JOIN public.inv_clientes cl ON cl.id=c.cliente_id JOIN public.inv_vendedores v ON v.id=c.vendedor_id JOIN public.cln_payroll_people p ON p.id=s.persona_id
  UNION ALL
  SELECT s.contrato_id,(s.revertido_en AT TIME ZONE 'America/El_Salvador')::date,'Anulación',-s.comision,s.total,cl.nombre,v.nombre,p.nombre_operativo,s.motivo_reversion FROM cln_admin_internal.supervision_v50 s JOIN public.inv_contratos c ON c.id=s.contrato_id JOIN public.inv_clientes cl ON cl.id=c.cliente_id JOIN public.inv_vendedores v ON v.id=c.vendedor_id JOIN public.cln_payroll_people p ON p.id=s.persona_id WHERE s.revertido_en IS NOT NULL
  UNION ALL
  SELECT rv.contrato_id,rv.fecha,'Devolución',-rv.monto,s.total,cl.nombre,v.nombre,p.nombre_operativo,e.motivo FROM cln_admin_internal.reversiones_devolucion_v57 rv JOIN cln_admin_internal.cierres_comerciales_v57 e USING(contrato_id) JOIN cln_admin_internal.supervision_v50 s USING(contrato_id) JOIN public.inv_contratos c ON c.id=rv.contrato_id JOIN public.inv_clientes cl ON cl.id=c.cliente_id JOIN public.inv_vendedores v ON v.id=c.vendedor_id JOIN public.cln_payroll_people p ON p.id=rv.persona_id WHERE rv.concepto='supervisor'
 ),base AS (SELECT * FROM events WHERE fecha BETWEEN p_desde AND p_hasta),pag AS (SELECT * FROM base ORDER BY fecha DESC,contrato_id,tipo LIMIT 50 OFFSET p_pagina*50)
 SELECT (SELECT count(*) FROM base),(SELECT coalesce(sum(monto),0) FROM base WHERE tipo='Supervisión'),(SELECT coalesce(sum(monto),0) FROM base WHERE tipo IN ('Anulación','Devolución')),(SELECT coalesce(jsonb_agg(to_jsonb(pag) ORDER BY fecha DESC,contrato_id,tipo),'[]'::jsonb) FROM pag) INTO n,credits,debits,rows;
 RETURN jsonb_build_object('filas',rows,'total',n,'hay_mas',n>(p_pagina+1)*50,'supervision',credits,'reversiones',debits,'neto',credits+debits);
END $function$
;
CREATE OR REPLACE FUNCTION cln_admin_internal.calcular_libro_v57(p_desde date, p_hasta date)
 RETURNS jsonb
 LANGUAGE sql
 STABLE
 SET search_path TO ''
AS $function$
WITH ventas AS (
 SELECT v.id,v.total,v.modalidad FROM public.inv_ventas v
 WHERE v.fecha BETWEEN p_desde AND p_hasta AND v.estado='registrada' AND v.anulada_en IS NULL
 AND NOT EXISTS(SELECT 1 FROM public.inv_contratos c JOIN cln_admin_internal.cierres_comerciales_v57 e ON e.contrato_id=c.id WHERE c.venta_id=v.id AND e.fecha<=p_hasta)
), cierres AS (
 SELECT * FROM cln_admin_internal.cierres_comerciales_v57 WHERE fecha BETWEEN p_desde AND p_hasta
), clases AS (
 SELECT 'ventas' tipo,count(*) cantidad,coalesce(sum(total),0) monto,0::numeric prima,0::numeric abonos,0::numeric saldo FROM ventas
 UNION ALL SELECT k.tipo,count(c.contrato_id),coalesce(sum(c.valor),0),coalesce(sum(c.prima),0),coalesce(sum(c.abonos),0),coalesce(sum(c.saldo),0)
 FROM (VALUES('cancelada'),('devolucion'),('depurada')) k(tipo) LEFT JOIN cierres c USING(tipo) GROUP BY k.tipo
)
SELECT jsonb_build_object('totales',(SELECT jsonb_object_agg(tipo,to_jsonb(clases)-'tipo') FROM clases),
'credito',(SELECT jsonb_build_object('cantidad',count(*),'monto',coalesce(sum(total),0)) FROM ventas WHERE modalidad='credito'),
'contado',(SELECT jsonb_build_object('cantidad',count(*),'monto',coalesce(sum(total),0)) FROM ventas WHERE modalidad='contado'),
'cierres',(SELECT coalesce(jsonb_agg(jsonb_build_object('tipo',tipo,'fecha',fecha,'fecha_venta',fecha_venta,'valor',valor,'prima',prima,'abonos',abonos,'saldo',saldo,'ultimo_abono',ultimo_abono,'cliente',datos->>'cliente','articulo',datos->>'articulo','ruta',datos->>'ruta','vendedor',datos->>'vendedor','dui',datos->>'dui','direccion',datos->>'direccion','motivo',motivo,'total_abonado',prima+abonos,'costo',datos->'costo','depreciacion',datos->'depreciacion','comision_cobrador',datos->'comision_cobrador_registrada','comision_vendedor',datos->'comision_vendedor_base_y_bateria','comision_supervisor',datos->'comision_supervisor','estado_mercaderia',datos->'captura'->>'estado_mercaderia') ORDER BY fecha DESC,contrato_id),'[]'::jsonb) FROM cierres),
'desde',p_desde,'hasta',p_hasta,'alcance','Registros operativos CL Nexus; cierres históricos del Excel pendientes de importar')
$function$
;
 THEN RAISE EXCEPTION 'Indique el monto cancelado';END IF;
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
 abonado_cliente:=(p_datos->>'total_abonado_cliente')::numeric; IF abonado_cliente>v.total THEN RAISE EXCEPTION 'El monto cancelado no puede superar el valor original de la venta';END IF;
 IF saldo<0 OR (p_tipo='depurada' AND saldo=0) THEN RAISE EXCEPTION 'Saldo no válido para este cierre';END IF;
 IF p_fecha<greatest(c.fecha,ultima,(SELECT max((fecha_recibida AT TIME ZONE 'America/El_Salvador')::date) FROM public.inv_contrato_primas WHERE contrato_id=p_id AND estado='recibida')) THEN RAISE EXCEPTION 'Fecha anterior a venta o último abono';END IF;
 SELECT monto INTO ultimo FROM public.cln_route_payments WHERE contrato_id=p_id ORDER BY fecha DESC,creado_en DESC,id DESC LIMIT 1;
 SELECT id INTO persona FROM public.cln_payroll_people WHERE vendedor_id=c.vendedor_id;
 IF persona IS NULL THEN RAISE EXCEPTION 'Vendedor sin planilla vinculada';END IF;
 SELECT coalesce(pp.bono,0),coalesce(bb.bono,0) INTO prod,bono FROM cln_admin_internal.contract_productivity_v39 pp LEFT JOIN cln_admin_internal.contract_battery_bonus_v39 bb USING(contrato_id) WHERE pp.contrato_id=p_id;
 IF NOT FOUND OR c.comision_total<prod THEN RAISE EXCEPTION 'Comisión requiere conciliación';END IF;
 reversible:=c.comision_total-prod;
 abonado_cliente:=coalesce(abonado_cliente,0);
 pagada:=c.comision_estado='pagada';
 IF pagada IS DISTINCT FROM EXISTS(SELECT 1 FROM cln_admin_internal.commission_payments WHERE contrato_id=p_id) THEN RAISE EXCEPTION 'Pago de comisión requiere conciliación';END IF;
 SELECT * INTO sup FROM cln_admin_internal.supervision_v50 WHERE contrato_id=p_id;
 IF sup.revertido_en IS NOT NULL THEN RAISE EXCEPTION 'Supervisión ya revertida';END IF;
 d:=cln_admin_internal.datos_tarjeta_v52(p_id)||jsonb_build_object('captura',p_datos,'total_abonado',pr+a,'total_abonado_cliente_capturado',abonado_cliente,'comision_vendedor_original',c.comision_total,'comision_vendedor_base_y_bateria',reversible,'bono_bateria',bono,'bono_productividad',prod,'comision_cobrador_registrada',cobro_com,'comision_supervisor',coalesce(sup.comision,0),'costo',costo,'depreciacion',deprec);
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
 IF p_tipo IN ('devolucion','depurada') THEN
 descuento_vendedor:=greatest(reversible-abonado_cliente,0);
 INSERT INTO cln_admin_internal.reversiones_devolucion_v57 VALUES(p_id,persona,'vendedor',p_fecha,descuento_vendedor,'descuento_planilla',jsonb_build_object('comision_original',c.comision_total,'comision_reversible',reversible,'total_abonado_cliente',abonado_cliente,'descuento_calculado',descuento_vendedor,'bateria',bono,'productividad',prod));
 IF NOT pagada THEN
 UPDATE public.inv_contrato_detalles SET comision_linea=0 WHERE contrato_id=p_id;
 UPDATE public.inv_contratos SET comision_total=prod,actualizado_en=clock_timestamp() WHERE id=p_id;
 END IF;
 IF sup.contrato_id IS NOT NULL THEN
 INSERT INTO cln_admin_internal.reversiones_devolucion_v57 VALUES(p_id,sup.persona_id,'supervisor',p_fecha,sup.comision,'descuento_planilla',jsonb_build_object('total_supervisado',sup.total));
 END IF;
 END IF;
 RETURN jsonb_build_object('guardado',true);
END $$;
CREATE OR REPLACE FUNCTION public.cln_registrar_cierre_v57(p_id uuid,p_tipo text,p_fecha date,p_motivo text,p_datos jsonb,p_op uuid)
RETURNS jsonb LANGUAGE sql SECURITY INVOKER SET search_path='' AS $$SELECT cln_admin_internal.registrar_cierre_v57(p_id,p_tipo,p_fecha,p_motivo,p_datos,p_op)$$;
REVOKE ALL ON FUNCTION cln_admin_internal.registrar_cierre_v57(uuid,text,date,text,jsonb,uuid) FROM PUBLIC,anon;
REVOKE ALL ON FUNCTION public.cln_registrar_cierre_v57(uuid,text,date,text,jsonb,uuid) FROM PUBLIC,anon;
GRANT EXECUTE ON FUNCTION cln_admin_internal.registrar_cierre_v57(uuid,text,date,text,jsonb,uuid) TO authenticated;
GRANT EXECUTE ON FUNCTION public.cln_registrar_cierre_v57(uuid,text,date,text,jsonb,uuid) TO authenticated;
-- Prevent later voids from creating a second reversal.
CREATE OR REPLACE FUNCTION cln_admin_internal.proteger_cierre_v57()
RETURNS trigger LANGUAGE plpgsql SECURITY DEFINER SET search_path='' AS $$
BEGIN
 IF OLD.estado IS DISTINCT FROM NEW.estado AND EXISTS(SELECT 1 FROM public.inv_contratos c JOIN cln_admin_internal.cierres_comerciales_v57 e ON e.contrato_id=c.id WHERE c.venta_id=OLD.id) THEN RAISE EXCEPTION 'Venta con cierre comercial; requiere conciliación';END IF;
 RETURN NEW;
END $$;
REVOKE ALL ON FUNCTION cln_admin_internal.proteger_cierre_v57() FROM PUBLIC,anon,authenticated;
CREATE TRIGGER cln_proteger_cierre_v57 BEFORE UPDATE OF estado ON public.inv_ventas FOR EACH ROW EXECUTE FUNCTION cln_admin_internal.proteger_cierre_v57();
CREATE OR REPLACE FUNCTION cln_admin_internal.descuentos_devolucion_v57(p_persona uuid,p_desde date,p_hasta date)
RETURNS jsonb LANGUAGE plpgsql STABLE SECURITY DEFINER SET search_path='' AS $$
BEGIN
 PERFORM cln_admin_internal.autorizar_tarjeta_v54();
 IF NOT EXISTS(SELECT 1 FROM public.inv_members WHERE user_id=auth.uid() AND rol='admin') THEN RAISE EXCEPTION 'Planillas: acceso reservado al administrador';END IF;
 IF p_persona IS NULL OR p_desde IS NULL OR p_hasta IS NULL OR p_hasta<p_desde OR p_hasta-p_desde>366 THEN RAISE EXCEPTION 'Período inválido';END IF;
 RETURN (SELECT jsonb_build_object('descuentos_centavos',coalesce(sum(r.monto*100) FILTER(WHERE modalidad='descuento_planilla'),0),'revertidas_centavos',coalesce(sum(r.monto*100) FILTER(WHERE modalidad='pendiente_revertida'),0),'filas',coalesce(jsonb_agg(jsonb_build_object('fecha',r.fecha,'concepto',r.concepto,'monto',r.monto,'modalidad',r.modalidad,'cliente',c.datos->>'cliente','articulo',c.datos->>'articulo') ORDER BY r.fecha,r.contrato_id,r.concepto),'[]'::jsonb)) FROM cln_admin_internal.reversiones_devolucion_v57 r JOIN cln_admin_internal.cierres_comerciales_v57 c USING(contrato_id) WHERE r.persona_id=p_persona AND r.fecha BETWEEN p_desde AND p_hasta);
END $$;
CREATE OR REPLACE FUNCTION public.cln_descuentos_devolucion_v57(p_persona uuid,p_desde date,p_hasta date)
RETURNS jsonb LANGUAGE sql SECURITY INVOKER SET search_path='' AS $$SELECT cln_admin_internal.descuentos_devolucion_v57(p_persona,p_desde,p_hasta)$$;
REVOKE ALL ON FUNCTION cln_admin_internal.descuentos_devolucion_v57(uuid,date,date) FROM PUBLIC,anon;
REVOKE ALL ON FUNCTION public.cln_descuentos_devolucion_v57(uuid,date,date) FROM PUBLIC,anon;
GRANT EXECUTE ON FUNCTION cln_admin_internal.descuentos_devolucion_v57(uuid,date,date) TO authenticated;
GRANT EXECUTE ON FUNCTION public.cln_descuentos_devolucion_v57(uuid,date,date) TO authenticated;
CREATE OR REPLACE FUNCTION cln_admin_internal.comisiones_desglose_v39(p_persona uuid, p_desde date, p_hasta date, p_pagina integer)
 RETURNS jsonb
 LANGUAGE plpgsql
 STABLE SECURITY DEFINER
 SET search_path TO ''
AS $function$
DECLARE b jsonb; r jsonb; totals jsonb;
BEGIN
 PERFORM cln_admin_internal.autorizar_cartera_v37();
 b:=cln_admin_internal.consultar_comisiones_planilla(p_persona,p_desde,p_hasta,p_pagina);
 IF b->>'vinculado'<>'true' THEN RETURN b; END IF;
 SELECT coalesce(jsonb_agg(x||jsonb_build_object('bono_baterias',coalesce(s.bono,0),'unidades_bateria',coalesce(s.unidades,0),'bono_productividad',coalesce(p.bono,0),'numero_venta_quincena',p.numero_venta,'inicio_quincena',p.inicio_quincena,'comision_base',(x->>'comision')::numeric-coalesce(s.bono,0)-coalesce(p.bono,0)) ORDER BY ord),'[]'::jsonb) INTO r
 FROM jsonb_array_elements(b->'filas') WITH ORDINALITY z(x,ord) LEFT JOIN cln_admin_internal.contract_battery_bonus_v39 s ON s.contrato_id=(x->>'contrato_id')::uuid AND NOT EXISTS(SELECT 1 FROM cln_admin_internal.reversiones_devolucion_v57 rv WHERE rv.contrato_id=s.contrato_id AND rv.concepto='vendedor' AND rv.modalidad='pendiente_revertida') LEFT JOIN cln_admin_internal.contract_productivity_v39 p ON p.contrato_id=(x->>'contrato_id')::uuid;
 SELECT jsonb_build_object('base_periodo',coalesce(sum(c.comision_total-coalesce(s.bono,0)-coalesce(p.bono,0)) FILTER(WHERE c.fecha BETWEEN p_desde AND p_hasta),0),'bono_periodo',coalesce(sum(s.bono) FILTER(WHERE c.fecha BETWEEN p_desde AND p_hasta),0),'productividad_periodo',coalesce(sum(p.bono) FILTER(WHERE c.fecha BETWEEN p_desde AND p_hasta),0),'ventas_periodo',count(*) FILTER(WHERE c.fecha BETWEEN p_desde AND p_hasta),'productividad_pendiente',coalesce(sum(p.bono) FILTER(WHERE c.comision_estado='pendiente' AND c.fecha<=p_hasta),0),'unidades_periodo',coalesce(sum(s.unidades) FILTER(WHERE c.fecha BETWEEN p_desde AND p_hasta),0),'bono_pendiente',coalesce(sum(s.bono) FILTER(WHERE c.comision_estado='pendiente' AND c.fecha<=p_hasta),0),'base_pendiente',coalesce(sum(c.comision_total-coalesce(s.bono,0)-coalesce(p.bono,0)) FILTER(WHERE c.comision_estado='pendiente' AND c.fecha<=p_hasta),0))
 INTO totals FROM public.inv_contratos c JOIN public.inv_ventas v ON v.id=c.venta_id JOIN public.cln_payroll_people w ON w.vendedor_id=c.vendedor_id LEFT JOIN cln_admin_internal.contract_battery_bonus_v39 s ON s.contrato_id=c.id AND NOT EXISTS(SELECT 1 FROM cln_admin_internal.reversiones_devolucion_v57 rv WHERE rv.contrato_id=s.contrato_id AND rv.concepto='vendedor' AND rv.modalidad='pendiente_revertida') LEFT JOIN cln_admin_internal.contract_productivity_v39 p ON p.contrato_id=c.id
 WHERE w.id=p_persona AND c.estado='confirmado' AND v.estado='registrada' AND v.anulada_en IS NULL;
 RETURN b||totals||jsonb_build_object('filas',r);
END $function$
;
CREATE OR REPLACE FUNCTION cln_admin_internal.supervision_report_v50(p_desde date, p_hasta date, p_pagina integer)
 RETURNS jsonb
 LANGUAGE plpgsql
 STABLE SECURITY DEFINER
 SET search_path TO ''
AS $function$
DECLARE n int; rows jsonb; credits numeric; debits numeric;
BEGIN
 PERFORM cln_admin_internal.autorizar_cartera_v37();
 IF p_desde IS NULL OR p_hasta IS NULL OR p_hasta<p_desde OR p_hasta-p_desde>366 OR p_pagina IS NULL OR p_pagina NOT BETWEEN 0 AND 10000 THEN RAISE EXCEPTION 'Período inválido';END IF;
 WITH events AS (
  SELECT s.contrato_id,s.fecha,'Supervisión'::text tipo,s.comision monto,s.total,cl.nombre cliente,v.nombre vendedor,p.nombre_operativo supervisor,NULL::text motivo FROM cln_admin_internal.supervision_v50 s JOIN public.inv_contratos c ON c.id=s.contrato_id JOIN public.inv_clientes cl ON cl.id=c.cliente_id JOIN public.inv_vendedores v ON v.id=c.vendedor_id JOIN public.cln_payroll_people p ON p.id=s.persona_id
  UNION ALL
  SELECT s.contrato_id,(s.revertido_en AT TIME ZONE 'America/El_Salvador')::date,'Anulación',-s.comision,s.total,cl.nombre,v.nombre,p.nombre_operativo,s.motivo_reversion FROM cln_admin_internal.supervision_v50 s JOIN public.inv_contratos c ON c.id=s.contrato_id JOIN public.inv_clientes cl ON cl.id=c.cliente_id JOIN public.inv_vendedores v ON v.id=c.vendedor_id JOIN public.cln_payroll_people p ON p.id=s.persona_id WHERE s.revertido_en IS NOT NULL
  UNION ALL
  SELECT rv.contrato_id,rv.fecha,'Devolución',-rv.monto,s.total,cl.nombre,v.nombre,p.nombre_operativo,e.motivo FROM cln_admin_internal.reversiones_devolucion_v57 rv JOIN cln_admin_internal.cierres_comerciales_v57 e USING(contrato_id) JOIN cln_admin_internal.supervision_v50 s USING(contrato_id) JOIN public.inv_contratos c ON c.id=rv.contrato_id JOIN public.inv_clientes cl ON cl.id=c.cliente_id JOIN public.inv_vendedores v ON v.id=c.vendedor_id JOIN public.cln_payroll_people p ON p.id=rv.persona_id WHERE rv.concepto='supervisor'
 ),base AS (SELECT * FROM events WHERE fecha BETWEEN p_desde AND p_hasta),pag AS (SELECT * FROM base ORDER BY fecha DESC,contrato_id,tipo LIMIT 50 OFFSET p_pagina*50)
 SELECT (SELECT count(*) FROM base),(SELECT coalesce(sum(monto),0) FROM base WHERE tipo='Supervisión'),(SELECT coalesce(sum(monto),0) FROM base WHERE tipo IN ('Anulación','Devolución')),(SELECT coalesce(jsonb_agg(to_jsonb(pag) ORDER BY fecha DESC,contrato_id,tipo),'[]'::jsonb) FROM pag) INTO n,credits,debits,rows;
 RETURN jsonb_build_object('filas',rows,'total',n,'hay_mas',n>(p_pagina+1)*50,'supervision',credits,'reversiones',debits,'neto',credits+debits);
END $function$
;
CREATE OR REPLACE FUNCTION cln_admin_internal.calcular_libro_v57(p_desde date, p_hasta date)
 RETURNS jsonb
 LANGUAGE sql
 STABLE
 SET search_path TO ''
AS $function$
WITH ventas AS (
 SELECT v.id,v.total,v.modalidad FROM public.inv_ventas v
 WHERE v.fecha BETWEEN p_desde AND p_hasta AND v.estado='registrada' AND v.anulada_en IS NULL
 AND NOT EXISTS(SELECT 1 FROM public.inv_contratos c JOIN cln_admin_internal.cierres_comerciales_v57 e ON e.contrato_id=c.id WHERE c.venta_id=v.id AND e.fecha<=p_hasta)
), cierres AS (
 SELECT * FROM cln_admin_internal.cierres_comerciales_v57 WHERE fecha BETWEEN p_desde AND p_hasta
), clases AS (
 SELECT 'ventas' tipo,count(*) cantidad,coalesce(sum(total),0) monto,0::numeric prima,0::numeric abonos,0::numeric saldo FROM ventas
 UNION ALL SELECT k.tipo,count(c.contrato_id),coalesce(sum(c.valor),0),coalesce(sum(c.prima),0),coalesce(sum(c.abonos),0),coalesce(sum(c.saldo),0)
 FROM (VALUES('cancelada'),('devolucion'),('depurada')) k(tipo) LEFT JOIN cierres c USING(tipo) GROUP BY k.tipo
)
SELECT jsonb_build_object('totales',(SELECT jsonb_object_agg(tipo,to_jsonb(clases)-'tipo') FROM clases),
'credito',(SELECT jsonb_build_object('cantidad',count(*),'monto',coalesce(sum(total),0)) FROM ventas WHERE modalidad='credito'),
'contado',(SELECT jsonb_build_object('cantidad',count(*),'monto',coalesce(sum(total),0)) FROM ventas WHERE modalidad='contado'),
'cierres',(SELECT coalesce(jsonb_agg(jsonb_build_object('tipo',tipo,'fecha',fecha,'fecha_venta',fecha_venta,'valor',valor,'prima',prima,'abonos',abonos,'saldo',saldo,'ultimo_abono',ultimo_abono,'cliente',datos->>'cliente','articulo',datos->>'articulo','ruta',datos->>'ruta','vendedor',datos->>'vendedor','dui',datos->>'dui','direccion',datos->>'direccion','motivo',motivo,'total_abonado',prima+abonos,'costo',datos->'costo','depreciacion',datos->'depreciacion','comision_cobrador',datos->'comision_cobrador_registrada','comision_vendedor',datos->'comision_vendedor_base_y_bateria','comision_supervisor',datos->'comision_supervisor','estado_mercaderia',datos->'captura'->>'estado_mercaderia') ORDER BY fecha DESC,contrato_id),'[]'::jsonb) FROM cierres),
'desde',p_desde,'hasta',p_hasta,'alcance','Registros operativos CL Nexus; cierres históricos del Excel pendientes de importar')
$function$
;
 THEN RAISE EXCEPTION 'Indique el total abonado por el cliente (prima y todos los abonos)';END IF;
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
 d:=cln_admin_internal.datos_tarjeta_v52(p_id)||jsonb_build_object('captura',p_datos,'total_abonado',pr+a,'comision_vendedor_original',c.comision_total,'comision_vendedor_base_y_bateria',reversible,'bono_bateria',bono,'bono_productividad',prod,'comision_cobrador_registrada',cobro_com,'comision_supervisor',coalesce(sup.comision,0),'costo',costo,'depreciacion',deprec);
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
 IF sup.contrato_id IS NOT NULL THEN
 INSERT INTO cln_admin_internal.reversiones_devolucion_v57 VALUES(p_id,sup.persona_id,'supervisor',p_fecha,round(v.total*0.01,2),'descuento_planilla',jsonb_build_object('total_original_venta',v.total,'porcentaje',1,'descuento_calculado',round(v.total*0.01,2)));
 END IF;
 END IF;
 RETURN jsonb_build_object('guardado',true);
END $$;
CREATE OR REPLACE FUNCTION public.cln_registrar_cierre_v57(p_id uuid,p_tipo text,p_fecha date,p_motivo text,p_datos jsonb,p_op uuid)
RETURNS jsonb LANGUAGE sql SECURITY INVOKER SET search_path='' AS $$SELECT cln_admin_internal.registrar_cierre_v57(p_id,p_tipo,p_fecha,p_motivo,p_datos,p_op)$$;
REVOKE ALL ON FUNCTION cln_admin_internal.registrar_cierre_v57(uuid,text,date,text,jsonb,uuid) FROM PUBLIC,anon;
REVOKE ALL ON FUNCTION public.cln_registrar_cierre_v57(uuid,text,date,text,jsonb,uuid) FROM PUBLIC,anon;
GRANT EXECUTE ON FUNCTION cln_admin_internal.registrar_cierre_v57(uuid,text,date,text,jsonb,uuid) TO authenticated;
GRANT EXECUTE ON FUNCTION public.cln_registrar_cierre_v57(uuid,text,date,text,jsonb,uuid) TO authenticated;
-- Prevent later voids from creating a second reversal.
CREATE OR REPLACE FUNCTION cln_admin_internal.proteger_cierre_v57()
RETURNS trigger LANGUAGE plpgsql SECURITY DEFINER SET search_path='' AS $$
BEGIN
 IF OLD.estado IS DISTINCT FROM NEW.estado AND EXISTS(SELECT 1 FROM public.inv_contratos c JOIN cln_admin_internal.cierres_comerciales_v57 e ON e.contrato_id=c.id WHERE c.venta_id=OLD.id) THEN RAISE EXCEPTION 'Venta con cierre comercial; requiere conciliación';END IF;
 RETURN NEW;
END $$;
REVOKE ALL ON FUNCTION cln_admin_internal.proteger_cierre_v57() FROM PUBLIC,anon,authenticated;
CREATE TRIGGER cln_proteger_cierre_v57 BEFORE UPDATE OF estado ON public.inv_ventas FOR EACH ROW EXECUTE FUNCTION cln_admin_internal.proteger_cierre_v57();
CREATE OR REPLACE FUNCTION cln_admin_internal.descuentos_devolucion_v57(p_persona uuid,p_desde date,p_hasta date)
RETURNS jsonb LANGUAGE plpgsql STABLE SECURITY DEFINER SET search_path='' AS $$
BEGIN
 PERFORM cln_admin_internal.autorizar_tarjeta_v54();
 IF NOT EXISTS(SELECT 1 FROM public.inv_members WHERE user_id=auth.uid() AND rol='admin') THEN RAISE EXCEPTION 'Planillas: acceso reservado al administrador';END IF;
 IF p_persona IS NULL OR p_desde IS NULL OR p_hasta IS NULL OR p_hasta<p_desde OR p_hasta-p_desde>366 THEN RAISE EXCEPTION 'Período inválido';END IF;
 RETURN (SELECT jsonb_build_object('descuentos_centavos',coalesce(sum(r.monto*100) FILTER(WHERE modalidad='descuento_planilla'),0),'revertidas_centavos',coalesce(sum(r.monto*100) FILTER(WHERE modalidad='pendiente_revertida'),0),'filas',coalesce(jsonb_agg(jsonb_build_object('fecha',r.fecha,'concepto',r.concepto,'monto',r.monto,'modalidad',r.modalidad,'cliente',c.datos->>'cliente','articulo',c.datos->>'articulo') ORDER BY r.fecha,r.contrato_id,r.concepto),'[]'::jsonb)) FROM cln_admin_internal.reversiones_devolucion_v57 r JOIN cln_admin_internal.cierres_comerciales_v57 c USING(contrato_id) WHERE r.persona_id=p_persona AND r.fecha BETWEEN p_desde AND p_hasta);
END $$;
CREATE OR REPLACE FUNCTION public.cln_descuentos_devolucion_v57(p_persona uuid,p_desde date,p_hasta date)
RETURNS jsonb LANGUAGE sql SECURITY INVOKER SET search_path='' AS $$SELECT cln_admin_internal.descuentos_devolucion_v57(p_persona,p_desde,p_hasta)$$;
REVOKE ALL ON FUNCTION cln_admin_internal.descuentos_devolucion_v57(uuid,date,date) FROM PUBLIC,anon;
REVOKE ALL ON FUNCTION public.cln_descuentos_devolucion_v57(uuid,date,date) FROM PUBLIC,anon;
GRANT EXECUTE ON FUNCTION cln_admin_internal.descuentos_devolucion_v57(uuid,date,date) TO authenticated;
GRANT EXECUTE ON FUNCTION public.cln_descuentos_devolucion_v57(uuid,date,date) TO authenticated;
CREATE OR REPLACE FUNCTION cln_admin_internal.comisiones_desglose_v39(p_persona uuid, p_desde date, p_hasta date, p_pagina integer)
 RETURNS jsonb
 LANGUAGE plpgsql
 STABLE SECURITY DEFINER
 SET search_path TO ''
AS $function$
DECLARE b jsonb; r jsonb; totals jsonb;
BEGIN
 PERFORM cln_admin_internal.autorizar_cartera_v37();
 b:=cln_admin_internal.consultar_comisiones_planilla(p_persona,p_desde,p_hasta,p_pagina);
 IF b->>'vinculado'<>'true' THEN RETURN b; END IF;
 SELECT coalesce(jsonb_agg(x||jsonb_build_object('bono_baterias',coalesce(s.bono,0),'unidades_bateria',coalesce(s.unidades,0),'bono_productividad',coalesce(p.bono,0),'numero_venta_quincena',p.numero_venta,'inicio_quincena',p.inicio_quincena,'comision_base',(x->>'comision')::numeric-coalesce(s.bono,0)-coalesce(p.bono,0)) ORDER BY ord),'[]'::jsonb) INTO r
 FROM jsonb_array_elements(b->'filas') WITH ORDINALITY z(x,ord) LEFT JOIN cln_admin_internal.contract_battery_bonus_v39 s ON s.contrato_id=(x->>'contrato_id')::uuid AND NOT EXISTS(SELECT 1 FROM cln_admin_internal.reversiones_devolucion_v57 rv WHERE rv.contrato_id=s.contrato_id AND rv.concepto='vendedor' AND rv.modalidad='pendiente_revertida') LEFT JOIN cln_admin_internal.contract_productivity_v39 p ON p.contrato_id=(x->>'contrato_id')::uuid;
 SELECT jsonb_build_object('base_periodo',coalesce(sum(c.comision_total-coalesce(s.bono,0)-coalesce(p.bono,0)) FILTER(WHERE c.fecha BETWEEN p_desde AND p_hasta),0),'bono_periodo',coalesce(sum(s.bono) FILTER(WHERE c.fecha BETWEEN p_desde AND p_hasta),0),'productividad_periodo',coalesce(sum(p.bono) FILTER(WHERE c.fecha BETWEEN p_desde AND p_hasta),0),'ventas_periodo',count(*) FILTER(WHERE c.fecha BETWEEN p_desde AND p_hasta),'productividad_pendiente',coalesce(sum(p.bono) FILTER(WHERE c.comision_estado='pendiente' AND c.fecha<=p_hasta),0),'unidades_periodo',coalesce(sum(s.unidades) FILTER(WHERE c.fecha BETWEEN p_desde AND p_hasta),0),'bono_pendiente',coalesce(sum(s.bono) FILTER(WHERE c.comision_estado='pendiente' AND c.fecha<=p_hasta),0),'base_pendiente',coalesce(sum(c.comision_total-coalesce(s.bono,0)-coalesce(p.bono,0)) FILTER(WHERE c.comision_estado='pendiente' AND c.fecha<=p_hasta),0))
 INTO totals FROM public.inv_contratos c JOIN public.inv_ventas v ON v.id=c.venta_id JOIN public.cln_payroll_people w ON w.vendedor_id=c.vendedor_id LEFT JOIN cln_admin_internal.contract_battery_bonus_v39 s ON s.contrato_id=c.id AND NOT EXISTS(SELECT 1 FROM cln_admin_internal.reversiones_devolucion_v57 rv WHERE rv.contrato_id=s.contrato_id AND rv.concepto='vendedor' AND rv.modalidad='pendiente_revertida') LEFT JOIN cln_admin_internal.contract_productivity_v39 p ON p.contrato_id=c.id
 WHERE w.id=p_persona AND c.estado='confirmado' AND v.estado='registrada' AND v.anulada_en IS NULL;
 RETURN b||totals||jsonb_build_object('filas',r);
END $function$
;
CREATE OR REPLACE FUNCTION cln_admin_internal.supervision_report_v50(p_desde date, p_hasta date, p_pagina integer)
 RETURNS jsonb
 LANGUAGE plpgsql
 STABLE SECURITY DEFINER
 SET search_path TO ''
AS $function$
DECLARE n int; rows jsonb; credits numeric; debits numeric;
BEGIN
 PERFORM cln_admin_internal.autorizar_cartera_v37();
 IF p_desde IS NULL OR p_hasta IS NULL OR p_hasta<p_desde OR p_hasta-p_desde>366 OR p_pagina IS NULL OR p_pagina NOT BETWEEN 0 AND 10000 THEN RAISE EXCEPTION 'Período inválido';END IF;
 WITH events AS (
  SELECT s.contrato_id,s.fecha,'Supervisión'::text tipo,s.comision monto,s.total,cl.nombre cliente,v.nombre vendedor,p.nombre_operativo supervisor,NULL::text motivo FROM cln_admin_internal.supervision_v50 s JOIN public.inv_contratos c ON c.id=s.contrato_id JOIN public.inv_clientes cl ON cl.id=c.cliente_id JOIN public.inv_vendedores v ON v.id=c.vendedor_id JOIN public.cln_payroll_people p ON p.id=s.persona_id
  UNION ALL
  SELECT s.contrato_id,(s.revertido_en AT TIME ZONE 'America/El_Salvador')::date,'Anulación',-s.comision,s.total,cl.nombre,v.nombre,p.nombre_operativo,s.motivo_reversion FROM cln_admin_internal.supervision_v50 s JOIN public.inv_contratos c ON c.id=s.contrato_id JOIN public.inv_clientes cl ON cl.id=c.cliente_id JOIN public.inv_vendedores v ON v.id=c.vendedor_id JOIN public.cln_payroll_people p ON p.id=s.persona_id WHERE s.revertido_en IS NOT NULL
  UNION ALL
  SELECT rv.contrato_id,rv.fecha,'Devolución',-rv.monto,s.total,cl.nombre,v.nombre,p.nombre_operativo,e.motivo FROM cln_admin_internal.reversiones_devolucion_v57 rv JOIN cln_admin_internal.cierres_comerciales_v57 e USING(contrato_id) JOIN cln_admin_internal.supervision_v50 s USING(contrato_id) JOIN public.inv_contratos c ON c.id=rv.contrato_id JOIN public.inv_clientes cl ON cl.id=c.cliente_id JOIN public.inv_vendedores v ON v.id=c.vendedor_id JOIN public.cln_payroll_people p ON p.id=rv.persona_id WHERE rv.concepto='supervisor'
 ),base AS (SELECT * FROM events WHERE fecha BETWEEN p_desde AND p_hasta),pag AS (SELECT * FROM base ORDER BY fecha DESC,contrato_id,tipo LIMIT 50 OFFSET p_pagina*50)
 SELECT (SELECT count(*) FROM base),(SELECT coalesce(sum(monto),0) FROM base WHERE tipo='Supervisión'),(SELECT coalesce(sum(monto),0) FROM base WHERE tipo IN ('Anulación','Devolución')),(SELECT coalesce(jsonb_agg(to_jsonb(pag) ORDER BY fecha DESC,contrato_id,tipo),'[]'::jsonb) FROM pag) INTO n,credits,debits,rows;
 RETURN jsonb_build_object('filas',rows,'total',n,'hay_mas',n>(p_pagina+1)*50,'supervision',credits,'reversiones',debits,'neto',credits+debits);
END $function$
;
CREATE OR REPLACE FUNCTION cln_admin_internal.calcular_libro_v57(p_desde date, p_hasta date)
 RETURNS jsonb
 LANGUAGE sql
 STABLE
 SET search_path TO ''
AS $function$
WITH ventas AS (
 SELECT v.id,v.total,v.modalidad FROM public.inv_ventas v
 WHERE v.fecha BETWEEN p_desde AND p_hasta AND v.estado='registrada' AND v.anulada_en IS NULL
 AND NOT EXISTS(SELECT 1 FROM public.inv_contratos c JOIN cln_admin_internal.cierres_comerciales_v57 e ON e.contrato_id=c.id WHERE c.venta_id=v.id AND e.fecha<=p_hasta)
), cierres AS (
 SELECT * FROM cln_admin_internal.cierres_comerciales_v57 WHERE fecha BETWEEN p_desde AND p_hasta
), clases AS (
 SELECT 'ventas' tipo,count(*) cantidad,coalesce(sum(total),0) monto,0::numeric prima,0::numeric abonos,0::numeric saldo FROM ventas
 UNION ALL SELECT k.tipo,count(c.contrato_id),coalesce(sum(c.valor),0),coalesce(sum(c.prima),0),coalesce(sum(c.abonos),0),coalesce(sum(c.saldo),0)
 FROM (VALUES('cancelada'),('devolucion'),('depurada')) k(tipo) LEFT JOIN cierres c USING(tipo) GROUP BY k.tipo
)
SELECT jsonb_build_object('totales',(SELECT jsonb_object_agg(tipo,to_jsonb(clases)-'tipo') FROM clases),
'credito',(SELECT jsonb_build_object('cantidad',count(*),'monto',coalesce(sum(total),0)) FROM ventas WHERE modalidad='credito'),
'contado',(SELECT jsonb_build_object('cantidad',count(*),'monto',coalesce(sum(total),0)) FROM ventas WHERE modalidad='contado'),
'cierres',(SELECT coalesce(jsonb_agg(jsonb_build_object('tipo',tipo,'fecha',fecha,'fecha_venta',fecha_venta,'valor',valor,'prima',prima,'abonos',abonos,'saldo',saldo,'ultimo_abono',ultimo_abono,'cliente',datos->>'cliente','articulo',datos->>'articulo','ruta',datos->>'ruta','vendedor',datos->>'vendedor','dui',datos->>'dui','direccion',datos->>'direccion','motivo',motivo,'total_abonado',prima+abonos,'costo',datos->'costo','depreciacion',datos->'depreciacion','comision_cobrador',datos->'comision_cobrador_registrada','comision_vendedor',datos->'comision_vendedor_base_y_bateria','comision_supervisor',datos->'comision_supervisor','estado_mercaderia',datos->'captura'->>'estado_mercaderia') ORDER BY fecha DESC,contrato_id),'[]'::jsonb) FROM cierres),
'desde',p_desde,'hasta',p_hasta,'alcance','Registros operativos CL Nexus; cierres históricos del Excel pendientes de importar')
$function$
;
