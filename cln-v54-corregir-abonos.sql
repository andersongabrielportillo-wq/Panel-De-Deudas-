
CREATE TABLE cln_import_private.ediciones_cobros_v54(
 op_id uuid PRIMARY KEY, cobro_id uuid NOT NULL REFERENCES cln_import_private.cobros_v44(id),
 anterior jsonb NOT NULL,nuevo jsonb NOT NULL,solicitud jsonb NOT NULL,
 motivo text NOT NULL,actor uuid NOT NULL,creado_en timestamptz NOT NULL DEFAULT now()
);
ALTER TABLE cln_import_private.ediciones_cobros_v54 ENABLE ROW LEVEL SECURITY;
REVOKE ALL ON cln_import_private.ediciones_cobros_v54 FROM PUBLIC,anon,authenticated;
CREATE OR REPLACE FUNCTION cln_admin_internal.recalcular_cobros_v54(p_ruta text,p_fila integer,p_col integer)
RETURNS void LANGUAGE sql SET search_path='' AS $$
 WITH orden AS (
 SELECT c.id,a.saldo-sum(c.monto) OVER(ORDER BY c.fecha,c.creado_en,c.id ROWS UNBOUNDED PRECEDING) saldo
 FROM cln_import_private.cobros_v44 c JOIN cln_import_private.aperturas_v44 a USING(hoja,fila,columna)
 WHERE (c.hoja,c.fila,c.columna)=(p_ruta,p_fila,p_col)
 )
 UPDATE cln_import_private.cobros_v44 c SET saldo_resultante=o.saldo FROM orden o
 WHERE c.id=o.id AND c.saldo_resultante IS DISTINCT FROM o.saldo;
$$;
REVOKE ALL ON FUNCTION cln_admin_internal.recalcular_cobros_v54(text,integer,integer) FROM PUBLIC,anon,authenticated;
CREATE OR REPLACE FUNCTION cln_admin_internal.editar_cobro_v54(p_id uuid,p_op uuid,p_revision text,p_fecha date,p_monto numeric,p_cobrador uuid,p_motivo text)
RETURNS jsonb LANGUAGE plpgsql SECURITY DEFINER SET search_path='' AS $$
DECLARE u uuid:=cln_admin_internal.autorizar_tarjeta_v54(); c cln_import_private.cobros_v44%ROWTYPE; a cln_import_private.aperturas_v44%ROWTYPE; prev cln_import_private.ediciones_cobros_v54%ROWTYPE; w uuid; antes jsonb; solicitud jsonb; disponible numeric; hoy date:=(now() AT TIME ZONE 'America/El_Salvador')::date;
BEGIN
 IF p_id IS NULL OR p_op IS NULL OR p_revision IS NULL OR p_fecha IS NULL OR p_fecha>hoy OR p_monto IS NULL OR p_monto<=0 OR p_monto>999999999999.99 OR round(p_monto,2)<>p_monto OR p_cobrador IS NULL OR length(coalesce(trim(p_motivo),'')) NOT BETWEEN 3 AND 300 THEN RAISE EXCEPTION 'Datos de corrección inválidos'; END IF;
 solicitud:=jsonb_build_object('revision',p_revision,'fecha',p_fecha,'monto',p_monto,'cobrador',p_cobrador,'motivo',trim(p_motivo));
 PERFORM pg_advisory_xact_lock(hashtextextended(p_op::text,54));
 SELECT * INTO prev FROM cln_import_private.ediciones_cobros_v54 WHERE op_id=p_op;
 IF FOUND THEN
 IF (prev.cobro_id,prev.actor,prev.solicitud) IS DISTINCT FROM (p_id,u,solicitud) THEN RAISE EXCEPTION 'Operación repetida con otros datos';END IF;
 RETURN jsonb_build_object('guardado',true,'repetido',true);
 END IF;
 SELECT * INTO c FROM cln_import_private.cobros_v44 WHERE id=p_id;
 IF NOT FOUND THEN RAISE EXCEPTION 'Abono no encontrado';END IF;
 FOR w IN SELECT DISTINCT x FROM unnest(ARRAY[c.cobrador_persona_id,p_cobrador]) x ORDER BY x LOOP
 PERFORM pg_advisory_xact_lock(hashtextextended('cln-cobros-planilla-v35:'||w::text,0));
 END LOOP;
 SELECT * INTO a FROM cln_import_private.aperturas_v44 WHERE (hoja,fila,columna)=(c.hoja,c.fila,c.columna) FOR UPDATE;
 IF NOT FOUND THEN RAISE EXCEPTION 'Saldo de apertura no encontrado';END IF;
 SELECT * INTO c FROM cln_import_private.cobros_v44 WHERE id=p_id FOR UPDATE;
 IF NOT FOUND OR md5(to_jsonb(c)::text) IS DISTINCT FROM p_revision THEN RAISE EXCEPTION 'El abono cambió; vuelve a consultar';END IF;
 PERFORM cln_admin_internal.tarjeta_cobrable_v44(c.hoja,c.fila,c.columna);
 IF p_fecha<=a.corte THEN RAISE EXCEPTION 'Fecha anterior o igual al corte histórico';END IF;
 IF NOT EXISTS(SELECT 1 FROM public.cln_payroll_people WHERE id=p_cobrador AND estado_laboral='actual' AND cargo_actual='cobrador' AND tasa_comision=.10) THEN RAISE EXCEPTION 'Cobrador no autorizado';END IF;
 LOCK TABLE cln_admin_internal.route_settlements_v39 IN SHARE MODE;
 IF EXISTS(SELECT 1 FROM cln_admin_internal.route_settlements_v39 s WHERE s.anulado_en IS NULL AND s.ruta_key=upper(trim(c.hoja)) AND ((s.fecha,s.cobrador_id)=(c.fecha,c.cobrador_persona_id) OR (s.fecha,s.cobrador_id)=(p_fecha,p_cobrador))) THEN RAISE EXCEPTION 'Cobro incluido en liquidación: requiere conciliación';END IF;
 IF EXISTS(SELECT 1 FROM cln_admin_internal.payroll_detail_drafts d WHERE (d.persona_id=c.cobrador_persona_id AND c.fecha BETWEEN d.desde AND d.hasta) OR (d.persona_id=p_cobrador AND p_fecha BETWEEN d.desde AND d.hasta)) OR EXISTS(SELECT 1 FROM public.cln_payroll_periods d JOIN public.cln_payroll_templates t ON t.id=d.plantilla_id WHERE (t.persona_id=c.cobrador_persona_id AND c.fecha BETWEEN d.desde AND d.hasta) OR (t.persona_id=p_cobrador AND p_fecha BETWEEN d.desde AND d.hasta)) THEN RAISE EXCEPTION 'Cobro en período con planilla guardada: requiere conciliación';END IF;
 SELECT a.saldo-coalesce(sum(monto),0) INTO disponible FROM cln_import_private.cobros_v44 WHERE (hoja,fila,columna)=(c.hoja,c.fila,c.columna) AND id<>c.id;
 IF p_monto>disponible THEN RAISE EXCEPTION 'El abono supera el saldo disponible';END IF;
 antes:=to_jsonb(c);
 UPDATE cln_import_private.cobros_v44 SET fecha=p_fecha,monto=p_monto,cobrador_persona_id=p_cobrador WHERE id=c.id;
 PERFORM cln_admin_internal.recalcular_cobros_v54(c.hoja,c.fila,c.columna);
 SELECT * INTO c FROM cln_import_private.cobros_v44 WHERE id=p_id;
 INSERT INTO cln_import_private.ediciones_cobros_v54(op_id,cobro_id,anterior,nuevo,solicitud,motivo,actor) VALUES(p_op,p_id,antes,to_jsonb(c),solicitud,trim(p_motivo),u);
 RETURN jsonb_build_object('guardado',true);
END $$;
CREATE OR REPLACE FUNCTION public.cln_editar_cobro_v54(p_id uuid,p_op uuid,p_revision text,p_fecha date,p_monto numeric,p_cobrador uuid,p_motivo text)
RETURNS jsonb LANGUAGE sql SECURITY INVOKER SET search_path='' AS $$ SELECT cln_admin_internal.editar_cobro_v54(p_id,p_op,p_revision,p_fecha,p_monto,p_cobrador,p_motivo) $$;
REVOKE ALL ON FUNCTION cln_admin_internal.editar_cobro_v54(uuid,uuid,text,date,numeric,uuid,text) FROM PUBLIC,anon;
REVOKE ALL ON FUNCTION public.cln_editar_cobro_v54(uuid,uuid,text,date,numeric,uuid,text) FROM PUBLIC,anon;
GRANT EXECUTE ON FUNCTION cln_admin_internal.editar_cobro_v54(uuid,uuid,text,date,numeric,uuid,text) TO authenticated;
GRANT EXECUTE ON FUNCTION public.cln_editar_cobro_v54(uuid,uuid,text,date,numeric,uuid,text) TO authenticated;
CREATE OR REPLACE FUNCTION cln_admin_internal.cobrar_v44(p_ruta text, p_fila integer, p_col integer, p_op uuid, p_monto numeric, p_fecha date, p_cobrador uuid)
 RETURNS jsonb
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO ''
AS $function$
DECLARE u uuid; a cln_import_private.aperturas_v44%ROWTYPE; c cln_import_private.cobros_v44%ROWTYPE; disponible numeric; propuesta jsonb;
BEGIN
 u:=cln_admin_internal.autorizar_tarjeta_v54();
 PERFORM cln_admin_internal.tarjeta_cobrable_v44(p_ruta,p_fila,p_col);
 IF p_op IS NULL OR p_monto IS NULL OR p_monto<=0 OR p_monto>999999999999.99 OR p_monto<>round(p_monto,2) OR p_fecha IS NULL OR p_fecha>(now() AT TIME ZONE 'America/El_Salvador')::date OR p_cobrador IS NULL THEN RAISE EXCEPTION 'Cobro inválido';END IF;
 PERFORM pg_advisory_xact_lock(hashtextextended(p_op::text,44));
 SELECT * INTO c FROM cln_import_private.cobros_v44 WHERE op_id=p_op;
 IF FOUND THEN
 IF (c.hoja,c.fila,c.columna,c.fecha,c.monto,c.cobrador_persona_id,c.actor) IS DISTINCT FROM (p_ruta,p_fila,p_col,p_fecha,p_monto,p_cobrador,u) THEN RAISE EXCEPTION 'Operación utilizada con otros datos';END IF;
 ELSE
 PERFORM pg_advisory_xact_lock(hashtextextended('cln-cobros-planilla-v35:'||p_cobrador::text,0));
 SELECT * INTO a FROM cln_import_private.aperturas_v44 WHERE (hoja,fila,columna)=(p_ruta,p_fila,p_col) FOR UPDATE;
 IF NOT FOUND THEN
  PERFORM pg_advisory_xact_lock(hashtextextended('cln-apertura-v44:'||p_ruta||':'||p_fila||':'||p_col,0));
  SELECT * INTO a FROM cln_import_private.aperturas_v44 WHERE (hoja,fila,columna)=(p_ruta,p_fila,p_col) FOR UPDATE;
  IF NOT FOUND THEN
   propuesta:=cln_admin_internal.apertura_propuesta_v54(cln_admin_internal.tarjeta_cobrable_v44(p_ruta,p_fila,p_col));
   IF propuesta IS NULL THEN RAISE EXCEPTION 'Saldo histórico requiere verificación antes de cobrar';END IF;
   INSERT INTO cln_import_private.aperturas_v44(hoja,fila,columna,saldo,corte,referencia,actor)
   VALUES(p_ruta,p_fila,p_col,(propuesta->>'saldo')::numeric,(propuesta->>'corte')::date,'Apertura automática al guardar primer abono; último saldo histórico conciliado v54',u) RETURNING * INTO a;
  END IF;
 END IF;
 IF p_fecha<=a.corte THEN RAISE EXCEPTION 'Cobro debe ser posterior al corte';END IF;
 IF NOT EXISTS(SELECT 1 FROM public.cln_payroll_people WHERE id=p_cobrador AND estado_laboral='actual' AND cargo_actual='cobrador' AND tasa_comision=.10) THEN RAISE EXCEPTION 'Cobrador no autorizado';END IF;
 SELECT a.saldo-coalesce(sum(monto),0) INTO disponible FROM cln_import_private.cobros_v44 WHERE (hoja,fila,columna)=(p_ruta,p_fila,p_col);
 IF p_monto>disponible THEN RAISE EXCEPTION 'Cobro supera saldo pendiente';END IF;
 INSERT INTO cln_import_private.cobros_v44(op_id,hoja,fila,columna,fecha,monto,cobrador_persona_id,saldo_resultante,actor) VALUES(p_op,p_ruta,p_fila,p_col,p_fecha,p_monto,p_cobrador,disponible-p_monto,u) RETURNING * INTO c;
 PERFORM cln_admin_internal.recalcular_cobros_v54(p_ruta,p_fila,p_col);
 SELECT * INTO c FROM cln_import_private.cobros_v44 WHERE id=c.id;
 END IF;
 RETURN jsonb_build_object('registrado',true,'id',c.id,'monto',c.monto,'comision',c.comision,'saldo_despues_del_registro',c.saldo_resultante);
END $function$
;
CREATE OR REPLACE FUNCTION cln_admin_internal.detalle_cobros_v44(p_ruta text, p_fila integer, p_col integer, p_pagina integer)
 RETURNS jsonb
 LANGUAGE plpgsql
 STABLE SECURITY DEFINER
 SET search_path TO ''
AS $function$
DECLARE d jsonb; a cln_import_private.aperturas_v44%ROWTYPE; filas jsonb; cobradores jsonb; n bigint; saldo numeric; propuesta jsonb;
BEGIN
 PERFORM cln_admin_internal.autorizar_tarjeta_v54();
 d:=cln_admin_internal.tarjeta_cobrable_v44(p_ruta,p_fila,p_col);
 IF p_pagina IS NULL OR p_pagina NOT BETWEEN 0 AND 1000 THEN RAISE EXCEPTION 'Página inválida';END IF;
 SELECT * INTO a FROM cln_import_private.aperturas_v44 WHERE (hoja,fila,columna)=(p_ruta,p_fila,p_col);
 SELECT count(*),a.saldo-coalesce(sum(monto),0) INTO n,saldo FROM cln_import_private.cobros_v44 WHERE (hoja,fila,columna)=(p_ruta,p_fila,p_col);
 SELECT coalesce(jsonb_agg(to_jsonb(x) ORDER BY x.fecha DESC,x.creado_en DESC,x.id DESC),'[]'::jsonb) INTO filas FROM (SELECT c.id,c.fecha,c.monto,c.comision,c.saldo_resultante,c.creado_en,c.cobrador_persona_id,md5(to_jsonb(c)::text) revision,coalesce(w.nombre_operativo,w.nombre) cobrador FROM cln_import_private.cobros_v44 c JOIN public.cln_payroll_people w ON w.id=c.cobrador_persona_id WHERE (c.hoja,c.fila,c.columna)=(p_ruta,p_fila,p_col) ORDER BY c.fecha DESC,c.creado_en DESC,c.id DESC LIMIT 50 OFFSET p_pagina*50) x;
 SELECT coalesce(jsonb_agg(jsonb_build_object('id',id,'nombre',coalesce(nombre_operativo,nombre)) ORDER BY nombre),'[]'::jsonb) INTO cobradores FROM public.cln_payroll_people WHERE estado_laboral='actual' AND cargo_actual='cobrador' AND tasa_comision=.10;
 IF a.corte IS NULL THEN propuesta:=cln_admin_internal.apertura_propuesta_v54(d);END IF;
 RETURN jsonb_build_object('apertura_automatica',propuesta IS NOT NULL,'estado',CASE WHEN a.corte IS NULL AND propuesta IS NULL THEN 'pendiente_confirmacion' WHEN saldo=0 THEN 'liquidada' ELSE 'activa' END,'saldo_historico',d->>'saldo','valor_original',d->>'valor','ultimo_pago_historico',cln_admin_internal.ultimo_pago_v44(d),'saldo_confirmado',a.saldo,'fecha_corte',coalesce(a.corte,(propuesta->>'corte')::date),'saldo_operativo',coalesce(saldo,(propuesta->>'saldo')::numeric),'filas',filas,'hay_mas',n>(p_pagina+1)*50,'cobradores',cobradores,'hoy',(now() AT TIME ZONE 'America/El_Salvador')::date);
END $function$
;
