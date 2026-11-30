// Runs Diego's page (the HTML each node serves, its <script> unchanged) in
// jsdom against three real nodes. fetch is the real one, wrapped only to
// lose a reply on purpose or to freeze a window's GETs (a stale window).
//   node prueba.cjs <jsdom-deps dir> <ctl cookie> <port1> <port2> <port3>
const path = require('path');
const { execFileSync } = require('child_process');
const [deps, cookie, ...puertos] = process.argv.slice(2);
const { JSDOM, VirtualConsole } = require(path.join(deps, 'node_modules', 'jsdom'));

const espera = ms => new Promise(r => setTimeout(r, ms));
const errores = [];
let fallos = 0;
const ok = (cond, msg) => { console.log(`   ${cond ? 'OK   ' : 'FALLO'} ${msg}`); if (!cond) fallos++; };

async function hasta(f, ms = 15000) {
  const fin = Date.now() + ms;
  while (Date.now() < fin) { if (await f()) return true; await espera(100); }
  return false;
}

async function texto(puerto) {
  return (await (await fetch(`http://127.0.0.1:${puerto}/api/doc`)).json()).text;
}

function rpc(nodo, expr) {
  return execFileSync('elixir', ['--name', `js${process.pid}${Math.floor(Math.random() * 1e6)}@127.0.0.1`,
    '--cookie', cookie, '--hidden', '-e',
    `Node.connect(:"${nodo}"); IO.inspect(:erpc.call(:"${nodo}", Code, :eval_string, [${JSON.stringify(expr)}]))`]).toString();
}

async function ventana(puerto, nombre) {
  const base = `http://127.0.0.1:${puerto}`;
  const html = await (await fetch(base + '/')).text();
  const control = { perder: 0, congelar: false, ultimoGet: null, posts: [] };
  const vc = new VirtualConsole();
  vc.on('jsdomError', e => errores.push(`${nombre}: ${e.message}`));
  vc.on('error', e => errores.push(`${nombre}: ${e}`));
  const dom = new JSDOM(html, {
    url: base + '/', runScripts: 'dangerously', pretendToBeVisual: true, virtualConsole: vc,
    beforeParse(w) {
      w.fetch = async (ruta, o = {}) => {
        if (!o.method && control.congelar && control.ultimoGet && String(ruta) === '/state')
          return { ok: true, status: 200, json: async () => JSON.parse(control.ultimoGet) };
        const r = await fetch(new URL(ruta, base), o);
        const cuerpo = await r.text();
        if (!o.method && String(ruta) === '/state') control.ultimoGet = cuerpo;
        if (o.method === 'POST') {
          control.posts.push({ body: o.body, status: r.status });
          if (control.perder > 0) { control.perder--; throw new w.TypeError('Failed to fetch'); }
        }
        return { ok: r.ok, status: r.status, json: async () => JSON.parse(cuerpo) };
      };
    }
  });
  const w = dom.window;
  const v = { nombre, puerto, w, ta: w.document.getElementById('ta'), control, $: id => w.document.getElementById(id) };
  await hasta(() => v.$('node').textContent.includes('@'));
  return v;
}

// What a user does: the textarea changes and an input event fires.
function escribir(v, nuevo) {
  v.ta.value = nuevo;
  v.ta.setSelectionRange(nuevo.length, nuevo.length);
  v.ta.dispatchEvent(new v.w.Event('input'));
}

async function quieta(v, esperado) {
  return hasta(async () => v.ta.value === esperado && (await texto(v.puerto)) === esperado);
}

(async () => {
  const [p1, p2, p3] = puertos;
  console.log('== 1 respuesta perdida: el servidor aplica «A», la respuesta no llega, la página reintenta');
  const w1 = await ventana(p1, 'w1');
  w1.control.perder = 1;
  escribir(w1, 'A');
  ok(await hasta(() => w1.control.posts.length >= 2), `la página reintentó (${w1.control.posts.length} POST)`);
  await espera(1000);
  ok(await quieta(w1, 'A'), `después del reintento, servidor y ventana con una sola «A» (servidor: ${JSON.stringify(await texto(p1))})`);
  const [a, b] = w1.control.posts;
  ok(w1.control.posts.length >= 2 && a.body === b.body, `el reintento fue el mismo POST (${w1.control.posts.length} POST, estados ${w1.control.posts.map(p => p.status)})`);

  console.log('== 2 respuesta perdida mientras el usuario sigue escribiendo');
  w1.control.posts = [];
  w1.control.perder = 1;
  escribir(w1, 'AB');
  await espera(50);
  escribir(w1, 'ABC');
  await hasta(() => w1.control.posts.length >= 3);
  await espera(1000);
  ok(await quieta(w1, 'ABC'), `queda «ABC», sin duplicar «B» (servidor: ${JSON.stringify(await texto(p1))})`);

  console.log('== 3 dos ventanas en el mismo nodo: la segunda edita sobre un estado viejo');
  const w2 = await ventana(p1, 'w2');
  ok(await hasta(() => w2.ta.value === 'ABC'), 'la segunda ventana carga «ABC»');
  w2.control.congelar = true;
  escribir(w1, '1ABC');
  ok(await quieta(w1, '1ABC'), 'la primera ventana aplica «1ABC»');
  w2.control.posts = [];
  escribir(w2, 'ABC2');
  w2.control.congelar = false;
  ok(await hasta(async () => (await texto(p1)) === '1ABC2'), `el servidor tiene «1ABC2», cada letra una vez (servidor: ${JSON.stringify(await texto(p1))})`);
  ok(w2.control.posts.some(p => p.status === 409), `la segunda recibió 409 y reenvió (estados ${w2.control.posts.map(p => p.status)})`);
  ok(await hasta(() => w1.ta.value === '1ABC2' && w2.ta.value === '1ABC2'), 'las dos ventanas muestran «1ABC2»');

  console.log('== 4 dos nodos escriben a la vez: los autores remotos no causan 409');
  const w3 = await ventana(p2, 'w3');
  ok(await hasta(() => w3.ta.value === '1ABC2'), 'la ventana del otro nodo ve «1ABC2»');
  w1.control.posts = []; w3.control.posts = [];
  for (let k = 0; k < 10; k++) {
    escribir(w1, w1.ta.value + 'x');
    escribir(w3, 'y' + w3.ta.value);
    await espera(60);
  }
  const iguales = async () => {
    const [t1, t2, t3] = [await texto(p1), await texto(p2), await texto(p3)];
    return t1 === t2 && t2 === t3 && w1.ta.value === t1 && w3.ta.value === t1 && t1;
  };
  ok(await hasta(iguales), 'los tres nodos y las dos ventanas convergen');
  const final = await texto(p1);
  ok((final.match(/x/g) || []).length === 10 && (final.match(/y/g) || []).length === 10, `10 «x» y 10 «y», ninguna perdida ni duplicada (${JSON.stringify(final)})`);
  const estados = [...w1.control.posts, ...w3.control.posts].map(p => p.status);
  ok(estados.every(s => s === 200), `todas las ediciones 200, ningún 409 por autores remotos (${estados.length} POST)`);

  console.log('== 5 pestañas State, Nodes y Raw');
  for (const tab of ['state', 'nodes', 'raw']) {
    w1.w.document.querySelector(`nav button[data-tab="${tab}"]`).click();
    await espera(1500);
  }
  ok(w1.$('p-state').textContent.includes('Vector clock'), 'State muestra el reloj vectorial');
  w1.w.document.querySelector('nav button[data-tab="nodes"]').click();
  ok(await hasta(() => (w1.$('p-nodes').textContent.match(/in sync/g) || []).length === 2), 'Nodes muestra los otros dos nodos «in sync»');
  ok(w1.$('p-nodes').textContent.includes('same ✓'), 'Nodes: mismo texto ✓');
  w1.w.document.querySelector('nav button[data-tab="raw"]').click();
  ok(await hasta(() => w1.$('p-raw').textContent.includes('Raw document')), 'Raw muestra el documento con PosIDs');

  console.log('== 6 salir y unirse se ven en la página');
  const nodo3 = (await (await fetch(`http://127.0.0.1:${p3}/state`)).json()).node;
  const w4 = await ventana(p3, 'w4');
  rpc(nodo3, 'CpdDoc.salir()');
  ok(await hasta(() => w4.$('err').textContent.startsWith('left')), `la cabecera dice «${w4.$('err').textContent}»`);
  escribir(w4, w4.ta.value + '!');
  escribir(w1, 'z' + w1.ta.value);
  await espera(1500);
  ok(!(await texto(p1)).includes('!') && !(await texto(p3)).includes('z'), 'fuera de línea no se ven las ediciones del otro');
  rpc(nodo3, 'CpdDoc.unirse()');
  ok(await hasta(iguales_con(w1, w4, [p1, p2, p3])), 'tras unirse convergen, con «!» y «z»');

  console.log('== 7 vaciar el documento desde la página: seleccionar todo y borrar');
  const antes = (await texto(p1)).length;
  w1.w.document.querySelector('nav button[data-tab="doc"]').click();
  escribir(w1, '');
  ok(await hasta(async () => (await Promise.all([p1, p2, p3].map(texto))).every(t => t === '')), 'los tres nodos quedan con el documento vacío');
  ok(await hasta(() => w4.ta.value === ''), 'la ventana del otro nodo también queda vacía');
  w1.w.document.querySelector('nav button[data-tab="raw"]').click();
  ok(await hasta(() => w1.$('p-raw').textContent.includes(`${antes} tombstones`)), `Raw: los ${antes} caracteres quedan como lápidas`);
  escribir(w1, 'de nuevo');
  ok(await hasta(async () => (await Promise.all([p1, p2, p3].map(texto))).every(t => t === 'de nuevo')), 'se puede volver a escribir y llega a todos');

  console.log('== 8 pestaña History: cada edición agrupada, la más nueva primero');
  w1.w.document.querySelector('nav button[data-tab="history"]').click();
  const filas = () => [...w1.$('p-history').querySelectorAll('tr')].slice(1).map(tr => [...tr.children].map(td => td.textContent));
  ok(await hasta(() => filas().length > 0), `History muestra ediciones (${w1.$('p-history').querySelector('h3')?.textContent})`);
  const [primera, segunda] = filas();
  ok(primera && primera[1] === 'b1' && primera[2] === 'inserted' && primera[3] === 'de␠nuevo', `la más nueva: b1 inserted «de nuevo» (${JSON.stringify(primera)})`);
  ok(segunda && segunda[2] === 'deleted' && [...segunda[3]].length === antes, `antes: el borrado de los ${antes} caracteres en una fila (${JSON.stringify(segunda && segunda.slice(0, 3))})`);
  ok(/^\d{1,2}:\d{2}:\d{2}/.test(primera[0]), `con la hora (${primera[0]})`);
  w1.w.document.querySelector('nav button[data-tab="doc"]').click();
  escribir(w1, w1.ta.value + '!');
  await quieta(w1, 'de nuevo!');
  w1.w.document.querySelector('nav button[data-tab="history"]').click();
  ok(await hasta(() => filas()[0] && filas()[0][3] === 'de␠nuevo!'), `seguir escribiendo en menos de 1,5 s se une a la misma fila (${JSON.stringify(filas()[0])})`);
  await espera(1600);
  w1.w.document.querySelector('nav button[data-tab="doc"]').click();
  escribir(w1, w1.ta.value + '?');
  await quieta(w1, 'de nuevo!?');
  w1.w.document.querySelector('nav button[data-tab="history"]').click();
  ok(await hasta(() => filas()[0] && filas()[0][3] === '?' && filas()[1][3] === 'de␠nuevo!'), 'más tarde, una edición nueva es otra fila arriba');
  const sel = w1.$('sel');
  const otro = [...sel.options].find(o => o.value.startsWith('b2'));
  sel.value = otro.value;
  sel.dispatchEvent(new w1.w.Event('change'));
  ok(await hasta(() => (w1.$('p-history').querySelector('h3')?.textContent || '').includes('b2@')), 'con el selector muestra el History de otro nodo');

  console.log(`== errores de JavaScript en las páginas: ${errores.length}`);
  errores.slice(0, 5).forEach(e => console.log('   ' + e));
  for (const v of [w1, w2, w3, w4]) v.w.close();
  console.log(fallos === 0 && errores.length === 0 ? '== RESULTADO: OK' : `== RESULTADO: FALLÓ (${fallos} comprobaciones)`);
  process.exit(fallos === 0 && errores.length === 0 ? 0 : 1);
})();

function iguales_con(va, vb, ps) {
  return async () => {
    const ts = await Promise.all(ps.map(texto));
    return ts.every(t => t === ts[0]) && va.ta.value === ts[0] && vb.ta.value === ts[0] && ts[0].includes('!') && ts[0].includes('z');
  };
}
