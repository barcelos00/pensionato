-- Optional migration for occupancy conflict protection and payment proof URLs.
-- Run after financeiro-locacoes.sql and security-hardening.sql.

alter table public.recebimentos
  add column if not exists comprovante_url text;

alter table public.despesas
  add column if not exists comprovante_url text;

create or replace function public.validar_conflito_locacao()
returns trigger
language plpgsql
security invoker
set search_path = ''
as $$
declare
  modalidade text;
  conflito bigint;
begin
  select locacao_modalidade into modalidade
  from (
    select l.modalidade as locacao_modalidade
    from public.locacoes l
    where l.id <> coalesce(new.id, 0)
      and l.quarto_id = new.quarto_id
      and l.status = 'ativa'
      and l.data_inicio < new.data_fim
      and case
        when l.modalidade = 'diaria' then l.data_fim > new.data_inicio
        else l.data_fim >= new.data_inicio
      end
    limit 1
  ) as conflito_locacao;

  if modalidade is not null then
    raise exception 'Esta acomodação já está ocupada no período informado.';
  end if;
  return new;
end;
$$;

drop trigger if exists locacoes_validar_conflito on public.locacoes;
create trigger locacoes_validar_conflito
  before insert or update of quarto_id, data_inicio, data_fim, status
  on public.locacoes
  for each row execute function public.validar_conflito_locacao();

update storage.buckets
set allowed_mime_types =
  array[
    'image/jpeg',
    'image/png',
    'image/webp',
    'image/gif',
    'image/avif',
    'image/heic',
    'image/heif',
    'image/bmp',
    'application/pdf'
  ]
where id = 'pensionato-uploads';
