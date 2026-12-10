-- Run after financeiro-locacoes.sql and security-hardening.sql.

alter table public.recebimentos
  add column if not exists comprovante_path text;

alter table public.despesas
  add column if not exists comprovante_path text;

grant update (comprovante_path) on public.recebimentos, public.despesas to authenticated;
grant update (data_fim) on public.locacoes to authenticated;
grant update (valor, descricao, atualizado_em) on public.recebimentos to authenticated;

update storage.buckets
set allowed_mime_types = array[
  'image/jpeg',
  'image/png',
  'image/webp',
  'image/gif',
  'image/avif',
  'image/heic',
  'image/heif',
  'image/bmp'
]
where id = 'pensionato-uploads';

insert into storage.buckets (id, name, public, file_size_limit, allowed_mime_types)
values (
  'pensionato-private-documents',
  'pensionato-private-documents',
  false,
  10485760,
  array['image/jpeg', 'image/png', 'image/webp', 'application/pdf']
)
on conflict (id) do update
set public = false,
    file_size_limit = excluded.file_size_limit,
    allowed_mime_types = excluded.allowed_mime_types;

drop policy if exists "Administrators read pensionato documents" on storage.objects;
create policy "Administrators read pensionato documents"
  on storage.objects for select
  to authenticated
  using (
    bucket_id = 'pensionato-private-documents'
    and public.is_pensionato_admin()
  );

drop policy if exists "Administrators upload pensionato documents" on storage.objects;
create policy "Administrators upload pensionato documents"
  on storage.objects for insert
  to authenticated
  with check (
    bucket_id = 'pensionato-private-documents'
    and public.is_pensionato_admin()
  );

drop policy if exists "Administrators delete pensionato documents" on storage.objects;
create policy "Administrators delete pensionato documents"
  on storage.objects for delete
  to authenticated
  using (
    bucket_id = 'pensionato-private-documents'
    and public.is_pensionato_admin()
  );

create or replace function public.validar_conflito_locacao()
returns trigger
language plpgsql
security invoker
set search_path = ''
as $$
begin
  perform pg_advisory_xact_lock(new.quarto_id);

  if exists (
    select 1
    from public.locacoes as locacao
    where locacao.id <> coalesce(new.id, 0)
      and locacao.quarto_id = new.quarto_id
      and locacao.status = 'ativa'
      and locacao.data_inicio < case
        when new.modalidade = 'mensal' then new.data_fim + 1
        else new.data_fim
      end
      and case
        when locacao.modalidade = 'mensal' then locacao.data_fim + 1
        else locacao.data_fim
      end > new.data_inicio
  ) then
    raise exception 'Esta acomodação já está ocupada no período informado.';
  end if;

  return new;
end;
$$;

drop trigger if exists locacoes_validar_conflito on public.locacoes;
create trigger locacoes_validar_conflito
  before insert or update of quarto_id, modalidade, data_inicio, data_fim, status
  on public.locacoes
  for each row execute function public.validar_conflito_locacao();

create or replace function public.renovar_locacao_financeira(
  p_locacao_id bigint,
  p_data_fim date
)
returns jsonb
language plpgsql
security invoker
set search_path = ''
as $$
declare
  v_locacao public.locacoes%rowtype;
  v_mes date;
  v_dias_mes integer;
  v_dias_novos integer;
  v_valor_novo numeric(10,2);
  v_valor_pago numeric(10,2);
  v_valor_restante numeric(10,2);
  v_inicio_periodo date;
  v_fim_periodo date;
  v_inicio_adicional date;
  v_vencimento date;
  v_chave text;
  v_cobranca_pendente_id bigint;
  v_cobrancas integer := 0;
  v_cobrancas_atualizadas integer := 0;
  v_hoje date := timezone('America/Sao_Paulo', now())::date;
begin
  if not public.is_pensionato_admin() then
    raise exception 'Apenas um administrador pode renovar locações.';
  end if;
  if p_locacao_id is null or p_data_fim is null then
    raise exception 'Informe a locação e a nova data final.';
  end if;

  select *
    into v_locacao
    from public.locacoes
    where id = p_locacao_id
      and status = 'ativa';
  if not found then
    raise exception 'A locação não foi encontrada ou não está ativa.';
  end if;

  perform pg_advisory_xact_lock(v_locacao.quarto_id);

  select *
    into v_locacao
    from public.locacoes
    where id = p_locacao_id
      and status = 'ativa'
    for update;
  if not found then
    raise exception 'A locação não foi encontrada ou não está ativa.';
  end if;
  if p_data_fim <= v_locacao.data_fim then
    raise exception 'A nova data final deve ser posterior à data atual.';
  end if;

  if exists (
    select 1
    from public.locacoes as outra
    where outra.id <> v_locacao.id
      and outra.quarto_id = v_locacao.quarto_id
      and outra.status = 'ativa'
      and outra.data_inicio < case
        when v_locacao.modalidade = 'mensal' then p_data_fim + 1
        else p_data_fim
      end
      and case
        when outra.modalidade = 'mensal' then outra.data_fim + 1
        else outra.data_fim
      end > v_locacao.data_inicio
  ) then
    raise exception 'A acomodação já possui outra locação ativa no período solicitado.';
  end if;

  if v_locacao.modalidade = 'diaria' then
    select
      coalesce(sum(valor) filter (where status = 'Pago'), 0),
      (array_agg(id order by id) filter (where status = 'Pendente'))[1]
      into v_valor_pago, v_cobranca_pendente_id
      from public.recebimentos
      where locacao_id = v_locacao.id
        and categoria = 'diaria'
        and status in ('Pago', 'Pendente');

    v_valor_novo := round(v_locacao.valor * (p_data_fim - v_locacao.data_inicio), 2);
    v_valor_restante := greatest(0, v_valor_novo - v_valor_pago);

    if v_cobranca_pendente_id is not null and v_valor_restante > 0 then
      update public.recebimentos
        set valor = v_valor_restante,
            descricao = case
              when v_valor_pago > 0 then 'Extensão da estadia'
              else 'Estadia de ' || (p_data_fim - v_locacao.data_inicio)::text || ' noites'
            end,
            atualizado_em = now()
        where id = v_cobranca_pendente_id;
      update public.recebimentos
        set status = 'Cancelado', atualizado_em = now()
        where locacao_id = v_locacao.id
          and categoria = 'diaria'
          and status = 'Pendente'
          and id <> v_cobranca_pendente_id;
      v_cobrancas_atualizadas := v_cobrancas_atualizadas + 1;
    elsif v_cobranca_pendente_id is not null then
      update public.recebimentos
        set status = 'Cancelado', atualizado_em = now()
        where locacao_id = v_locacao.id
          and categoria = 'diaria'
          and status = 'Pendente';
      v_cobrancas_atualizadas := v_cobrancas_atualizadas + 1;
    elsif v_valor_restante > 0 then
      insert into public.recebimentos (
        locacao_id, inquilino_id, categoria, descricao, valor, data_vencimento,
        mes_referencia, forma_pagamento, chave_unica
      )
      values (
        v_locacao.id,
        v_locacao.inquilino_id,
        'diaria',
        case
          when v_valor_pago > 0 then 'Extensão da estadia'
          else 'Estadia de ' || (p_data_fim - v_locacao.data_inicio)::text || ' noites'
        end,
        v_valor_restante,
        greatest(v_locacao.data_fim, v_hoje),
        to_char(v_locacao.data_fim, 'YYYY-MM'),
        v_locacao.forma_pagamento,
        'locacao:' || v_locacao.id || ':diaria:renovacao:' || p_data_fim::text
      );
      v_cobrancas := v_cobrancas + 1;
    end if;
  else
    v_inicio_adicional := v_locacao.data_fim + 1;
    v_mes := date_trunc('month', v_inicio_adicional)::date;

    while v_mes <= date_trunc('month', p_data_fim)::date loop
      v_dias_mes := extract(day from (v_mes + interval '1 month - 1 day'))::integer;
      v_inicio_periodo := greatest(v_locacao.data_inicio, v_mes);
      v_fim_periodo := least(p_data_fim, (v_mes + interval '1 month - 1 day')::date);
      v_inicio_adicional := greatest(v_locacao.data_fim + 1, v_mes);
      v_dias_novos := greatest(0, v_fim_periodo - v_inicio_periodo + 1);
      v_valor_novo := round(v_locacao.valor * v_dias_novos / v_dias_mes, 2);
      select
        coalesce(sum(valor) filter (where status = 'Pago'), 0),
        (array_agg(id order by id) filter (where status = 'Pendente'))[1]
        into v_valor_pago, v_cobranca_pendente_id
        from public.recebimentos
        where locacao_id = v_locacao.id
          and categoria = 'aluguel'
          and mes_referencia = to_char(v_mes, 'YYYY-MM')
          and status in ('Pago', 'Pendente');
      v_valor_restante := greatest(0, v_valor_novo - v_valor_pago);
      v_vencimento := make_date(
        extract(year from v_mes)::integer,
        extract(month from v_mes)::integer,
        least(v_locacao.dia_vencimento, v_dias_mes)
      );
      v_vencimento := greatest(v_vencimento, v_inicio_adicional, v_hoje);

      if v_cobranca_pendente_id is not null and v_valor_restante > 0 then
        update public.recebimentos
          set valor = v_valor_restante,
              descricao = case
                when v_valor_pago > 0 then 'Complemento de aluguel - ' || to_char(v_mes, 'MM/YYYY')
                else 'Aluguel mensal - ' || to_char(v_mes, 'MM/YYYY')
              end,
              atualizado_em = now()
          where id = v_cobranca_pendente_id;
        update public.recebimentos
          set status = 'Cancelado', atualizado_em = now()
          where locacao_id = v_locacao.id
            and categoria = 'aluguel'
            and mes_referencia = to_char(v_mes, 'YYYY-MM')
            and status = 'Pendente'
            and id <> v_cobranca_pendente_id;
        v_cobrancas_atualizadas := v_cobrancas_atualizadas + 1;
      elsif v_cobranca_pendente_id is not null then
        update public.recebimentos
          set status = 'Cancelado', atualizado_em = now()
          where locacao_id = v_locacao.id
            and categoria = 'aluguel'
            and mes_referencia = to_char(v_mes, 'YYYY-MM')
            and status = 'Pendente';
        v_cobrancas_atualizadas := v_cobrancas_atualizadas + 1;
      elsif v_valor_restante > 0 then
        v_chave := 'locacao:' || v_locacao.id || ':renovacao:' || p_data_fim::text || ':' || to_char(v_mes, 'YYYY-MM');
        insert into public.recebimentos (
          locacao_id, inquilino_id, categoria, descricao, valor, data_vencimento,
          mes_referencia, forma_pagamento, chave_unica
        )
        values (
          v_locacao.id, v_locacao.inquilino_id, 'aluguel',
          case
            when v_valor_pago > 0 then 'Complemento de aluguel - ' || to_char(v_mes, 'MM/YYYY')
            else 'Aluguel mensal - ' || to_char(v_mes, 'MM/YYYY')
          end,
          v_valor_restante, v_vencimento, to_char(v_mes, 'YYYY-MM'),
          v_locacao.forma_pagamento, v_chave
        );
        v_cobrancas := v_cobrancas + 1;
      end if;

      v_mes := (v_mes + interval '1 month')::date;
    end loop;
  end if;

  update public.locacoes
    set data_fim = p_data_fim
    where id = v_locacao.id;

  return jsonb_build_object(
    'locacao_id', v_locacao.id,
    'data_fim', p_data_fim,
    'cobrancas_geradas', v_cobrancas,
    'cobrancas_atualizadas', v_cobrancas_atualizadas
  );
end;
$$;

revoke all on function public.renovar_locacao_financeira(bigint, date) from public, anon;
grant execute on function public.renovar_locacao_financeira(bigint, date) to authenticated;
