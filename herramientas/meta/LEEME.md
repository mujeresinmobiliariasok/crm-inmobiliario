# Importar contactos de Meta Lead Ads al CRM (Etapa 1)

1. **Una sola vez:** pegar `supabase/migrations/20261216_consultas_meta.sql` en Supabase → SQL Editor → Run.
2. Descargar de Meta Business Suite los CSV de cada formulario (rango de fechas más amplio).
3. Generar el SQL de carga:
   `node herramientas/meta/importar-meta.js importacion.sql formulario1.csv formulario2.csv ...`
4. Pegar `importacion.sql` en el SQL Editor → Run. Al final muestra cuántos clientes se crearon y cuántos ya existían.

Qué hace:
- Una persona = un cliente. Se unen por email o teléfono (el teléfono se normaliza a 549…), dentro de los archivos y contra los clientes que ya están en el CRM.
- Los nuevos entran en etapa **Nuevo**, origen Facebook o Instagram según de dónde vino el formulario, con la fecha en que lo completaron.
- A los que ya existían no se les toca nada: solo se les suma la consulta.
- Cada formulario queda en la tabla `consultas_meta` (anuncio, campaña, formulario, fecha, respuestas) y como nota en el historial del cliente.
- Se puede correr de nuevo con archivos que se superponen: no duplica (usa el id de lead de Meta).
- Filas sin email ni teléfono se omiten.

Los CSV contienen datos personales: no subirlos al repositorio.
