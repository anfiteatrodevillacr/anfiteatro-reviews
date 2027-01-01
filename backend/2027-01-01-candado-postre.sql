-- Candado del postre: se canjea desde el día siguiente a la visita, y no después de vencido.
-- Solo cambia la función que usa la pantalla de canje. No borra ni cambia datos.
create or replace function public.canjear_codigo(p_codigo text, p_canjeado_por text default null, p_notas text default null)
returns table(ok boolean, mensaje text, tipo codigo_tipo, resena_id uuid)
language plpgsql security definer set search_path = public
as $func$
#variable_conflict use_column
declare v_id uuid; v_tipo codigo_tipo; v_estado codigo_estado; v_vence timestamptz; v_visita date;
begin
  select c.id, c.tipo, c.estado, c.vence_at,
         coalesce((select max(i.fecha_visita) from public.encuesta_invitaciones i where i.codigo = c.codigo),
                  (c.emitido_at at time zone 'America/Costa_Rica')::date)
    into v_id, v_tipo, v_estado, v_vence, v_visita
    from public.codigos_cortesia c where c.codigo = p_codigo for update of c;
  if v_id is null then return query select false, 'Codigo no encontrado'::text, null::codigo_tipo, null::uuid; return; end if;
  if v_estado = 'canjeado' then return query select false, 'Codigo ya fue canjeado'::text, v_tipo, null::uuid; return; end if;
  if v_estado = 'expirado' or v_vence < now() then return query select false, 'Codigo expirado'::text, v_tipo, null::uuid; return; end if;
  if v_tipo = 'postre_cortesia' and v_visita >= (now() at time zone 'America/Costa_Rica')::date then
    return query select false, 'Este postre es para la próxima visita. El sistema lo deja canjear a partir de mañana.'::text, v_tipo, null::uuid; return;
  end if;
  update public.codigos_cortesia set estado='canjeado', canjeado_at=now(), canjeado_por=coalesce(p_canjeado_por, canjeado_por), notas=coalesce(p_notas, notas) where id = v_id;
  insert into public.eventos_metricas (tipo, metadata) values ('codigo_canjeado', jsonb_build_object('codigo_id', v_id, 'tipo', v_tipo));
  return query select true, 'Codigo canjeado OK'::text, v_tipo, (select resena_id from public.codigos_cortesia where id = v_id);
end $func$;
revoke all on function public.canjear_codigo(text,text,text) from public;
grant execute on function public.canjear_codigo(text,text,text) to anon, authenticated;
select 'Candado puesto' as listo;
