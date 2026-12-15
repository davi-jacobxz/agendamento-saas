-- Cancelamento individual por token de alta entropia.
-- A migration é aditiva: não altera nem remove marcações existentes.
create table if not exists public.appointment_cancel_tokens (
  token_hash text primary key,
  appointment_id uuid not null references public.appointments(id) on delete restrict,
  expires_at timestamptz not null default (now() + interval '90 days'),
  used_at timestamptz,
  created_at timestamptz not null default now()
);

create index if not exists appointment_cancel_tokens_appointment_idx
  on public.appointment_cancel_tokens (appointment_id);

alter table public.appointment_cancel_tokens enable row level security;
revoke all on table public.appointment_cancel_tokens from public, anon, authenticated;

create or replace function public.book_appointment(
  p_slug text, p_service_id uuid, p_professional_id uuid, p_inicio timestamptz,
  p_nome text, p_telefone text, p_consentimento boolean, p_website text default null)
returns jsonb language plpgsql volatile security definer set search_path = '' as $$
declare
  b public.businesses;
  v_tel text;
  v_hdr json;
  v_ip text;
  v_tel_key text;
  v_ip_key text;
  v_res jsonb;
  v_token text;
  v_appointment_id uuid;
begin
  if coalesce(p_website, '') <> '' then
    return app_private.err('invalido', 'Pedido inválido.');
  end if;

  select * into b from public.businesses where slug = lower(coalesce(p_slug, ''));
  if not found or not app_private.business_available(b) then
    return app_private.err('indisponivel', 'Serviço indisponível.');
  end if;

  v_tel := app_private.normalize_phone(p_telefone);
  if v_tel is null then
    return app_private.err('telefone_invalido', 'Indique um número de telefone válido.');
  end if;

  v_tel_key := 'tel:' || encode(sha256(convert_to(v_tel, 'utf8')), 'hex');
  begin
    v_hdr := nullif(current_setting('request.headers', true), '')::json;
  exception when others then v_hdr := null;
  end;
  v_ip := nullif(btrim(split_part(coalesce(v_hdr->>'x-forwarded-for', ''), ',', 1)), '');

  if (select count(*) from app_private.rate_events
      where bucket = v_tel_key and created_at > now() - interval '1 hour') >= 5 then
    return app_private.err('muitas_tentativas', 'Demasiadas tentativas. Tente novamente mais tarde.');
  end if;
  insert into app_private.rate_events (bucket) values (v_tel_key);

  if v_ip is not null then
    v_ip_key := 'ip:' || encode(sha256(convert_to(v_ip, 'utf8')), 'hex');
    if (select count(*) from app_private.rate_events
        where bucket = v_ip_key and created_at > now() - interval '1 hour') >= 30 then
      return app_private.err('muitas_tentativas', 'Demasiadas tentativas. Tente novamente mais tarde.');
    end if;
    insert into app_private.rate_events (bucket) values (v_ip_key);
  end if;

  -- Mantém o limite global por negócio contra pedidos distribuídos.
  if (select count(*) from app_private.rate_events
      where bucket = 'bizok:' || b.id::text and created_at > now() - interval '1 hour') >= 40 then
    return app_private.err('muitas_tentativas', 'Este negócio está a receber muitos pedidos. Tente novamente daqui a pouco.');
  end if;

  -- Mantém o limite de cinco marcações futuras por telefone e negócio.
  if (select count(*) from public.appointments a
      where a.business_id = b.id and a.telefone = v_tel and a.status = 'confirmado' and a.inicio > now()) >= 5 then
    return app_private.err('limite_marcacoes', 'Já tem 5 marcações futuras neste negócio. Para marcar mais, contacte o negócio.');
  end if;

  if random() < 0.02 then
    delete from app_private.rate_events where created_at < now() - interval '2 days';
  end if;

  v_res := app_private.create_appointment(b, p_service_id, p_professional_id, p_inicio,
                                          p_nome, v_tel, p_consentimento, false);
  if coalesce((v_res->>'ok')::boolean, false) then
    insert into app_private.rate_events (bucket) values ('bizok:' || b.id::text);

    v_appointment_id := (v_res->'marcacao'->>'id')::uuid;
    v_token := encode(extensions.gen_random_bytes(32), 'hex');
    insert into public.appointment_cancel_tokens (token_hash, appointment_id)
    values (encode(sha256(convert_to(v_token, 'utf8')), 'hex'), v_appointment_id);

    return v_res || jsonb_build_object('cancel_token', v_token);
  end if;

  return v_res;
end $$;
create or replace function public.cancel_appointment_with_token(p_token text)
returns jsonb language plpgsql volatile security definer set search_path = '' as $$
declare
  v_hash text;
  v_appointment_id uuid;
  v_status text;
begin
  if p_token is null or p_token !~ '^[a-f0-9]{64}$' then
    return jsonb_build_object('ok', false, 'mensagem', 'Este link é inválido ou já não está disponível.');
  end if;

  v_hash := encode(sha256(convert_to(p_token, 'utf8')), 'hex');
  select appointment_id into v_appointment_id
  from public.appointment_cancel_tokens
  where token_hash = v_hash and used_at is null and expires_at > now()
  for update;

  if v_appointment_id is null then
    return jsonb_build_object('ok', false, 'mensagem', 'Este link é inválido, expirou ou já foi utilizado.');
  end if;

  update public.appointments
  set status = 'cancelado', cancelado_em = now()
  where id = v_appointment_id and status = 'confirmado' and inicio > now()
  returning status into v_status;

  update public.appointment_cancel_tokens set used_at = now() where token_hash = v_hash;

  if v_status is null then
    return jsonb_build_object('ok', false, 'mensagem', 'Esta marcação já não pode ser cancelada por este link.');
  end if;

  return jsonb_build_object('ok', true, 'mensagem', 'A sua marcação foi cancelada com sucesso.');
end $$;

revoke all on function public.cancel_appointment_with_token(text) from public, anon, authenticated;
grant execute on function public.cancel_appointment_with_token(text) to anon, authenticated;
revoke all on function public.book_appointment(text, uuid, uuid, timestamptz, text, text, boolean, text) from public, anon, authenticated;
grant execute on function public.book_appointment(text, uuid, uuid, timestamptz, text, text, boolean, text) to anon, authenticated;
