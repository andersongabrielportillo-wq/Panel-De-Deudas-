-- v53: edit confirmed contracts' administrative fields; financial changes are separate.
CREATE TABLE IF NOT EXISTS cln_admin_internal.contract_edits_v53(
 id uuid PRIMARY KEY DEFAULT gen_random_uuid(), op_id uuid NOT NULL UNIQUE,
 contrato_id uuid NOT NULL REFERENCES public.inv_contratos(id),
 anterior jsonb NOT NULL, nuevo jsonb NOT NULL, solicitud jsonb NOT NULL,
 motivo text NOT NULL, actor uuid NOT NULL, creado_en timestamptz NOT NULL DEFAULT now()
);
ALTER TABLE cln_admin_internal.contract_edits_v53 ENABLE ROW LEVEL SECURITY;
REVOKE ALL ON cln_admin_internal.contract_edits_v53 FROM PUBLIC,anon,authenticated;
CREATE OR REPLACE FUNCTION cln_admin_internal.editar_contrato_v53(p_id uuid,p_esperado text DEFAULT NULL,p_cambios jsonb DEFAULT NULL,p_motivo text DEFAULT NULL,p_op uuid DEFAULT NULL)
RETURNS jsonb LANGUAGE plpgsql SECURITY DEFINER SET search_path='' AS $$
DECLARE u uuid:=auth.uid(); c public.inv_contratos%ROWTYPE; cl public.inv_clientes%ROWTYPE; cc cln_admin_internal.contract_contact_v47%ROWTYPE; before_data jsonb; after_data jsonb; rev text; previous cln_admin_internal.contract_edits_v53%ROWTYPE; name_val text; dui_val text; tel_val text; dir_val text; route_val text; freq_val text; plan_val text; day_val text; obs_val text;
BEGIN
 IF u IS NULL OR NOT EXISTS(SELECT 1 FROM public.inv_members WHERE user_id=u AND rol IN ('admin','secretaria')) OR NOT EXISTS(SELECT 1 FROM auth.sessions WHERE user_id=u AND id::text=auth.jwt()->>'session_id' AND (not_after IS NULL OR not_after>now())) THEN RAISE EXCEPTION 'No autorizado';END IF;
 IF p_id IS NULL THEN RAISE EXCEPTION 'Contrato inválido';END IF;
 SELECT * INTO c FROM public.inv_contratos WHERE id=p_id AND estado='confirmado' FOR UPDATE;
 IF NOT FOUND OR NOT EXISTS(SELECT 1 FROM public.inv_ventas v WHERE v.id=c.venta_id AND v.estado='registrada' AND v.anulada_en IS NULL) THEN RAISE EXCEPTION 'Contrato no editable';END IF;
 SELECT * INTO cl FROM public.inv_clientes WHERE id=c.cliente_id FOR UPDATE;
 IF NOT FOUND THEN RAISE EXCEPTION 'Cliente no encontrado';END IF;
 SELECT * INTO cc FROM cln_admin_internal.contract_contact_v47 WHERE contrato_id=p_id FOR UPDATE;
 before_data:=jsonb_build_object('nombre',cl.nombre,'dui',cl.dui,'telefono',cl.telefono,'direccion',coalesce(nullif(cc.direccion,''),cl.direccion),'ruta',c.ruta,'frecuencia',c.frecuencia,'plan',c.plan,'dia_cobro',c.dia_cobro,'observaciones',c.observaciones);
 rev:=md5(before_data::text);
 IF p_cambios IS NULL THEN RETURN jsonb_build_object('datos',before_data,'revision',rev);END IF;
 IF p_op IS NULL OR p_esperado IS NULL OR jsonb_typeof(p_cambios) IS DISTINCT FROM 'object' OR octet_length(p_cambios::text)>10000 OR length(coalesce(trim(p_motivo),'')) NOT BETWEEN 3 AND 300 THEN RAISE EXCEPTION 'Edición inválida';END IF;
 SELECT * INTO previous FROM cln_admin_internal.contract_edits_v53 WHERE op_id=p_op;
 IF FOUND THEN
  IF previous.contrato_id IS DISTINCT FROM p_id OR previous.actor IS DISTINCT FROM u OR previous.solicitud IS DISTINCT FROM p_cambios OR previous.motivo IS DISTINCT FROM trim(p_motivo) THEN RAISE EXCEPTION 'Operación repetida con otros datos';END IF;
  RETURN jsonb_build_object('datos',before_data,'revision',rev,'guardado',true,'repetido',true);
 END IF;
 IF rev IS DISTINCT FROM p_esperado THEN RAISE EXCEPTION 'El contrato cambió; vuelve a cargar';END IF;
 IF EXISTS(SELECT 1 FROM jsonb_each(p_cambios) e WHERE e.key NOT IN ('nombre','dui','telefono','direccion','ruta','frecuencia','plan','dia_cobro','observaciones') OR jsonb_typeof(e.value) NOT IN ('string','null')) THEN RAISE EXCEPTION 'Campo no permitido';END IF;
 after_data:=before_data||p_cambios;
 name_val:=trim(after_data->>'nombre');dui_val:=nullif(trim(after_data->>'dui'),'');tel_val:=coalesce(trim(after_data->>'telefono'),'');dir_val:=coalesce(trim(after_data->>'direccion'),'');route_val:=nullif(trim(after_data->>'ruta'),'');freq_val:=nullif(trim(after_data->>'frecuencia'),'');plan_val:=trim(after_data->>'plan');day_val:=nullif(trim(after_data->>'dia_cobro'),'');obs_val:=coalesce(trim(after_data->>'observaciones'),'');
 IF name_val IS NULL OR length(name_val) NOT BETWEEN 2 AND 200 THEN RAISE EXCEPTION 'Nombre inválido';END IF;
 IF dui_val ~ '^[0-9]{9}$' THEN dui_val:=substr(dui_val,1,8)||'-'||substr(dui_val,9,1);END IF;
 IF dui_val IS NOT NULL AND dui_val !~ '^[0-9]{8}-[0-9]$' THEN RAISE EXCEPTION 'DUI inválido';END IF;
 IF length(tel_val)>24 OR length(dir_val)>1000 OR length(coalesce(route_val,''))>31 OR length(coalesce(day_val,''))>100 OR length(obs_val)>1000 THEN RAISE EXCEPTION 'Texto demasiado largo';END IF;
 IF freq_val IS NOT NULL AND freq_val NOT IN ('semanal','quincenal','mensual') OR plan_val IS NULL OR plan_val NOT IN ('normal','3_pagos','6_pagos') THEN RAISE EXCEPTION 'Plan o frecuencia inválidos';END IF;
 IF route_val IS DISTINCT FROM c.ruta THEN
  IF route_val IS NULL OR route_val NOT IN ('ANEXO DE MORA','MORA DOMINGO','COMERCIAL','APOPA 2','NEJAPA','LAS DELICIAS','AYUTUXTE','AGUILARES','S.SALVADOR','SAN MARTIN','SOYAPANGO','QUEZALTE','SANTO TOMAS','HUIZUCAR') THEN RAISE EXCEPTION 'Selecciona una ruta activa';END IF;
  IF EXISTS(SELECT 1 FROM public.cln_route_payments WHERE contrato_id=p_id) THEN RAISE EXCEPTION 'La ruta tiene cobros registrados; requiere conciliación para preservar reportes anteriores';END IF;
 END IF;
 IF (name_val,dui_val,tel_val) IS DISTINCT FROM (cl.nombre,cl.dui,coalesce(cl.telefono,'')) THEN
  UPDATE public.inv_clientes SET nombre=name_val,dui=dui_val,telefono=tel_val,actualizado_en=clock_timestamp() WHERE id=cl.id;
 END IF;
 IF dir_val IS DISTINCT FROM coalesce(before_data->>'direccion','') THEN
  IF dir_val='' THEN RAISE EXCEPTION 'La dirección no puede borrarse desde este editor';END IF;
  INSERT INTO cln_admin_internal.contract_contact_v47(contrato_id,direccion,referencias,registrado_por) VALUES(p_id,dir_val,'[]'::jsonb,u)
  ON CONFLICT(contrato_id) DO UPDATE SET direccion=excluded.direccion;
 END IF;
 UPDATE public.inv_contratos SET ruta=route_val,frecuencia=freq_val,plan=plan_val,dia_cobro=day_val,observaciones=obs_val,actualizado_en=clock_timestamp() WHERE id=p_id;
 after_data:=jsonb_build_object('nombre',name_val,'dui',dui_val,'telefono',tel_val,'direccion',dir_val,'ruta',route_val,'frecuencia',freq_val,'plan',plan_val,'dia_cobro',day_val,'observaciones',obs_val);
 INSERT INTO cln_admin_internal.contract_edits_v53(op_id,contrato_id,anterior,nuevo,solicitud,motivo,actor) VALUES(p_op,p_id,before_data,after_data,p_cambios,trim(p_motivo),u);
 RETURN jsonb_build_object('datos',after_data,'revision',md5(after_data::text),'guardado',true);
END $$;
CREATE OR REPLACE FUNCTION public.cln_editar_contrato_v53(p_id uuid,p_esperado text DEFAULT NULL,p_cambios jsonb DEFAULT NULL,p_motivo text DEFAULT NULL,p_op uuid DEFAULT NULL)
RETURNS jsonb LANGUAGE sql SECURITY INVOKER SET search_path='' AS $$ SELECT cln_admin_internal.editar_contrato_v53(p_id,p_esperado,p_cambios,p_motivo,p_op) $$;
REVOKE ALL ON FUNCTION cln_admin_internal.editar_contrato_v53(uuid,text,jsonb,text,uuid) FROM PUBLIC,anon;
REVOKE ALL ON FUNCTION public.cln_editar_contrato_v53(uuid,text,jsonb,text,uuid) FROM PUBLIC,anon;
GRANT EXECUTE ON FUNCTION cln_admin_internal.editar_contrato_v53(uuid,text,jsonb,text,uuid) TO authenticated;
GRANT EXECUTE ON FUNCTION public.cln_editar_contrato_v53(uuid,text,jsonb,text,uuid) TO authenticated;
