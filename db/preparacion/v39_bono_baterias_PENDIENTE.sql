-- Activar junto con la interfaz v39. No modifica registros históricos.
-- En contratos el bono se aplica por cantidad de unidades; en filas manuales, una unidad por fila.
CREATE FUNCTION cln_admin_internal.bono_bateria_v39(p_articulo text,p_cantidad integer)
RETURNS numeric LANGUAGE sql IMMUTABLE SECURITY INVOKER SET search_path='' AS $$
 SELECT CASE WHEN p_cantidad>0 AND upper(translate(trim(coalesce(p_articulo,'')),'áéíóúÁÉÍÓÚ','aeiouAEIOU')) ~ '^BATERIAS?([^A-Z0-9]|$)' THEN 3::numeric*p_cantidad ELSE 0::numeric END
$$;
REVOKE ALL ON FUNCTION cln_admin_internal.bono_bateria_v39(text,integer) FROM PUBLIC,anon,authenticated;

DO $patch$
DECLARE d text; old_fragment text; new_fragment text; sig regprocedure;
BEGIN
 sig:='public.inv_crear_contrato_borrador(text,uuid,uuid,date,text,text,text,numeric,numeric,date,text,text,text,numeric,numeric,boolean,jsonb,text)'::regprocedure;
 SELECT pg_get_functiondef(sig) INTO d;
 old_fragment:='v_accum_commission numeric:=0;';
 new_fragment:='v_accum_commission numeric:=0; v_bonus_accum numeric:=0;';
 IF (length(d)-length(replace(d,old_fragment,'')))/length(old_fragment)<>1 THEN RAISE EXCEPTION 'Declaración del contrato inesperada'; END IF;
 d:=replace(d,old_fragment,new_fragment);
 old_fragment:='v_line_commission:=round(v_total*v_rate,2)-v_accum_commission;';
 new_fragment:='v_bonus_accum:=v_bonus_accum+cln_admin_internal.bono_bateria_v39((SELECT nombre_original FROM public.inv_items WHERE id=v_item),v_cantidad); v_line_commission:=round(v_total*v_rate,2)+v_bonus_accum-v_accum_commission;';
 IF (length(d)-length(replace(d,old_fragment,'')))/length(old_fragment)<>1 THEN RAISE EXCEPTION 'Cálculo del contrato inesperado'; END IF;
 EXECUTE replace(d,old_fragment,new_fragment);
 sig:='cln_admin_internal.planilla_detalle(uuid,date,date,text,jsonb,integer)'::regprocedure;
 SELECT pg_get_functiondef(sig) INTO d;
 old_fragment:=$before$IF v_sec='ventas' AND v_person.estado_laboral='actual' AND v_person.cargo_actual='vendedor' AND jsonb_typeof(v_row->4)='number' AND (v_row->>4)::numeric>0 AND (jsonb_typeof(v_row->5)<>'number' OR (v_row->>5)::numeric IS DISTINCT FROM round((v_row->>4)::numeric*0.09)) THEN RAISE EXCEPTION 'La comisión de venta debe ser 9 por ciento';END IF;$before$;
 new_fragment:=$after$IF v_sec IN ('ventas','pendientes') AND v_person.estado_laboral='actual' AND v_person.cargo_actual='vendedor' AND jsonb_typeof(v_row->4)='number' AND (v_row->>4)::numeric>0 AND (jsonb_typeof(v_row->5)<>'number' OR (v_row->>5)::numeric IS DISTINCT FROM (round((v_row->>4)::numeric*0.09)+100*cln_admin_internal.bono_bateria_v39(v_row->>2,1))) THEN RAISE EXCEPTION 'La comisión de venta debe ser 9 por ciento más $3 por batería (una unidad por fila manual)';END IF;$after$;
 IF (length(d)-length(replace(d,old_fragment,'')))/length(old_fragment)<>1 THEN RAISE EXCEPTION 'Cálculo de planilla inesperado'; END IF;
 EXECUTE replace(d,old_fragment,new_fragment);
END $patch$;

DO $verify$
DECLARE n integer; v numeric;
BEGIN
 IF cln_admin_internal.bono_bateria_v39('BATERÍA DE COCINA',1)<>3 OR cln_admin_internal.bono_bateria_v39('BATERIA ALSASA',2)<>6 OR cln_admin_internal.bono_bateria_v39('LICUADORA',1)<>0 OR cln_admin_internal.bono_bateria_v39('BATERIAL',1)<>0 THEN RAISE EXCEPTION 'Bono incorrecto'; END IF;
 SELECT count(*) INTO n FROM public.inv_items WHERE estado='activo' AND cln_admin_internal.bono_bateria_v39(nombre_original,1)=3;
 IF n<>12 THEN RAISE EXCEPTION 'Catálogo distinto al verificado'; END IF;
 IF has_function_privilege('authenticated','cln_admin_internal.bono_bateria_v39(text,integer)','EXECUTE') OR has_function_privilege('anon','cln_admin_internal.bono_bateria_v39(text,integer)','EXECUTE') THEN RAISE EXCEPTION 'Permiso inesperado'; END IF;
END $verify$;
