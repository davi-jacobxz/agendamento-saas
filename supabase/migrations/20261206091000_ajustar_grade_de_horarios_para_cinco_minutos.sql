-- Grade de 5 minutos: permite que a próxima marcação comece exatamente quando termina um serviço
-- com duração múltipla de 5 minutos, sem criar um intervalo artificial.
update public.businesses
set slot_interval_minutes = 5
where slug = 'ana-cleia-nails';