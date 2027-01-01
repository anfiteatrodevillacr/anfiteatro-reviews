-- ══════════════════════════════════════════════════════════════════════════
-- Encuesta por tipo de visita: agrega sala romántica, boda, evento corporativo
-- y evento familiar. Proyecto: synmmfoiyzkdnyfaddpo. Idempotente.
-- Va después de 2026-12-31-encuesta-piloto.sql y ANTES de publicar encuesta.html.
--
-- La nota de la sala o del evento viaja en p_evento: la función conserva su firma
-- y la página ya publicada sigue sirviendo mientras se actualiza.
--
-- PARA DESHACER: volver a correr 2026-12-31-encuesta-piloto.sql y poner la regla
-- encuesta_invitaciones_visita_check solo con tour, mesa, ambas y evento.
-- ══════════════════════════════════════════════════════════════════════════

begin;

alter table public.encuesta_invitaciones drop constraint if exists encuesta_invitaciones_visita_check;
alter table public.encuesta_invitaciones add constraint encuesta_invitaciones_visita_check
  check (visita in ('tour','mesa','ambas','evento','romantica','boda','corporativo','familiar'));

create or replace function public.responder_encuesta(
  p_token text, p_visita text,
  p_tour smallint default null, p_servicio smallint default null,
  p_comida smallint default null, p_evento smallint default null,
  p_comentario text default null
) returns jsonb language plpgsql security definer set search_path = public as $f$
declare
  cfg public.encuesta_config%rowtype;
  inv public.encuesta_invitaciones%rowtype;
  v_visita text := p_visita;
  v_nota_mesa smallint;
  v_min smallint;
  v_coment text := nullif(left(trim(coalesce(p_comentario,'')), 400), '');
  v_codigo text;
  v_dados integer;
  v_premio text;
  letras constant text := 'ABCDEFGHJKLMNPQRSTUVWXYZ23456789';
begin
  select * into cfg from public.encuesta_config where id = 1;

  if p_token is not null then
    select * into inv from public.encuesta_invitaciones where token = p_token for update;
    if found then
      if inv.usada_at is not null then
        return jsonb_build_object('estado','ya_contestada','codigo',inv.codigo,'premio',inv.premio,'pct',cfg.pct_descuento);
      end if;
      v_visita := inv.visita;      -- manda la invitación, no la dirección
    end if;
  end if;

  if v_visita is null or v_visita not in ('tour','mesa','ambas','evento','romantica','boda','corporativo','familiar') then
    raise exception 'visita invalida';
  end if;
  if exists (select 1 from unnest(array[p_tour,p_servicio,p_comida,p_evento]) n where n not between 1 and 5) then
    raise exception 'nota fuera de rango';
  end if;
  if (v_visita in ('tour','ambas') and p_tour is null)
     or (v_visita in ('mesa','ambas') and (p_servicio is null or p_comida is null))
     -- En eventos y sala romántica la comida es opcional: no siempre hay.
     or (v_visita in ('evento','boda','corporativo','familiar','romantica') and (p_evento is null or p_servicio is null))
     or (v_visita = 'romantica' and p_tour is null) then
    raise exception 'faltan notas';
  end if;

  v_nota_mesa := round((p_servicio + p_comida) / 2.0);

  -- «ambas» guarda una fila por área. El comentario va una sola vez, en la nota más baja.
  if v_visita in ('tour','ambas') then
    insert into public.resenas (canal, destino, estrellas, comentario, idioma)
    values ('cavernas','privada', p_tour,
            case when v_visita = 'tour' or p_tour <= least(p_servicio, p_comida) then v_coment end, 'es');
  end if;
  if v_visita in ('mesa','ambas') then
    insert into public.resenas (canal, destino, estrellas, estrellas_servicio, estrellas_comida, comentario, idioma)
    values ('restaurante','privada', v_nota_mesa, p_servicio, p_comida,
            case when v_visita = 'mesa' or p_tour > least(p_servicio, p_comida) then v_coment end, 'es');
  end if;
  -- Eventos y sala romántica: la nota va a eventos con su tipo al inicio del comentario;
  -- el tour de la sala a cavernas, y la comida, si la hubo, a restaurante.
  if v_visita in ('evento','boda','corporativo','familiar','romantica') then
    insert into public.resenas (canal, destino, estrellas, estrellas_servicio, comentario, idioma)
    values ('evento','privada', p_evento, p_servicio,
            nullif(concat_ws(': ', case v_visita when 'romantica' then 'Sala Romántica' when 'boda' then 'Boda'
              when 'corporativo' then 'Evento corporativo' when 'familiar' then 'Evento familiar' end, v_coment), ''), 'es');
    if v_visita = 'romantica' then
      insert into public.resenas (canal, destino, estrellas, idioma) values ('cavernas','privada', p_tour, 'es');
    end if;
    if p_comida is not null then
      insert into public.resenas (canal, destino, estrellas, estrellas_servicio, estrellas_comida, idioma)
      values ('restaurante','privada', v_nota_mesa, p_servicio, p_comida, 'es');
    end if;
  end if;

  insert into public.encuesta_respuestas (visita, con_invitacion, tour, servicio, comida, evento, comentario)
  values (v_visita, inv.token is not null, p_tour, p_servicio, p_comida, p_evento, v_coment);

  if inv.token is not null then
    v_min := least(p_tour, p_servicio, p_comida, p_evento);
    if inv.ruta = 'interna' then
      -- Un candado para que dos respuestas a la vez no se pasen del tope.
      perform pg_advisory_xact_lock(hashtext('premios_postre_cortesia'));
      v_dados := public.premios_del_mes('postre_cortesia');
      if v_dados < cfg.tope_postres_mes then v_premio := 'postre';
      elsif cfg.pct_descuento > 0 then v_premio := 'descuento';
      end if;
      while v_premio is not null loop
        select case v_premio when 'postre' then 'POSTRE-' else 'VUELVE' || cfg.pct_descuento || '-' end
               || string_agg(substr(letras, 1 + floor(random() * length(letras))::int, 1), '')
          into v_codigo from generate_series(1, 8);
        insert into public.codigos_cortesia (codigo, tipo, vence_at)
        values (v_codigo,
                (case v_premio when 'postre' then 'postre_cortesia' else 'descuento_proxima_visita' end)::codigo_tipo,
                now() + make_interval(days => cfg.dias_vigencia))
        on conflict (codigo) do nothing;
        exit when found;
      end loop;
    end if;
    update public.encuesta_invitaciones
       set usada_at = now(), codigo = v_codigo, premio = v_premio, nota_minima = v_min where token = inv.token;
  end if;

  return jsonb_build_object('estado','ok','codigo',v_codigo,'premio',v_premio,'pct',cfg.pct_descuento,'dias',cfg.dias_vigencia);
end $f$;

create or replace function public.encuesta_resumen(p_desde date, p_hasta date)
returns jsonb language plpgsql security definer set search_path = public as $f$
declare
  cfg public.encuesta_config%rowtype;
  d timestamptz := p_desde::timestamp at time zone 'America/Costa_Rica';
  h timestamptz := (p_hasta + 1)::timestamp at time zone 'America/Costa_Rica';
  v_mes integer;
begin
  select * into cfg from public.encuesta_config where id = 1;
  -- Los postres vencidos dejan de servir desde aquí.
  update public.codigos_cortesia set estado = 'expirado'
   where vence_at < now() and estado not in ('canjeado','expirado');
  v_mes := public.premios_del_mes('postre_cortesia');
  return jsonb_build_object(
    'pct_interna', cfg.pct_interna,
    'invitaciones_internas', (select count(*) from public.encuesta_invitaciones where ruta = 'interna' and creada_at >= d and creada_at < h),
    'invitaciones_publicas', (select count(*) from public.encuesta_invitaciones where ruta = 'publica' and creada_at >= d and creada_at < h),
    'clics_google', (select count(*) from public.encuesta_invitaciones where clic_destino = 'google' and clic_at >= d and clic_at < h),
    'clics_tripadvisor', (select count(*) from public.encuesta_invitaciones where clic_destino = 'tripadvisor' and clic_at >= d and clic_at < h),
    'contestadas', (select count(*) from public.encuesta_invitaciones where usada_at >= d and usada_at < h),
    'notas_bajas', (select count(*) from public.encuesta_invitaciones where usada_at >= d and usada_at < h and nota_minima <= 3),
    'descuentos_dados', (select count(*) from public.encuesta_invitaciones where premio = 'descuento' and usada_at >= d and usada_at < h),
    'postres_dados', (select count(*) from public.encuesta_invitaciones where premio = 'postre' and usada_at >= d and usada_at < h),
    'postres_usados', (select count(*) from public.codigos_cortesia c join public.encuesta_invitaciones i on i.codigo = c.codigo
                        where i.premio = 'postre' and c.canjeado_at >= d and c.canjeado_at < h),
    'sin_invitacion', (select count(*) from public.encuesta_respuestas where not con_invitacion and creada_at >= d and creada_at < h),
    'promedios', (select jsonb_build_object('tour', round(avg(tour),1), 'servicio', round(avg(servicio),1),
                    'comida', round(avg(comida),1), 'evento', round(avg(evento) filter (where visita <> 'romantica'),1),
                    'romantica', round(avg(evento) filter (where visita = 'romantica'),1))
                    from public.encuesta_respuestas where creada_at >= d and creada_at < h),
    'postres_mes', v_mes,
    'tope_mes', cfg.tope_postres_mes,
    'alerta', v_mes >= cfg.tope_postres_mes * 0.8,
    'tours_mes', public.premios_del_mes('tour_cortesia'),
    'tope_tours', cfg.tope_tours_mes,
    'alerta_tours', public.premios_del_mes('tour_cortesia') >= cfg.tope_tours_mes * 0.8);
end $f$;

commit;
