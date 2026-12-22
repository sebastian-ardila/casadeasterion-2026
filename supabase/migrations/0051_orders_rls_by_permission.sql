-- Los pedidos se leen y cambian según el permiso «Pedidos» de cada usuario.
--
-- Las políticas de 0032 y 0034 usan is_admin(), que desde 0026 también es
-- verdadera para los editores. Un editor sin permiso no veía la sección en el
-- CMS, pero con su sesión podía leer, cambiar y borrar cualquier pedido —con
-- email, teléfono y notas del cliente— llamando a la API directamente.
--
-- has_permission() da siempre sí al owner y consulta admin_permissions para el
-- resto, igual que el CMS. El cliente sigue viendo sus propios pedidos.

begin;

drop policy "purchase_intents select own or admin" on public.purchase_intents;
create policy "purchase_intents select own or permitted"
  on public.purchase_intents for select
  to authenticated
  using (
    profile_id = (select auth.uid())
    or (select public.has_permission(auth.uid(), 'orders', 'view'))
  );

drop policy "purchase_intent_items select own or admin" on public.purchase_intent_items;
create policy "purchase_intent_items select own or permitted"
  on public.purchase_intent_items for select
  to authenticated
  using (
    (select public.has_permission(auth.uid(), 'orders', 'view'))
    or exists (
      select 1 from public.purchase_intents pi
      where pi.id = intent_id and pi.profile_id = (select auth.uid())
    )
  );

drop policy "purchase_intents update admin" on public.purchase_intents;
create policy "purchase_intents update permitted"
  on public.purchase_intents for update
  to authenticated
  using ((select public.has_permission(auth.uid(), 'orders', 'edit')))
  with check ((select public.has_permission(auth.uid(), 'orders', 'edit')));

drop policy "purchase_intents delete admin" on public.purchase_intents;
create policy "purchase_intents delete permitted"
  on public.purchase_intents for delete
  to authenticated
  using ((select public.has_permission(auth.uid(), 'orders', 'edit')));

commit;
