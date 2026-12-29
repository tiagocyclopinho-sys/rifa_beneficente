// Testa a migração 02 num Postgres em memória (não toca no banco real).
// Rodar: npm i @electric-sql/pglite  e depois  node database/testes/vales.test.mjs
import { createRequire } from 'node:module';
import { pathToFileURL } from 'node:url';
import fs from 'node:fs';
import path from 'node:path';
import assert from 'node:assert/strict';
import test from 'node:test';

const req = createRequire(path.join(process.env.PGLITE_DIR || process.cwd(), 'x.js'));
const main = req.resolve('@electric-sql/pglite');
const { PGlite } = await import(pathToFileURL(main));
const { pgcrypto } = await import(pathToFileURL(path.join(path.dirname(main), 'contrib/pgcrypto.js')));
const sql = f => fs.readFileSync(new URL('../' + f, import.meta.url), 'utf8');

export async function banco({ migrar = true, antes } = {}) {
  const db = new PGlite({ extensions: { pgcrypto } });
  await db.exec(`create role anon; create role authenticated; create schema auth;
    create function auth.jwt() returns jsonb language sql as $$ select '{"email":"adm@teste.com"}'::jsonb $$;
    grant usage on schema auth to anon, authenticated;`);
  await db.exec(sql('schema.sql'));
  await db.exec(`insert into rifa_admins values ('adm@teste.com');
    update rifa_config set descricao = 'x R$ 20 por número, sorteio em 30/12';`);
  if (antes) await antes(db);
  if (migrar) await db.exec(sql('migration_02_vales.sql'));
  return db;
}
const um = async (db, q, p) => Object.values((await db.query(q, p)).rows[0] ?? {})[0];
const vender = (db, nome, nums) => um(db, 'select rifa_venda_manual($1,$2,$3)', [nome, '11999990000', nums]).then(r => r.codigo);
const reservar = (db, nums, w = '11988887777') => um(db, 'select rifa_reservar($1,$2,$3)', ['Fulano Teste', w, nums]);
const escolher = (db, cod, nums) => um(db, 'select rifa_vale_escolher($1,$2)', [cod, nums]);
const pend = db => um(db, 'select rifa_vales_pendentes()');
const mapa = db => um(db, 'select rifa_mapa()');
const vencer = db => db.exec("update rifa_config set vale_prazo = now() - interval '1 minute'");
const faixa = (a, b) => Array.from({ length: b - a + 1 }, (_, i) => a + i);

test('migração dá 1 vale por número pago, muda preço e data, e não duplica', async () => {
  const db = await banco({ antes: async d => { await vender(d, 'Ana Silva', [1, 2, 3]); await reservar(d, [9]); } });
  await db.exec(sql('migration_02_vales.sql'));
  assert.equal(await pend(db), 3);
  const m = await mapa(db);
  assert.equal(m.valor_cota, 10); assert.equal(m.data_sorteio, '2027-01-30');
  assert.equal(new Date(m.vale_prazo).toISOString(), '2027-01-04T02:59:59.000Z');
  assert.equal(await um(db, 'select descricao from rifa_config'), 'x R$ 10 por número, sorteio em 30/01');
  // compra nova a R$ 10 não dá vale, mesmo rodando a migração de novo
  await vender(db, 'Novo', [50]); await db.exec(sql('migration_02_vales.sql'));
  assert.equal(await pend(db), 3);
});

test('escolha em partes, sem passar do limite, sem número ocupado, e R$ 0 no financeiro', async () => {
  let c; const db = await banco({ antes: async d => { c = await vender(d, 'Ana Silva', [1, 2, 3]); } });
  assert.equal((await escolher(db, c.toLowerCase(), [10])).restantes, 2);
  await assert.rejects(escolher(db, c, [11, 12, 13]), /só tem 2/);
  await assert.rejects(escolher(db, c, [1]), /outra pessoa/);
  await assert.rejects(escolher(db, c, [501]), /fora da faixa/);
  await assert.rejects(escolher(db, c, []), /pelo menos um/);
  await assert.rejects(escolher(db, 'RXXXXXX', [20]), /não tem vale/);
  assert.equal((await escolher(db, c, [11, 12, 12])).restantes, 0);
  await assert.rejects(escolher(db, c, [14]), /só tem 0/);
  assert.equal(Number(await um(db, "select sum(valor) from rifa_pedidos where status='pago'")), 60);
  const v = await um(db, 'select rifa_vale_consultar($1)', [c]);
  assert.deepEqual(v.escolhidos, [10, 11, 12]); assert.equal(v.nome, 'Ana');
  const meus = await um(db, "select rifa_meus_numeros('11999990000')");
  assert.equal(meus.length, 3); assert.equal(meus.find(p => p.codigo === c).vales_restantes, 0);
});

test('vendas não consomem os números guardados para vales', async () => {
  let c; const db = await banco({ antes: async d => { c = await vender(d, 'Ana Silva', faixa(1, 240)); } });
  await assert.rejects(vender(db, 'Bia', faixa(241, 261)), /só há 20 número/);
  await vender(db, 'Bia', faixa(241, 260));
  await assert.rejects(reservar(db, [300]), /só há 0 número/);
  await escolher(db, c, faixa(261, 500));
  assert.equal(await pend(db), 0);
});

test('pedido feito a R$ 20 e confirmado depois ganha vale; pedido a R$ 10 não', async () => {
  let r; const db = await banco({ antes: async d => { r = await reservar(d, [7, 8]); } });
  const id = cod => um(db, 'select id from rifa_pedidos where codigo=$1', [cod]);
  await db.query('select rifa_confirmar($1)', [await id(r.codigo)]);
  assert.equal(await pend(db), 2);
  const novo = await reservar(db, [30]); assert.equal(novo.valor, 10);
  await db.query('select rifa_confirmar($1)', [await id(novo.codigo)]);
  assert.equal(await pend(db), 2);
});

test('após o prazo distribui o restante uma única vez e fecha a escolha', async () => {
  let a, b; const db = await banco({ antes: async d => { a = await vender(d, 'Ana Silva', [1, 2, 3]); b = await vender(d, 'Beto', [4]); } });
  await escolher(db, a, [100]);
  await vencer(db);
  await assert.rejects(escolher(db, b, [101]), /prazo/);
  const m = await mapa(db);
  assert.equal(m.pagos.length, 8); assert.equal(m.vales_pendentes, 0);
  assert.equal((await mapa(db)).pagos.length, 8);
  assert.equal((await um(db, 'select rifa_vale_consultar($1)', [a])).escolhidos.length, 3);
});

test('cancelar: original leva os vales junto; só o vale devolve o direito', async () => {
  let c; const db = await banco({ antes: async d => { c = await vender(d, 'Ana Silva', [1, 2]); } });
  const v = await escolher(db, c, [10, 11]);
  const id = cod => um(db, 'select id from rifa_pedidos where codigo=$1', [cod]);
  await db.query('select rifa_cancelar($1)', [await id(v.codigo)]);
  assert.equal(await pend(db), 2);
  await escolher(db, c, [12]);
  await db.query('select rifa_cancelar($1)', [await id(c)]);
  assert.equal(await pend(db), 0); assert.equal((await mapa(db)).pagos.length, 0);
});

test('editar o comprador atualiza também o número do vale', async () => {
  let c; const db = await banco({ antes: async d => { c = await vender(d, 'Ana Silva', [1]); } });
  await escolher(db, c, [2]);
  await db.query("update rifa_pedidos set nome='Ana Souza', whatsapp='11911112222' where codigo=$1", [c]);
  assert.equal(await um(db, "select count(*)::int from rifa_pedidos where nome='Ana Souza' and whatsapp='11911112222'"), 2);
});

test('sorteio espera os vales; após o prazo distribui e apura', async () => {
  let c; const db = await banco({ antes: async d => { c = await vender(d, 'Ana Silva', faixa(1, 240)); } });
  await vender(db, 'Bia', faixa(241, 260));
  await escolher(db, c, faixa(261, 400));
  const sortear = () => um(db, "select rifa_sortear('1', array['12450','1','1','1','1'])");
  await assert.rejects(sortear(), /100 vale/);
  await vencer(db);
  assert.equal((await sortear()).numero, 450);   // 450 só existe por causa da distribuição
});

test('ganhador pelo vale', async () => {
  let c; const db = await banco({ antes: async d => { c = await vender(d, 'Ana Silva', faixa(1, 200)); } });
  await escolher(db, c, faixa(301, 500));
  const r = await um(db, "select rifa_sortear('1', array['12450','11111','11111','11111','11111'])");
  assert.equal(r.numero, 450);
  assert.match((await mapa(db)).resultado.ganhador, /^Ana/);
});

test('público não executa funções internas nem lê tabelas; executa as do vale', async () => {
  let c; const db = await banco({ antes: async d => { c = await vender(d, 'Ana Silva', [1]); } });
  await db.exec('set role anon');
  await assert.rejects(db.query('select rifa_distribuir_vales()'), /permission denied/);
  await assert.rejects(db.query('select rifa_vales_pendentes()'), /permission denied/);
  await assert.rejects(db.query('select * from rifa_pedidos'), /permission denied/);
  await escolher(db, c, [2]);
  assert.equal((await mapa(db)).pagos.length, 2);
});
