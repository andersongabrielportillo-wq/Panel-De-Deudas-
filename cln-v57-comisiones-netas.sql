
-- Preserve previously paid commissions; correct only pending December credit sales.
CREATE TABLE cln_admin_internal.comision_correcciones_v57(
 contrato_id uuid PRIMARY KEY REFERENCES public.inv_contratos(id),
 anterior numeric NOT NULL,nuevo numeric NOT NULL,prima numeric NOT NULL,
 detalle_anterior jsonb NOT NULL,creado_en timestamptz NOT NULL DEFAULT clock_timestamp()
);
ALTER TABLE cln_admin_internal.comision_correcciones_v57 ENABLE ROW LEVEL SECURITY;
REVOKE ALL ON cln_admin_internal.comision_correcciones_v57 FROM PUBLIC,anon,authenticated;
LOCK TABLE public.inv_contratos,public.inv_contrato_detalles,public.inv_contrato_primas,public.inv_ventas IN SHARE ROW EXCLUSIVE MODE;
DO $$
DECLARE n integer; total_anterior numeric; total_nuevo numeric; bad integer;
BEGIN
 SELECT count(*),sum(c.comision_total),sum(CASE WHEN pp.solo_prima THEN 0 ELSE round((v.total-pr.monto)*.09,2)+coalesce(b.bono,0)+pp.bono END),
 count(*) FILTER(WHERE pp.contrato_id IS NULL OR pr.monto>v.total OR pr.monto<0 OR (SELECT sum(d.cantidad*d.precio_credito_unitario) FROM public.inv_contrato_detalles d WHERE d.contrato_id=c.id) IS DISTINCT FROM v.total OR coalesce((SELECT sum(d.comision_linea) FROM public.inv_contrato_detalles d WHERE d.contrato_id=c.id),0)+coalesce(pp.bono,0)<>c.comision_total OR EXISTS(SELECT 1 FROM cln_admin_internal.commission_payments cp WHERE cp.contrato_id=c.id))
 INTO n,total_anterior,total_nuevo,bad
 FROM public.inv_contratos c JOIN public.inv_ventas v ON v.id=c.venta_id JOIN public.inv_contrato_primas pr ON pr.contrato_id=c.id
 LEFT JOIN cln_admin_internal.contract_productivity_v39 pp ON pp.contrato_id=c.id LEFT JOIN cln_admin_internal.contract_battery_bonus_v39 b ON b.contrato_id=c.id
 WHERE c.fecha>=date '2026-12-01' AND c.estado='confirmado' AND c.modalidad='credito' AND c.comision_estado='pendiente' AND v.estado='registrada' AND v.anulada_en IS NULL;
 IF n<>18 OR total_anterior<>360.30 OR total_nuevo<>342.30 OR bad<>0 THEN RAISE EXCEPTION 'El lote cambió; verificar antes de corregir';END IF;
END $$;
INSERT INTO cln_admin_internal.comision_correcciones_v57(contrato_id,anterior,nuevo,prima,detalle_anterior)
SELECT c.id,c.comision_total,CASE WHEN pp.solo_prima THEN 0 ELSE round((v.total-pr.monto)*.09,2)+coalesce(b.bono,0)+pp.bono END,pr.monto,
 (SELECT jsonb_agg(jsonb_build_object('id',d.id,'comision',d.comision_linea) ORDER BY d.id) FROM public.inv_contrato_detalles d WHERE d.contrato_id=c.id)
FROM public.inv_contratos c JOIN public.inv_ventas v ON v.id=c.venta_id JOIN public.inv_contrato_primas pr ON pr.contrato_id=c.id
JOIN cln_admin_internal.contract_productivity_v39 pp ON pp.contrato_id=c.id LEFT JOIN cln_admin_internal.contract_battery_bonus_v39 b ON b.contrato_id=c.id
WHERE c.fecha>=date '2026-12-01' AND c.estado='confirmado' AND c.modalidad='credito' AND c.comision_estado='pendiente' AND v.estado='registrada' AND v.anulada_en IS NULL;
WITH base AS (
 SELECT d.id,d.contrato_id,a.prima,pp.solo_prima,
 sum(d.cantidad*d.precio_credito_unitario) OVER(PARTITION BY d.contrato_id ORDER BY d.id ROWS UNBOUNDED PRECEDING) acumulado,
 d.cantidad*d.precio_credito_unitario importe,
 cln_admin_internal.bono_bateria_v39(i.nombre_original,d.cantidad) bateria
 FROM public.inv_contrato_detalles d JOIN cln_admin_internal.comision_correcciones_v57 a ON a.contrato_id=d.contrato_id
 JOIN cln_admin_internal.contract_productivity_v39 pp ON pp.contrato_id=d.contrato_id
 JOIN public.inv_items i ON i.id=d.item_id
)
UPDATE public.inv_contrato_detalles d SET comision_linea=CASE WHEN b.solo_prima THEN 0 ELSE round(greatest(b.acumulado-b.prima,0)*.09,2)-round(greatest(b.acumulado-b.importe-b.prima,0)*.09,2)+b.bateria END FROM base b WHERE b.id=d.id;
UPDATE public.inv_contratos c SET comision_total=a.nuevo,actualizado_en=clock_timestamp() FROM cln_admin_internal.comision_correcciones_v57 a WHERE c.id=a.contrato_id;
DO $$BEGIN
 IF EXISTS(SELECT 1 FROM cln_admin_internal.comision_correcciones_v57 a JOIN public.inv_contratos c ON c.id=a.contrato_id JOIN cln_admin_internal.contract_productivity_v39 pp ON pp.contrato_id=c.id WHERE c.comision_total<>a.nuevo OR (SELECT sum(d.comision_linea) FROM public.inv_contrato_detalles d WHERE d.contrato_id=c.id)+pp.bono<>a.nuevo) THEN RAISE EXCEPTION 'Descuadre de líneas de comisión';END IF;
END $$;
CREATE OR REPLACE FUNCTION public.inv_crear_contrato_borrador(p_numero text, p_cliente_id uuid, p_vendedor_id uuid, p_fecha date, p_modalidad text, p_frecuencia text, p_plan text, p_cuota numeric, p_saldo_inicial numeric, p_fecha_plan date, p_ruta text, p_dia_cobro text, p_receptor_alterno text, p_comision numeric, p_prima numeric, p_prima_recibida boolean, p_detalles jsonb, p_observaciones text DEFAULT NULL::text)
 RETURNS uuid
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO ''
AS $function$
DECLARE v_id uuid;v_line jsonb;v_item uuid;v_cantidad int;v_precio numeric;v_comision numeric;
 v_total numeric:=0; v_rate numeric; v_line_commission numeric; v_accum_commission numeric:=0; v_bonus_accum numeric:=0;
BEGIN
 IF auth.uid() IS NULL OR NOT EXISTS(
 SELECT 1 FROM public.inv_members WHERE user_id=auth.uid() AND rol IN ('admin','secretaria')
 ) THEN RAISE EXCEPTION 'No autorizado'; END IF;
 IF length(pg_catalog.btrim(coalesce(p_numero,''))) NOT BETWEEN 1 AND 80
 OR p_cliente_id IS NULL OR p_vendedor_id IS NULL OR p_fecha IS NULL
 THEN RAISE EXCEPTION 'Datos principales incompletos'; END IF;
 IF NOT EXISTS(SELECT 1 FROM public.inv_clientes WHERE id=p_cliente_id)
 OR NOT EXISTS(SELECT 1 FROM public.inv_vendedores_manual vm
   JOIN public.inv_vendedores v ON v.id=vm.id
   WHERE vm.id=p_vendedor_id AND vm.activo=true AND v.activo=true)
 THEN RAISE EXCEPTION 'Cliente o vendedor inválido'; END IF;
 SELECT tasa_comision INTO v_rate FROM public.cln_payroll_people WHERE vendedor_id=p_vendedor_id AND estado_laboral='actual' AND cargo_actual='vendedor';
 IF NOT FOUND THEN RAISE EXCEPTION 'Vendedor no incluido en la plantilla actual'; END IF;
 IF p_modalidad NOT IN ('credito','contado') OR p_modalidad IS NULL
 OR p_plan NOT IN ('normal','3_pagos','6_pagos') OR p_plan IS NULL
 OR (p_frecuencia IS NOT NULL AND p_frecuencia NOT IN ('semanal','quincenal','mensual'))
 THEN RAISE EXCEPTION 'Modalidad o plan inválido'; END IF;
 IF p_comision IS NULL OR p_comision<0 OR p_prima IS NULL OR p_prima<0
 OR p_comision>999999999999.99 OR p_prima>999999999999.99
 OR p_comision<>pg_catalog.round(p_comision,2) OR p_prima<>pg_catalog.round(p_prima,2)
 OR p_prima_recibida IS NULL
 THEN RAISE EXCEPTION 'Comisión o prima inválida'; END IF;
 IF (p_cuota IS NOT NULL AND (p_cuota<0 OR p_cuota>999999999999.99 OR p_cuota<>pg_catalog.round(p_cuota,2)))
 OR (p_saldo_inicial IS NOT NULL AND (p_saldo_inicial<0 OR p_saldo_inicial>999999999999.99 OR p_saldo_inicial<>pg_catalog.round(p_saldo_inicial,2)))
 THEN RAISE EXCEPTION 'Cuota o saldo inicial inválido'; END IF;
 IF p_detalles IS NULL OR pg_catalog.jsonb_typeof(p_detalles)<>'array'
 OR pg_catalog.jsonb_array_length(p_detalles) NOT BETWEEN 1 AND 100
 THEN RAISE EXCEPTION 'Agrega entre 1 y 100 líneas'; END IF;
 INSERT INTO public.inv_contratos(numero,cliente_id,vendedor_id,fecha,modalidad,frecuencia,plan,cuota,saldo_inicial,
 fecha_plan,ruta,dia_cobro,receptor_alterno,comision_total,observaciones)
 VALUES(pg_catalog.btrim(p_numero),p_cliente_id,p_vendedor_id,p_fecha,p_modalidad,p_frecuencia,p_plan,p_cuota,p_saldo_inicial,
 p_fecha_plan,p_ruta,p_dia_cobro,p_receptor_alterno,p_comision,p_observaciones) RETURNING id INTO v_id;
 FOR v_line IN SELECT value FROM pg_catalog.jsonb_array_elements(p_detalles) LOOP
   IF pg_catalog.jsonb_typeof(v_line)<>'object' THEN RAISE EXCEPTION 'Línea inválida'; END IF;
   IF pg_catalog.jsonb_typeof(v_line->'item_id')<>'string'
      OR (v_line->>'item_id') !~* '^[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}$'
   THEN RAISE EXCEPTION 'Identificador de artículo inválido'; END IF;
   IF pg_catalog.jsonb_typeof(v_line->'cantidad')<>'number'
      OR (v_line->>'cantidad') !~ '^[1-9][0-9]*$'
      OR length(v_line->>'cantidad')>9
   THEN RAISE EXCEPTION 'Cantidad debe ser un entero positivo'; END IF;
   IF pg_catalog.jsonb_typeof(v_line->'precio_credito_unitario')<>'number'
      OR (v_line ? 'comision_linea' AND pg_catalog.jsonb_typeof(v_line->'comision_linea')<>'number')
      OR (v_line->>'precio_credito_unitario') !~ '^[0-9]+([.][0-9]+)?$'
      OR (v_line ? 'comision_linea' AND (v_line->>'comision_linea') !~ '^[0-9]+([.][0-9]+)?$')
   THEN RAISE EXCEPTION 'Importes de artículo inválidos'; END IF;
   v_item:=(v_line->>'item_id')::uuid;
   v_cantidad:=(v_line->>'cantidad')::integer;
   v_precio:=(v_line->>'precio_credito_unitario')::numeric;
   v_comision:=coalesce((v_line->>'comision_linea')::numeric,0);
   IF v_item IS NULL OR NOT EXISTS(SELECT 1 FROM public.inv_items WHERE id=v_item AND estado='activo')
   OR v_cantidad IS NULL OR v_cantidad<=0 OR v_precio IS NULL OR v_precio<0
   OR v_comision<0 OR v_precio>999999999999.99 OR v_comision>999999999999.99
   OR v_precio<>pg_catalog.round(v_precio,2) OR v_comision<>pg_catalog.round(v_comision,2)
   THEN RAISE EXCEPTION 'Artículo, cantidad o importe inválido'; END IF;
   v_total:=v_total+v_cantidad*v_precio;
   v_bonus_accum:=v_bonus_accum+cln_admin_internal.bono_bateria_v39((SELECT nombre_original FROM public.inv_items WHERE id=v_item),v_cantidad); v_line_commission:=round((CASE WHEN p_fecha>=date '2026-12-01' THEN greatest(v_total-p_prima,0) ELSE v_total END)*v_rate,2)+v_bonus_accum-v_accum_commission;
   v_accum_commission:=v_accum_commission+v_line_commission;
   IF v_total>999999999999.99 THEN
     RAISE EXCEPTION 'El total del contrato supera el límite permitido'; END IF;
   INSERT INTO public.inv_contrato_detalles(contrato_id,item_id,cantidad,precio_credito_unitario,comision_linea)
   VALUES(v_id,v_item,v_cantidad,v_precio,v_line_commission);
 END LOOP;
 UPDATE public.inv_contratos SET comision_total=v_accum_commission WHERE id=v_id; IF v_bonus_accum>0 THEN INSERT INTO cln_admin_internal.contract_battery_bonus_v39(contrato_id,unidades,bono) VALUES(v_id,(v_bonus_accum/3)::integer,v_bonus_accum); END IF;
 IF p_prima>v_total THEN RAISE EXCEPTION 'La prima supera el valor del contrato'; END IF;
 IF p_saldo_inicial IS NOT NULL AND p_saldo_inicial<>v_total-p_prima THEN
   RAISE EXCEPTION 'El saldo inicial no coincide con el total menos la prima'; END IF;
 INSERT INTO public.inv_contrato_primas(contrato_id,monto,estado,fecha_recibida,registrado_por)
 VALUES(v_id,p_prima,CASE WHEN p_prima_recibida THEN 'recibida' ELSE 'pendiente' END,
 CASE WHEN p_prima_recibida THEN now() ELSE NULL END,auth.uid());
 INSERT INTO public.inv_prima_eventos(prima_id,estado_anterior,estado_nuevo,usuario,observaciones)
 SELECT id,NULL,estado,auth.uid(),'Registro inicial de prima'
 FROM public.inv_contrato_primas WHERE contrato_id=v_id;
 RETURN v_id;
END $function$
;
