-- v53 hotfix: visual deduplication of earlier Excel copies only; original rows and payments are untouched.
CREATE OR REPLACE FUNCTION cln_admin_internal.buscar_archivo_v43(p_ruta text, p_busqueda text, p_pagina integer)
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
 WITH base AS (
 SELECT a.hoja ruta,a.fila,a.columna,a.datos->>'cliente' cliente,a.datos->>'articulo' articulo,a.datos->>'vendedor' vendedor,a.datos->>'valor' valor_original,a.datos->>'saldo' saldo_anotado,a.datos->>'estado' estado,'excel_v43'::text origen
 FROM cln_import_private.archive_snapshot_v43 a
 WHERE (coalesce(p_ruta,'')='' OR a.hoja=p_ruta) AND cln_admin_internal.coincide_nombre_v42(concat_ws(' ',a.datos->>'cliente',a.datos->>'articulo',a.datos->>'vendedor'),p_busqueda)
 UNION ALL
 SELECT t.sheet,t.header_row,t.column_num,t.cliente,t.articulo,t.vendedor,t.valor_original,t.saldo_anotado,'archivo_anterior','excel_anterior'
 FROM cln_import_private.route_card_index t
 WHERE (coalesce(p_ruta,'')='' OR t.sheet=p_ruta) AND cln_admin_internal.coincide_nombre_v42(concat_ws(' ',t.cliente,t.articulo,t.vendedor),p_busqueda)
 AND NOT EXISTS(
  SELECT 1 FROM cln_import_private.archive_snapshot_v43 a
  WHERE a.hoja=t.sheet
  AND upper(trim(a.datos->>'cliente'))=upper(trim(t.cliente))
  AND upper(trim(coalesce(a.datos->>'articulo','')))=upper(trim(coalesce(t.articulo,'')))
  AND ((a.fila,a.columna)=(t.header_row,t.column_num)
       OR (nullif(trim(t.cliente),'') IS NOT NULL AND nullif(trim(t.articulo),'') IS NOT NULL))
 )
 ), page AS(SELECT * FROM base ORDER BY ruta,cliente,fila,columna,origen LIMIT 100 OFFSET p_pagina*100)
 SELECT (SELECT count(*) FROM base),(SELECT coalesce(jsonb_agg(to_jsonb(page) ORDER BY ruta,cliente,fila,columna,origen),'[]'::jsonb) FROM page) INTO total,rows;
 SELECT coalesce(jsonb_agg(hoja ORDER BY hoja),'[]'::jsonb) INTO rutas FROM (SELECT hoja FROM cln_import_private.archive_snapshot_v43 UNION SELECT sheet FROM cln_import_private.route_card_index) x;
 RETURN jsonb_build_object('filas',rows,'rutas',rutas,'total',total,'hay_mas',total>(p_pagina+1)*100,'completo',true);
END $function$
;
