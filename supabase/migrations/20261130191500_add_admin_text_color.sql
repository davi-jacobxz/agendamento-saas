alter table public.businesses
  add column if not exists text_color text not null default '#14211f'
  check (text_color ~ '^#[0-9A-Fa-f]{6}$');

grant update (text_color) on public.businesses to authenticated;
