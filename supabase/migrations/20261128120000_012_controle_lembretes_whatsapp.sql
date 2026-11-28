-- Controle central de acesso aos lembretes WhatsApp por negócio.
-- Por segurança, todos os negócios começam desativados até o super admin autorizar.
alter table public.businesses
  add column if not exists whatsapp_reminders_enabled boolean not null default false;

drop function if exists public.admin_list_businesses();

create function public.admin_list_businesses()
returns table (
  id uuid, slug text, name text, contacto text, status text, paid_until timestamptz,
  created_at timestamptz, total_marcacoes bigint, disponivel boolean,
  whatsapp_reminders_enabled boolean
)
language plpgsql stable security definer set search_path = '' as $$
begin
  if not app_private.is_super_admin() then
    raise exception 'forbidden' using errcode = '42501';
  end if;

  return query
  select
    b.id, b.slug, b.name, b.contacto, b.status, b.paid_until, b.created_at,
    (select count(*) from public.appointments a where a.business_id = b.id),
    app_private.business_available(b),
    b.whatsapp_reminders_enabled
  from public.businesses b
  order by b.created_at desc;
end
$$;

create or replace function public.admin_set_whatsapp_reminders(
  p_business_id uuid,
  p_enabled boolean
)
returns void
language plpgsql volatile security definer set search_path = '' as $$
declare
  v_count integer;
begin
  if not app_private.is_super_admin() then
    raise exception 'forbidden' using errcode = '42501';
  end if;

  update public.businesses
     set whatsapp_reminders_enabled = coalesce(p_enabled, false)
   where id = p_business_id;
  get diagnostics v_count = row_count;

  if v_count = 0 then
    raise exception 'business_not_found' using errcode = 'P0002';
  end if;

  insert into public.audit_log (actor_id, business_id, action, details)
  values (
    (select auth.uid()),
    p_business_id,
    case when p_enabled then 'enable_whatsapp_reminders' else 'disable_whatsapp_reminders' end,
    jsonb_build_object('enabled', coalesce(p_enabled, false))
  );
end
$$;

revoke all on function public.admin_list_businesses() from public, anon, authenticated;
revoke all on function public.admin_set_whatsapp_reminders(uuid, boolean) from public, anon, authenticated;
grant execute on function public.admin_list_businesses() to authenticated;
grant execute on function public.admin_set_whatsapp_reminders(uuid, boolean) to authenticated;
