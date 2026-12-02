
-- Daily historical card entry. The original archive is not rewritten.
CREATE OR REPLACE FUNCTION cln_admin_internal.autorizar_tarjeta_v54()
RETURNS uuid LANGUAGE plpgsql STABLE SET search_path='' AS $$
DECLARE u uuid:=auth.uid();
BEGIN
 IF u IS NULL OR NOT EXISTS(SELECT 1 FROM public.inv_members WHERE user_id=u AND rol IN ('admin','secretaria'))
 OR NOT EXISTS(SELECT 1 FROM auth.sessions WHERE user_id=u AND id::text=auth.jwt()->>'session_id' AND (not_after IS NULL OR not_after>now())) THEN
 RAISE EXCEPTION 'No autorizado o sesión no activa' USING ERRCODE='42501';END IF;
 RETURN u;
END $$;
REVOKE ALL ON FUNCTION cln_admin_internal.autorizar_tarjeta_v54() FROM PUBLIC,anon,authenticated;
CREATE OR REPLACE FUNCTION cln_admin_internal.apertura_propuesta_v54(d jsonb)
RETURNS jsonb LANGUAGE plpgsql STABLE SET search_path='' AS $$
DECLARE h jsonb; saldo numeric; corte date;
BEGIN
 IF coalesce(d->>'saldo','') !~ '^[0-9]{1,12}([.][0-9]{1,12})?$' OR coalesce(d->>'valor','') !~ '^[0-9]{1,12}([.][0-9]{1,12})?$' THEN RETURN NULL; END IF;
 saldo:=(d->>'saldo')::numeric;
 IF saldo<=0 OR saldo<>round(saldo,2) OR saldo>(d->>'valor')::numeric THEN RETURN NULL;END IF;
 SELECT value INTO h FROM jsonb_array_elements(d->'historial') WITH ORDINALITY z(value,i)
 WHERE nullif(trim(coalesce(value->>'abono','')),'') IS NOT NULL OR nullif(trim(coalesce(value->>'fecha','')),'') IS NOT NULL
 ORDER BY i DESC LIMIT 1;
 IF coalesce(h->>'resta','') !~ '^[0-9]{1,12}([.][0-9]{1,12})?$' OR coalesce(h->>'fecha','') !~ '^[0-9]{5}([.]0+)?$' THEN RETURN NULL; END IF;
 corte:=date '1899-12-30'+(h->>'fecha')::numeric::integer;
 IF (h->>'resta')::numeric<>saldo OR corte IS DISTINCT FROM cln_admin_internal.ultimo_pago_v44(d) OR corte>=(now() AT TIME ZONE 'America/El_Salvador')::date OR corte<date '2000-01-01' THEN RETURN NULL;END IF;
 RETURN jsonb_build_object('saldo',saldo,'corte',corte);
END $$;
REVOKE ALL ON FUNCTION cln_admin_internal.apertura_propuesta_v54(jsonb) FROM PUBLIC,anon,authenticated;
CREATE OR REPLACE FUNCTION cln_admin_internal.abrir_v44(p_ruta text, p_fila integer, p_col integer, p_saldo numeric, p_corte date, p_referencia text)
 RETURNS jsonb
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO ''
AS $function$
DECLARE u uuid; d jsonb; a cln_import_private.aperturas_v44%ROWTYPE; ultimo date; hoy date:=(now() AT TIME ZONE 'America/El_Salvador')::date;
BEGIN
 u:=cln_admin_internal.autorizar_tarjeta_v54();
 d:=cln_admin_internal.tarjeta_cobrable_v44(p_ruta,p_fila,p_col);
 ultimo:=cln_admin_internal.ultimo_pago_v44(d);
 IF p_saldo IS NULL OR p_saldo<0 OR p_saldo>999999999999.99 OR p_saldo<>round(p_saldo,2) OR p_corte IS NULL OR p_corte>hoy OR p_corte<date '2000-01-01' OR (ultimo IS NOT NULL AND p_corte<ultimo) OR coalesce(length(trim(p_referencia)),0) NOT BETWEEN 5 AND 500 THEN RAISE EXCEPTION 'Saldo, fecha de corte o referencia inválidos';END IF;
 IF d->>'valor' ~ '^[0-9]{1,12}(\.[0-9]{1,2})?$' AND (d->>'valor')::numeric>0 AND p_saldo>(d->>'valor')::numeric THEN RAISE EXCEPTION 'Saldo supera valor original';END IF;
 PERFORM pg_advisory_xact_lock(hashtextextended('cln-apertura-v44:'||p_ruta||':'||p_fila||':'||p_col,0));
 SELECT * INTO a FROM cln_import_private.aperturas_v44 WHERE (hoja,fila,columna)=(p_ruta,p_fila,p_col);
 IF FOUND THEN
 IF (a.saldo,a.corte,a.referencia,a.actor) IS DISTINCT FROM (p_saldo,p_corte,trim(p_referencia),u) THEN RAISE EXCEPTION 'Saldo ya confirmado; no se permite sobrescribir';END IF;
 ELSE
 INSERT INTO cln_import_private.aperturas_v44(hoja,fila,columna,saldo,corte,referencia,actor) VALUES(p_ruta,p_fila,p_col,p_saldo,p_corte,trim(p_referencia),u);
 END IF;
 RETURN jsonb_build_object('confirmado',true);
END $function$
;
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
 SELECT coalesce(jsonb_agg(to_jsonb(x) ORDER BY x.creado_en DESC,x.id),'[]'::jsonb) INTO filas FROM (SELECT c.id,c.fecha,c.monto,c.comision,c.saldo_resultante,c.creado_en,coalesce(w.nombre_operativo,w.nombre) cobrador FROM cln_import_private.cobros_v44 c JOIN public.cln_payroll_people w ON w.id=c.cobrador_persona_id WHERE (c.hoja,c.fila,c.columna)=(p_ruta,p_fila,p_col) ORDER BY c.creado_en DESC,c.id LIMIT 50 OFFSET p_pagina*50) x;
 SELECT coalesce(jsonb_agg(jsonb_build_object('id',id,'nombre',coalesce(nombre_operativo,nombre)) ORDER BY nombre),'[]'::jsonb) INTO cobradores FROM public.cln_payroll_people WHERE estado_laboral='actual' AND cargo_actual='cobrador' AND tasa_comision=.10;
 IF a.corte IS NULL THEN propuesta:=cln_admin_internal.apertura_propuesta_v54(d);END IF;
 RETURN jsonb_build_object('apertura_automatica',propuesta IS NOT NULL,'estado',CASE WHEN a.corte IS NULL AND propuesta IS NULL THEN 'pendiente_confirmacion' WHEN saldo=0 THEN 'liquidada' ELSE 'activa' END,'saldo_historico',d->>'saldo','valor_original',d->>'valor','ultimo_pago_historico',cln_admin_internal.ultimo_pago_v44(d),'saldo_confirmado',a.saldo,'fecha_corte',coalesce(a.corte,(propuesta->>'corte')::date),'saldo_operativo',coalesce(saldo,(propuesta->>'saldo')::numeric),'filas',filas,'hay_mas',n>(p_pagina+1)*50,'cobradores',cobradores,'hoy',(now() AT TIME ZONE 'America/El_Salvador')::date);
END $function$
;
