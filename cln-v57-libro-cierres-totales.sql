
-- Commercial account closure is distinct from voiding a sale and preserves receipts.
CREATE TABLE cln_admin_internal.cierres_comerciales_v57(
 contrato_id uuid PRIMARY KEY REFERENCES public.inv_contratos(id),
 op_id uuid NOT NULL UNIQUE,tipo text NOT NULL CHECK(tipo IN ('cancelada','devolucion','depurada')),
 fecha date NOT NULL,fecha_venta date NOT NULL,valor numeric NOT NULL CHECK(valor>=0),
 prima numeric NOT NULL CHECK(prima>=0),abonos numeric NOT NULL CHECK(abonos>=0),
 saldo numeric NOT NULL CHECK(saldo>=0),ultimo_abono numeric,
 datos jsonb NOT NULL,motivo text NOT NULL,actor uuid NOT NULL,creado_en timestamptz NOT NULL DEFAULT clock_timestamp(),
 CHECK(valor=prima+abonos+saldo),CHECK(tipo<>'cancelada' OR saldo=0)
);
ALTER TABLE cln_admin_internal.cierres_comerciales_v57 ENABLE ROW LEVEL SECURITY;
REVOKE ALL ON cln_admin_internal.cierres_comerciales_v57 FROM PUBLIC,anon,authenticated;
CREATE INDEX cierres_v57_fecha_tipo ON cln_admin_internal.cierres_comerciales_v57(fecha,tipo);
CREATE OR REPLACE FUNCTION cln_admin_internal.cancelar_cuenta_v57(p_id uuid,p_fecha date,p_motivo text,p_op uuid)
RETURNS jsonb LANGUAGE plpgsql SECURITY DEFINER SET search_path='' AS $$
DECLARE u uuid:=cln_admin_internal.autorizar_tarjeta_v54(); c public.inv_contratos%ROWTYPE; v public.inv_ventas%ROWTYPE; x cln_admin_internal.cierres_comerciales_v57%ROWTYPE; a numeric; pr numeric; ult date; ult_monto numeric; d jsonb;
BEGIN
 IF p_id IS NULL OR p_op IS NULL OR p_fecha IS NULL OR p_fecha>(now() AT TIME ZONE 'America/El_Salvador')::date OR length(coalesce(trim(p_motivo),''))>1000 THEN RAISE EXCEPTION 'Datos inválidos';END IF;
 PERFORM pg_advisory_xact_lock(hashtextextended(p_op::text,57));
 SELECT * INTO x FROM cln_admin_internal.cierres_comerciales_v57 WHERE op_id=p_op;
 IF FOUND THEN
 IF (x.contrato_id,x.fecha,x.motivo,x.actor,x.tipo) IS DISTINCT FROM (p_id,p_fecha,coalesce(trim(p_motivo),''),u,'cancelada'::text) THEN RAISE EXCEPTION 'Operación ya utilizada';END IF;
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
 IF v.total-pr-a<>0 THEN RAISE EXCEPTION 'La cuenta todavía tiene saldo o un descuadre';END IF;
 IF p_fecha<greatest(c.fecha,ult,(SELECT max((fecha_recibida AT TIME ZONE 'America/El_Salvador')::date) FROM public.inv_contrato_primas WHERE contrato_id=p_id AND estado='recibida')) THEN RAISE EXCEPTION 'Fecha anterior al último pago';END IF;
 SELECT monto INTO ult_monto FROM public.cln_route_payments WHERE contrato_id=p_id ORDER BY fecha DESC,creado_en DESC,id DESC LIMIT 1;
 d:=cln_admin_internal.datos_tarjeta_v52(p_id);
 INSERT INTO cln_admin_internal.cierres_comerciales_v57(contrato_id,op_id,tipo,fecha,fecha_venta,valor,prima,abonos,saldo,ultimo_abono,datos,motivo,actor)
 VALUES(p_id,p_op,'cancelada',p_fecha,c.fecha,v.total,pr,a,0,coalesce(ult_monto,pr),d,coalesce(trim(p_motivo),''),u);
 RETURN jsonb_build_object('guardado',true);
END $$;
CREATE OR REPLACE FUNCTION cln_admin_internal.buscar_cierre_v57(p_busqueda text)
RETURNS jsonb LANGUAGE plpgsql STABLE SECURITY DEFINER SET search_path='' AS $$
DECLARE q text:=trim(coalesce(p_busqueda,'')); resultado jsonb;
BEGIN
 PERFORM cln_admin_internal.autorizar_tarjeta_v54();
 IF length(q) NOT BETWEEN 2 AND 150 THEN RAISE EXCEPTION 'Escribe al menos dos caracteres';END IF;
 SELECT coalesce(jsonb_agg(to_jsonb(x)),'[]'::jsonb) INTO resultado FROM (
 SELECT c.id contrato_id,c.fecha,cl.nombre cliente,cl.dui,c.ruta,v.total,
 v.total-coalesce(pr.monto,0)-coalesce(a.monto,0) saldo,e.tipo cierre,
 (SELECT string_agg(i.nombre_original||' × '||d.cantidad,', ' ORDER BY d.id) FROM public.inv_contrato_detalles d JOIN public.inv_items i ON i.id=d.item_id WHERE d.contrato_id=c.id) articulo
 FROM public.inv_contratos c JOIN public.inv_clientes cl ON cl.id=c.cliente_id JOIN public.inv_ventas v ON v.id=c.venta_id
 LEFT JOIN cln_admin_internal.cierres_comerciales_v57 e ON e.contrato_id=c.id
 LEFT JOIN LATERAL(SELECT sum(monto) monto FROM public.inv_contrato_primas WHERE contrato_id=c.id AND estado='recibida')pr ON true
 LEFT JOIN LATERAL(SELECT sum(monto) monto FROM public.cln_route_payments WHERE contrato_id=c.id)a ON true
 WHERE c.estado='confirmado' AND c.modalidad='credito' AND v.estado='registrada' AND v.anulada_en IS NULL
 AND (cln_admin_internal.coincide_nombre_v42(cl.nombre,q) OR (q ~ '^[0-9-]+$' AND regexp_replace(coalesce(cl.dui,''),'[^0-9]','','g')=regexp_replace(q,'[^0-9]','','g')))
 ORDER BY c.fecha DESC,c.id LIMIT 50
 )x;
 RETURN resultado;
END $$;
CREATE OR REPLACE FUNCTION cln_admin_internal.calcular_libro_v57(p_desde date,p_hasta date)
RETURNS jsonb LANGUAGE sql STABLE SET search_path='' AS $$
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
'cierres',(SELECT coalesce(jsonb_agg(jsonb_build_object('tipo',tipo,'fecha',fecha,'fecha_venta',fecha_venta,'valor',valor,'prima',prima,'abonos',abonos,'saldo',saldo,'ultimo_abono',ultimo_abono,'cliente',datos->>'cliente','articulo',datos->>'articulo','ruta',datos->>'ruta','vendedor',datos->>'vendedor','dui',datos->>'dui','direccion',datos->>'direccion','motivo',motivo) ORDER BY fecha DESC,contrato_id),'[]'::jsonb) FROM cierres),
'desde',p_desde,'hasta',p_hasta,'alcance','Registros operativos CL Nexus; cierres históricos del Excel pendientes de importar')
$$;
REVOKE ALL ON FUNCTION cln_admin_internal.calcular_libro_v57(date,date) FROM PUBLIC,anon,authenticated;
CREATE OR REPLACE FUNCTION cln_admin_internal.libro_totales_v57(p_desde date,p_hasta date)
RETURNS jsonb LANGUAGE plpgsql STABLE SECURITY DEFINER SET search_path='' AS $$
BEGIN
 PERFORM cln_admin_internal.autorizar_tarjeta_v54();
 IF p_desde IS NULL OR p_hasta IS NULL OR p_hasta<p_desde OR p_hasta-p_desde>31 THEN RAISE EXCEPTION 'Selecciona un período de hasta 32 días';END IF;
 RETURN cln_admin_internal.calcular_libro_v57(p_desde,p_hasta);
END $$;
CREATE OR REPLACE FUNCTION public.cln_cancelar_cuenta_v57(p_id uuid,p_fecha date,p_motivo text,p_op uuid) RETURNS jsonb LANGUAGE sql SECURITY INVOKER SET search_path='' AS $$ SELECT cln_admin_internal.cancelar_cuenta_v57(p_id,p_fecha,p_motivo,p_op) $$;
REVOKE ALL ON FUNCTION cln_admin_internal.cancelar_cuenta_v57(uuid,date,text,uuid) FROM PUBLIC,anon;
REVOKE ALL ON FUNCTION public.cln_cancelar_cuenta_v57(uuid,date,text,uuid) FROM PUBLIC,anon;
GRANT EXECUTE ON FUNCTION cln_admin_internal.cancelar_cuenta_v57(uuid,date,text,uuid) TO authenticated;
GRANT EXECUTE ON FUNCTION public.cln_cancelar_cuenta_v57(uuid,date,text,uuid) TO authenticated;
CREATE OR REPLACE FUNCTION public.cln_buscar_cierre_v57(p_busqueda text) RETURNS jsonb LANGUAGE sql SECURITY INVOKER SET search_path='' AS $$ SELECT cln_admin_internal.buscar_cierre_v57(p_busqueda) $$;
REVOKE ALL ON FUNCTION cln_admin_internal.buscar_cierre_v57(text) FROM PUBLIC,anon;
REVOKE ALL ON FUNCTION public.cln_buscar_cierre_v57(text) FROM PUBLIC,anon;
GRANT EXECUTE ON FUNCTION cln_admin_internal.buscar_cierre_v57(text) TO authenticated;
GRANT EXECUTE ON FUNCTION public.cln_buscar_cierre_v57(text) TO authenticated;
CREATE OR REPLACE FUNCTION public.cln_libro_totales_v57(p_desde date,p_hasta date) RETURNS jsonb LANGUAGE sql SECURITY INVOKER SET search_path='' AS $$ SELECT cln_admin_internal.libro_totales_v57(p_desde,p_hasta) $$;
REVOKE ALL ON FUNCTION cln_admin_internal.libro_totales_v57(date,date) FROM PUBLIC,anon;
REVOKE ALL ON FUNCTION public.cln_libro_totales_v57(date,date) FROM PUBLIC,anon;
GRANT EXECUTE ON FUNCTION cln_admin_internal.libro_totales_v57(date,date) TO authenticated;
GRANT EXECUTE ON FUNCTION public.cln_libro_totales_v57(date,date) TO authenticated;
CREATE OR REPLACE FUNCTION cln_admin_internal.registrar_abono(p_contrato uuid, p_op uuid, p_monto numeric, p_fecha date, p_cobrador text)
 RETURNS uuid
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO ''
AS $function$
DECLARE v_user uuid:=auth.uid(); v_contract public.inv_contratos%ROWTYPE;
 v_sale public.inv_ventas%ROWTYPE; v_existing public.cln_route_payments%ROWTYPE;
 v_paid numeric; v_prima numeric; v_id uuid;
BEGIN
 IF v_user IS NULL OR NOT EXISTS(SELECT 1 FROM public.inv_members m WHERE m.user_id=v_user AND m.rol IN ('admin','secretaria')) THEN RAISE EXCEPTION 'No autorizado'; END IF;
 IF p_contrato IS NULL OR p_op IS NULL OR p_monto IS NULL OR p_monto<=0 OR p_monto>999999999999.99 OR round(p_monto,2)<>p_monto OR p_fecha IS NULL OR length(trim(coalesce(p_cobrador,''))) NOT BETWEEN 1 AND 200 THEN RAISE EXCEPTION 'Abono inválido'; END IF;
 PERFORM pg_catalog.pg_advisory_xact_lock(pg_catalog.hashtextextended(p_op::text,1));
 SELECT * INTO v_existing FROM public.cln_route_payments WHERE op_id=p_op;
 IF FOUND THEN
  IF v_existing.contrato_id IS DISTINCT FROM p_contrato OR v_existing.monto IS DISTINCT FROM p_monto OR v_existing.fecha IS DISTINCT FROM p_fecha OR v_existing.cobrador IS DISTINCT FROM trim(p_cobrador) OR v_existing.registrado_por IS DISTINCT FROM v_user THEN RAISE EXCEPTION 'Operación ya utilizada con otros datos'; END IF;
  RETURN v_existing.id;
 END IF;
 SELECT * INTO v_contract FROM public.inv_contratos WHERE id=p_contrato FOR UPDATE;
 IF NOT FOUND OR v_contract.estado<>'confirmado' OR v_contract.modalidad<>'credito' THEN RAISE EXCEPTION 'Contrato no cobrable'; END IF;
 IF EXISTS(SELECT 1 FROM cln_admin_internal.cierres_comerciales_v57 WHERE contrato_id=p_contrato) THEN RAISE EXCEPTION 'Cuenta cerrada';END IF;
 SELECT * INTO v_sale FROM public.inv_ventas WHERE id=v_contract.venta_id FOR UPDATE;
 IF NOT FOUND OR v_sale.estado<>'registrada' OR v_sale.anulada_en IS NOT NULL THEN RAISE EXCEPTION 'Venta no vigente'; END IF;
 SELECT coalesce(sum(monto),0) INTO v_paid FROM public.cln_route_payments WHERE contrato_id=p_contrato;
 SELECT coalesce(sum(monto),0) INTO v_prima FROM public.inv_contrato_primas WHERE contrato_id=p_contrato AND estado='recibida';
 IF p_monto>v_sale.total-v_paid-v_prima THEN RAISE EXCEPTION 'Abono supera el saldo disponible'; END IF;
 INSERT INTO public.cln_route_payments(contrato_id,op_id,monto,fecha,cobrador,registrado_por) VALUES(p_contrato,p_op,p_monto,p_fecha,trim(p_cobrador),v_user) RETURNING id INTO v_id;
 RETURN v_id;
END;
$function$
;
CREATE OR REPLACE FUNCTION cln_admin_internal.consultar(p_tipo text, p_desde date, p_hasta date, p_pagina integer)
 RETURNS jsonb
 LANGUAGE plpgsql
 STABLE SECURITY DEFINER
 SET search_path TO ''
AS $function$
DECLARE v_rows jsonb; v_offset integer;
BEGIN
 IF auth.uid() IS NULL OR NOT EXISTS (
 SELECT 1 FROM public.inv_members m WHERE m.user_id=auth.uid()
 AND m.rol IN ('admin','secretaria')
 ) THEN RAISE EXCEPTION 'No autorizado'; END IF;
 IF p_tipo NOT IN ('libro','rutas','planillas') OR p_tipo IS NULL
 OR p_desde IS NULL OR p_hasta IS NULL OR p_desde>p_hasta
 OR p_hasta-p_desde>366 OR p_pagina IS NULL OR p_pagina NOT BETWEEN 0 AND 10000
 THEN RAISE EXCEPTION 'Consulta inválida'; END IF;
 -- Payroll is restricted to admin pending an explicit payroll access policy.
 IF p_tipo='planillas' AND NOT EXISTS (
 SELECT 1 FROM public.inv_members m WHERE m.user_id=auth.uid() AND m.rol='admin'
 ) THEN RAISE EXCEPTION 'Planillas: acceso reservado al administrador'; END IF;
 v_offset:=p_pagina*100;
 IF p_tipo='libro' THEN
 -- Historic records remain independent from stock, operational contracts and payroll.
 SELECT coalesce(jsonb_agg(to_jsonb(x) ORDER BY x.fecha DESC,x.origen,x.orden),'[]'::jsonb) INTO v_rows FROM (
 SELECT * FROM (
 SELECT coalesce(c.fecha,v.fecha) AS fecha,v.numero::text AS venta,c.numero AS contrato,
 cl.nombre AS cliente,s.nombre AS vendedor,v.modalidad,v.total,
 CASE WHEN v.estado='anulada' OR c.estado='anulado' THEN 'anulada' ELSE coalesce((SELECT e.tipo FROM cln_admin_internal.cierres_comerciales_v57 e WHERE e.contrato_id=c.id),v.estado) END AS estado,
 'CL Nexus'::text AS origen,v.id::text AS orden,c.ruta,
 (SELECT string_agg(i.nombre_original || ' × ' || d.cantidad::text, ', ' ORDER BY d.id)
 FROM public.inv_venta_detalles d JOIN public.inv_items i ON i.id=d.item_id WHERE d.venta_id=v.id) AS articulo,
 (SELECT sum(p.monto) FROM public.inv_contrato_primas p WHERE p.contrato_id=c.id AND p.estado='recibida') AS prima,
 NULL::text AS valor_original
 FROM public.inv_ventas v
 JOIN public.inv_vendedores s ON s.id=v.vendedor_id
 LEFT JOIN public.inv_contratos c ON c.venta_id=v.id
 LEFT JOIN public.inv_clientes cl ON cl.id=c.cliente_id
 WHERE coalesce(c.fecha,v.fecha) BETWEEN p_desde AND p_hasta
 UNION ALL
 SELECT h.fecha,nullif(trim(h.cells->>'B'),''),NULL::text,
 h.cells->>'E',h.cells->>'L',h.modalidad,
 CASE WHEN trim(h.cells->>'I') ~ '^[0-9]{1,12}([.][0-9]{1,12})?$' THEN (trim(h.cells->>'I'))::numeric END,
 CASE WHEN trim(h.cells->>'I') ~ '^[0-9]{1,12}([.][0-9]{1,12})?$' THEN 'Histórica · sin conciliar' ELSE 'Histórica · revisar valor' END,
 'Excel histórico',lpad(h.source_row::text,10,'0'),h.cells->>'K',h.cells->>'F',
 CASE WHEN trim(h.cells->>'J') ~ '^[0-9]{1,12}([.][0-9]{1,12})?$' THEN (trim(h.cells->>'J'))::numeric END,
 h.cells->>'I'
 FROM cln_import_private.sales_stage h
 WHERE h.status='eligible' AND h.fecha<DATE '2026-11-01' AND h.fecha BETWEEN p_desde AND p_hasta
 ) u
 ORDER BY fecha DESC,origen,orden
 LIMIT 101 OFFSET v_offset
 ) x;
 ELSIF p_tipo='rutas' THEN
 SELECT coalesce(jsonb_agg(to_jsonb(x)),'[]'::jsonb) INTO v_rows FROM (
 SELECT c.id AS contrato_id,c.fecha,c.numero AS contrato,cl.nombre AS cliente,
 nullif(trim(c.ruta),'') AS ruta,c.frecuencia,c.dia_cobro,c.plan,c.fecha_plan,
 c.cuota,v.total,
 CASE WHEN p.estado='recibida' THEN p.monto ELSE 0 END AS prima_recibida,
 coalesce(a.pagado,0) AS abonos,
 greatest(0,v.total-CASE WHEN p.estado='recibida' THEN p.monto ELSE 0 END-coalesce(a.pagado,0)) AS saldo_pendiente
 FROM public.inv_contratos c
 JOIN public.inv_ventas v ON v.id=c.venta_id
 JOIN public.inv_clientes cl ON cl.id=c.cliente_id
 LEFT JOIN public.inv_contrato_primas p ON p.contrato_id=c.id
 LEFT JOIN LATERAL (SELECT sum(monto) AS pagado FROM public.cln_route_payments a WHERE a.contrato_id=c.id) a ON true
 WHERE c.estado='confirmado' AND v.estado='registrada' AND v.anulada_en IS NULL
 AND NOT EXISTS(SELECT 1 FROM cln_admin_internal.cierres_comerciales_v57 e WHERE e.contrato_id=c.id)
 AND c.modalidad='credito' AND c.fecha BETWEEN p_desde AND p_hasta
 ORDER BY c.ruta NULLS LAST,cl.nombre,c.id
 LIMIT 101 OFFSET v_offset
 ) x;
 ELSE
 -- This is only the sales contribution, not a complete payroll calculation.
 -- Historical Excel imports must go to separate legacy tables and not into these aggregates.
 SELECT coalesce(jsonb_agg(to_jsonb(x)),'[]'::jsonb) INTO v_rows FROM (
 SELECT pp.id AS persona_id,coalesce(pp.nombre_operativo,pp.nombre) AS vendedor,pp.nombre AS nombre_original,pp.estado_laboral,pp.cargo_actual,pp.sueldo_fijo,pp.tasa_comision,x.contratos,x.ventas_confirmadas,x.comision_registrada
 FROM public.cln_payroll_people pp
 LEFT JOIN LATERAL (SELECT nullif(count(*),0) AS contratos,sum(v.total) AS ventas_confirmadas,
 sum(c.comision_total) AS comision_registrada
 FROM public.inv_contratos c JOIN public.inv_ventas v ON v.id=c.venta_id
 WHERE c.vendedor_id=pp.vendedor_id AND c.estado='confirmado' AND v.estado='registrada' AND v.anulada_en IS NULL
 AND c.fecha BETWEEN p_desde AND p_hasta) x ON true
 ORDER BY pp.nombre,pp.id
 LIMIT 101 OFFSET v_offset
 ) x;
 END IF;
 RETURN jsonb_build_object('filas',CASE WHEN jsonb_array_length(v_rows)>100 THEN v_rows-100 ELSE v_rows END,
 'hay_mas',jsonb_array_length(v_rows)>100);
END;
$function$
;
CREATE OR REPLACE FUNCTION cln_admin_internal.calcular_reporte_rutas_v56()
 RETURNS jsonb
 LANGUAGE sql
 STABLE
 SET search_path TO ''
AS $function$
WITH pagos_h AS (
 SELECT hoja,fila,columna,sum(monto) pagado FROM cln_import_private.cobros_v44 GROUP BY 1,2,3
), hist AS (
 SELECT l.ruta,CASE WHEN a.saldo IS NOT NULL THEN a.saldo-coalesce(p.pagado,0)
 WHEN l.saldo_anotado ~ '^[0-9]{1,12}([.][0-9]{1,12})?$' THEN l.saldo_anotado::numeric END saldo
 FROM cln_import_private.listado_rutas_v55 l
 LEFT JOIN cln_import_private.aperturas_v44 a ON (a.hoja,a.fila,a.columna)=(l.ruta_original,l.fila,l.columna)
 LEFT JOIN pagos_h p ON (p.hoja,p.fila,p.columna)=(l.ruta_original,l.fila,l.columna)
 WHERE l.estado='historica_activa' AND l.origen='excel_v43'
), pagos_n AS (
 SELECT contrato_id,sum(monto) pagado FROM public.cln_route_payments GROUP BY contrato_id
), primas AS (
 SELECT contrato_id,sum(monto) prima FROM public.inv_contrato_primas WHERE estado='recibida' GROUP BY contrato_id
), nuevos AS (
 SELECT coalesce(nullif(trim(c.ruta),''),'SIN RUTA') ruta,v.total-coalesce(p.pagado,0)-coalesce(pr.prima,0) saldo
 FROM public.inv_contratos c JOIN public.inv_ventas v ON v.id=c.venta_id
 LEFT JOIN pagos_n p ON p.contrato_id=c.id LEFT JOIN primas pr ON pr.contrato_id=c.id
 WHERE c.estado='confirmado' AND c.modalidad='credito' AND v.estado='registrada' AND v.anulada_en IS NULL
 AND NOT EXISTS(SELECT 1 FROM cln_admin_internal.cierres_comerciales_v57 e WHERE e.contrato_id=c.id)
), cuentas AS (SELECT * FROM hist UNION ALL SELECT * FROM nuevos), a AS (
 SELECT ruta,count(*) cuentas,count(*) FILTER(WHERE saldo>0) pendientes,
 count(*) FILTER(WHERE saldo=0) liquidadas,count(*) FILTER(WHERE saldo IS NULL OR saldo<0) sin_saldo,
 coalesce(sum(saldo) FILTER(WHERE saldo>=0),0) total FROM cuentas GROUP BY ruta
), f AS (
 SELECT coalesce(c.ruta,a.ruta) ruta,coalesce(c.orden,999) orden,coalesce(c.dia,'Sin asignar') dia,coalesce(c.gestor,'Sin asignar') gestor,
 coalesce(a.cuentas,0) cuentas,coalesce(a.pendientes,0) pendientes,coalesce(a.liquidadas,0) liquidadas,coalesce(a.sin_saldo,0) sin_saldo,coalesce(a.total,0) total
 FROM cln_import_private.reporte_rutas_config_v56 c FULL JOIN a USING(ruta)
), g AS (
 SELECT gestor,sum(cuentas) cuentas,sum(pendientes) pendientes,sum(liquidadas) liquidadas,sum(sin_saldo) sin_saldo,sum(total) total FROM f GROUP BY gestor
)
SELECT jsonb_build_object('filas',(SELECT jsonb_agg(to_jsonb(f) ORDER BY orden,ruta) FROM f),
'gestores',(SELECT jsonb_agg(to_jsonb(g) ORDER BY gestor) FROM g),
'totales',(SELECT jsonb_build_object('cuentas',sum(cuentas),'pendientes',sum(pendientes),'liquidadas',sum(liquidadas),'sin_saldo',sum(sin_saldo),'total',sum(total)) FROM f))
$function$
;
CREATE OR REPLACE FUNCTION cln_admin_internal.resumen_rutas_v55()
 RETURNS jsonb
 LANGUAGE plpgsql
 STABLE SECURITY DEFINER
 SET search_path TO ''
AS $function$
DECLARE resultado jsonb;
BEGIN
 IF auth.uid() IS NULL OR NOT EXISTS(SELECT 1 FROM public.inv_members WHERE user_id=auth.uid() AND rol IN ('admin','secretaria')) OR NOT EXISTS(SELECT 1 FROM auth.sessions WHERE user_id=auth.uid() AND id::text=auth.jwt()->>'session_id' AND (not_after IS NULL OR not_after>now())) THEN RAISE EXCEPTION 'No autorizado'; END IF;
 WITH fuente AS (
 SELECT coalesce(p.ruta,a.hoja) AS ruta, a.datos->>'estado' AS estado,
 CASE WHEN trim(a.datos->>'valor') ~ '^[0-9]{1,12}([.][0-9]{1,12})?$' THEN trim(a.datos->>'valor')::numeric END AS valor
 FROM cln_import_private.archive_snapshot_v43 a LEFT JOIN cln_import_private.posiciones_v55 p USING(hoja,fila,columna)
 WHERE EXISTS(SELECT 1 FROM cln_import_private.archive_snapshot_status_v43 WHERE singleton AND finalizado_en IS NOT NULL)
 UNION ALL
 SELECT coalesce(nullif(trim(c.ruta),''),'Sin ruta'), 'nuevo', v.total
 FROM public.inv_contratos c JOIN public.inv_ventas v ON v.id=c.venta_id
 WHERE c.estado='confirmado' AND c.modalidad='credito' AND v.estado='registrada' AND v.anulada_en IS NULL
 AND NOT EXISTS(SELECT 1 FROM cln_admin_internal.cierres_comerciales_v57 e WHERE e.contrato_id=c.id)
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
END $function$
;
