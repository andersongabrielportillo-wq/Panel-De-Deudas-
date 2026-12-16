
ALTER TABLE cln_import_private.cierres_h_v78
  DROP CONSTRAINT IF EXISTS cierres_h_v79_tipo_check,
  DROP CONSTRAINT IF EXISTS cierres_h_v79_saldo_check;
ALTER TABLE cln_import_private.cierres_h_v78
  ADD CONSTRAINT cierres_h_v95_tipo_check
    CHECK (tipo = ANY (ARRAY['cancelada','devolucion','depurada','recogida']::text[])),
  ADD CONSTRAINT cierres_h_v95_saldo_check
    CHECK ((tipo <> 'depurada') OR saldo > 0);

CREATE OR REPLACE FUNCTION cln_admin_internal.registrar_cierre_h_v80(
 p_ruta text, p_fila integer, p_col integer, p_tipo text, p_fecha date,
 p_motivo text, p_esperado numeric, p_costo numeric, p_depreciacion numeric,
 p_monto_cancelado numeric, p_supervisor text, p_estado_mercaderia text, p_op uuid
) RETURNS jsonb
LANGUAGE plpgsql SECURITY DEFINER SET search_path TO ''
AS $function$
DECLARE
 u uuid; z jsonb; d jsonb; a cln_import_private.aperturas_v44%ROWTYPE;
 prev cln_import_private.cierres_h_v78%ROWTYPE;
 ult numeric; saldo numeric; captura jsonb; v_articulo text;
 v_comision numeric:=0; v_descuento_vendedor numeric:=0;
 v_descuento_supervisor numeric:=0; v_combo boolean:=false;
 v_baterias integer:=0; v_valor numeric; v_prima numeric;
BEGIN
 u:=cln_admin_internal.autorizar_cartera_v37();
 IF p_tipo IS NULL OR p_tipo NOT IN ('cancelada','devolucion','depurada','recogida')
 OR p_ruta IS NULL OR p_fila IS NULL OR p_col IS NULL OR p_fecha IS NULL
 OR p_fecha>(now() AT TIME ZONE 'America/El_Salvador')::date
 OR p_op IS NULL OR p_esperado IS NULL
 OR p_monto_cancelado IS NULL OR p_monto_cancelado<0
 OR p_monto_cancelado>9999999999.99 OR p_monto_cancelado<>round(p_monto_cancelado,2)
 OR length(coalesce(trim(p_motivo),''))>1000
 OR length(coalesce(trim(p_supervisor),''))>150
 OR length(coalesce(trim(p_estado_mercaderia),''))>500
 THEN RAISE EXCEPTION 'Datos inválidos'; END IF;

 IF p_tipo IN ('devolucion','depurada','recogida')
    AND length(coalesce(trim(p_motivo),''))<3
 THEN RAISE EXCEPTION 'El motivo es obligatorio'; END IF;
 IF p_tipo IN ('devolucion','recogida')
    AND length(coalesce(trim(p_estado_mercaderia),''))<2
 THEN RAISE EXCEPTION 'Indique el estado de la mercadería'; END IF;
 IF p_tipo='depurada' AND (p_costo IS NULL OR p_depreciacion IS NULL
    OR p_costo<0 OR p_depreciacion<0 OR p_depreciacion>p_costo
    OR p_costo>9999999999.99 OR p_depreciacion>9999999999.99
    OR p_costo<>round(p_costo,2) OR p_depreciacion<>round(p_depreciacion,2))
 THEN RAISE EXCEPTION 'Costo y depreciación requeridos'; END IF;
 IF p_tipo<>'depurada' AND (p_costo IS NOT NULL OR p_depreciacion IS NOT NULL)
 THEN RAISE EXCEPTION 'Costos solo aplican a depuraciones'; END IF;

 captura:=jsonb_build_object(
  'costo',p_costo,'depreciacion',p_depreciacion,
  'total_abonado_cliente',p_monto_cancelado,
  'supervisor_nombre',nullif(trim(p_supervisor),''),
  'estado_mercaderia',nullif(trim(p_estado_mercaderia),'')
 );
 PERFORM pg_catalog.pg_advisory_xact_lock(hashtextextended(p_op::text,80));
 SELECT * INTO prev FROM cln_import_private.cierres_h_v78 WHERE op_id=p_op;
 IF FOUND THEN
  IF (prev.hoja,prev.fila,prev.columna,prev.tipo,prev.fecha,prev.motivo,prev.saldo,prev.datos->'captura',prev.actor)
   IS DISTINCT FROM (p_ruta,p_fila,p_col,p_tipo,p_fecha,coalesce(trim(p_motivo),''),p_esperado,captura,u)
  THEN RAISE EXCEPTION 'Operación repetida con otros datos'; END IF;
  RETURN jsonb_build_object('guardado',true,'repetido',true);
 END IF;

 PERFORM pg_catalog.pg_advisory_xact_lock(hashtextextended('cln-orden-rutas-v55',0));
 PERFORM pg_catalog.pg_advisory_xact_lock(hashtextextended('cln-apertura-v44:'||p_ruta||':'||p_fila||':'||p_col,0));
 SELECT * INTO a FROM cln_import_private.aperturas_v44
 WHERE (hoja,fila,columna)=(p_ruta,p_fila,p_col) FOR UPDATE;

 z:=cln_admin_internal.validar_historial_cierre_v77(p_ruta,p_fila,p_col);
 IF z->>'valido' IS DISTINCT FROM 'true'
 THEN RAISE EXCEPTION '%',coalesce(z->>'motivo','Cuenta no validada'); END IF;
 saldo:=(z->>'saldo')::numeric;
 v_valor:=(z->>'valor')::numeric;
 v_prima:=(z->>'prima')::numeric;
 IF saldo IS DISTINCT FROM p_esperado OR p_fecha<(z->>'fecha_minima')::date
 OR p_monto_cancelado>v_valor
 OR (p_tipo='depurada' AND saldo<=0)
 THEN RAISE EXCEPTION 'Saldo, monto cancelado o fecha no válidos'; END IF;

 d:=cln_admin_internal.tarjeta_cobrable_v44(p_ruta,p_fila,p_col);
 v_articulo:=coalesce(d->>'articulo','');
 IF p_tipo IN ('devolucion','depurada','recogida') THEN
  v_combo:=v_articulo ~* '([+;,]|[[:space:]]Y[[:space:]])';
  IF NOT (v_prima>=40 AND NOT v_combo) THEN
   v_comision:=round(greatest(v_valor-v_prima,0)*0.09,2);
  END IF;
  IF v_articulo ~* 'BATERIA' THEN
   v_baterias:=coalesce(nullif((regexp_match(v_articulo,'([0-9]+)[[:space:]]+BATERIA','i'))[1], '')::integer,1);
   v_baterias:=greatest(1,least(v_baterias,20));
   v_comision:=v_comision+(3*v_baterias);
  END IF;
  -- Regla confirmada: si el monto cancelado no alcanza a cubrir toda
  -- la comisión, se revierte la comisión completa; si la cubre, no se descuenta.
  IF p_monto_cancelado<v_comision THEN v_descuento_vendedor:=v_comision; END IF;
  IF nullif(trim(p_supervisor),'') IS NOT NULL THEN
   v_descuento_supervisor:=round(v_valor*0.01,2);
  END IF;
 END IF;

 SELECT monto INTO ult FROM cln_import_private.cobros_v44
 WHERE (hoja,fila,columna)=(p_ruta,p_fila,p_col)
 ORDER BY fecha DESC,creado_en DESC,id DESC LIMIT 1;

 INSERT INTO cln_import_private.cierres_h_v78
 (hoja,fila,columna,op_id,tipo,fecha,valor,prima,abonos,descuentos,saldo,ultimo_abono,datos,motivo,actor)
 VALUES
 (p_ruta,p_fila,p_col,p_op,p_tipo,p_fecha,v_valor,v_prima,
  (z->>'abonos_historicos')::numeric+(z->>'abonos_operativos')::numeric,
  (z->>'descuentos')::numeric,saldo,ult,
  z||jsonb_build_object(
   'cliente',d->>'cliente','articulo',d->>'articulo','vendedor',d->>'vendedor',
   'origen','historica','captura',captura,'costo',p_costo,'depreciacion',p_depreciacion,
   'total_abonado_cliente',p_monto_cancelado,'comision_vendedor_revertir',v_comision,
   'descuento_vendedor',v_descuento_vendedor,
   'supervisor_nombre',nullif(trim(p_supervisor),''),
   'descuento_supervisor',v_descuento_supervisor
  ),coalesce(trim(p_motivo),''),u);
 RETURN jsonb_build_object('guardado',true,'comision_vendedor',v_comision,
  'descuento_vendedor',v_descuento_vendedor,'descuento_supervisor',v_descuento_supervisor);
END $function$;

CREATE OR REPLACE FUNCTION public.cln_registrar_cierre_h_v80(
 p_ruta text, p_fila integer, p_col integer, p_tipo text, p_fecha date,
 p_motivo text, p_esperado numeric, p_costo numeric, p_depreciacion numeric,
 p_monto_cancelado numeric, p_supervisor text, p_estado_mercaderia text, p_op uuid
) RETURNS jsonb LANGUAGE sql SET search_path TO ''
AS $function$
 SELECT cln_admin_internal.registrar_cierre_h_v80(
  p_ruta,p_fila,p_col,p_tipo,p_fecha,p_motivo,p_esperado,p_costo,p_depreciacion,
  p_monto_cancelado,p_supervisor,p_estado_mercaderia,p_op
 )
$function$;

CREATE OR REPLACE FUNCTION cln_admin_internal.ajustes_historicos_planilla_v95(
 p_persona uuid,p_desde date,p_hasta date
) RETURNS jsonb
LANGUAGE plpgsql STABLE SECURITY DEFINER SET search_path TO ''
AS $function$
DECLARE v_key text; v_seller numeric:=0; v_supervisor numeric:=0;
 v_seller_rows jsonb:='[]'::jsonb; v_supervisor_rows jsonb:='[]'::jsonb;
BEGIN
 PERFORM cln_admin_internal.autorizar_tarjeta_v54();
 IF NOT EXISTS(SELECT 1 FROM public.inv_members WHERE user_id=auth.uid() AND rol='admin')
 THEN RAISE EXCEPTION 'Planillas: acceso reservado al administrador'; END IF;
 IF p_persona IS NULL OR p_desde IS NULL OR p_hasta IS NULL OR p_hasta<p_desde OR p_hasta-p_desde>366
 THEN RAISE EXCEPTION 'Período inválido'; END IF;
 SELECT regexp_replace(upper(translate(coalesce(nullif(nombre_operativo,''),nombre),
   'áéíóúÁÉÍÓÚ','aeiouAEIOU')),'[^A-Z0-9]','','g')
 INTO v_key FROM public.cln_payroll_people WHERE id=p_persona;
 IF v_key IS NULL THEN RAISE EXCEPTION 'Persona no disponible'; END IF;

 WITH matched AS (
  SELECT c.fecha,c.tipo,c.datos,'vendedor'::text rol,
   coalesce(nullif(c.datos->>'descuento_vendedor','')::numeric,0) monto
  FROM cln_import_private.cierres_h_v78 c
  WHERE c.fecha BETWEEN p_desde AND p_hasta
   AND c.tipo IN ('devolucion','depurada','recogida')
   AND regexp_replace(upper(translate(coalesce(c.datos->>'vendedor',''),
    'áéíóúÁÉÍÓÚ','aeiouAEIOU')),'[^A-Z0-9]','','g')=v_key
  UNION ALL
  SELECT c.fecha,c.tipo,c.datos,'supervisor'::text rol,
   coalesce(nullif(c.datos->>'descuento_supervisor','')::numeric,0) monto
  FROM cln_import_private.cierres_h_v78 c
  WHERE c.fecha BETWEEN p_desde AND p_hasta
   AND c.tipo IN ('devolucion','depurada','recogida')
   AND regexp_replace(upper(translate(coalesce(c.datos->>'supervisor_nombre',''),
    'áéíóúÁÉÍÓÚ','aeiouAEIOU')),'[^A-Z0-9]','','g')=v_key
 )
 SELECT
  coalesce(sum(monto*100) FILTER(WHERE rol='vendedor'),0),
  coalesce(sum(monto*100) FILTER(WHERE rol='supervisor'),0),
  coalesce(jsonb_agg(jsonb_build_object('fecha',fecha,'cliente',datos->>'cliente',
   'concepto','Cierre histórico · '||tipo,'monto',monto,'modalidad','descuento_planilla')
   ORDER BY fecha,datos->>'cliente') FILTER(WHERE rol='vendedor' AND monto>0),'[]'::jsonb),
  coalesce(jsonb_agg(jsonb_build_object('fecha',fecha,'cliente',datos->>'cliente',
   'concepto','Supervisión histórica · '||tipo,'monto',monto,'modalidad','anulacion_supervision')
   ORDER BY fecha,datos->>'cliente') FILTER(WHERE rol='supervisor' AND monto>0),'[]'::jsonb)
 INTO v_seller,v_supervisor,v_seller_rows,v_supervisor_rows
 FROM matched;
 RETURN jsonb_build_object('seller_centavos',v_seller,'supervisor_centavos',v_supervisor,
  'seller_rows',v_seller_rows,'supervisor_rows',v_supervisor_rows);
END $function$;

CREATE OR REPLACE FUNCTION public.cln_planilla_detalle_v95(
 p_persona uuid,p_desde date,p_hasta date,p_tipo text,p_datos jsonb,p_revision integer
) RETURNS jsonb
LANGUAGE plpgsql SET search_path TO ''
AS $function$
DECLARE d jsonb;s jsonb;r jsonb;h jsonb;
BEGIN
 d:=cln_admin_internal.descuentos_devolucion_v57(p_persona,p_desde,p_hasta);
 s:=cln_admin_internal.supervision_persona_v57(p_persona,p_desde,p_hasta);
 r:=public.cln_planilla_detalle_v52(p_persona,p_desde,p_hasta,p_tipo,p_datos,p_revision);
 h:=cln_admin_internal.ajustes_historicos_planilla_v95(p_persona,p_desde,p_hasta);
 RETURN r||jsonb_build_object(
  'devoluciones_centavos',coalesce((d->>'descuentos_centavos')::numeric,0)+coalesce((h->>'seller_centavos')::numeric,0),
  'comisiones_revertidas_centavos',d->'revertidas_centavos',
  'devoluciones_filas',coalesce(d->'filas','[]'::jsonb)||coalesce(h->'seller_rows','[]'::jsonb)||coalesce(h->'supervisor_rows','[]'::jsonb),
  'supervision_centavos',s->'ingresos_centavos',
  'supervision_anulaciones_centavos',coalesce((s->>'anulaciones_centavos')::numeric,0)+coalesce((h->>'supervisor_centavos')::numeric,0),
  'supervision_historica_anulaciones_centavos',h->'supervisor_centavos'
 );
END $function$;

CREATE OR REPLACE FUNCTION cln_admin_internal.buscar_archivo_v56(p_ruta text,p_busqueda text,p_pagina integer)
RETURNS jsonb LANGUAGE plpgsql STABLE SECURITY DEFINER SET search_path TO ''
AS $function$
DECLARE rows jsonb; total integer; rutas jsonb; ready boolean; q text:=trim(coalesce(p_busqueda,'')); qn text;
BEGIN
 PERFORM cln_admin_internal.autorizar_tarjeta_v54();
 IF p_pagina IS NULL OR p_pagina NOT BETWEEN 0 AND 1000 OR length(coalesce(p_ruta,''))>31 OR length(q)>200 THEN RAISE EXCEPTION 'Consulta inválida'; END IF;
 qn:=regexp_replace(q,'[^0-9]','','g');
 SELECT finalizado_en IS NOT NULL INTO ready FROM cln_import_private.archive_snapshot_status_v43 WHERE singleton;
 IF NOT ready THEN RETURN cln_admin_internal.consultar_rutas_historicas(p_ruta,p_busqueda,'',p_pagina)||jsonb_build_object('completo',false); END IF;
 WITH base AS (
  SELECT l.*,c.tipo cierre_tipo
  FROM cln_import_private.listado_rutas_v55 l
  LEFT JOIN LATERAL(SELECT x.tipo FROM cln_import_private.cierres_h_v78 x WHERE (x.hoja,x.fila,x.columna)=(l.ruta_original,l.fila,l.columna) ORDER BY x.fecha DESC,x.creado_en DESC,x.op_id DESC LIMIT 1)c ON true
  WHERE (coalesce(p_ruta,'')='' OR l.ruta=p_ruta)
  AND (cln_admin_internal.coincide_nombre_v42(concat_ws(' ',l.cliente,l.articulo,l.vendedor),q)
   OR (l.origen='excel_v43' AND q ~ '^[0-9+() -]+$' AND length(qn) IN (8,9,11)
    AND (EXISTS(SELECT 1 FROM cln_import_private.contactos_historicos_v53 x WHERE (x.hoja,x.fila,x.columna)=(l.ruta_original,l.fila,l.columna) AND (regexp_replace(coalesce(x.dui,''),'[^0-9]','','g')=qn OR regexp_replace(coalesce(x.telefono,''),'[^0-9]','','g')=qn))
     OR EXISTS(SELECT 1 FROM cln_import_private.dui_tarjetas_v46 x WHERE (x.hoja,x.fila,x.columna)=(l.ruta_original,l.fila,l.columna) AND regexp_replace(x.dui,'[^0-9]','','g')=qn))))
 ), page AS(SELECT * FROM base ORDER BY ruta,numero_ruta LIMIT 100 OFFSET p_pagina*100),
 balances AS (
  SELECT l.*,CASE WHEN l.estado='historica_activa' AND l.origen='excel_v43' AND l.cierre_tipo IS NULL THEN
   CASE WHEN a.saldo IS NOT NULL THEN a.saldo-coalesce(p.pagado,0)-cln_admin_internal.total_descuentos_h_v73(l.ruta_original,l.fila,l.columna)
    WHEN l.saldo_anotado ~ '^[0-9]{1,12}([.][0-9]{1,32})?$' THEN l.saldo_anotado::numeric END END saldo_actual
  FROM page l
  LEFT JOIN cln_import_private.aperturas_v44 a ON (a.hoja,a.fila,a.columna)=(l.ruta_original,l.fila,l.columna) AND l.origen='excel_v43'
  LEFT JOIN LATERAL(SELECT sum(c.monto) pagado FROM cln_import_private.cobros_v44 c WHERE (c.hoja,c.fila,c.columna)=(l.ruta_original,l.fila,l.columna))p ON a.saldo IS NOT NULL
 ), display AS (
  SELECT b.*,CASE WHEN cierre_tipo='cancelada' THEN 'cancelada'
   WHEN cierre_tipo IN ('depurada','devolucion','recogida') THEN 'archivo'
   WHEN estado='cancelada' THEN 'cancelada'
   WHEN estado<>'historica_activa' OR origen<>'excel_v43' THEN 'archivo'
   WHEN saldo_actual IS NULL OR saldo_actual<0 THEN 'revisar'
   WHEN saldo_actual=0 THEN 'liquidada' ELSE 'pendiente' END estado_cobro FROM balances b
 )
 SELECT (SELECT count(*) FROM base),
  (SELECT coalesce(jsonb_agg(jsonb_set(to_jsonb(display),'{estado}',to_jsonb(coalesce(cierre_tipo,estado)),true) ORDER BY ruta,numero_ruta),'[]'::jsonb) FROM display)
 INTO total,rows;
 SELECT coalesce(jsonb_agg(hoja ORDER BY hoja),'[]'::jsonb) INTO rutas
 FROM (SELECT hoja FROM cln_import_private.archive_snapshot_v43 UNION SELECT sheet FROM cln_import_private.route_card_index)x;
 RETURN jsonb_build_object('filas',rows,'rutas',rutas,'total',total,'hay_mas',total>(p_pagina+1)*100,'completo',true);
END $function$;

CREATE OR REPLACE FUNCTION public.cln_buscar_archivo_v56(p_ruta text,p_busqueda text,p_pagina integer)
RETURNS jsonb LANGUAGE sql SET search_path TO ''
AS $function$ SELECT cln_admin_internal.buscar_archivo_v56(p_ruta,p_busqueda,p_pagina) $function$;

REVOKE ALL ON FUNCTION cln_admin_internal.registrar_cierre_h_v80(text,integer,integer,text,date,text,numeric,numeric,numeric,numeric,text,text,uuid) FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION cln_admin_internal.registrar_cierre_h_v80(text,integer,integer,text,date,text,numeric,numeric,numeric,numeric,text,text,uuid) TO authenticated;
REVOKE ALL ON FUNCTION public.cln_registrar_cierre_h_v80(text,integer,integer,text,date,text,numeric,numeric,numeric,numeric,text,text,uuid) FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION public.cln_registrar_cierre_h_v80(text,integer,integer,text,date,text,numeric,numeric,numeric,numeric,text,text,uuid) TO authenticated;
REVOKE ALL ON FUNCTION cln_admin_internal.ajustes_historicos_planilla_v95(uuid,date,date) FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION cln_admin_internal.ajustes_historicos_planilla_v95(uuid,date,date) TO authenticated;
REVOKE ALL ON FUNCTION public.cln_planilla_detalle_v95(uuid,date,date,text,jsonb,integer) FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION public.cln_planilla_detalle_v95(uuid,date,date,text,jsonb,integer) TO authenticated;
REVOKE ALL ON FUNCTION public.cln_buscar_archivo_v56(text,text,integer) FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION public.cln_buscar_archivo_v56(text,text,integer) TO authenticated;
