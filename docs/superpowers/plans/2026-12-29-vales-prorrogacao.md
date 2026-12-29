# Vales e prorrogação — Implementation Plan

**Goal:** cota a R$ 10, sorteio em 30/01/2027 e 1 número extra para cada número pago a R$ 20.
**Architecture:** migração SQL com as regras; site e painel só exibem e chamam funções.
**Tech Stack:** PostgreSQL (Supabase), HTML/JS puro; testes com PGlite.
**Spec:** ../specs/2026-12-29-vales-prorrogacao-design.md

## Global Constraints
- Prazo `2027-01-03 23:59:59-03`; sorteio `2027-01-30`; cota 10; vale para valor por número >= 20.
- Migração pode rodar duas vezes sem duplicar vales. O site novo funciona mesmo antes da migração.
- Nada é publicado por aqui: conta pessoal do usuário.

## Review Focus
- Rodar a migração duas vezes; escolher mais números que os vales; venda que invade os números guardados;
  confirmar após a mudança um pedido de R$ 20; cancelar pedido que já usou vale. Todos com teste na Task 1.

## Task 1: Banco — `database/migration_02_vales.sql`, teste `database/testes/vales.test.mjs`
- Colunas: `rifa_config.vale_prazo`, `rifa_config.vale_valor_min`, `rifa_pedidos.vales`, `rifa_pedidos.pedido_origem`; origem `vale`.
- `rifa_vales_pendentes() int`, `rifa_distribuir_vales() void` (internas)
- `rifa_vale_consultar(p_codigo text) json`: codigo, nome, numeros, vales, restantes, escolhidos, prazo, aberto
- `rifa_vale_escolher(p_codigo text, p_numeros int[]) json`: codigo, numeros, restantes
- `rifa_mapa` ganha `vale_prazo`, `vales_pendentes`; `rifa_meus_numeros` ganha `origem`, `vales`, `vales_restantes`.
- [ ] Teste falha sem a migração; [ ] migração; [ ] teste passa.

## Task 2: Site — `index.html`, `js/app.js`
- [ ] Modo vale por `?vale=` ou botão em Meus números; barra "Confirmar"; regulamento.

## Task 3: Painel — `admin.html`, `js/admin.js`
- [ ] Situação do vale por pedido, botão de WhatsApp, "Escolher por ele", filtro e indicador; sorteio bloqueado com vale pendente.

## Task 4: Navegador de ponta a ponta e GUIA.md
