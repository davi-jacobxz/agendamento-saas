-- A grade passa a usar 30 minutos por padrão em todos os negócios existentes.
-- A duração do serviço continua a determinar o horário final real.
-- Nenhum agendamento existente é alterado.
alter table public.businesses
  alter column slot_interval_minutes set default 30;

update public.businesses
set slot_interval_minutes = 30
where slot_interval_minutes is distinct from 30;

-- Aplica o intervalo mínimo entre inícios tanto às marcações públicas como às manuais.
-- A sobreposição continua a considerar a duração real do serviço.
-- Marcações manuais continuam a poder ficar fora do expediente, mas não podem
-- sobrepor-se nem começar antes do intervalo mínimo após outra marcação.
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
begin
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

  -- Intervalo mínimo entre os horários de início (30 min por padrão).
  -- A igualdade exata é permitida; a duração do serviço é validada abaixo.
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

  -- Impede sobreposição com a duração real e preserva os buffers públicos existentes.
  if exists (
    select 1
    from public.appointments a
    where a.business_id = p_business_id
      and a.professional_id = p_professional_id
      and a.status = 'confirmado'
      and a.inicio between p_inicio - interval '2 days' and p_fim + interval '2 days'
      and tstzrange(
        a.inicio,
        a.fim + make_interval(mins => case when p_strict then a.intervalo_depois_min else 0 end)
      ) && tstzrange(
        p_inicio,
        p_fim + make_interval(mins => case when p_strict then coalesce(p_buffer, 0) else 0 end)
      )
  ) then
    return 'ocupado';
  end if;

  return null;
end;
$function$;
