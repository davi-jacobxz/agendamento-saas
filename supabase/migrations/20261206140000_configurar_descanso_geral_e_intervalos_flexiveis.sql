-- Flexibiliza a cadência configurável e ativa o descanso geral do estabelecimento.
-- O descanso geral e o descanso específico do serviço não se somam:
-- prevalece o maior dos dois para evitar duplicar a mesma pausa.
-- Nenhuma marcação existente é alterada.

alter table public.businesses
  drop constraint if exists businesses_slot_interval_minutes_check;

alter table public.businesses
  add constraint businesses_slot_interval_minutes_check
  check (slot_interval_minutes between 5 and 180 and mod(slot_interval_minutes, 5) = 0);

create or replace function app_private.slot_conflict(
  p_business_id uuid,
  p_professional_id uuid,
  p_inicio timestamptz,
  p_fim timestamptz,
  p_buffer integer,
  p_slot_interval integer,
  p_strict boolean
)
returns text
language plpgsql
stable
security definer
set search_path = ''
as $function$
declare
  v_tz constant text := 'Europe/Lisbon';
  v_date date := (p_inicio at time zone 'Europe/Lisbon')::date;
  v_dow int := extract(dow from (p_inicio at time zone 'Europe/Lisbon')::date)::int;
  v_interval integer := greatest(coalesce(p_slot_interval, 30), 1);
  v_business_rest integer := 0;
  v_new_rest integer := greatest(coalesce(p_buffer, 0), 0);
begin
  select coalesce(b.buffer_minutes, 0)
    into v_business_rest
  from public.businesses b
  where b.id = p_business_id;

  v_new_rest := greatest(v_new_rest, coalesce(v_business_rest, 0));

  if p_strict then
    if not exists (
      select 1
      from public.working_hours wh
      where wh.business_id = p_business_id
        and wh.professional_id = p_professional_id
        and wh.weekday = v_dow
        and p_inicio >= ((v_date + wh.start_time) at time zone v_tz)
        and p_inicio <= ((v_date + wh.end_time) at time zone v_tz)
        and (
          p_inicio = ((v_date + wh.end_time) at time zone v_tz)
          or mod(
            (extract(epoch from (p_inicio - ((v_date + wh.start_time) at time zone v_tz))) / 60)::int,
            v_interval
          ) = 0
        )
    ) then
      return 'fora_do_horario';
    end if;

    if exists (
      select 1
      from public.blocked_times bt
      where bt.business_id = p_business_id
        and (bt.professional_id is null or bt.professional_id = p_professional_id)
        and tstzrange(bt.starts_at, bt.ends_at) && tstzrange(p_inicio, p_fim)
    ) then
      return 'bloqueado';
    end if;
  end if;

  if exists (
    select 1
    from public.appointments a
    where a.business_id = p_business_id
      and a.professional_id = p_professional_id
      and a.status = 'confirmado'
      and a.inicio > p_inicio - make_interval(mins => v_interval)
      and a.inicio < p_inicio + make_interval(mins => v_interval)
  ) then
    return 'ocupado';
  end if;

  if exists (
    select 1
    from public.appointments a
    where a.business_id = p_business_id
      and a.professional_id = p_professional_id
      and a.status = 'confirmado'
      and a.inicio between p_inicio - interval '2 days' and p_fim + interval '2 days'
      and tstzrange(
        a.inicio,
        a.fim + make_interval(mins => greatest(coalesce(a.intervalo_depois_min, 0), coalesce(v_business_rest, 0)))
      ) && tstzrange(
        p_inicio,
        p_fim + make_interval(mins => v_new_rest)
      )
  ) then
    return 'ocupado';
  end if;

  return null;
end;
$function$;

create or replace function app_private.create_appointment(
  b public.businesses,
  p_service_id uuid,
  p_professional_id uuid,
  p_inicio timestamptz,
  p_nome text,
  p_telefone text,
  p_consentimento boolean,
  p_manual boolean
)
returns jsonb
language plpgsql
security definer
set search_path = ''
as $function$
declare
  s public.services;
  v_nome text := btrim(coalesce(p_nome, ''));
  v_fim timestamptz;
  v_rest integer;
  r record;
  v_code text;
  v_found boolean := false;
  v_busy boolean := false;
  v_id uuid;
  v_prof_name text;
begin
  if p_inicio is null then return app_private.err('invalido', 'Pedido inválido.'); end if;
  if char_length(v_nome) < 2 or char_length(v_nome) > 100 then
    return app_private.err('nome_invalido', 'Indique um nome válido.');
  end if;
  if not p_manual and not coalesce(p_consentimento, false) then
    return app_private.err('consentimento_necessario', 'É necessário aceitar o uso do telefone para confirmar a marcação.');
  end if;

  select * into s from public.services where id = p_service_id and business_id = b.id and active;
  if not found then return app_private.err('servico_invalido', 'Serviço indisponível.'); end if;

  v_fim := p_inicio + make_interval(mins => s.duration_minutes);
  v_rest := greatest(coalesce(s.buffer_minutes, 0), coalesce(b.buffer_minutes, 0));

  if not p_manual then
    if p_inicio < now() then
      return app_private.err('no_passado', 'Esse horário já passou. Escolha outro.');
    end if;
    if p_inicio < now() + make_interval(mins => b.min_notice_minutes) then
      return app_private.err('antecedencia_minima', 'Esse horário já não tem antecedência suficiente. Escolha outro.');
    end if;
    if p_inicio > now() + make_interval(days => b.max_advance_days) then
      return app_private.err('antecedencia_maxima', 'Ainda não é possível marcar para essa data.');
    end if;
  end if;

  for r in
    select pr.id, pr.name from public.professionals pr
    join public.professional_services ps on ps.professional_id = pr.id and ps.service_id = s.id
    where pr.business_id = b.id and pr.active
      and (p_professional_id is null or pr.id = p_professional_id)
    order by pr.position, pr.id
  loop
    v_found := true;
    perform pg_advisory_xact_lock(hashtextextended(r.id::text, 0));
    v_code := app_private.slot_conflict(b.id, r.id, p_inicio, v_fim, v_rest, b.slot_interval_minutes, not p_manual);
    if v_code is null then
      begin
        insert into public.appointments (business_id, professional_id, service_id, inicio, fim,
                                         nome_cliente, telefone, origem, consentimento_em, intervalo_depois_min)
        values (b.id, r.id, s.id, p_inicio, v_fim, v_nome, p_telefone,
                case when p_manual then 'manual' else 'publico' end,
                case when coalesce(p_consentimento, false) then now() end, v_rest)
        returning id into v_id;
        v_prof_name := r.name;
        exit;
      exception when exclusion_violation then
        v_code := 'ocupado';
      end;
    end if;
    if v_code in ('ocupado', 'bloqueado') then v_busy := true; end if;
  end loop;

  if v_id is null then
    if not v_found then
      return app_private.err('profissional_invalido', 'Profissional indisponível para este serviço.');
    elsif v_busy then
      return app_private.err('slot_taken', 'Esse horário acabou de ser ocupado. Escolha outro.');
    else
      return app_private.err('fora_do_horario', 'Esse horário não está disponível. Escolha outro.');
    end if;
  end if;

  return jsonb_build_object(
    'ok', true,
    'marcacao', jsonb_build_object(
      'id', v_id, 'inicio', p_inicio, 'fim', v_fim, 'servico', s.name,
      'duracao_minutos', s.duration_minutes, 'preco_cents', s.price_cents,
      'profissional', v_prof_name, 'nome_cliente', v_nome),
    'negocio', b.name,
    'mensagem_confirmacao', b.confirmation_message,
    'whatsapp', b.whatsapp);
end $function$;

create or replace function public.get_available_slots(
  p_slug text,
  p_service_id uuid,
  p_professional_id uuid,
  p_data date
)
returns table(inicio timestamptz)
language plpgsql
security definer
set search_path = ''
as $function$
declare
  b public.businesses;
  s public.services;
  v_dow int;
  v_ip text := app_private.ip_hash();
  v_rest integer;
begin
  if v_ip is not null and not app_private.rate_hit('rd:' || v_ip, 600, interval '10 minutes') then
    raise exception 'muitas_tentativas' using errcode = 'P0001';
  end if;

  select * into b
  from public.businesses
  where slug = lower(coalesce(p_slug, ''));

  if not found or not app_private.business_available(b) then
    return;
  end if;

  select * into s
  from public.services
  where id = p_service_id
    and business_id = b.id
    and active;

  if not found or p_data is null then
    return;
  end if;

  v_dow := extract(dow from p_data)::int;
  v_rest := greatest(coalesce(s.buffer_minutes, 0), coalesce(b.buffer_minutes, 0));

  return query
  select distinct g.slot as inicio
  from (
    select
      generate_series(
        (p_data + wh.start_time) at time zone 'Europe/Lisbon',
        (p_data + wh.end_time) at time zone 'Europe/Lisbon',
        make_interval(mins => greatest(b.slot_interval_minutes, 5))
      ) as slot,
      p.id as pid
    from public.professionals p
    join public.professional_services ps
      on ps.professional_id = p.id
     and ps.service_id = s.id
    join public.working_hours wh
      on wh.professional_id = p.id
     and wh.business_id = b.id
     and wh.weekday = v_dow
    where p.business_id = b.id
      and p.active
      and (p_professional_id is null or p.id = p_professional_id)
  ) g
  where g.slot >= now() + make_interval(mins => b.min_notice_minutes)
    and g.slot <= now() + make_interval(days => b.max_advance_days)
    and app_private.slot_conflict(
      b.id,
      g.pid,
      g.slot,
      g.slot + make_interval(mins => s.duration_minutes),
      v_rest,
      b.slot_interval_minutes,
      true
    ) is null
  order by 1;
end;
$function$;
