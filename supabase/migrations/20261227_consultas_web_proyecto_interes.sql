-- Consultas desde las páginas + proyecto de interés del cliente.
--
-- Todo es aditivo: no borra ni modifica datos existentes.
--  1) clientes.proyecto_interes: código del proyecto en el catálogo de las páginas (ej. inv-haaus-soldado).
--  2) consultas_web: historial de cada consulta que llega desde una página (el CRM solo la lee).
--  3) El alta anónima de las páginas acepta el campo nuevo, con tope de largo como los demás.
--  4) Si quien ya es cliente vuelve a consultar desde una página (mismo email), en vez de fallar con
--     "ya existe" (409) la consulta se guarda en su historial, se completan los datos que tenía vacíos
--     y, si estaba en "Descartado", vuelve a "Nuevo". Solo rige para altas anónimas (los formularios
--     de las páginas): el CRM y los procesos del servidor funcionan igual que antes.

-- 1) Proyecto de interés
alter table public.clientes add column if not exists proyecto_interes text;

-- 2) Historial de consultas desde las páginas
create table if not exists public.consultas_web (
  id              uuid primary key default gen_random_uuid(),
  cliente_id      uuid not null references public.clientes(id) on delete cascade,
  created_at      timestamptz not null default now(),
  origen          text,
  pagina          text,
  proyecto_codigo text,
  ticket_interes  text,
  mensaje         text,
  notas           text,
  cliente_nuevo   boolean not null default false
);
create index if not exists consultas_web_cliente_idx  on public.consultas_web (cliente_id, created_at desc);
create index if not exists consultas_web_proyecto_idx on public.consultas_web (proyecto_codigo) where proyecto_codigo is not null;

alter table public.consultas_web enable row level security;
revoke all on public.consultas_web from anon, authenticated;
grant select on public.consultas_web to authenticated;
create policy consultas_web_auth_select on public.consultas_web
  for select to authenticated
  using (exists (select 1 from public.clientes c where c.id = consultas_web.cliente_id));

-- 3) El alta anónima admite el campo nuevo (mismas condiciones de siempre + tope de largo)
alter policy clientes_anon_insert on public.clientes
  with check (
    (coalesce(etapa, 'nuevo'::text) = 'nuevo'::text)
    and (char_length(coalesce(notas, ''::text)) <= 2000)
    and ((char_length(coalesce(nombre, ''::text)) >= 1) and (char_length(coalesce(nombre, ''::text)) <= 120))
    and (char_length(coalesce(apellido, ''::text)) <= 120)
    and (char_length(coalesce(email, ''::text)) <= 200)
    and (char_length(coalesce(telefono, ''::text)) <= 40)
    and (char_length(coalesce(origen, ''::text)) <= 80)
    and (char_length(coalesce(ticket_interes, ''::text)) <= 120)
    and (char_length(coalesce(mensaje, ''::text)) <= 2000)
    and (char_length(coalesce(proyecto_interes, ''::text)) <= 120)
  );

-- 4) Página de la que viene una consulta, según el origen que mandan los formularios
create or replace function public.pagina_de_origen(p_origen text)
returns text
language sql
immutable
set search_path = ''
as $$
  select case p_origen
           when 'Landing' then 'inversiones'
           when 'Web'     then 'especiales'
           when 'Nordeste' then 'nordeste'
         end
$$;

-- 4a) Antes de guardar un alta anónima: si el email ya es de un cliente, no se crea otro;
--     se registra la consulta en su historial y se actualiza lo mínimo.
create or replace function public.clientes_web_antes()
returns trigger
language plpgsql
security definer
set search_path = ''
as $$
declare
  v_email text;
  v_id    uuid;
begin
  -- Solo altas anónimas (formularios de las páginas). CRM y servidor quedan igual.
  if coalesce(auth.role(), '') <> 'anon' then
    return new;
  end if;

  v_email := nullif(lower(btrim(new.email)), '');
  new.email := v_email;
  if v_email is null then
    return new;
  end if;

  select c.id into v_id
    from public.clientes c
   where lower(btrim(c.email)) = v_email
   order by c.created_at asc, c.id asc
   limit 1
   for update;

  if v_id is null then
    return new;
  end if;

  -- Este camino no pasa por la política de alta (la fila no se inserta): los topes de largo se aplican acá.
  insert into public.consultas_web (cliente_id, origen, pagina, proyecto_codigo, ticket_interes, mensaje, notas, cliente_nuevo)
  values (v_id,
          left(new.origen, 80),
          public.pagina_de_origen(new.origen),
          left(new.proyecto_interes, 120),
          left(new.ticket_interes, 120),
          left(new.mensaje, 2000),
          left(new.notas, 2000),
          false);

  update public.clientes c
     set etapa            = case when c.etapa = 'descartado' then 'nuevo' else c.etapa end,
         temperatura      = case when c.etapa = 'descartado' and c.temperatura = 'frio' then 'tibio' else c.temperatura end,
         telefono         = coalesce(nullif(c.telefono, ''),       left(nullif(new.telefono, ''), 40),       c.telefono),
         apellido         = coalesce(nullif(c.apellido, ''),       left(nullif(new.apellido, ''), 120),      c.apellido),
         ticket_interes   = coalesce(nullif(c.ticket_interes, ''), left(nullif(new.ticket_interes, ''), 120), c.ticket_interes),
         mensaje          = coalesce(nullif(c.mensaje, ''),        left(nullif(new.mensaje, ''), 2000),      c.mensaje),
         proyecto_interes = coalesce(left(nullif(new.proyecto_interes, ''), 120), c.proyecto_interes)
   where c.id = v_id;

  return null;   -- no se inserta una fila duplicada
end;
$$;

-- 4b) Después de guardar un alta anónima nueva: queda su primera consulta en el historial.
create or replace function public.clientes_web_despues()
returns trigger
language plpgsql
security definer
set search_path = ''
as $$
begin
  if coalesce(auth.role(), '') = 'anon' then
    insert into public.consultas_web (cliente_id, origen, pagina, proyecto_codigo, ticket_interes, mensaje, notas, cliente_nuevo)
    values (new.id, new.origen, public.pagina_de_origen(new.origen), new.proyecto_interes, new.ticket_interes, new.mensaje, new.notas, true);
  end if;
  return null;
end;
$$;

revoke all on function public.pagina_de_origen(text)   from public, anon, authenticated;
revoke all on function public.clientes_web_antes()     from public, anon, authenticated;
revoke all on function public.clientes_web_despues()   from public, anon, authenticated;

create trigger clientes_web_antes
  before insert on public.clientes
  for each row execute function public.clientes_web_antes();

create trigger clientes_web_despues
  after insert on public.clientes
  for each row execute function public.clientes_web_despues();

-- Que la API de datos reconozca enseguida la columna nueva.
notify pgrst, 'reload schema';

-- ---------------------------------------------------------------------------------------------
-- PARA DESHACER (no se ejecuta; copiar y correr solo si hiciera falta volver atrás)
-- ---------------------------------------------------------------------------------------------
-- -- Deshace migracion_consultas_web.sql: quita los disparadores, funciones, el historial y la columna nueva,
-- -- y deja la política de alta anónima como estaba. Los clientes y sus datos no se tocan.
-- -- (Se pierde lo guardado en consultas_web y en clientes.proyecto_interes.)
-- drop trigger  clientes_web_despues on public.clientes;
-- drop trigger  clientes_web_antes   on public.clientes;
-- drop function public.clientes_web_despues();
-- drop function public.clientes_web_antes();
-- drop function public.pagina_de_origen(text);
-- drop table    public.consultas_web;
-- alter policy clientes_anon_insert on public.clientes
--   with check (
--     (coalesce(etapa, 'nuevo'::text) = 'nuevo'::text)
--     and (char_length(coalesce(notas, ''::text)) <= 2000)
--     and ((char_length(coalesce(nombre, ''::text)) >= 1) and (char_length(coalesce(nombre, ''::text)) <= 120))
--     and (char_length(coalesce(apellido, ''::text)) <= 120)
--     and (char_length(coalesce(email, ''::text)) <= 200)
--     and (char_length(coalesce(telefono, ''::text)) <= 40)
--     and (char_length(coalesce(origen, ''::text)) <= 80)
--     and (char_length(coalesce(ticket_interes, ''::text)) <= 120)
--     and (char_length(coalesce(mensaje, ''::text)) <= 2000)
--   );
-- alter table public.clientes drop column proyecto_interes;
-- notify pgrst, 'reload schema';
