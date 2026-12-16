-- Integración Meta Lead Ads → CRM · Etapa 1
-- Pegar UNA vez en Supabase → SQL Editor → Run.
-- Crea:
--   1) normalizar_tel(): deja el teléfono como 549XXXXXXXXXX (igual que el botón de WhatsApp del CRM),
--      para detectar duplicados aunque estén escritos distinto.
--   2) consultas_meta: una fila por cada formulario completado en un anuncio de Meta.
--      Un mismo cliente puede tener varias (consultó por varios anuncios).
-- No modifica ni borra datos existentes.

create or replace function public.normalizar_tel(tel text)
returns text language plpgsql immutable as $$
declare n text := regexp_replace(coalesce(tel, ''), '\D', '', 'g');
begin
  if n = '' then return ''; end if;
  if n like '00%' then return substr(n, 3); end if;
  if n like '54%' then
    -- 54 + 11 15 xxxx → 549 11 xxxx ; 54 11 xxxx → 549 11 xxxx
    if length(n) = 12 and substr(n, 3, 1) <> '9' then return '549' || substr(n, 3); end if;
    return n;
  end if;
  if n like '0%' then n := substr(n, 2); end if;
  if length(n) = 12 and substr(n, 3, 2) = '15' then n := substr(n, 1, 2) || substr(n, 5); end if;
  if length(n) = 10 then return '549' || n; end if;
  return n;
end $$;

create table if not exists public.consultas_meta (
  id uuid primary key default gen_random_uuid(),
  cliente_id uuid not null references public.clientes(id) on delete cascade,
  meta_lead_id text unique,          -- id del lead en Meta (evita cargar dos veces el mismo)
  fecha timestamptz,                 -- cuándo completó el formulario
  plataforma text,                   -- fb / ig
  formulario text,
  anuncio text,
  conjunto text,
  campania text,
  es_organico boolean,
  respuestas jsonb,                  -- preguntas extra del formulario
  created_at timestamptz not null default now()
);
create index if not exists consultas_meta_cliente_idx on public.consultas_meta (cliente_id);

alter table public.consultas_meta enable row level security;
drop policy if exists consultas_meta_auth_all on public.consultas_meta;
-- Cada usuario ve las consultas de los clientes que puede ver (respeta socio/vendedor).
create policy consultas_meta_auth_all on public.consultas_meta
  for all to authenticated
  using (exists (select 1 from public.clientes c where c.id = cliente_id))
  with check (exists (select 1 from public.clientes c where c.id = cliente_id));
revoke all on public.consultas_meta from anon;
