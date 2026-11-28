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


-- Store the bonus at contract creation, so later catalog renaming cannot alter it.
CREATE TABLE cln_admin_internal.contract_battery_bonus_v39(
 contrato_id uuid PRIMARY KEY REFERENCES public.inv_contratos(id),
 unidades integer NOT NULL CHECK(unidades>0),
 bono numeric(14,2) NOT NULL CHECK(bono=unidades*3),
 registrado_en timestamptz NOT NULL DEFAULT now()
);
ALTER TABLE cln_admin_internal.contract_battery_bonus_v39 ENABLE ROW LEVEL SECURITY;
REVOKE ALL ON cln_admin_internal.contract_battery_bonus_v39 FROM PUBLIC,anon,authenticated;
DO $snapshot$
DECLARE d text; fragment text:='UPDATE public.inv_contratos SET comision_total=v_accum_commission WHERE id=v_id;';
BEGIN
 SELECT pg_get_functiondef('public.inv_crear_contrato_borrador(text,uuid,uuid,date,text,text,text,numeric,numeric,date,text,text,text,numeric,numeric,boolean,jsonb,text)'::regprocedure) INTO d;
 IF (length(d)-length(replace(d,fragment,'')))/length(fragment)<>1 THEN RAISE EXCEPTION 'Ancla de bono inesperada'; END IF;
 EXECUTE replace(d,fragment,fragment||' IF v_bonus_accum>0 THEN INSERT INTO cln_admin_internal.contract_battery_bonus_v39(contrato_id,unidades,bono) VALUES(v_id,(v_bonus_accum/3)::integer,v_bonus_accum); END IF;');
END $snapshot$;

CREATE FUNCTION cln_admin_internal.inicio_quincena_v39(p_fecha date) RETURNS date LANGUAGE sql IMMUTABLE SECURITY INVOKER SET search_path='' AS $$
 SELECT make_date(extract(year FROM p_fecha)::int,extract(month FROM p_fecha)::int,CASE WHEN extract(day FROM p_fecha)<=15 THEN 1 ELSE 16 END)
$$;
REVOKE ALL ON FUNCTION cln_admin_internal.inicio_quincena_v39(date) FROM PUBLIC,anon,authenticated;
CREATE TABLE cln_admin_internal.contract_productivity_v39(
 contrato_id uuid PRIMARY KEY REFERENCES public.inv_contratos(id), vendedor_id uuid NOT NULL REFERENCES public.inv_vendedores(id),
 inicio_quincena date NOT NULL, numero_venta integer NOT NULL CHECK(numero_venta>0),
 bono numeric(12,2) NOT NULL CHECK(bono=CASE WHEN numero_venta>20 THEN 1 ELSE 0 END), registrado_en timestamptz NOT NULL DEFAULT now()
);
ALTER TABLE cln_admin_internal.contract_productivity_v39 ENABLE ROW LEVEL SECURITY;
REVOKE ALL ON cln_admin_internal.contract_productivity_v39 FROM PUBLIC,anon,authenticated;
DO $productivity$
DECLARE d text; fragment text;
BEGIN
 SELECT pg_get_functiondef('public.inv_confirmar_contrato(uuid,jsonb,uuid)'::regprocedure) INTO d;
 fragment:='v_prima numeric;';
 IF (length(d)-length(replace(d,fragment,'')))/length(fragment)<>1 THEN RAISE EXCEPTION 'Declaración inesperada';END IF;
 d:=replace(d,fragment,fragment||' v_inicio date; v_fin date; v_num integer; v_bono numeric;');
 fragment:='v_venta_id:=public.inv_registrar_venta(';
 IF (length(d)-length(replace(d,fragment,'')))/length(fragment)<>1 THEN RAISE EXCEPTION 'Ancla venta inesperada';END IF;
 d:=replace(d,fragment,$code$
 v_inicio:=cln_admin_internal.inicio_quincena_v39(v_contrato.fecha);
 v_fin:=CASE WHEN extract(day FROM v_inicio)=1 THEN v_inicio+15 ELSE (date_trunc('month',v_inicio)+interval '1 month')::date END;
 PERFORM pg_catalog.pg_advisory_xact_lock(pg_catalog.hashtextextended('cln-productividad-v39:'||v_contrato.vendedor_id::text||':'||v_inicio::text,0));
 SELECT count(*)+1 INTO v_num FROM public.inv_contratos c JOIN public.inv_ventas v ON v.id=c.venta_id WHERE c.vendedor_id=v_contrato.vendedor_id AND c.fecha>=v_inicio AND c.fecha<v_fin AND c.estado='confirmado' AND v.estado='registrada' AND v.anulada_en IS NULL;
 v_bono:=CASE WHEN v_num>20 THEN 1 ELSE 0 END;
 v_venta_id:=public.inv_registrar_venta($code$);
 fragment:='SET estado=''confirmado'',venta_id=v_venta_id,actualizado_en=now()';
 IF (length(d)-length(replace(d,fragment,'')))/length(fragment)<>1 THEN RAISE EXCEPTION 'Ancla confirmación inesperada';END IF;
 d:=replace(d,fragment,fragment||',comision_total=comision_total+v_bono');
 fragment:='RETURN v_venta_id;';
 IF (length(d)-length(replace(d,fragment,'')))/length(fragment)<>1 THEN RAISE EXCEPTION 'Retorno inesperado';END IF;
 d:=replace(d,fragment,'INSERT INTO cln_admin_internal.contract_productivity_v39(contrato_id,vendedor_id,inicio_quincena,numero_venta,bono) VALUES(p_contrato_id,v_contrato.vendedor_id,v_inicio,v_num,v_bono); '||fragment);
 EXECUTE d;
END $productivity$;

CREATE FUNCTION cln_admin_internal.comisiones_desglose_v39(p_persona uuid,p_desde date,p_hasta date,p_pagina integer)
RETURNS jsonb LANGUAGE plpgsql STABLE SECURITY DEFINER SET search_path='' AS $$
DECLARE b jsonb; r jsonb; totals jsonb;
BEGIN
 PERFORM cln_admin_internal.autorizar_cartera_v37();
 b:=cln_admin_internal.consultar_comisiones_planilla(p_persona,p_desde,p_hasta,p_pagina);
 IF b->>'vinculado'<>'true' THEN RETURN b; END IF;
 SELECT coalesce(jsonb_agg(x||jsonb_build_object('bono_baterias',coalesce(s.bono,0),'unidades_bateria',coalesce(s.unidades,0),'bono_productividad',coalesce(p.bono,0),'numero_venta_quincena',p.numero_venta,'inicio_quincena',p.inicio_quincena,'comision_base',(x->>'comision')::numeric-coalesce(s.bono,0)-coalesce(p.bono,0)) ORDER BY ord),'[]'::jsonb) INTO r
 FROM jsonb_array_elements(b->'filas') WITH ORDINALITY z(x,ord) LEFT JOIN cln_admin_internal.contract_battery_bonus_v39 s ON s.contrato_id=(x->>'contrato_id')::uuid LEFT JOIN cln_admin_internal.contract_productivity_v39 p ON p.contrato_id=(x->>'contrato_id')::uuid;
 SELECT jsonb_build_object('base_periodo',coalesce(sum(c.comision_total-coalesce(s.bono,0)-coalesce(p.bono,0)) FILTER(WHERE c.fecha BETWEEN p_desde AND p_hasta),0),'bono_periodo',coalesce(sum(s.bono) FILTER(WHERE c.fecha BETWEEN p_desde AND p_hasta),0),'productividad_periodo',coalesce(sum(p.bono) FILTER(WHERE c.fecha BETWEEN p_desde AND p_hasta),0),'ventas_periodo',count(*) FILTER(WHERE c.fecha BETWEEN p_desde AND p_hasta),'productividad_pendiente',coalesce(sum(p.bono) FILTER(WHERE c.comision_estado='pendiente' AND c.fecha<=p_hasta),0),'unidades_periodo',coalesce(sum(s.unidades) FILTER(WHERE c.fecha BETWEEN p_desde AND p_hasta),0),'bono_pendiente',coalesce(sum(s.bono) FILTER(WHERE c.comision_estado='pendiente' AND c.fecha<=p_hasta),0),'base_pendiente',coalesce(sum(c.comision_total-coalesce(s.bono,0)-coalesce(p.bono,0)) FILTER(WHERE c.comision_estado='pendiente' AND c.fecha<=p_hasta),0))
 INTO totals FROM public.inv_contratos c JOIN public.inv_ventas v ON v.id=c.venta_id JOIN public.cln_payroll_people w ON w.vendedor_id=c.vendedor_id LEFT JOIN cln_admin_internal.contract_battery_bonus_v39 s ON s.contrato_id=c.id LEFT JOIN cln_admin_internal.contract_productivity_v39 p ON p.contrato_id=c.id
 WHERE w.id=p_persona AND c.estado='confirmado' AND v.estado='registrada' AND v.anulada_en IS NULL;
 RETURN b||totals||jsonb_build_object('filas',r);
END $$;
CREATE FUNCTION public.cln_comisiones_desglose_v39(p_persona uuid,p_desde date,p_hasta date,p_pagina integer) RETURNS jsonb LANGUAGE sql STABLE SECURITY INVOKER SET search_path='' AS $$ SELECT cln_admin_internal.comisiones_desglose_v39(p_persona,p_desde,p_hasta,p_pagina) $$;
REVOKE ALL ON FUNCTION cln_admin_internal.comisiones_desglose_v39(uuid,date,date,integer),public.cln_comisiones_desglose_v39(uuid,date,date,integer) FROM PUBLIC,anon,authenticated;
GRANT EXECUTE ON FUNCTION cln_admin_internal.comisiones_desglose_v39(uuid,date,date,integer),public.cln_comisiones_desglose_v39(uuid,date,date,integer) TO authenticated;


-- Reajuste de ventas vigentes: no modificar comisiones ya pagadas.
ALTER TABLE cln_admin_internal.contract_productivity_v39 ADD COLUMN orden_confirmacion bigint GENERATED ALWAYS AS IDENTITY;
CREATE TABLE cln_admin_internal.productivity_adjustments_v39(
 id bigint GENERATED ALWAYS AS IDENTITY PRIMARY KEY,
 contrato_id uuid NOT NULL REFERENCES public.inv_contratos(id),
 venta_anulada uuid NOT NULL REFERENCES public.inv_ventas(id),
 numero_anterior integer NOT NULL, numero_nuevo integer NOT NULL,
 bono_anterior numeric(12,2) NOT NULL, bono_nuevo numeric(12,2) NOT NULL,
 registrado_por uuid NOT NULL, registrado_en timestamptz NOT NULL DEFAULT now()
);
ALTER TABLE cln_admin_internal.productivity_adjustments_v39 ENABLE ROW LEVEL SECURITY;
REVOKE ALL ON cln_admin_internal.productivity_adjustments_v39 FROM PUBLIC,anon,authenticated;
DO $lock_cancel$
DECLARE d text; x text:='-- 3. Bloquear cabecera de venta'; 
BEGIN
 SELECT pg_get_functiondef('public.inv_anular_venta(uuid,text)'::regprocedure) INTO d;
 IF (length(d)-length(replace(d,x,'')))/length(x)<>1 THEN RAISE EXCEPTION 'Ancla de anulación inesperada';END IF;
 EXECUTE replace(d,x,$code$
 PERFORM pg_catalog.pg_advisory_xact_lock(pg_catalog.hashtextextended('cln-productividad-v39:'||p.vendedor_id::text||':'||p.inicio_quincena::text,0))
 FROM cln_admin_internal.contract_productivity_v39 p JOIN public.inv_contratos c ON c.id=p.contrato_id WHERE c.venta_id=p_venta_id;
 -- 3. Bloquear cabecera de venta$code$);
END $lock_cancel$;
CREATE FUNCTION cln_admin_internal.reajustar_productividad_v39() RETURNS trigger LANGUAGE plpgsql SECURITY DEFINER SET search_path='' AS $$
DECLARE p cln_admin_internal.contract_productivity_v39%ROWTYPE; r record;
BEGIN
 IF OLD.estado<>'registrada' OR NEW.estado<>'anulada' THEN RETURN NEW; END IF;
 SELECT q.* INTO p FROM cln_admin_internal.contract_productivity_v39 q JOIN public.inv_contratos c ON c.id=q.contrato_id WHERE c.venta_id=NEW.id;
 IF NOT FOUND THEN RETURN NEW; END IF;
 IF auth.uid() IS NULL THEN RAISE EXCEPTION 'No autorizado'; END IF;
 PERFORM pg_catalog.pg_advisory_xact_lock(pg_catalog.hashtextextended('cln-productividad-v39:'||p.vendedor_id::text||':'||p.inicio_quincena::text,0));
 FOR r IN
 SELECT a.*,CASE WHEN a.nuevo>20 THEN 1 ELSE 0 END bono_nuevo FROM (
 SELECT q.contrato_id,q.numero_venta,q.bono,row_number() OVER (ORDER BY q.orden_confirmacion)::int nuevo
 FROM cln_admin_internal.contract_productivity_v39 q JOIN public.inv_contratos c ON c.id=q.contrato_id JOIN public.inv_ventas v ON v.id=c.venta_id
 WHERE q.vendedor_id=p.vendedor_id AND q.inicio_quincena=p.inicio_quincena AND c.estado='confirmado' AND v.estado='registrada' AND v.anulada_en IS NULL
 ) a WHERE a.numero_venta<>a.nuevo OR a.bono<>CASE WHEN a.nuevo>20 THEN 1 ELSE 0 END
 LOOP
  IF r.bono<>r.bono_nuevo THEN
   UPDATE public.inv_contratos SET comision_total=comision_total+r.bono_nuevo-r.bono,actualizado_en=now()
   WHERE id=r.contrato_id AND comision_estado='pendiente';
   IF NOT FOUND THEN RAISE EXCEPTION 'La anulación modifica un bono de productividad ya pagado; requiere conciliación administrativa'; END IF;
  END IF;
  INSERT INTO cln_admin_internal.productivity_adjustments_v39(contrato_id,venta_anulada,numero_anterior,numero_nuevo,bono_anterior,bono_nuevo,registrado_por)
  VALUES(r.contrato_id,NEW.id,r.numero_venta,r.nuevo,r.bono,r.bono_nuevo,auth.uid());
  UPDATE cln_admin_internal.contract_productivity_v39 SET numero_venta=r.nuevo,bono=r.bono_nuevo WHERE contrato_id=r.contrato_id;
 END LOOP;
 RETURN NEW;
END $$;
REVOKE ALL ON FUNCTION cln_admin_internal.reajustar_productividad_v39() FROM PUBLIC,anon,authenticated;
CREATE TRIGGER cln_reajustar_productividad_v39 AFTER UPDATE OF estado ON public.inv_ventas FOR EACH ROW WHEN (OLD.estado='registrada' AND NEW.estado='anulada') EXECUTE FUNCTION cln_admin_internal.reajustar_productividad_v39();
