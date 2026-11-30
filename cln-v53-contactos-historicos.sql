-- Private historical contact enrichment. Only the imported original workbook is accepted.
CREATE TABLE IF NOT EXISTS cln_import_private.contactos_historicos_v53(
 hoja text NOT NULL, fila integer NOT NULL, columna integer NOT NULL,
 source_sha text NOT NULL, direccion text, telefono text, dui text, vencimiento date,
 actor uuid NOT NULL, creado_en timestamptz NOT NULL DEFAULT now(),
 PRIMARY KEY(hoja,fila,columna)
);
ALTER TABLE cln_import_private.contactos_historicos_v53 ENABLE ROW LEVEL SECURITY;
REVOKE ALL ON cln_import_private.contactos_historicos_v53 FROM PUBLIC,anon,authenticated;
CREATE OR REPLACE FUNCTION cln_admin_internal.importar_contactos_v53(p_sha text,p_tarjetas jsonb)
RETURNS jsonb LANGUAGE plpgsql SECURITY DEFINER SET search_path='' AS $$
DECLARE actor uuid:=auth.uid(); item jsonb; old jsonb; n int:=0; skipped int:=0; unchanged int:=0; d text; tel text; doc text; ven date; h text; f int; c int;
BEGIN
 IF actor IS NULL OR NOT EXISTS(SELECT 1 FROM public.inv_members WHERE user_id=actor AND rol='admin') OR NOT EXISTS(SELECT 1 FROM auth.sessions WHERE user_id=actor AND id::text=auth.jwt()->>'session_id' AND (not_after IS NULL OR not_after>now())) THEN RAISE EXCEPTION 'No autorizado'; END IF;
 IF NOT EXISTS(SELECT 1 FROM cln_import_private.archive_snapshot_status_v43 WHERE singleton AND finalizado_en IS NOT NULL AND source_sha=p_sha) THEN RAISE EXCEPTION 'Archivo no coincide con la importación original'; END IF;
 IF jsonb_typeof(p_tarjetas) IS DISTINCT FROM 'array' OR jsonb_array_length(p_tarjetas)>150 OR octet_length(p_tarjetas::text)>500000 THEN RAISE EXCEPTION 'Lote inválido'; END IF;
 FOR item IN SELECT value FROM jsonb_array_elements(p_tarjetas) LOOP
  IF jsonb_typeof(item) IS DISTINCT FROM 'object' OR coalesce(item->>'fila','') !~ '^[0-9]{1,7}$' OR coalesce(item->>'columna','') !~ '^[0-9]{1,5}$' THEN skipped:=skipped+1;CONTINUE;END IF;
  h:=item->>'hoja';f:=(item->>'fila')::int;c:=(item->>'columna')::int;
  SELECT datos INTO old FROM cln_import_private.archive_snapshot_v43 WHERE (hoja,fila,columna)=(h,f,c);
  IF old IS NULL OR nullif(trim(item->>'cliente'),'') IS NULL OR upper(trim(old->>'cliente')) IS DISTINCT FROM upper(trim(item->>'cliente')) OR upper(trim(coalesce(old->>'articulo',''))) IS DISTINCT FROM upper(trim(coalesce(item->>'articulo',''))) THEN skipped:=skipped+1;CONTINUE;END IF;
  d:=nullif(trim(item->>'direccion'),'');tel:=nullif(trim(item->>'telefono'),'');doc:=nullif(trim(item->>'dui'),'');ven:=NULL;
  IF length(coalesce(d,''))>1000 OR length(coalesce(tel,''))>24 OR length(coalesce(doc,''))>10 THEN skipped:=skipped+1;CONTINUE;END IF;
  IF tel IS NOT NULL AND tel !~ '^(\+?503[ -]?)?[0-9]{4}[ -]?[0-9]{4}$' THEN tel:=NULL;END IF;
  IF doc IS NOT NULL AND doc !~ '^[0-9]{8}-?[0-9]$' THEN doc:=NULL;END IF;
  IF coalesce(item->>'vencimiento','') ~ '^[0-9]{4}-[0-9]{2}-[0-9]{2}$' THEN
   BEGIN ven:=(item->>'vencimiento')::date;EXCEPTION WHEN datetime_field_overflow OR invalid_datetime_format THEN ven:=NULL;END;
  END IF;
  IF d IS NULL AND tel IS NULL AND doc IS NULL AND ven IS NULL THEN unchanged:=unchanged+1;CONTINUE;END IF;
  INSERT INTO cln_import_private.contactos_historicos_v53(hoja,fila,columna,source_sha,direccion,telefono,dui,vencimiento,actor)
  VALUES(h,f,c,p_sha,d,tel,doc,ven,actor) ON CONFLICT(hoja,fila,columna) DO NOTHING;
  IF FOUND THEN n:=n+1;ELSE unchanged:=unchanged+1;END IF;
 END LOOP;
 RETURN jsonb_build_object('insertados',n,'omitidos',skipped,'existentes',unchanged);
END $$;
CREATE OR REPLACE FUNCTION public.cln_importar_contactos_v53(p_sha text,p_tarjetas jsonb)
RETURNS jsonb LANGUAGE sql SECURITY INVOKER SET search_path='' AS $$ SELECT cln_admin_internal.importar_contactos_v53(p_sha,p_tarjetas) $$;
REVOKE ALL ON FUNCTION cln_admin_internal.importar_contactos_v53(text,jsonb) FROM PUBLIC,anon;
REVOKE ALL ON FUNCTION public.cln_importar_contactos_v53(text,jsonb) FROM PUBLIC,anon;
GRANT EXECUTE ON FUNCTION cln_admin_internal.importar_contactos_v53(text,jsonb) TO authenticated;
GRANT EXECUTE ON FUNCTION public.cln_importar_contactos_v53(text,jsonb) TO authenticated;
CREATE OR REPLACE FUNCTION cln_admin_internal.tarjeta_archivo_v43(p_ruta text,p_fila integer,p_columna integer)
RETURNS jsonb LANGUAGE plpgsql STABLE SECURITY DEFINER SET search_path='' AS $$
DECLARE rec jsonb; contacto cln_import_private.contactos_historicos_v53%ROWTYPE;
BEGIN
 IF auth.uid() IS NULL OR NOT EXISTS(SELECT 1 FROM public.inv_members WHERE user_id=auth.uid() AND rol IN ('admin','secretaria')) OR NOT EXISTS(SELECT 1 FROM auth.sessions WHERE user_id=auth.uid() AND id::text=auth.jwt()->>'session_id' AND (not_after IS NULL OR not_after>now())) THEN RAISE EXCEPTION 'No autorizado'; END IF;
 IF NOT EXISTS(SELECT 1 FROM cln_import_private.archive_snapshot_status_v43 WHERE singleton AND finalizado_en IS NOT NULL) THEN RAISE EXCEPTION 'Archivo pendiente de finalizar';END IF;
 SELECT datos INTO rec FROM cln_import_private.archive_snapshot_v43 WHERE (hoja,fila,columna)=(p_ruta,p_fila,p_columna);
 IF rec IS NULL THEN RAISE EXCEPTION 'Tarjeta no encontrada';END IF;
 SELECT * INTO contacto FROM cln_import_private.contactos_historicos_v53 WHERE (hoja,fila,columna)=(p_ruta,p_fila,p_columna);
 RETURN rec||jsonb_build_object('ruta',rec->>'hoja','filas',rec->'historial','direccion',contacto.direccion,'telefono',contacto.telefono,'dui',contacto.dui,'vencimiento_original',contacto.vencimiento);
END $$;
REVOKE ALL ON FUNCTION cln_admin_internal.tarjeta_archivo_v43(text,integer,integer) FROM PUBLIC,anon;
GRANT EXECUTE ON FUNCTION cln_admin_internal.tarjeta_archivo_v43(text,integer,integer) TO authenticated;
