-- Módulo de propiedades · CRM Mujeres Inmobiliarias
-- Reusa las tablas existentes emprendimientos y unidades.
-- Agrega el vínculo cliente ↔ unidad y permisos para usuarios con sesión iniciada.

create table if not exists public.cliente_unidades (
  id uuid primary key default gen_random_uuid(),
  cliente_id uuid not null references public.clientes(id) on delete cascade,
  unidad_id uuid not null references public.unidades(id) on delete cascade,
  relacion text not null default 'interesado'
    check (relacion in ('interesado','visito','oferto','reservo','compro')),
  notas text,
  created_at timestamptz not null default now(),
  unique (cliente_id, unidad_id)
);
create index if not exists cliente_unidades_unidad_idx on public.cliente_unidades (unidad_id);

alter table public.cliente_unidades enable row level security;
alter table public.emprendimientos enable row level security;
alter table public.unidades enable row level security;

create policy cliente_unidades_auth_all on public.cliente_unidades for all to authenticated using (true) with check (true);
create policy emprendimientos_auth_all on public.emprendimientos for all to authenticated using (true) with check (true);
create policy unidades_auth_all on public.unidades for all to authenticated using (true) with check (true);

-- Origen del lead: por qué emprendimiento o unidad ingresó el cliente
-- (las páginas web pueden enviarlo al cargar el lead)
alter table public.clientes
  add column if not exists emprendimiento_origen_id uuid references public.emprendimientos(id) on delete set null,
  add column if not exists unidad_origen_id uuid references public.unidades(id) on delete set null;
create index if not exists clientes_emp_origen_idx on public.clientes (emprendimiento_origen_id);
