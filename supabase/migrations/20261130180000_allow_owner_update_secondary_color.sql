-- Permite que cada proprietaria atualize apenas a cor secundaria do seu negocio.
-- A politica businesses_owner_update ja restringe a linha ao negocio associado.
grant update (secondary_color) on public.businesses to authenticated;
