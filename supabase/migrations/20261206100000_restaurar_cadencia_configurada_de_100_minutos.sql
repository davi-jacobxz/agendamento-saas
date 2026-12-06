-- Restaura a cadência escolhida pela proprietária: 1h40 entre inícios.
-- A duração do serviço continua sendo independente da cadência.
update public.businesses
set slot_interval_minutes = 100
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