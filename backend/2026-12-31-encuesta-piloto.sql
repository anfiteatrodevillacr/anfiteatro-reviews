-- ══════════════════════════════════════════════════════════════════════════
-- Encuesta interna (piloto de un mes) — /encuesta
-- Proyecto: synmmfoiyzkdnyfaddpo. Idempotente: se puede volver a correr.
--
-- CÓMO SE REPARTE (encuesta_config.pct_interna):
--   100 → piloto: todas las invitaciones van a la encuesta interna.
--    40 → después del piloto: 40 % encuesta interna, 60 % Google y TripAdvisor.
-- El reparto es al azar y se decide al crear la invitación, ANTES de saber cómo
-- le fue al cliente. Así debe quedarse: escoger a los contentos lo prohíben
-- Google y TripAdvisor.
--
-- PREMIO: solo por la encuesta interna, con cualquier nota. Los primeros
-- `tope_postres_mes` del mes ganan un postre; los demás, un descuento. Quien va
-- a Google o TripAdvisor no recibe premio.
--
-- La visita la manda la invitación: a quien vino al tour se le pregunta por el
-- tour. Sin invitación (QR) la encuesta se guarda igual, sin premio.
--
-- PARA DESHACER: drop function crear_invitacion, responder_encuesta,
-- encuesta_estado, encuesta_clic, encuesta_resumen; drop table encuesta_respuestas, encuesta_invitaciones,
-- encuesta_config.
-- ══════════════════════════════════════════════════════════════════════════

begin;

alter type public.codigo_tipo add value if not exists 'descuento_proxima_visita';

create table if not exists public.encuesta_config (
  id smallint primary key default 1 check (id = 1),
  pct_interna smallint not null default 100 check (pct_interna between 0 and 100),
  tope_postres_mes integer not null default 50 check (tope_postres_mes >= 0),
  pct_descuento smallint not null default 5 check (pct_descuento between 0 and 100),
  dias_vigencia integer not null default 60 check (dias_vigencia > 0)
);
insert into public.encuesta_config (id) values (1) on conflict do nothing;

-- Sin nombre ni teléfono: eso se queda en el ERP. Acá solo viaja el token.
create table if not exists public.encuesta_invitaciones (
  token text primary key check (length(token) >= 16),
  visita text not null check (visita in ('tour','mesa','ambas','evento')),
  fecha_visita date not null,
  ruta text not null default 'interna' check (ruta in ('interna','publica')),
  creada_at timestamptz not null default now(),
  usada_at timestamptz,
  nota_minima smallint,
  premio text check (premio in ('postre','descuento')),
  codigo text,
  clic_at timestamptz,
  clic_destino text check (clic_destino in ('google','tripadvisor'))
);
create index if not exists encuesta_invitaciones_creada on public.encuesta_invitaciones (creada_at);

-- Fuente del reporte semanal. Las mismas notas van a `resenas` para el dashboard.
create table if not exists public.encuesta_respuestas (
  id bigint generated always as identity primary key,
  creada_at timestamptz not null default now(),
  visita text not null,
  con_invitacion boolean not null,
  tour smallint, servicio smallint, comida smallint, evento smallint,
  comentario text
);
create index if not exists encuesta_respuestas_creada on public.encuesta_respuestas (creada_at);

alter table public.encuesta_config enable row level security;
alter table public.encuesta_invitaciones enable row level security;
alter table public.encuesta_respuestas enable row level security;
revoke all on public.encuesta_config, public.encuesta_invitaciones, public.encuesta_respuestas from anon, authenticated;

alter table public.codigos_cortesia add column if not exists vence_at timestamptz;

-- ── Crear una invitación (solo el ERP). Devuelve el token del enlace ──
create or replace function public.crear_invitacion(p_visita text, p_fecha date)
returns text language sql volatile security definer set search_path = public as $f$
  insert into public.encuesta_invitaciones (token, visita, fecha_visita, ruta)
  select replace(gen_random_uuid()::text, '-', ''), p_visita, p_fecha,
         case when random() * 100 < c.pct_interna then 'interna' else 'publica' end
    from public.encuesta_config c where c.id = 1
  returning token;
$f$;

-- ── Anotar que tocó Google o TripAdvisor (no prueba que publicó) ──
create or replace function public.encuesta_clic(p_token text, p_destino text)
returns void language sql security definer set search_path = public as $f$
  update public.encuesta_invitaciones set clic_at = now(), clic_destino = p_destino
   where token = p_token and ruta = 'publica' and clic_at is null;
$f$;

-- ── Qué debe mostrar la página al abrir ──
create or replace function public.encuesta_estado(p_token text default null)
returns jsonb language sql stable security definer set search_path = public as $f$
  select jsonb_build_object(
    'ruta', coalesce(i.ruta, 'interna'),
    'premio', i.premio,
    'pct', c.pct_descuento,
    'visita', i.visita,
    'usada', i.usada_at is not null,
    'codigo', i.codigo)
  from public.encuesta_config c
  left join public.encuesta_invitaciones i on i.token = p_token
  where c.id = 1;
$f$;

-- ── Guardar la encuesta y, si corresponde, dar el postre ──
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
  v_mes timestamptz := date_trunc('month', now() at time zone 'America/Costa_Rica') at time zone 'America/Costa_Rica';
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

  if v_visita is null or v_visita not in ('tour','mesa','ambas','evento') then
    raise exception 'visita invalida';
  end if;
  if exists (select 1 from unnest(array[p_tour,p_servicio,p_comida,p_evento]) n where n not between 1 and 5) then
    raise exception 'nota fuera de rango';
  end if;
  if (v_visita in ('tour','ambas') and p_tour is null)
     or (v_visita in ('mesa','ambas') and (p_servicio is null or p_comida is null))
     or (v_visita = 'evento' and (p_evento is null or p_servicio is null)) then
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
  if v_visita = 'evento' then
    insert into public.resenas (canal, destino, estrellas, estrellas_servicio, comentario, idioma)
    values ('evento','privada', p_evento, p_servicio, v_coment, 'es');
  end if;

  insert into public.encuesta_respuestas (visita, con_invitacion, tour, servicio, comida, evento, comentario)
  values (v_visita, inv.token is not null, p_tour, p_servicio, p_comida, p_evento, v_coment);

  if inv.token is not null then
    v_min := least(p_tour, p_servicio, p_comida, p_evento);
    if inv.ruta = 'interna' then
      -- Un candado para que dos respuestas a la vez no se pasen del tope.
      perform pg_advisory_xact_lock(hashtext('encuesta_postres'));
      select count(*) into v_dados from public.encuesta_invitaciones
       where premio = 'postre' and usada_at >= v_mes;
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

-- ── Resumen para el reporte del lunes y la alerta del tope (solo el ERP) ──
create or replace function public.encuesta_resumen(p_desde date, p_hasta date)
returns jsonb language plpgsql security definer set search_path = public as $f$
declare
  cfg public.encuesta_config%rowtype;
  d timestamptz := p_desde::timestamp at time zone 'America/Costa_Rica';
  h timestamptz := (p_hasta + 1)::timestamp at time zone 'America/Costa_Rica';
  mes timestamptz := date_trunc('month', now() at time zone 'America/Costa_Rica') at time zone 'America/Costa_Rica';
  v_mes integer;
begin
  select * into cfg from public.encuesta_config where id = 1;
  -- Los postres vencidos dejan de servir desde aquí.
  update public.codigos_cortesia set estado = 'expirado'
   where vence_at < now() and estado not in ('canjeado','expirado');
  select count(*) into v_mes from public.encuesta_invitaciones where premio = 'postre' and usada_at >= mes;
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
                    'comida', round(avg(comida),1), 'evento', round(avg(evento),1))
                    from public.encuesta_respuestas where creada_at >= d and creada_at < h),
    'postres_mes', v_mes,
    'tope_mes', cfg.tope_postres_mes,
    'alerta', v_mes >= cfg.tope_postres_mes * 0.8);
end $f$;

-- Supabase da EXECUTE a anon por defecto: hay que quitárselo por nombre.
revoke all on function public.encuesta_estado(text) from public, anon, authenticated;
revoke all on function public.responder_encuesta(text,text,smallint,smallint,smallint,smallint,text) from public, anon, authenticated;
revoke all on function public.encuesta_resumen(date,date) from public, anon, authenticated;
grant execute on function public.encuesta_estado(text) to anon, authenticated, service_role;
grant execute on function public.responder_encuesta(text,text,smallint,smallint,smallint,smallint,text) to anon, authenticated, service_role;
grant execute on function public.encuesta_resumen(date,date) to service_role;
revoke all on function public.crear_invitacion(text,date) from public, anon, authenticated;
revoke all on function public.encuesta_clic(text,text) from public, anon, authenticated;
grant execute on function public.crear_invitacion(text,date) to service_role;
grant execute on function public.encuesta_clic(text,text) to anon, authenticated, service_role;
grant select on public.encuesta_respuestas to service_role;
grant select on public.encuesta_invitaciones to service_role;
grant select, update on public.encuesta_config to service_role;

commit;
