-- Mantem o fim do expediente como limite superior da grade de INICIOS.
-- Com inicio 09:00, fim 18:00 e cadencia 100 min, o ultimo inicio e 17:20.
-- A duracao do servico pode ultrapassar o fim do expediente.
-- Nenhum registro de appointments e alterado por esta migration.

create or replace function public.get_available_slots(
  p_slug text, p_service_id uuid, p_professional_id uuid, p_data date
)
returns table (inicio timestamptz)
language plpgsql volatile security definer set search_path = ''
as $function$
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
  select * into s from public.services where id = p_service_id and business_id = b.id and active;
  if not found or p_data is null then return; end if;
  v_dow := extract(dow from p_data)::int;
  return query
  select distinct g.slot as inicio
  from (
    select generate_series(
      (p_data + wh.start_time) at time zone 'Europe/Lisbon',
      (p_data + wh.end_time) at time zone 'Europe/Lisbon',
      make_interval(mins => greatest(b.slot_interval_minutes, 1))
    ) as slot, p.id as pid
    from public.professionals p
    join public.professional_services ps on ps.professional_id = p.id and ps.service_id = s.id
    join public.working_hours wh on wh.professional_id = p.id and wh.business_id = b.id and wh.weekday = v_dow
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
$function$;