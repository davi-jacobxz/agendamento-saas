-- Corrige a disponibilidade da Ana Cléia: duração do serviço não é intervalo entre horários.
-- Mantém as durações cadastradas; remove apenas os intervalos extras indevidos e usa grade de 15 minutos.
update public.businesses
set slot_interval_minutes = 15
where slug = 'ana-cleia-nails';

update public.services s
set buffer_minutes = 0
from public.businesses b
where s.business_id = b.id
  and b.slug = 'ana-cleia-nails';

update public.appointments a
set intervalo_depois_min = 0
from public.businesses b
where a.business_id = b.id
  and b.slug = 'ana-cleia-nails';

-- Um horário só é válido se o serviço inteiro couber no expediente.
create or replace function app_private.slot_conflict(
  p_business_id uuid,
  p_professional_id uuid,
  p_inicio timestamptz,
  p_fim timestamptz,
  p_buffer int,
  p_slot_interval int,
  p_strict boolean
)
returns text
language plpgsql
stable
security definer
set search_path = ''
as $$
declare
  v_tz constant text := 'Europe/Lisbon';
  v_date date := (p_inicio at time zone 'Europe/Lisbon')::date;
  v_dow int := extract(dow from (p_inicio at time zone 'Europe/Lisbon')::date)::int;
begin
  if p_strict then
    if not exists (
      select 1 from public.working_hours wh
      where wh.professional_id = p_professional_id
        and wh.weekday = v_dow
        and p_inicio >= ((v_date + wh.start_time) at time zone v_tz)
        and p_fim <= ((v_date + wh.end_time) at time zone v_tz)
        and mod((extract(epoch from (p_inicio - ((v_date + wh.start_time) at time zone v_tz))) / 60)::int, p_slot_interval) = 0
    ) then return 'fora_do_horario'; end if;

    if exists (
      select 1 from public.blocked_times bt
      where bt.business_id = p_business_id
        and (bt.professional_id is null or bt.professional_id = p_professional_id)
        and tstzrange(bt.starts_at, bt.ends_at) && tstzrange(p_inicio, p_fim)
    ) then return 'bloqueado'; end if;
  end if;

  if exists (
    select 1 from public.appointments a
    where a.professional_id = p_professional_id
      and a.status = 'confirmado'
      and a.inicio between p_inicio - interval '2 days' and p_fim + interval '2 days'
      and tstzrange(a.inicio, a.fim + make_interval(mins => case when p_strict then a.intervalo_depois_min else 0 end))
          && tstzrange(p_inicio, p_fim + make_interval(mins => case when p_strict then p_buffer else 0 end))
  ) then return 'ocupado'; end if;

  return null;
end;
$$;

create or replace function public.get_available_slots(
  p_slug text,
  p_service_id uuid,
  p_professional_id uuid,
  p_data date
)
returns table (inicio timestamptz)
language plpgsql
volatile
security definer
set search_path = ''
as $$
declare
  b public.businesses;
  s public.services;
  v_dow int;
  v_ip text := app_private.ip_hash();
begin
  if v_ip is not null and not app_private.rate_hit('rd:' || v_ip, 600, interval '10 minutes') then
    raise exception 'muitas_tentativas' using errcode = 'P0001';
  end if;

  select * into b from public.businesses where slug = lower(coalesce(p_slug, ''));
  if not found or not app_private.business_available(b) then return; end if;

  select * into s from public.services
  where id = p_service_id and business_id = b.id and active;
  if not found or p_data is null then return; end if;

  v_dow := extract(dow from p_data)::int;

  return query
  select distinct g.slot as inicio
  from (
    select generate_series(
      (p_data + wh.start_time) at time zone 'Europe/Lisbon',
      ((p_data + wh.end_time) at time zone 'Europe/Lisbon') - make_interval(mins => s.duration_minutes),
      make_interval(mins => b.slot_interval_minutes)
    ) as slot, p.id as pid
    from public.professionals p
    join public.professional_services ps on ps.professional_id = p.id and ps.service_id = s.id
    join public.working_hours wh on wh.professional_id = p.id and wh.weekday = v_dow
    where p.business_id = b.id and p.active
      and (p_professional_id is null or p.id = p_professional_id)
  ) g
  where g.slot >= now() + make_interval(mins => b.min_notice_minutes)
    and g.slot <= now() + make_interval(days => b.max_advance_days)
    and app_private.slot_conflict(
      b.id, g.pid, g.slot,
      g.slot + make_interval(mins => s.duration_minutes),
      s.buffer_minutes, b.slot_interval_minutes, true
    ) is null
  order by 1;
end;
$$;