
-- Keep the original workbook identity immutable; current collection route/order are independent.
CREATE TABLE cln_import_private.posiciones_v55(
 hoja text NOT NULL,fila integer NOT NULL,columna integer NOT NULL,
 ruta text NOT NULL,posicion integer NOT NULL CHECK(posicion>0),
 PRIMARY KEY(hoja,fila,columna),
 FOREIGN KEY(hoja,fila,columna) REFERENCES cln_import_private.archive_snapshot_v43(hoja,fila,columna)
);
ALTER TABLE cln_import_private.posiciones_v55 ENABLE ROW LEVEL SECURITY;
REVOKE ALL ON cln_import_private.posiciones_v55 FROM PUBLIC,anon,authenticated;
CREATE TABLE cln_import_private.movimientos_tarjetas_v55(
 op_id uuid PRIMARY KEY,hoja text NOT NULL,fila integer NOT NULL,columna integer NOT NULL,
 desde_ruta text NOT NULL,desde_posicion integer NOT NULL,hacia_ruta text NOT NULL,hacia_posicion integer NOT NULL,
 actor uuid NOT NULL,creado_en timestamptz NOT NULL DEFAULT now()
);
ALTER TABLE cln_import_private.movimientos_tarjetas_v55 ENABLE ROW LEVEL SECURITY;
REVOKE ALL ON cln_import_private.movimientos_tarjetas_v55 FROM PUBLIC,anon,authenticated;
CREATE VIEW cln_import_private.listado_rutas_v55 WITH(security_invoker=true) AS
WITH b AS (
 SELECT coalesce(p.ruta,l.ruta) ruta,l.ruta ruta_original,l.fila,l.columna,l.cliente,l.articulo,l.vendedor,l.valor_original,l.saldo_anotado,l.estado,l.origen,l.orden_excel,
 coalesce(p.posicion,l.numero_ruta) posicion
 FROM cln_import_private.listado_rutas_v53 l LEFT JOIN cln_import_private.posiciones_v55 p
 ON l.origen='excel_v43' AND l.estado='historica_activa' AND (p.hoja,p.fila,p.columna)=(l.ruta,l.fila,l.columna)
)
SELECT b.*,row_number() OVER(PARTITION BY ruta ORDER BY (estado<>'historica_activa'),(origen<>'excel_v43'),posicion,fila,columna,ruta_original)::integer numero_ruta,
 count(*) OVER(PARTITION BY ruta)::integer total_ruta,
 count(*) FILTER(WHERE estado='historica_activa') OVER(PARTITION BY ruta)::integer total_activas
FROM b;
REVOKE ALL ON cln_import_private.listado_rutas_v55 FROM PUBLIC,anon,authenticated;
CREATE OR REPLACE FUNCTION cln_admin_internal.mover_tarjeta_v55(p_hoja text,p_fila integer,p_columna integer,p_desde text,p_posicion_actual integer,p_destino text,p_posicion integer,p_op uuid)
RETURNS jsonb LANGUAGE plpgsql SECURITY DEFINER SET search_path='' AS $$
DECLARE u uuid:=cln_admin_internal.autorizar_tarjeta_v54(); t record; n integer; previo cln_import_private.movimientos_tarjetas_v55%ROWTYPE;
BEGIN
 IF p_op IS NULL OR p_destino IS NULL OR p_destino NOT IN ('ANEXO DE MORA','MORA DOMINGO','COMERCIAL','APOPA 2','NEJAPA','LAS DELICIAS','AYUTUXTE','AGUILARES','S.SALVADOR','SAN MARTIN','SOYAPANGO','QUEZALTE','SANTO TOMAS','HUIZUCAR') OR p_posicion IS NULL OR p_posicion<1 OR p_posicion_actual IS NULL OR p_desde IS NULL THEN RAISE EXCEPTION 'Ruta o posición inválida'; END IF;
 PERFORM pg_advisory_xact_lock(hashtextextended('cln-orden-rutas-v55',0));
 SELECT * INTO previo FROM cln_import_private.movimientos_tarjetas_v55 WHERE op_id=p_op;
 IF FOUND THEN
 IF (previo.hoja,previo.fila,previo.columna,previo.desde_ruta,previo.desde_posicion,previo.hacia_ruta,previo.hacia_posicion,previo.actor) IS DISTINCT FROM (p_hoja,p_fila,p_columna,p_desde,p_posicion_actual,p_destino,p_posicion,u) THEN RAISE EXCEPTION 'Operación repetida con otros datos';END IF;
 RETURN jsonb_build_object('guardado',true,'repetido',true);
 END IF;
 SELECT * INTO t FROM cln_import_private.listado_rutas_v55 WHERE (ruta_original,fila,columna)=(p_hoja,p_fila,p_columna) AND estado='historica_activa' AND origen='excel_v43';
 IF NOT FOUND OR (t.ruta,t.numero_ruta) IS DISTINCT FROM (p_desde,p_posicion_actual) THEN RAISE EXCEPTION 'El orden cambió; vuelve a consultar';END IF;
 SELECT count(*) INTO n FROM cln_import_private.listado_rutas_v55 WHERE ruta=p_destino AND estado='historica_activa' AND origen='excel_v43' AND (ruta_original,fila,columna)<>(p_hoja,p_fila,p_columna);
 IF p_posicion>n+1 THEN RAISE EXCEPTION 'Posición supera el tamaño de la ruta';END IF;
 WITH filas AS (
 SELECT ruta_original hoja,fila,columna,ruta,row_number() OVER(PARTITION BY ruta ORDER BY numero_ruta)::integer pos
 FROM cln_import_private.listado_rutas_v55 WHERE ruta IN (p_desde,p_destino) AND estado='historica_activa' AND origen='excel_v43' AND (ruta_original,fila,columna)<>(p_hoja,p_fila,p_columna)
 ), nuevo AS (
 SELECT hoja,fila,columna,ruta,pos+CASE WHEN ruta=p_destino AND pos>=p_posicion THEN 1 ELSE 0 END posicion FROM filas
 UNION ALL SELECT p_hoja,p_fila,p_columna,p_destino,p_posicion
 )
 INSERT INTO cln_import_private.posiciones_v55(hoja,fila,columna,ruta,posicion) SELECT hoja,fila,columna,ruta,posicion FROM nuevo
 ON CONFLICT(hoja,fila,columna) DO UPDATE SET ruta=excluded.ruta,posicion=excluded.posicion;
 INSERT INTO cln_import_private.movimientos_tarjetas_v55(op_id,hoja,fila,columna,desde_ruta,desde_posicion,hacia_ruta,hacia_posicion,actor)
 VALUES(p_op,p_hoja,p_fila,p_columna,p_desde,p_posicion_actual,p_destino,p_posicion,u);
 RETURN jsonb_build_object('guardado',true);
END $$;
CREATE OR REPLACE FUNCTION cln_admin_internal.vecino_tarjeta_v55(p_hoja text,p_fila integer,p_columna integer,p_origen text,p_direccion integer)
RETURNS jsonb LANGUAGE plpgsql STABLE SECURITY DEFINER SET search_path='' AS $$
DECLARE t record; resultado jsonb;
BEGIN
 PERFORM cln_admin_internal.autorizar_tarjeta_v54();
 IF p_direccion IS NULL OR p_direccion NOT IN (-1,1) OR p_origen NOT IN ('excel_v43','excel_anterior') THEN RAISE EXCEPTION 'Consulta inválida';END IF;
 SELECT * INTO t FROM cln_import_private.listado_rutas_v55 WHERE (ruta_original,fila,columna,origen)=(p_hoja,p_fila,p_columna,p_origen);
 IF NOT FOUND THEN RAISE EXCEPTION 'Tarjeta no encontrada';END IF;
 SELECT to_jsonb(v) INTO resultado FROM cln_import_private.listado_rutas_v55 v WHERE ruta=t.ruta AND numero_ruta=t.numero_ruta+p_direccion AND (t.estado<>'historica_activa' OR v.estado='historica_activa');
 RETURN resultado;
END $$;
CREATE OR REPLACE FUNCTION cln_admin_internal.buscar_archivo_v55(p_ruta text, p_busqueda text, p_pagina integer)
 RETURNS jsonb
 LANGUAGE plpgsql
 STABLE SECURITY DEFINER
 SET search_path TO ''
AS $function$
DECLARE rows jsonb; total integer; rutas jsonb; ready boolean;
BEGIN
 IF auth.uid() IS NULL OR NOT EXISTS(SELECT 1 FROM public.inv_members WHERE user_id=auth.uid() AND rol IN ('admin','secretaria')) OR NOT EXISTS(SELECT 1 FROM auth.sessions WHERE user_id=auth.uid() AND id::text=auth.jwt()->>'session_id' AND (not_after IS NULL OR not_after>now())) THEN RAISE EXCEPTION 'No autorizado'; END IF;
 IF p_pagina IS NULL OR p_pagina NOT BETWEEN 0 AND 1000 OR length(coalesce(p_ruta,''))>31 OR length(coalesce(p_busqueda,''))>200 THEN RAISE EXCEPTION 'Consulta inválida'; END IF;
 SELECT finalizado_en IS NOT NULL INTO ready FROM cln_import_private.archive_snapshot_status_v43 WHERE singleton;
 IF NOT ready THEN RETURN cln_admin_internal.consultar_rutas_historicas(p_ruta,p_busqueda,'',p_pagina)||jsonb_build_object('completo',false); END IF;
 WITH base AS (SELECT * FROM cln_import_private.listado_rutas_v55 WHERE (coalesce(p_ruta,'')='' OR ruta=p_ruta)
 AND cln_admin_internal.coincide_nombre_v42(concat_ws(' ',cliente,articulo,vendedor),p_busqueda)),
 page AS(SELECT * FROM base ORDER BY ruta,numero_ruta LIMIT 100 OFFSET p_pagina*100)
 SELECT (SELECT count(*) FROM base),(SELECT coalesce(jsonb_agg(to_jsonb(page) ORDER BY ruta,numero_ruta),'[]'::jsonb) FROM page) INTO total,rows;
 SELECT coalesce(jsonb_agg(hoja ORDER BY hoja),'[]'::jsonb) INTO rutas FROM (SELECT hoja FROM cln_import_private.archive_snapshot_v43 UNION SELECT sheet FROM cln_import_private.route_card_index) x;
 RETURN jsonb_build_object('filas',rows,'rutas',rutas,'total',total,'hay_mas',total>(p_pagina+1)*100,'completo',true);
END $function$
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
CREATE OR REPLACE FUNCTION public.cln_buscar_archivo_v55(p_ruta text,p_busqueda text,p_pagina integer) RETURNS jsonb LANGUAGE sql SECURITY INVOKER SET search_path='' AS $$ SELECT cln_admin_internal.buscar_archivo_v55(p_ruta,p_busqueda,p_pagina) $$;
REVOKE ALL ON FUNCTION cln_admin_internal.buscar_archivo_v55(text,text,integer) FROM PUBLIC,anon;
REVOKE ALL ON FUNCTION public.cln_buscar_archivo_v55(text,text,integer) FROM PUBLIC,anon;
GRANT EXECUTE ON FUNCTION cln_admin_internal.buscar_archivo_v55(text,text,integer) TO authenticated;
GRANT EXECUTE ON FUNCTION public.cln_buscar_archivo_v55(text,text,integer) TO authenticated;
CREATE OR REPLACE FUNCTION public.cln_resumen_rutas_v55() RETURNS jsonb LANGUAGE sql SECURITY INVOKER SET search_path='' AS $$ SELECT cln_admin_internal.resumen_rutas_v55() $$;
REVOKE ALL ON FUNCTION cln_admin_internal.resumen_rutas_v55() FROM PUBLIC,anon;
REVOKE ALL ON FUNCTION public.cln_resumen_rutas_v55() FROM PUBLIC,anon;
GRANT EXECUTE ON FUNCTION cln_admin_internal.resumen_rutas_v55() TO authenticated;
GRANT EXECUTE ON FUNCTION public.cln_resumen_rutas_v55() TO authenticated;
CREATE OR REPLACE FUNCTION public.cln_vecino_tarjeta_v55(p_hoja text,p_fila integer,p_columna integer,p_origen text,p_direccion integer) RETURNS jsonb LANGUAGE sql SECURITY INVOKER SET search_path='' AS $$ SELECT cln_admin_internal.vecino_tarjeta_v55(p_hoja,p_fila,p_columna,p_origen,p_direccion) $$;
REVOKE ALL ON FUNCTION cln_admin_internal.vecino_tarjeta_v55(text,integer,integer,text,integer) FROM PUBLIC,anon;
REVOKE ALL ON FUNCTION public.cln_vecino_tarjeta_v55(text,integer,integer,text,integer) FROM PUBLIC,anon;
GRANT EXECUTE ON FUNCTION cln_admin_internal.vecino_tarjeta_v55(text,integer,integer,text,integer) TO authenticated;
GRANT EXECUTE ON FUNCTION public.cln_vecino_tarjeta_v55(text,integer,integer,text,integer) TO authenticated;
CREATE OR REPLACE FUNCTION public.cln_mover_tarjeta_v55(p_hoja text,p_fila integer,p_columna integer,p_desde text,p_posicion_actual integer,p_destino text,p_posicion integer,p_op uuid) RETURNS jsonb LANGUAGE sql SECURITY INVOKER SET search_path='' AS $$ SELECT cln_admin_internal.mover_tarjeta_v55(p_hoja,p_fila,p_columna,p_desde,p_posicion_actual,p_destino,p_posicion,p_op) $$;
REVOKE ALL ON FUNCTION cln_admin_internal.mover_tarjeta_v55(text,integer,integer,text,integer,text,integer,uuid) FROM PUBLIC,anon;
REVOKE ALL ON FUNCTION public.cln_mover_tarjeta_v55(text,integer,integer,text,integer,text,integer,uuid) FROM PUBLIC,anon;
GRANT EXECUTE ON FUNCTION cln_admin_internal.mover_tarjeta_v55(text,integer,integer,text,integer,text,integer,uuid) TO authenticated;
GRANT EXECUTE ON FUNCTION public.cln_mover_tarjeta_v55(text,integer,integer,text,integer,text,integer,uuid) TO authenticated;

-- Preserve the route where each new collection actually happened, even after a card is transferred.
ALTER TABLE cln_import_private.cobros_v44 ADD COLUMN ruta_operativa text;
CREATE OR REPLACE FUNCTION cln_admin_internal.fijar_ruta_cobro_v55()
RETURNS trigger LANGUAGE plpgsql SET search_path='' AS $$
BEGIN
 PERFORM pg_advisory_xact_lock(hashtextextended('cln-orden-rutas-v55',0));
 SELECT ruta INTO NEW.ruta_operativa FROM cln_import_private.posiciones_v55 WHERE (hoja,fila,columna)=(NEW.hoja,NEW.fila,NEW.columna);
 NEW.ruta_operativa:=coalesce(NEW.ruta_operativa,NEW.hoja);
 RETURN NEW;
END $$;
REVOKE ALL ON FUNCTION cln_admin_internal.fijar_ruta_cobro_v55() FROM PUBLIC,anon,authenticated;
CREATE TRIGGER fijar_ruta_cobro_v55 BEFORE INSERT ON cln_import_private.cobros_v44 FOR EACH ROW EXECUTE FUNCTION cln_admin_internal.fijar_ruta_cobro_v55();
CREATE OR REPLACE VIEW cln_import_private.cobros_unificados_v44 AS
SELECT fecha,ruta,monto,comision,cobrador_persona_id FROM cln_import_private.cartera_cobros_v35
UNION ALL SELECT fecha,coalesce(ruta_operativa,hoja),monto,comision,cobrador_persona_id FROM cln_import_private.cobros_v44;
REVOKE ALL ON cln_import_private.cobros_unificados_v44 FROM PUBLIC,anon,authenticated;
CREATE OR REPLACE FUNCTION cln_admin_internal.editar_cobro_v54(p_id uuid, p_op uuid, p_revision text, p_fecha date, p_monto numeric, p_cobrador uuid, p_motivo text)
 RETURNS jsonb
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO ''
AS $function$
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
 IF EXISTS(SELECT 1 FROM cln_admin_internal.route_settlements_v39 s WHERE s.anulado_en IS NULL AND s.ruta_key=upper(trim(coalesce(c.ruta_operativa,c.hoja))) AND ((s.fecha,s.cobrador_id)=(c.fecha,c.cobrador_persona_id) OR (s.fecha,s.cobrador_id)=(p_fecha,p_cobrador))) THEN RAISE EXCEPTION 'Cobro incluido en liquidación: requiere conciliación';END IF;
 IF EXISTS(SELECT 1 FROM cln_admin_internal.payroll_detail_drafts d WHERE (d.persona_id=c.cobrador_persona_id AND c.fecha BETWEEN d.desde AND d.hasta) OR (d.persona_id=p_cobrador AND p_fecha BETWEEN d.desde AND d.hasta)) OR EXISTS(SELECT 1 FROM public.cln_payroll_periods d JOIN public.cln_payroll_templates t ON t.id=d.plantilla_id WHERE (t.persona_id=c.cobrador_persona_id AND c.fecha BETWEEN d.desde AND d.hasta) OR (t.persona_id=p_cobrador AND p_fecha BETWEEN d.desde AND d.hasta)) THEN RAISE EXCEPTION 'Cobro en período con planilla guardada: requiere conciliación';END IF;
 SELECT a.saldo-coalesce(sum(monto),0) INTO disponible FROM cln_import_private.cobros_v44 WHERE (hoja,fila,columna)=(c.hoja,c.fila,c.columna) AND id<>c.id;
 IF p_monto>disponible THEN RAISE EXCEPTION 'El abono supera el saldo disponible';END IF;
 antes:=to_jsonb(c);
 UPDATE cln_import_private.cobros_v44 SET fecha=p_fecha,monto=p_monto,cobrador_persona_id=p_cobrador WHERE id=c.id;
 PERFORM cln_admin_internal.recalcular_cobros_v54(c.hoja,c.fila,c.columna);
 SELECT * INTO c FROM cln_import_private.cobros_v44 WHERE id=p_id;
 INSERT INTO cln_import_private.ediciones_cobros_v54(op_id,cobro_id,anterior,nuevo,solicitud,motivo,actor) VALUES(p_op,p_id,antes,to_jsonb(c),solicitud,trim(p_motivo),u);
 RETURN jsonb_build_object('guardado',true);
END $function$
;
