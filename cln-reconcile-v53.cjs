/* v53: comparison only. No database writes or implicit identity merges.
 * Both input arrays must be complete normalized snapshots, not paginated fragments.
 * A row may have fecha/abono/resta/cobrador (Excel) or fecha/monto/cobrador (app).
 */
(function(root,factory){
 const api=factory();
 if(typeof module==="object"&&module.exports)module.exports=api;
 else root.CLNReconcileV53=api;
})(typeof globalThis!=="undefined"?globalThis:this,function(){
 "use strict";
 function norm(v){return String(v??"").normalize("NFD").replace(/[\u0300-\u036f]/g,"").trim().replace(/\s+/g," ").toUpperCase();}
 function route(v){const s=norm(v);return ["S.SALVADOR","S. SALVADOR","SAN SALVADOR"].includes(s)?"SAN SALVADOR":s;}
 function cents(v){const s=String(v??"").trim();if(!/^\d{1,10}(?:\.\d{1,2})?$/.test(s))return null;const x=Math.round(Number(s)*100);return Number.isSafeInteger(x)?x:null;}
 function date(v){const s=String(v??"").trim();let d=s;if(/^\d{5}(?:\.0+)?$/.test(s)&&Number(s)>=30000&&Number(s)<=80000)d=new Date(Date.UTC(1899,11,30)+Number(s)*86400000).toISOString().slice(0,10);if(!/^\d{4}-\d{2}-\d{2}$/.test(d))return null;const x=new Date(d+"T00:00:00Z");return Number.isFinite(x.getTime())&&x.toISOString().slice(0,10)===d?d:null;}
 function dui(v){const s=String(v??"").replace(/-/g,"").trim();return /^\d{9}$/.test(s)?s:null;}
 function identity(c){const name=norm(c.cliente),item=norm(c.articulo),total=cents(c.valor??c.total);return name&&item&&total!==null&&total>0?JSON.stringify([name,item,total]):null;}
 function payment(p){const d=date(p.fecha),m=cents(p.abono??p.monto),worker=norm(p.cobrador);if(!d||m===null||m<=0||!worker)return null;return {fecha:d,centavos:m,cobrador:worker,key:JSON.stringify([d,m,worker]),prima:worker==="PRIMA"};}
 function records(c){const raw=c.filas??c.historial??c.abonos;if(!Array.isArray(raw))return null;const list=[];for(const x of raw){if(!x||typeof x!=="object")return null;const values=[x.fecha,x.abono??x.monto,x.resta,x.cobrador];if(values.every(v=>String(v??"").trim()===""))continue;const p=payment(x);if(!p)return null;list.push(p);}return list;}
 function comparePayments(incoming,stored){
  const a=records(incoming),b=records(stored);
  if(a===null||b===null)return {estado:"revisar",motivo:"Historial incompleto o no interpretable",nuevos:[]};
  const current=new Map(),seen=new Map();
  for(const p of b)current.set(p.key,(current.get(p.key)||0)+1);
  const added=[];
  for(const p of a){const n=(seen.get(p.key)||0)+1;seen.set(p.key,n);if(n>(current.get(p.key)||0))added.push(p);}
  const missing=[...current].filter(([k,n])=>(seen.get(k)||0)<n);
  if(missing.length)return {estado:"revisar",motivo:"El Excel omite o modifica abonos existentes; no se sobrescriben",nuevos:[]};
  if(added.some(p=>p.prima))return {estado:"revisar",motivo:"Prima nueva o modificada; conciliar contrato",nuevos:[]};
  // Repeated identical rows without receipts cannot establish a new payment.
  if(added.some(p=>(seen.get(p.key)||0)>1))return {estado:"revisar",motivo:"Abonos idénticos repetidos sin identificador de recibo",nuevos:[]};
  const total=cents(incoming.valor??incoming.total),end=cents(incoming.saldo);
  const calculated=total===null?null:total-a.reduce((sum,p)=>sum+p.centavos,0);
  if(calculated===null||calculated<0||end===null||end!==calculated)return {estado:"revisar",motivo:"Saldo del Excel no coincide con venta menos abonos",nuevos:[]};
  return {estado:added.length?"abonos_nuevos":"sin_cambios",nuevos:added.map(({fecha,centavos,cobrador})=>({fecha,centavos,cobrador})),saldo_centavos:calculated};
 }
 function reconcile(incoming,stored){
  if(!Array.isArray(incoming)||!Array.isArray(stored))throw Error("Se requieren dos inventarios completos de tarjetas");
  const byKey=new Map(),incomingCount=new Map(),byName=new Map();
  for(const c of stored){const k=identity(c),name=norm(c.cliente);if(k){if(!byKey.has(k))byKey.set(k,[]);byKey.get(k).push(c);}if(name){if(!byName.has(name))byName.set(name,[]);byName.get(name).push(c);}}
  for(const c of incoming){const k=identity(c);if(k)incomingCount.set(k,(incomingCount.get(k)||0)+1);}
  const result=[];
  for(let i=0;i<incoming.length;i++){
   const c=incoming[i],k=identity(c),name=norm(c.cliente),existing=k?byKey.get(k)||[]:[],base={indice:i};
   if(!k){result.push({...base,estado:"revisar",motivo:"Identidad o valor insuficiente"});continue;}
   if(incomingCount.get(k)>1||existing.length>1){result.push({...base,estado:"revisar",motivo:"Varias tarjetas coinciden; identificar contrato"});continue;}
   if(existing.length===0){result.push({...base,estado:byName.has(name)?"revisar":"cliente_nuevo_candidato",motivo:byName.has(name)?"Cliente conocido con otro artículo o valor; verificar venta":"No existe coincidencia exacta; validar identidad antes de crear"});continue;}
   const match=existing[0],ref={...base,referencia:match.id??null};
   const d1=dui(c.dui),d2=dui(match.dui);
   if((d1&&d2&&d1!==d2)||route(c.ruta??c.hoja)!==route(match.ruta??match.hoja)||norm(c.vendedor)!==norm(match.vendedor)){result.push({...ref,estado:"revisar",motivo:"Datos de identificación o ruta diferentes"});continue;}
   if(["CANCELADA","ARCHIVO","ARCHIVO_ANTERIOR"].includes(norm(c.estado))||["CANCELADA","ARCHIVO","ARCHIVO_ANTERIOR"].includes(norm(match.estado))){result.push({...ref,estado:"historico",motivo:"Conservar archivo; no reactivar automáticamente"});continue;}
   result.push({...ref,...comparePayments(c,match)});
  }
  const totals={};for(const x of result)totals[x.estado]=(totals[x.estado]||0)+1;
  return {solo_lectura:true,totales:totals,filas:result};
 }
 return {reconcile,comparePayments,cents,date};
});
