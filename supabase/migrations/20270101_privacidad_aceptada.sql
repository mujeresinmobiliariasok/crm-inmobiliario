-- Privacidad aceptada: marca de quienes consultaron desde una página.
--
-- Todo es aditivo: no borra ni modifica datos existentes (solo marca a quienes ya entraron por un formulario).
--  1) clientes.privacidad_aceptada_at: fecha en que la persona aceptó la política de privacidad.
--     Los formularios de las páginas muestran el aviso «Al enviar tus datos, aceptás que los usemos para responder
--     tu consulta, según nuestra Política de privacidad» junto al botón de enviar: enviar el formulario es aceptarla.
--     La fecha la pone la base; lo que mande la página se ignora.
--  2) Si quien ya era cliente vuelve a consultar desde una página y todavía no tenía la aceptación, se registra.
--     Si ya la tenía, se conserva la fecha original.
--  3) Se marca a quienes ya entraron por un formulario desde que el aviso está publicado (20/12/2026).
--  Solo rige para altas anónimas desde las páginas (origen Landing, Web o Nordeste): el CRM y los procesos del
--  servidor no marcan nada.

-- 1) Fecha de aceptación
alter table public.clientes add column if not exists privacidad_aceptada_at timestamptz;

-- 2) El disparador de las altas anónimas registra la aceptación (mismo comportamiento de antes + la marca)
create or replace function public.clientes_web_antes()
returns trigger
language plpgsql
security definer
set search_path = ''
as $$
declare
  v_email  text;
  v_id     uuid;
  v_acepta boolean;
begin
  -- Solo altas anónimas (formularios de las páginas). CRM y servidor quedan igual.
  if coalesce(auth.role(), '') <> 'anon' then
    return new;
  end if;

  -- Solo las páginas propias llevan el aviso de privacidad junto al botón de enviar.
  v_acepta := public.pagina_de_origen(new.origen) is not null;
  new.privacidad_aceptada_at := case when v_acepta then now() else null end;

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
     set etapa                  = case when c.etapa = 'descartado' then 'nuevo' else c.etapa end,
         temperatura            = case when c.etapa = 'descartado' and c.temperatura = 'frio' then 'tibio' else c.temperatura end,
         telefono               = coalesce(nullif(c.telefono, ''),       left(nullif(new.telefono, ''), 40),       c.telefono),
         apellido               = coalesce(nullif(c.apellido, ''),       left(nullif(new.apellido, ''), 120),      c.apellido),
         ticket_interes         = coalesce(nullif(c.ticket_interes, ''), left(nullif(new.ticket_interes, ''), 120), c.ticket_interes),
         mensaje                = coalesce(nullif(c.mensaje, ''),        left(nullif(new.mensaje, ''), 2000),      c.mensaje),
         proyecto_interes       = coalesce(left(nullif(new.proyecto_interes, ''), 120), c.proyecto_interes),
         privacidad_aceptada_at = case when v_acepta then coalesce(c.privacidad_aceptada_at, now()) else c.privacidad_aceptada_at end
   where c.id = v_id;

  return null;   -- no se inserta una fila duplicada
end;
$$;

revoke all on function public.clientes_web_antes() from public, anon, authenticated;

-- 3) Quienes ya consultaron desde una página con el aviso publicado
update public.clientes
   set privacidad_aceptada_at = created_at at time zone 'UTC'
 where privacidad_aceptada_at is null
   and origen in ('Landing', 'Web', 'Nordeste')
   and created_at >= timestamp '2026-12-21 00:00:00';

-- Que la API de datos reconozca enseguida la columna nueva.
notify pgrst, 'reload schema';

-- ---------------------------------------------------------------------------------------------
-- PARA DESHACER (no se ejecuta; copiar y correr solo si hiciera falta volver atrás)
-- ---------------------------------------------------------------------------------------------
-- -- Deshace migracion_privacidad.sql: deja el disparador como estaba y quita la columna nueva.
-- -- Los clientes y el resto de sus datos no se tocan. (Se pierde lo guardado en clientes.privacidad_aceptada_at.)
-- create or replace function public.clientes_web_antes()
-- returns trigger
-- language plpgsql
-- security definer
-- set search_path = ''
-- as $$
-- declare
--   v_email text;
--   v_id    uuid;
-- begin
--   -- Solo altas anónimas (formularios de las páginas). CRM y servidor quedan igual.
--   if coalesce(auth.role(), '') <> 'anon' then
--     return new;
--   end if;
--
--   v_email := nullif(lower(btrim(new.email)), '');
--   new.email := v_email;
--   if v_email is null then
--     return new;
--   end if;
--
--   select c.id into v_id
--     from public.clientes c
--    where lower(btrim(c.email)) = v_email
--    order by c.created_at asc, c.id asc
--    limit 1
--    for update;
--
--   if v_id is null then
--     return new;
--   end if;
--
--   -- Este camino no pasa por la política de alta (la fila no se inserta): los topes de largo se aplican acá.
--   insert into public.consultas_web (cliente_id, origen, pagina, proyecto_codigo, ticket_interes, mensaje, notas, cliente_nuevo)
--   values (v_id,
--           left(new.origen, 80),
--           public.pagina_de_origen(new.origen),
--           left(new.proyecto_interes, 120),
--           left(new.ticket_interes, 120),
--           left(new.mensaje, 2000),
--           left(new.notas, 2000),
--           false);
--
--   update public.clientes c
--      set etapa            = case when c.etapa = 'descartado' then 'nuevo' else c.etapa end,
--          temperatura      = case when c.etapa = 'descartado' and c.temperatura = 'frio' then 'tibio' else c.temperatura end,
--          telefono         = coalesce(nullif(c.telefono, ''),       left(nullif(new.telefono, ''), 40),       c.telefono),
--          apellido         = coalesce(nullif(c.apellido, ''),       left(nullif(new.apellido, ''), 120),      c.apellido),
--          ticket_interes   = coalesce(nullif(c.ticket_interes, ''), left(nullif(new.ticket_interes, ''), 120), c.ticket_interes),
--          mensaje          = coalesce(nullif(c.mensaje, ''),        left(nullif(new.mensaje, ''), 2000),      c.mensaje),
--          proyecto_interes = coalesce(left(nullif(new.proyecto_interes, ''), 120), c.proyecto_interes)
--    where c.id = v_id;
--
--   return null;   -- no se inserta una fila duplicada
-- end;
-- $$;
--
-- revoke all on function public.clientes_web_antes() from public, anon, authenticated;
-- alter table public.clientes drop column privacidad_aceptada_at;
-- notify pgrst, 'reload schema';
