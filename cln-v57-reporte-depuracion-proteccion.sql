
-- Close financial records against later direct changes, without deleting history.
CREATE OR REPLACE FUNCTION cln_admin_internal.proteger_movimiento_cerrado_v57()
RETURNS trigger LANGUAGE plpgsql SECURITY DEFINER SET search_path='' AS $$
DECLARE cid uuid; previo uuid;
BEGIN
 IF TG_OP<>'INSERT' THEN previo:=OLD.contrato_id; END IF;
 IF TG_OP<>'DELETE' THEN cid:=NEW.contrato_id; ELSE cid:=previo; END IF;
 IF previo IS NOT NULL AND previo IS DISTINCT FROM cid THEN RAISE EXCEPTION 'No se puede cambiar el contrato de un movimiento';END IF;
 PERFORM 1 FROM public.inv_contratos WHERE id=cid FOR UPDATE;
 IF EXISTS(SELECT 1 FROM cln_admin_internal.cierres_comerciales_v57 WHERE contrato_id=cid) THEN RAISE EXCEPTION 'Cuenta cerrada: concilie antes de cambiar prima o abonos';END IF;
 IF TG_OP='DELETE' THEN RETURN OLD;END IF;
 RETURN NEW;
END $$;
REVOKE ALL ON FUNCTION cln_admin_internal.proteger_movimiento_cerrado_v57() FROM PUBLIC,anon,authenticated;
CREATE TRIGGER cln_proteger_prima_cerrada_v57 BEFORE INSERT OR UPDATE OR DELETE ON public.inv_contrato_primas FOR EACH ROW EXECUTE FUNCTION cln_admin_internal.proteger_movimiento_cerrado_v57();
CREATE TRIGGER cln_proteger_abono_cerrado_v57 BEFORE INSERT OR UPDATE OR DELETE ON public.cln_route_payments FOR EACH ROW EXECUTE FUNCTION cln_admin_internal.proteger_movimiento_cerrado_v57();
CREATE OR REPLACE FUNCTION cln_admin_internal.editar_contrato_v53(p_id uuid, p_esperado text DEFAULT NULL::text, p_cambios jsonb DEFAULT NULL::jsonb, p_motivo text DEFAULT NULL::text, p_op uuid DEFAULT NULL::uuid)
 RETURNS jsonb
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO ''
AS $function$
DECLARE u uuid:=auth.uid(); c public.inv_contratos%ROWTYPE; cl public.inv_clientes%ROWTYPE; cc cln_admin_internal.contract_contact_v47%ROWTYPE; before_data jsonb; after_data jsonb; rev text; previous cln_admin_internal.contract_edits_v53%ROWTYPE; name_val text; dui_val text; tel_val text; dir_val text; route_val text; freq_val text; plan_val text; day_val text; obs_val text;
BEGIN
 IF u IS NULL OR NOT EXISTS(SELECT 1 FROM public.inv_members WHERE user_id=u AND rol IN ('admin','secretaria')) OR NOT EXISTS(SELECT 1 FROM auth.sessions WHERE user_id=u AND id::text=auth.jwt()->>'session_id' AND (not_after IS NULL OR not_after>now())) THEN RAISE EXCEPTION 'No autorizado';END IF;
 IF p_id IS NULL THEN RAISE EXCEPTION 'Contrato inválido';END IF;
 SELECT * INTO c FROM public.inv_contratos WHERE id=p_id AND estado='confirmado' FOR UPDATE;
 IF NOT FOUND OR NOT EXISTS(SELECT 1 FROM public.inv_ventas v WHERE v.id=c.venta_id AND v.estado='registrada' AND v.anulada_en IS NULL) THEN RAISE EXCEPTION 'Contrato no editable';END IF;
 SELECT * INTO cl FROM public.inv_clientes WHERE id=c.cliente_id FOR UPDATE;
 IF NOT FOUND THEN RAISE EXCEPTION 'Cliente no encontrado';END IF;
 SELECT * INTO cc FROM cln_admin_internal.contract_contact_v47 WHERE contrato_id=p_id FOR UPDATE;
 before_data:=jsonb_build_object('nombre',cl.nombre,'dui',cl.dui,'telefono',cl.telefono,'direccion',coalesce(nullif(cc.direccion,''),cl.direccion),'ruta',c.ruta,'frecuencia',c.frecuencia,'plan',c.plan,'dia_cobro',c.dia_cobro,'observaciones',c.observaciones);
 rev:=md5(before_data::text);
 IF p_cambios IS NULL THEN RETURN jsonb_build_object('datos',before_data,'revision',rev);END IF;
 IF p_op IS NULL OR p_esperado IS NULL OR jsonb_typeof(p_cambios) IS DISTINCT FROM 'object' OR octet_length(p_cambios::text)>10000 OR length(coalesce(trim(p_motivo),'')) NOT BETWEEN 3 AND 300 THEN RAISE EXCEPTION 'Edición inválida';END IF;
 SELECT * INTO previous FROM cln_admin_internal.contract_edits_v53 WHERE op_id=p_op;
 IF FOUND THEN
  IF previous.contrato_id IS DISTINCT FROM p_id OR previous.actor IS DISTINCT FROM u OR previous.solicitud IS DISTINCT FROM p_cambios OR previous.motivo IS DISTINCT FROM trim(p_motivo) THEN RAISE EXCEPTION 'Operación repetida con otros datos';END IF;
  RETURN jsonb_build_object('datos',before_data,'revision',rev,'guardado',true,'repetido',true);
 END IF;
 IF EXISTS(SELECT 1 FROM cln_admin_internal.cierres_comerciales_v57 WHERE contrato_id=p_id) THEN RAISE EXCEPTION 'Cuenta cerrada: solo consulta';END IF;
 IF rev IS DISTINCT FROM p_esperado THEN RAISE EXCEPTION 'El contrato cambió; vuelve a cargar';END IF;
 IF EXISTS(SELECT 1 FROM jsonb_each(p_cambios) e WHERE e.key NOT IN ('nombre','dui','telefono','direccion','ruta','frecuencia','plan','dia_cobro','observaciones') OR jsonb_typeof(e.value) NOT IN ('string','null')) THEN RAISE EXCEPTION 'Campo no permitido';END IF;
 after_data:=before_data||p_cambios;
 name_val:=trim(after_data->>'nombre');dui_val:=nullif(trim(after_data->>'dui'),'');tel_val:=coalesce(trim(after_data->>'telefono'),'');dir_val:=coalesce(trim(after_data->>'direccion'),'');route_val:=nullif(trim(after_data->>'ruta'),'');freq_val:=nullif(trim(after_data->>'frecuencia'),'');plan_val:=trim(after_data->>'plan');day_val:=nullif(trim(after_data->>'dia_cobro'),'');obs_val:=coalesce(trim(after_data->>'observaciones'),'');
 IF name_val IS NULL OR length(name_val) NOT BETWEEN 2 AND 200 THEN RAISE EXCEPTION 'Nombre inválido';END IF;
 IF dui_val ~ '^[0-9]{9}$' THEN dui_val:=substr(dui_val,1,8)||'-'||substr(dui_val,9,1);END IF;
 IF dui_val IS NOT NULL AND dui_val !~ '^[0-9]{8}-[0-9]$' THEN RAISE EXCEPTION 'DUI inválido';END IF;
 IF length(tel_val)>24 OR length(dir_val)>1000 OR length(coalesce(route_val,''))>31 OR length(coalesce(day_val,''))>100 OR length(obs_val)>1000 THEN RAISE EXCEPTION 'Texto demasiado largo';END IF;
 IF freq_val IS NOT NULL AND freq_val NOT IN ('semanal','quincenal','mensual') OR plan_val IS NULL OR plan_val NOT IN ('normal','3_pagos','6_pagos') THEN RAISE EXCEPTION 'Plan o frecuencia inválidos';END IF;
 IF route_val IS DISTINCT FROM c.ruta THEN
  IF route_val IS NULL OR route_val NOT IN ('ANEXO DE MORA','MORA DOMINGO','COMERCIAL','APOPA 2','NEJAPA','LAS DELICIAS','AYUTUXTE','AGUILARES','S.SALVADOR','SAN MARTIN','SOYAPANGO','QUEZALTE','SANTO TOMAS','HUIZUCAR') THEN RAISE EXCEPTION 'Selecciona una ruta activa';END IF;
  IF EXISTS(SELECT 1 FROM public.cln_route_payments WHERE contrato_id=p_id) THEN RAISE EXCEPTION 'La ruta tiene cobros registrados; requiere conciliación para preservar reportes anteriores';END IF;
 END IF;
 IF (name_val,dui_val,tel_val) IS DISTINCT FROM (cl.nombre,cl.dui,coalesce(cl.telefono,'')) THEN
  UPDATE public.inv_clientes SET nombre=name_val,dui=dui_val,telefono=tel_val,actualizado_en=clock_timestamp() WHERE id=cl.id;
 END IF;
 IF dir_val IS DISTINCT FROM coalesce(before_data->>'direccion','') THEN
  IF dir_val='' THEN RAISE EXCEPTION 'La dirección no puede borrarse desde este editor';END IF;
  INSERT INTO cln_admin_internal.contract_contact_v47(contrato_id,direccion,referencias,registrado_por) VALUES(p_id,dir_val,'[]'::jsonb,u)
  ON CONFLICT(contrato_id) DO UPDATE SET direccion=excluded.direccion;
 END IF;
 UPDATE public.inv_contratos SET ruta=route_val,frecuencia=freq_val,plan=plan_val,dia_cobro=day_val,observaciones=obs_val,actualizado_en=clock_timestamp() WHERE id=p_id;
 after_data:=jsonb_build_object('nombre',name_val,'dui',dui_val,'telefono',tel_val,'direccion',dir_val,'ruta',route_val,'frecuencia',freq_val,'plan',plan_val,'dia_cobro',day_val,'observaciones',obs_val);
 INSERT INTO cln_admin_internal.contract_edits_v53(op_id,contrato_id,anterior,nuevo,solicitud,motivo,actor) VALUES(p_op,p_id,before_data,after_data,p_cambios,trim(p_motivo),u);
 RETURN jsonb_build_object('datos',after_data,'revision',md5(after_data::text),'guardado',true);
END $function$
;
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

 END IF;
 RETURN jsonb_build_object('guardado',true);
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
'depuracion_detalle',(SELECT jsonb_build_object('cantidad',count(*),'monto_credito',coalesce(sum(valor),0),'prima',coalesce(sum(prima),0),'abonos',coalesce(sum(abonos),0),'quedo_debiendo',coalesce(sum(saldo),0),'comision_cobro_registrada',coalesce(sum((datos->>'comision_cobrador_registrada')::numeric),0),'comision_venta_pagada',CASE WHEN count(*) FILTER(WHERE NOT(datos?'comision_vendedor_pagada'))=0 THEN coalesce(sum((datos->>'comision_vendedor_pagada')::numeric),0) END,'costo',coalesce(sum((datos->>'costo')::numeric),0),'depreciacion',coalesce(sum((datos->>'depreciacion')::numeric),0),'entro_comercial_estimado',CASE WHEN count(*) FILTER(WHERE NOT(datos?'comision_vendedor_pagada'))=0 THEN coalesce(sum(valor-prima-saldo-(datos->>'comision_cobrador_registrada')::numeric-(datos->>'comision_vendedor_pagada')::numeric-(datos->>'costo')::numeric-(datos->>'depreciacion')::numeric),0) END,'nota','Fórmula E28 del Excel; usa comisión de cobro registrada, no pago confirmado.') FROM cierres WHERE tipo='depurada'),
'credito',(SELECT jsonb_build_object('cantidad',count(*),'monto',coalesce(sum(total),0)) FROM ventas WHERE modalidad='credito'),
'contado',(SELECT jsonb_build_object('cantidad',count(*),'monto',coalesce(sum(total),0)) FROM ventas WHERE modalidad='contado'),
'cierres',(SELECT coalesce(jsonb_agg(jsonb_build_object('tipo',tipo,'fecha',fecha,'fecha_venta',fecha_venta,'valor',valor,'prima',prima,'abonos',abonos,'saldo',saldo,'ultimo_abono',ultimo_abono,'cliente',datos->>'cliente','articulo',datos->>'articulo','ruta',datos->>'ruta','vendedor',datos->>'vendedor','dui',datos->>'dui','direccion',datos->>'direccion','motivo',motivo,'total_abonado',prima+abonos,'costo',datos->'costo','depreciacion',datos->'depreciacion','comision_cobrador',datos->'comision_cobrador_registrada','comision_vendedor',datos->'comision_vendedor_base_y_bateria','comision_supervisor',datos->'comision_supervisor','estado_mercaderia',datos->'captura'->>'estado_mercaderia') ORDER BY fecha DESC,contrato_id),'[]'::jsonb) FROM cierres),
'desde',p_desde,'hasta',p_hasta,'alcance','Registros operativos CL Nexus; cierres históricos del Excel pendientes de importar')
$function$
;
