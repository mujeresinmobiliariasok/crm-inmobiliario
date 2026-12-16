#!/usr/bin/env node
// Importación de contactos de Meta Lead Ads → CRM (Etapa 1)
//
// Uso:  node herramientas/meta/importar-meta.js salida.sql archivo1.csv [archivo2.csv ...]
//
// Lee los CSV que descarga Meta (Centro de clientes potenciales o Formularios instantáneos;
// acepta UTF-16 con tabulaciones o UTF-8 con comas) y genera un archivo SQL para pegar en
// Supabase → SQL Editor. Ese SQL:
//   - crea cada persona UNA sola vez (sin duplicados por email o teléfono, ni entre archivos
//     ni contra los clientes que ya están en el CRM);
//   - a los nuevos los carga en etapa "Nuevo", origen Facebook/Instagram;
//   - a los que ya existían NO les cambia la etapa ni los datos: solo les suma la consulta;
//   - registra cada formulario completado en consultas_meta (anuncio, campaña, formulario, fecha)
//     y deja una nota en el historial del cliente;
//   - se puede correr dos veces sin duplicar nada (usa el id de lead de Meta).
// Requiere haber aplicado antes supabase/migrations/20261216_consultas_meta.sql.

const fs = require('fs');
const path = require('path');

const [salida, ...archivos] = process.argv.slice(2);
if (!salida || !archivos.length) {
  console.error('Uso: node importar-meta.js salida.sql archivo1.csv [archivo2.csv ...]');
  process.exit(1);
}

// ---------- lectura de CSV ----------
function leerTexto(file) {
  const buf = fs.readFileSync(file);
  if (buf[0] === 0xff && buf[1] === 0xfe) return buf.slice(2).toString('utf16le');
  if (buf[0] === 0xfe && buf[1] === 0xff) { // UTF-16 BE → LE
    const b = Buffer.from(buf.slice(2)); b.swap16(); return b.toString('utf16le');
  }
  // UTF-16 LE sin BOM: muchos bytes 0 en posiciones impares
  if (buf.length > 4 && buf[1] === 0 && buf[3] === 0) return buf.toString('utf16le');
  let t = buf.toString('utf8');
  return t.charCodeAt(0) === 0xfeff ? t.slice(1) : t;
}

function parsearCSV(texto) {
  const primera = texto.split(/\r?\n/, 1)[0];
  const sep = (primera.match(/\t/g) || []).length > (primera.match(/,/g) || []).length ? '\t'
    : (primera.match(/;/g) || []).length > (primera.match(/,/g) || []).length ? ';' : ',';
  const filas = []; let fila = [], campo = '', comillas = false;
  for (let i = 0; i < texto.length; i++) {
    const ch = texto[i];
    if (comillas) {
      if (ch === '"') { if (texto[i + 1] === '"') { campo += '"'; i++; } else comillas = false; }
      else campo += ch;
    } else if (ch === '"' && campo === '') comillas = true;
    else if (ch === sep) { fila.push(campo); campo = ''; }
    else if (ch === '\n' || ch === '\r') {
      if (ch === '\r' && texto[i + 1] === '\n') i++;
      fila.push(campo); campo = '';
      if (fila.some(v => v.trim() !== '')) filas.push(fila);
      fila = [];
    } else campo += ch;
  }
  fila.push(campo); if (fila.some(v => v.trim() !== '')) filas.push(fila);
  const enc = (filas.shift() || []).map(h => h.trim());
  return filas.map(f => Object.fromEntries(enc.map((h, i) => [h, (f[i] || '').trim()])));
}

// ---------- normalización ----------
const limpiarMeta = v => String(v || '').replace(/^[a-z]{1,3}:/i, '').trim(); // Meta antepone "p:", "l:", "ag:", etc.
const sinAcentos = s => s.normalize('NFD').replace(/[̀-ͯ]/g, '').toLowerCase();

// Igual que public.normalizar_tel() en la base.
function normalizarTel(tel) {
  let n = String(tel || '').replace(/\D/g, '');
  if (!n) return '';
  if (n.startsWith('00')) return n.slice(2);
  if (n.startsWith('54')) return (n.length === 12 && n[2] !== '9') ? '549' + n.slice(2) : n;
  if (n.startsWith('0')) n = n.slice(1);
  if (n.length === 12 && n.slice(2, 4) === '15') n = n.slice(0, 2) + n.slice(4);
  return n.length === 10 ? '549' + n : n;
}
const normalizarEmail = e => { const v = limpiarMeta(e).toLowerCase(); return /.+@.+\..+/.test(v) ? v : ''; };

// Columnas fijas que exporta Meta (en inglés o castellano según la cuenta).
const COLS = {
  id: ['id', 'lead_id', 'id del cliente potencial'],
  fecha: ['created_time', 'fecha de creacion', 'hora de creacion'],
  anuncio: ['ad_name', 'nombre del anuncio'],
  conjunto: ['adset_name', 'nombre del conjunto de anuncios'],
  campania: ['campaign_name', 'nombre de la campana'],
  formulario: ['form_name', 'nombre del formulario'],
  organico: ['is_organic', 'es organico'],
  plataforma: ['platform', 'plataforma'],
  nombreCompleto: ['full_name', 'nombre completo', 'nombre_completo'],
  nombre: ['first_name', 'nombre'],
  apellido: ['last_name', 'apellido'],
  email: ['email', 'correo electronico', 'correo_electronico', 'work_email'],
  telefono: ['phone_number', 'phone', 'numero de telefono', 'telefono', 'número_de_teléfono', 'whatsapp_number'],
};
const IGNORAR = new Set(['ad_id', 'adset_id', 'campaign_id', 'form_id', 'lead_status', 'inbox_url', 'estado del cliente potencial'].map(sinAcentos));

function campo(row, claves) {
  for (const k of Object.keys(row)) {
    const kn = sinAcentos(k).replace(/_/g, ' ');
    if (claves.some(c => sinAcentos(c).replace(/_/g, ' ') === kn)) return row[k];
  }
  return '';
}
const usadas = new Set(Object.values(COLS).flat().map(c => sinAcentos(c).replace(/_/g, ' ')));

// ---------- procesamiento ----------
const personas = new Map(); // clave → persona
const porEmail = new Map(), porTel = new Map();
const leadsVistos = new Set();
let totalFilas = 0, sinContacto = 0, leadRepetido = 0;

for (const file of archivos) {
  const filas = parsearCSV(leerTexto(file));
  for (const r of filas) {
    totalFilas++;
    // Si el archivo no trae el id del lead, se arma uno estable con formulario+fecha+contacto.
    const leadId = limpiarMeta(campo(r, COLS.id)) || 'sin-id:' + require('crypto').createHash('sha1')
      .update([campo(r, COLS.formulario), campo(r, COLS.fecha), campo(r, COLS.email), campo(r, COLS.telefono)].join('|')).digest('hex').slice(0, 16);
    if (leadId && leadsVistos.has(leadId)) { leadRepetido++; continue; }
    if (leadId) leadsVistos.add(leadId);

    const email = normalizarEmail(campo(r, COLS.email));
    const telRaw = limpiarMeta(campo(r, COLS.telefono));
    const tel = normalizarTel(telRaw);
    if (!email && !tel) { sinContacto++; continue; }

    let nombre = limpiarMeta(campo(r, COLS.nombre)), apellido = limpiarMeta(campo(r, COLS.apellido));
    const completo = limpiarMeta(campo(r, COLS.nombreCompleto));
    if (!nombre && completo) { const p = completo.split(/\s+/); nombre = p.shift(); apellido = apellido || p.join(' '); }

    const respuestas = {};
    for (const [k, v] of Object.entries(r)) {
      const kn = sinAcentos(k).replace(/_/g, ' ');
      if (!v || usadas.has(kn) || IGNORAR.has(sinAcentos(k))) continue;
      respuestas[k.replace(/_/g, ' ')] = limpiarMeta(v).replace(/_/g, ' ');
    }

    const plat = limpiarMeta(campo(r, COLS.plataforma)).toLowerCase();
    const consulta = {
      leadId, fecha: limpiarMeta(campo(r, COLS.fecha)), plataforma: plat,
      formulario: limpiarMeta(campo(r, COLS.formulario)), anuncio: limpiarMeta(campo(r, COLS.anuncio)),
      conjunto: limpiarMeta(campo(r, COLS.conjunto)), campania: limpiarMeta(campo(r, COLS.campania)),
      organico: /^(true|verdadero|si|sí|1)$/i.test(limpiarMeta(campo(r, COLS.organico))),
      respuestas, archivo: path.basename(file),
    };

    // misma persona si coincide email o teléfono
    let p = (email && porEmail.get(email)) || (tel && porTel.get(tel));
    if (!p) {
      p = { clave: personas.size + 1, nombre: nombre || '(sin nombre)', apellido: apellido || '', email, tel, telRaw,
            origen: plat === 'ig' ? 'Instagram' : 'Facebook', consultas: [] };
      personas.set(p.clave, p);
    } else {
      if (!p.email && email) p.email = email;
      if (!p.tel && tel) { p.tel = tel; p.telRaw = telRaw; }
      if (p.nombre === '(sin nombre)' && nombre) { p.nombre = nombre; p.apellido = apellido || p.apellido; }
    }
    if (email) porEmail.set(email, p);
    if (tel) porTel.set(tel, p);
    p.consultas.push(consulta);
  }
}

// ---------- SQL ----------
const q = v => (v === null || v === undefined || v === '') ? 'null' : `'${String(v).replace(/'/g, "''")}'`;
const qj = o => Object.keys(o).length ? `${q(JSON.stringify(o))}::jsonb` : 'null';
const qts = v => { const d = new Date(v); return v && !isNaN(d) ? `'${d.toISOString()}'::timestamptz` : 'null'; };

function notaDe(c) {
  const partes = [c.anuncio && `anuncio "${c.anuncio}"`, c.formulario && `formulario "${c.formulario}"`, c.campania && `campaña "${c.campania}"`].filter(Boolean);
  const resp = Object.entries(c.respuestas).map(([k, v]) => `${k}: ${v}`).join(' · ');
  return `Consulta desde Meta (${c.plataforma === 'ig' ? 'Instagram' : 'Facebook'}${c.organico ? ', orgánico' : ''})` +
    (partes.length ? `: ${partes.join(', ')}` : '') + (resp ? `. Respuestas: ${resp}` : '');
}

const L = [];
L.push(`-- Importación Meta Lead Ads → CRM · generado ${new Date().toISOString().slice(0, 16).replace('T', ' ')} UTC`);
L.push(`-- Archivos: ${archivos.map(f => path.basename(f)).join(', ')}`);
L.push(`-- Personas únicas en los archivos: ${personas.size} · formularios: ${[...personas.values()].reduce((a, p) => a + p.consultas.length, 0)}`);
L.push('-- Pegar en Supabase → SQL Editor → Run. Al final muestra un resumen.');
L.push('begin;');
L.push('create temp table imp_personas (clave int primary key, nombre text, apellido text, telefono text, tel_n text, email_n text, origen text, cliente_id uuid, es_nuevo boolean default false) on commit drop;');
L.push('create temp table imp_consultas (clave int, meta_lead_id text, fecha timestamptz, plataforma text, formulario text, anuncio text, conjunto text, campania text, es_organico boolean, respuestas jsonb, nota text) on commit drop;');

const ps = [...personas.values()];
for (let i = 0; i < ps.length; i += 200) {
  L.push('insert into imp_personas (clave, nombre, apellido, telefono, tel_n, email_n, origen) values');
  L.push(ps.slice(i, i + 200).map(p => `(${p.clave}, ${q(p.nombre)}, ${q(p.apellido) === 'null' ? "''" : q(p.apellido)}, ${q(p.telRaw)}, ${q(p.tel)}, ${q(p.email)}, ${q(p.origen)})`).join(',\n') + ';');
}
const cs = ps.flatMap(p => p.consultas.map(c => ({ ...c, clave: p.clave })));
for (let i = 0; i < cs.length; i += 200) {
  L.push('insert into imp_consultas values');
  L.push(cs.slice(i, i + 200).map(c => `(${c.clave}, ${q(c.leadId)}, ${qts(c.fecha)}, ${q(c.plataforma)}, ${q(c.formulario)}, ${q(c.anuncio)}, ${q(c.conjunto)}, ${q(c.campania)}, ${c.organico}, ${qj(c.respuestas)}, ${q(notaDe(c))})`).join(',\n') + ';');
}

L.push(`
-- 1) Buscar si la persona ya está en el CRM (por email o teléfono)
update imp_personas i set cliente_id = (
  select c.id from public.clientes c
  where (i.email_n is not null and lower(trim(c.email)) = i.email_n)
     or (i.tel_n is not null and public.normalizar_tel(c.telefono) = i.tel_n)
  order by c.created_at limit 1);

-- 2) Crear los que no existen, en etapa "nuevo"
update imp_personas set cliente_id = gen_random_uuid(), es_nuevo = true where cliente_id is null;
insert into public.clientes (id, nombre, apellido, telefono, email, origen, temperatura, etapa, notas, created_at)
select i.id_, i.nombre, i.apellido, i.telefono, i.email_n, i.origen, 'tibio', 'nuevo',
       'Importado desde Meta Lead Ads', coalesce(i.primera, now())
from (select p.cliente_id as id_, p.*, (select min(fecha) from imp_consultas c where c.clave = p.clave) as primera
      from imp_personas p where p.es_nuevo) i;

-- 3) Registrar cada formulario (no repite si ya se importó antes)
with ins as (
  insert into public.consultas_meta (cliente_id, meta_lead_id, fecha, plataforma, formulario, anuncio, conjunto, campania, es_organico, respuestas)
  select p.cliente_id, c.meta_lead_id, c.fecha, c.plataforma, c.formulario, c.anuncio, c.conjunto, c.campania, c.es_organico, c.respuestas
  from imp_consultas c join imp_personas p using (clave)
  on conflict (meta_lead_id) do nothing
  returning meta_lead_id, cliente_id
)
-- 4) Nota en el historial del cliente por cada consulta nueva
insert into public.historial (cliente_id, tipo, descripcion, created_at)
select ins.cliente_id, 'Nota interna', c.nota, coalesce(c.fecha, now())
from ins join imp_consultas c on c.meta_lead_id = ins.meta_lead_id;

-- Resumen
select count(*) filter (where es_nuevo) as clientes_nuevos,
       count(*) filter (where not es_nuevo) as ya_existian_en_el_crm,
       (select count(*) from imp_consultas) as formularios_en_archivos
from imp_personas;
commit;`);

fs.writeFileSync(salida, L.join('\n') + '\n');
console.log(`Filas leídas: ${totalFilas}`);
console.log(`Personas únicas: ${personas.size}`);
console.log(`Formularios a registrar: ${cs.length}`);
console.log(`Duplicados unidos dentro de los archivos: ${cs.length - personas.size}`);
console.log(`Leads repetidos (mismo id de Meta): ${leadRepetido}`);
console.log(`Sin email ni teléfono (omitidos): ${sinContacto}`);
console.log(`SQL generado: ${salida}`);
