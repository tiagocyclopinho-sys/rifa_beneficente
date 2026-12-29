-- =================================================================
-- MIGRAÇÃO 02 — Prorrogação, cota a R$ 10 e vales
-- Rodar no SQL Editor do Supabase (projeto já em uso).
-- Pode rodar de novo sem problema: nada é duplicado.
--
--  * Cada número pago a R$ 20 dá 1 vale (1 número extra grátis).
--  * O comprador escolhe até 03/01/2027 23:59 (Brasília).
--  * Depois disso os vales restantes são distribuídos ao acaso.
--  * O número do vale é um pedido de R$ 0,00 ligado ao original.
-- =================================================================

begin;

alter table rifa_config  add column if not exists vale_prazo     timestamptz;
alter table rifa_config  add column if not exists vale_valor_min numeric(10,2);
alter table rifa_pedidos add column if not exists vales          int not null default 0;
alter table rifa_pedidos add column if not exists pedido_origem  uuid references rifa_pedidos(id);
create index if not exists rifa_pedidos_origem_idx on rifa_pedidos (pedido_origem);

alter table rifa_pedidos drop constraint if exists rifa_pedidos_origem_check;
alter table rifa_pedidos add constraint rifa_pedidos_origem_check check (origem in ('site','manual','vale'));

-- Virada da promoção: só na primeira vez
do $$
begin
  perform 1 from rifa_config where id = 1 for update;
  if (select sorteado_em from rifa_config where id = 1) is not null then
    raise exception 'O sorteio já foi realizado; migração não se aplica.';
  end if;
  if (select vale_prazo from rifa_config where id = 1) is null then
    update rifa_pedidos set vales = array_length(numeros, 1)
     where status = 'pago' and valor >= 20 * array_length(numeros, 1);
    update rifa_config set
      vale_prazo     = '2027-01-03 23:59:59-03',
      vale_valor_min = 20,
      valor_cota     = 10,
      data_sorteio   = '2027-01-30',
      descricao      = replace(replace(descricao, 'R$ 20 por número', 'R$ 10 por número'), 'em 30/12', 'em 30/01')
    where id = 1;
  end if;
end $$;

-- -----------------------------------------------------------------
-- FUNÇÕES INTERNAS
-- Ordem das travas em todas as funções: rifa_config, depois pedidos/números.
-- -----------------------------------------------------------------

-- Vales de um pedido que ainda não viraram número
create or replace function rifa_vales_restantes(p rifa_pedidos) returns int
language sql stable security definer set search_path = public as $$
  select case when p.status <> 'pago' then 0 else greatest(0, p.vales - coalesce((
    select sum(array_length(f.numeros, 1))::int from rifa_pedidos f
     where f.pedido_origem = p.id and f.status = 'pago'), 0)) end;
$$;

create or replace function rifa_vales_pendentes() returns int
language sql stable security definer set search_path = public as $$
  select coalesce(sum(rifa_vales_restantes(p)), 0)::int from rifa_pedidos p where p.vales > 0;
$$;

create or replace function rifa_criar_pedido_vale(p_pai rifa_pedidos, p_nums int[], p_obs text) returns rifa_pedidos
language plpgsql security definer set search_path = public as $$
declare v rifa_pedidos;
begin
  insert into rifa_pedidos (codigo, nome, whatsapp, numeros, valor, status, origem, forma_pagamento,
                            pago_em, pedido_origem, observacao)
  values (rifa_gerar_codigo(), p_pai.nome, p_pai.whatsapp, p_nums, 0, 'pago', 'vale', 'vale',
          now(), p_pai.id, concat_ws(' ', 'Vale do pedido ' || p_pai.codigo, p_obs))
  returning * into v;
  update rifa_numeros set status = 'pago', pedido_id = v.id where numero = any(p_nums);
  return v;
end $$;

-- Prazo encerrado: sorteia números livres para quem não escolheu.
create or replace function rifa_distribuir_vales() returns void
language plpgsql security definer set search_path = public as $$
declare c rifa_config; v_ped rifa_pedidos; v_nums int[];
begin
  select * into c from rifa_config where id = 1;
  if c.vale_prazo is null or now() <= c.vale_prazo or c.sorteado_em is not null
     or rifa_vales_pendentes() = 0 then return; end if;

  perform 1 from rifa_config where id = 1 for update;
  perform rifa_liberar_expiradas();
  for v_ped in select * from rifa_pedidos p where p.vales > 0 and p.status = 'pago' order by p.pago_em, p.id loop
    -- recalcula já com a trava: outra visita pode ter distribuído antes
    continue when rifa_vales_restantes(v_ped) = 0;
    select array_agg(numero order by numero) into v_nums from (
      select numero from rifa_numeros where status = 'livre'
       order by random() limit rifa_vales_restantes(v_ped)) s;
    exit when v_nums is null;
    perform rifa_criar_pedido_vale(v_ped, v_nums, '(sorteado pelo sistema)');
  end loop;
end $$;

-- Impede que uma venda use os números guardados para os vales.
create or replace function rifa_exigir_disponiveis(p_qtd int) returns void
language plpgsql security definer set search_path = public as $$
declare v_disp int;
begin
  v_disp := (select count(*) from rifa_numeros where status = 'livre') - rifa_vales_pendentes();
  if p_qtd > v_disp then
    raise exception 'No momento só há % número(s) à venda: os demais livres estão guardados para quem tem vale.', greatest(v_disp, 0);
  end if;
end $$;

-- Corrigiu nome/WhatsApp do pedido original? Repete nos números do vale.
create or replace function rifa_sync_vale() returns trigger
language plpgsql security definer set search_path = public as $$
begin
  update rifa_pedidos set nome = new.nome, whatsapp = new.whatsapp where pedido_origem = new.id;
  return new;
end $$;
drop trigger if exists rifa_sync_vale on rifa_pedidos;
create trigger rifa_sync_vale after update of nome, whatsapp on rifa_pedidos
  for each row when (new.nome is distinct from old.nome or new.whatsapp is distinct from old.whatsapp)
  execute function rifa_sync_vale();

-- -----------------------------------------------------------------
-- VALES (comprador)
-- -----------------------------------------------------------------

create or replace function rifa_vale_consultar(p_codigo text) returns json
language plpgsql security definer set search_path = public as $$
declare v_ped rifa_pedidos; c rifa_config;
begin
  perform rifa_distribuir_vales();
  select * into c from rifa_config where id = 1;
  select * into v_ped from rifa_pedidos where codigo = upper(btrim(p_codigo)) and status = 'pago' and vales > 0;
  if v_ped.id is null then raise exception 'Este pedido não tem vale.'; end if;
  return json_build_object(
    'codigo', v_ped.codigo, 'nome', split_part(btrim(v_ped.nome), ' ', 1), 'numeros', v_ped.numeros,
    'vales', v_ped.vales, 'restantes', rifa_vales_restantes(v_ped),
    'escolhidos', coalesce((select json_agg(x order by x) from rifa_pedidos f, unnest(f.numeros) x
                             where f.pedido_origem = v_ped.id and f.status = 'pago'), '[]'),
    'prazo', c.vale_prazo, 'aberto', now() <= c.vale_prazo and c.sorteado_em is null);
end $$;

create or replace function rifa_vale_escolher(p_codigo text, p_numeros int[]) returns json
language plpgsql security definer set search_path = public as $$
declare c rifa_config; v_ped rifa_pedidos; v_novo rifa_pedidos; v_nums int[]; v_ocupados int[]; v_rest int;
begin
  select * into c from rifa_config where id = 1 for update;
  perform rifa_liberar_expiradas();
  if c.sorteado_em is not null then raise exception 'O sorteio já foi realizado.'; end if;
  if c.vale_prazo is null or now() > c.vale_prazo then
    raise exception 'O prazo para escolher terminou. O sistema já definiu seus números: veja em "Meus números".';
  end if;

  select * into v_ped from rifa_pedidos where codigo = upper(btrim(p_codigo)) and status = 'pago' and vales > 0;
  if v_ped.id is null then raise exception 'Este pedido não tem vale.'; end if;
  select array_agg(distinct x order by x) into v_nums from unnest(p_numeros) x where x is not null;
  if v_nums is null then raise exception 'Escolha pelo menos um número.'; end if;
  if exists (select 1 from unnest(v_nums) x where x < 1 or x > c.total_numeros) then
    raise exception 'Número fora da faixa 1 a %.', c.total_numeros;
  end if;
  v_rest := rifa_vales_restantes(v_ped);
  if array_length(v_nums, 1) > v_rest then
    raise exception 'Você só tem % vale(s) para usar.', v_rest;
  end if;

  perform 1 from rifa_numeros where numero = any(v_nums) order by numero for update;
  select array_agg(numero order by numero) into v_ocupados
    from rifa_numeros where numero = any(v_nums) and status <> 'livre';
  if v_ocupados is not null then
    raise exception 'Estes números acabaram de ser escolhidos por outra pessoa: %. Escolha outros.',
      array_to_string(v_ocupados, ', ');
  end if;

  v_novo := rifa_criar_pedido_vale(v_ped, v_nums, null);
  return json_build_object('codigo', v_novo.codigo, 'numeros', v_novo.numeros,
                           'restantes', v_rest - array_length(v_nums, 1));
end $$;

-- -----------------------------------------------------------------
-- FUNÇÕES EXISTENTES, agora considerando os vales
-- -----------------------------------------------------------------

create or replace function rifa_mapa() returns json
language plpgsql security definer set search_path = public as $$
declare r json;
begin
  perform rifa_distribuir_vales();
  perform rifa_liberar_expiradas();
  select json_build_object(
    'titulo', c.titulo, 'descricao', c.descricao, 'premio', c.premio,
    'valor_cota', c.valor_cota, 'total_numeros', c.total_numeros,
    'percentual_minimo', c.percentual_minimo, 'minutos_reserva', c.minutos_reserva,
    'max_por_pedido', c.max_por_pedido, 'whatsapp_admin', c.whatsapp_admin,
    'data_sorteio', c.data_sorteio, 'vendas_abertas', c.vendas_abertas,
    'pix_nome', c.pix_nome,
    'vale_prazo', c.vale_prazo, 'vales_pendentes', rifa_vales_pendentes(),
    'resultado', case when c.sorteado_em is null then null else json_build_object(
        'concurso', c.federal_concurso, 'premios', c.federal_premios,
        'numero', c.numero_sorteado, 'premio_usado', c.premio_usado,
        'ganhador', (select regexp_replace(p.nome, '^(\S+).*$', '\1') || ' — final ' || right(p.whatsapp, 4)
                       from rifa_pedidos p where p.id = c.pedido_vencedor),
        'sorteado_em', c.sorteado_em) end,
    'pagos',      coalesce((select json_agg(numero order by numero) from rifa_numeros where status = 'pago'), '[]'),
    'reservados', coalesce((select json_agg(numero order by numero) from rifa_numeros where status = 'reservado'), '[]')
  ) into r from rifa_config c where c.id = 1;
  return r;
end $$;

create or replace function rifa_reservar(p_nome text, p_whatsapp text, p_numeros int[]) returns json
language plpgsql security definer set search_path = public as $$
declare
  c rifa_config;
  v_whats text := regexp_replace(coalesce(p_whatsapp, ''), '\D', '', 'g');
  v_nome  text := btrim(coalesce(p_nome, ''));
  v_nums  int[];
  v_ocupados int[];
  v_ped rifa_pedidos;
begin
  select * into c from rifa_config where id = 1 for update;
  perform rifa_liberar_expiradas();

  if not c.vendas_abertas or c.sorteado_em is not null then
    raise exception 'As vendas estão encerradas.';
  end if;
  if length(v_nome) < 3 then raise exception 'Informe seu nome completo.'; end if;
  if length(v_whats) not between 10 and 13 then raise exception 'WhatsApp inválido. Use DDD + número.'; end if;

  select array_agg(distinct x order by x) into v_nums from unnest(p_numeros) x;
  if v_nums is null then raise exception 'Escolha pelo menos um número.'; end if;
  if array_length(v_nums, 1) > c.max_por_pedido then
    raise exception 'Máximo de % números por pedido. Faça outro pedido para mais.', c.max_por_pedido;
  end if;
  if exists (select 1 from unnest(v_nums) x where x < 1 or x > c.total_numeros) then
    raise exception 'Número fora da faixa 1 a %.', c.total_numeros;
  end if;
  if (select count(*) from rifa_pedidos where whatsapp = v_whats and status = 'pendente') >= 3 then
    raise exception 'Você já tem 3 pedidos aguardando pagamento. Pague ou aguarde expirarem.';
  end if;

  -- trava as linhas para evitar dois compradores pegando o mesmo número
  perform 1 from rifa_numeros where numero = any(v_nums) order by numero for update;
  select array_agg(numero order by numero) into v_ocupados
    from rifa_numeros where numero = any(v_nums) and status <> 'livre';
  if v_ocupados is not null then
    raise exception 'Estes números acabaram de ser escolhidos por outra pessoa: %. Escolha outros.',
      array_to_string(v_ocupados, ', ');
  end if;

  perform rifa_exigir_disponiveis(array_length(v_nums, 1));

  insert into rifa_pedidos (codigo, nome, whatsapp, numeros, valor, expira_em)
  values (rifa_gerar_codigo(), v_nome, v_whats, v_nums,
          c.valor_cota * array_length(v_nums, 1),
          now() + make_interval(mins => c.minutos_reserva))
  returning * into v_ped;

  update rifa_numeros set status = 'reservado', pedido_id = v_ped.id where numero = any(v_nums);

  return json_build_object(
    'codigo', v_ped.codigo, 'numeros', v_ped.numeros, 'valor', v_ped.valor,
    'expira_em', v_ped.expira_em,
    'pix_chave', c.pix_chave, 'pix_nome', c.pix_nome, 'pix_cidade', c.pix_cidade,
    'whatsapp_admin', c.whatsapp_admin);
end $$;

create or replace function rifa_meus_numeros(p_whatsapp text) returns json
language plpgsql security definer set search_path = public as $$
declare v_whats text := regexp_replace(coalesce(p_whatsapp, ''), '\D', '', 'g');
begin
  perform rifa_distribuir_vales();
  perform rifa_liberar_expiradas();
  if length(v_whats) < 10 then raise exception 'WhatsApp inválido.'; end if;
  return coalesce((
    select json_agg(json_build_object(
             'codigo', codigo, 'numeros', numeros, 'valor', valor,
             'status', status, 'criado_em', criado_em, 'expira_em', expira_em,
             'origem', origem, 'vales', vales, 'vales_restantes', rifa_vales_restantes(p))
           order by criado_em desc)
      from rifa_pedidos p
     where whatsapp = v_whats and status in ('pendente','informado','pago')), '[]');
end $$;

create or replace function rifa_confirmar(p_pedido uuid) returns void
language plpgsql security definer set search_path = public as $$
declare c rifa_config; v_ped rifa_pedidos; v_tomados int[]; v_vales int := 0; v_proprios int;
begin
  perform rifa_exigir_admin();
  select * into c from rifa_config where id = 1 for update;
  if c.sorteado_em is not null then raise exception 'O sorteio já foi realizado.'; end if;
  select * into v_ped from rifa_pedidos where id = p_pedido for update;
  if v_ped.id is null then raise exception 'Pedido não encontrado.'; end if;
  if v_ped.status = 'pago' then return; end if;

  perform 1 from rifa_numeros where numero = any(v_ped.numeros) order by numero for update;
  select array_agg(numero order by numero) into v_tomados
    from rifa_numeros
   where numero = any(v_ped.numeros) and status <> 'livre' and pedido_id is distinct from v_ped.id;
  if v_tomados is not null then
    raise exception 'Os números % já pertencem a outro pedido. Cancele este e lance uma venda manual com outros números, ou devolva o valor.',
      array_to_string(v_tomados, ', ');
  end if;

  -- pedido feito quando a cota era R$ 20: também ganha vale
  if c.vale_prazo is not null and v_ped.valor >= c.vale_valor_min * array_length(v_ped.numeros, 1) then
    v_vales := array_length(v_ped.numeros, 1);
  end if;
  select count(*) into v_proprios from rifa_numeros where numero = any(v_ped.numeros) and status = 'livre';
  perform rifa_exigir_disponiveis(v_proprios + v_vales);

  update rifa_numeros set status = 'pago', pedido_id = v_ped.id where numero = any(v_ped.numeros);
  update rifa_pedidos set status = 'pago', vales = v_vales, pago_em = now(), expira_em = null,
         atualizado_por = auth.jwt() ->> 'email'
   where id = v_ped.id;
end $$;

create or replace function rifa_cancelar(p_pedido uuid, p_motivo text default null) returns void
language plpgsql security definer set search_path = public as $$
begin
  perform rifa_exigir_admin();
  if (select sorteado_em from rifa_config where id = 1 for update) is not null then
    raise exception 'O sorteio já foi realizado; não é possível cancelar pedidos.';
  end if;
  update rifa_numeros set status = 'livre', pedido_id = null
   where pedido_id = p_pedido or pedido_id in (select id from rifa_pedidos where pedido_origem = p_pedido);
  update rifa_pedidos set status = 'cancelado', expira_em = null,
         observacao = nullif(concat_ws(' | ', observacao, p_motivo), ''),
         atualizado_por = auth.jwt() ->> 'email'
   where id = p_pedido or (pedido_origem = p_pedido and status = 'pago');
end $$;

create or replace function rifa_venda_manual(p_nome text, p_whatsapp text, p_numeros int[], p_forma text default 'dinheiro')
returns json language plpgsql security definer set search_path = public as $$
declare
  c rifa_config;
  v_nums int[];
  v_ocupados int[];
  v_ped rifa_pedidos;
begin
  perform rifa_exigir_admin();
  select * into c from rifa_config where id = 1 for update;
  perform rifa_liberar_expiradas();
  if c.sorteado_em is not null then raise exception 'O sorteio já foi realizado.'; end if;

  select array_agg(distinct x order by x) into v_nums from unnest(p_numeros) x;
  if v_nums is null then raise exception 'Informe os números.'; end if;
  if exists (select 1 from unnest(v_nums) x where x < 1 or x > c.total_numeros) then
    raise exception 'Número fora da faixa 1 a %.', c.total_numeros;
  end if;

  perform 1 from rifa_numeros where numero = any(v_nums) order by numero for update;
  select array_agg(numero order by numero) into v_ocupados
    from rifa_numeros where numero = any(v_nums) and status <> 'livre';
  if v_ocupados is not null then
    raise exception 'Números já ocupados: %.', array_to_string(v_ocupados, ', ');
  end if;

  perform rifa_exigir_disponiveis(array_length(v_nums, 1));

  insert into rifa_pedidos (codigo, nome, whatsapp, numeros, valor, status, origem, forma_pagamento, pago_em, atualizado_por)
  values (rifa_gerar_codigo(), btrim(p_nome), regexp_replace(coalesce(p_whatsapp,''), '\D', '', 'g'), v_nums,
          c.valor_cota * array_length(v_nums, 1), 'pago', 'manual', coalesce(nullif(p_forma, ''), 'dinheiro'),
          now(), auth.jwt() ->> 'email')
  returning * into v_ped;

  update rifa_numeros set status = 'pago', pedido_id = v_ped.id where numero = any(v_nums);
  return json_build_object('codigo', v_ped.codigo);
end $$;

create or replace function rifa_sortear(p_concurso text, p_premios text[]) returns json
language plpgsql security definer set search_path = public as $$
declare
  c rifa_config;
  v_pagos int;
  v_min int;
  v_premio text;
  v_n int;
  v_primeiro int;
  v_ganhador int;
  v_usado int;
  v_ped uuid;
begin
  perform rifa_exigir_admin();
  select * into c from rifa_config where id = 1 for update;
  perform rifa_distribuir_vales();
  perform rifa_liberar_expiradas();
  if c.sorteado_em is not null then raise exception 'O sorteio já foi realizado.'; end if;

  select count(*) into v_pagos from rifa_numeros where status = 'pago';
  v_min := ceil(c.total_numeros * c.percentual_minimo / 100.0);
  if v_pagos < v_min then
    raise exception 'Sorteio bloqueado: % de % cotas pagas (mínimo %).', v_pagos, c.total_numeros, v_min;
  end if;
  if exists (select 1 from rifa_numeros where status = 'reservado') then
    raise exception 'Ainda há números reservados aguardando pagamento. Confirme ou cancele esses pedidos antes de sortear.';
  end if;
  if rifa_vales_pendentes() > 0 then
    raise exception 'Ainda há % vale(s) sem número escolhido. Aguarde o prazo ou escolha pelos compradores.', rifa_vales_pendentes();
  end if;
  if p_premios is null or array_length(p_premios, 1) is null then
    raise exception 'Informe os prêmios da Loteria Federal.';
  end if;

  for i in 1..least(array_length(p_premios, 1), 5) loop
    v_premio := regexp_replace(coalesce(p_premios[i], ''), '\D', '', 'g');
    if length(v_premio) < 3 then raise exception 'O %º prêmio está incompleto.', i; end if;
    v_n := right(v_premio, 3)::int;
    if v_n = 0 then v_n := 1000; end if;
    while v_n > c.total_numeros loop v_n := v_n - c.total_numeros; end loop;
    if i = 1 then v_primeiro := v_n; end if;
    if exists (select 1 from rifa_numeros where numero = v_n and status = 'pago') then
      v_ganhador := v_n; v_usado := i; exit;
    end if;
  end loop;

  if v_ganhador is null then
    select numero into v_ganhador from rifa_numeros
     where status = 'pago'
     order by (numero <= v_primeiro), numero   -- primeiro os acima; depois volta ao início
     limit 1;
    v_usado := 0;
  end if;

  select pedido_id into v_ped from rifa_numeros where numero = v_ganhador;

  update rifa_config set
    federal_concurso = btrim(p_concurso), federal_premios = p_premios,
    numero_sorteado = v_ganhador, premio_usado = v_usado,
    pedido_vencedor = v_ped, sorteado_em = now(), vendas_abertas = false
  where id = 1;

  return json_build_object('numero', v_ganhador, 'premio_usado', v_usado, 'pedido_id', v_ped);
end $$;

-- -----------------------------------------------------------------
-- PERMISSÕES
-- -----------------------------------------------------------------

revoke all on function rifa_vales_restantes(rifa_pedidos)                     from public, anon, authenticated;
revoke all on function rifa_vales_pendentes()                                 from public, anon, authenticated;
revoke all on function rifa_criar_pedido_vale(rifa_pedidos, int[], text)      from public, anon, authenticated;
revoke all on function rifa_distribuir_vales()                                from public, anon, authenticated;
revoke all on function rifa_exigir_disponiveis(int)                           from public, anon, authenticated;
revoke all on function rifa_sync_vale()                                       from public, anon, authenticated;
grant execute on function rifa_vale_consultar(text)        to anon, authenticated;
grant execute on function rifa_vale_escolher(text, int[])  to anon, authenticated;

commit;

-- Conferência: vales deve ser igual à quantidade de números pagos a R$ 20
select 'Migração aplicada' as resultado, valor_cota, data_sorteio, vale_prazo,
       (select coalesce(sum(vales), 0) from rifa_pedidos where status = 'pago') as vales_concedidos,
       (select count(*) from rifa_numeros where status = 'pago') as numeros_pagos
  from rifa_config where id = 1;
