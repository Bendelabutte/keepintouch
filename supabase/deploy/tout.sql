-- supabase/deploy/tout.sql
-- Les 17 migrations de Keepintouch 4.0, dans l'ordre exact du § 1.2 de DEPLOY.md, en un seul lancement.
-- FICHIER GÉNÉRÉ : concaténation fidèle de supabase/migrations (de 20261029100000_transactions.sql à
-- 20261120100000_arrondis_parts.sql). Ne pas le modifier à la main : corriger la migration, puis le régénérer.
--
-- Mode d'emploi : tout sélectionner, copier, coller dans une nouvelle requête de l'éditeur SQL Supabase, « Run ».
-- Résultat attendu : une ligne « Les 17 migrations sont appliquées ».
--
-- Chaque migration garde son begin / commit : en cas d'erreur, les migrations précédentes restent appliquées,
-- celle en erreur n'a rien modifié, les suivantes ne sont pas lancées. Pour savoir où l'on en est : le message
-- « Migration n/17 » (s'il est affiché) ou la requête V0 de l'annexe de DEPLOY.md. Après correction, ce fichier
-- peut être relancé en entier (toutes les migrations sont rejouables dans l'ordre).
--
-- AVANT de lancer : pré-contrôles V1, V4 et V5 de DEPLOY.md. APRÈS : supabase/deploy/controles.sql.


-- =====================================================================================
-- Migration 1/17 : 20261029100000_transactions.sql
-- =====================================================================================
do $notice$ begin raise notice 'Migration 1/17 : 20261029100000_transactions.sql'; end $notice$;

-- 2026-10-29 : Module Transactions (ventes et locations)
-- Biens, transactions, participants (négociateurs), déductions avant commission,
-- RLS, validation admin, RPC d'enregistrement et reprise de l'historique clients.commission_ttc.
-- Rejouable : create ... if not exists, create or replace, drop ... if exists, reprise sans doublon.
begin;

-- =====================================================================
-- 1. Tables
-- =====================================================================

create table if not exists public.properties (
  id            uuid primary key default gen_random_uuid(),
  address       text,
  postal_code   text,
  city          text,
  property_type text check (property_type in ('appartement', 'maison', 'local', 'parking', 'terrain', 'autre')),
  surface       numeric check (surface is null or surface >= 0),
  created_by    uuid default auth.uid() references public.profiles(id) on delete set null,
  created_at    timestamptz not null default now()
);

create table if not exists public.transactions (
  id               uuid primary key default gen_random_uuid(),
  kind             text not null check (kind in ('sale', 'rental')),
  property_id      uuid not null
                   constraint transactions_property_id_fkey references public.properties(id) on delete restrict,
  -- vendeur ou bailleur / acquéreur ou locataire : fiche client, ou libellé libre si pas de fiche
  seller_client_id uuid
                   constraint transactions_seller_client_id_fkey references public.clients(id) on delete set null,
  seller_label     text,
  buyer_client_id  uuid
                   constraint transactions_buyer_client_id_fkey references public.clients(id) on delete set null,
  buyer_label      text,
  -- prix de vente, ou loyer mensuel charges comprises pour une location
  price            numeric check (price is null or price >= 0),
  -- honoraires TTC de NOTRE agence (en cas de partage inter-agences : notre part uniquement)
  fees_ttc         numeric check (fees_ttc is null or fees_ttc >= 0),
  vat_rate         numeric not null default 20 check (vat_rate >= 0 and vat_rate <= 100),
  fees_ht          numeric generated always as (round(fees_ttc / (1 + vat_rate / 100), 2)) stored,
  status           text not null default 'in_progress'
                   check (status in ('in_progress', 'signed', 'cashed', 'cancelled')),
  preliminary_date date,   -- compromis ou promesse (vente uniquement)
  deed_date        date,   -- acte authentique, ou signature du bail
  move_in_date     date,   -- entrée dans les lieux (location uniquement)
  fees_received_at date,   -- encaissement réel des honoraires
  cancelled_at     timestamptz,
  cancel_reason    text,
  notes            text,
  created_by       uuid default auth.uid() references public.profiles(id) on delete set null,
  created_at       timestamptz not null default now(),
  updated_at       timestamptz not null default now(),
  validated_at     timestamptz,
  validated_by     uuid references public.profiles(id) on delete set null,

  constraint transactions_preliminary_sale_only check (kind = 'sale' or preliminary_date is null),
  constraint transactions_move_in_rental_only check (kind = 'rental' or move_in_date is null),
  constraint transactions_cashed_has_date check (status <> 'cashed' or fees_received_at is not null),
  constraint transactions_cancel_reason check (
    status <> 'cancelled'
    or (cancelled_at is not null and nullif(btrim(cancel_reason), '') is not null)
  )
);

create table if not exists public.transaction_participants (
  id             uuid primary key default gen_random_uuid(),
  transaction_id uuid not null references public.transactions(id) on delete cascade,
  user_id        uuid not null references public.profiles(id) on delete restrict,
  side           text not null check (side in ('entree', 'sortie')),
  share_pct      numeric not null check (share_pct >= 0 and share_pct <= 100),
  constraint transaction_participants_unique unique (transaction_id, user_id, side)
);

create table if not exists public.transaction_deductions (
  id             uuid primary key default gen_random_uuid(),
  transaction_id uuid not null references public.transactions(id) on delete cascade,
  label          text not null check (btrim(label) <> ''),
  beneficiary    text,
  amount_ht      numeric not null check (amount_ht > 0),
  reason         text not null check (btrim(reason) <> ''),
  created_by     uuid default auth.uid() references public.profiles(id) on delete set null,
  created_at     timestamptz not null default now()
);

create index if not exists transactions_property_idx on public.transactions (property_id);
create index if not exists transactions_seller_idx on public.transactions (seller_client_id);
create index if not exists transactions_buyer_idx on public.transactions (buyer_client_id);
create index if not exists transactions_created_by_idx on public.transactions (created_by);
create index if not exists transactions_fees_received_idx on public.transactions (fees_received_at);
create index if not exists transactions_deed_idx on public.transactions (deed_date);
create index if not exists transaction_participants_tx_idx on public.transaction_participants (transaction_id);
create index if not exists transaction_participants_user_idx on public.transaction_participants (user_id);
create index if not exists transaction_deductions_tx_idx on public.transaction_deductions (transaction_id);

-- 6. Lien fiche après-vente → fiche vendeur d'origine
alter table public.clients
  add column if not exists source_client_id uuid references public.clients(id) on delete set null;
create index if not exists clients_source_client_idx on public.clients (source_client_id);

-- =====================================================================
-- 5. Vue des totaux (security_invoker : les RLS de l'appelant s'appliquent)
-- =====================================================================

create or replace view public.transaction_totals
with (security_invoker = true) as
select
  t.id                                          as transaction_id,
  t.fees_ht,
  coalesce(d.total_ht, 0)                       as deductions_ht,
  coalesce(t.fees_ht, 0) - coalesce(d.total_ht, 0) as net_fees_ht
from public.transactions t
left join (
  select transaction_id, sum(amount_ht) as total_ht
  from public.transaction_deductions
  group by transaction_id
) d on d.transaction_id = t.id;

-- =====================================================================
-- 7. Fonctions d'accès (SECURITY DEFINER : évitent la récursion RLS
--    transactions ↔ transaction_participants)
-- =====================================================================

create or replace function public.is_manager_of(p_manager uuid, p_user uuid)
returns boolean
language sql
stable
security definer
set search_path = pg_catalog, public
as $$
  select p_manager is not null and p_user is not null and exists (
    select 1 from public.manager_assignments ma
    where ma.manager_id = p_manager and ma.user_id = p_user
  )
$$;

-- p_include_managed : compte aussi les participations des commerciaux gérés par p_uid
create or replace function public.transaction_has_participant(p_tx uuid, p_uid uuid, p_include_managed boolean)
returns boolean
language sql
stable
security definer
set search_path = pg_catalog, public
as $$
  select exists (
    select 1 from public.transaction_participants tp
    where tp.transaction_id = p_tx
      and (tp.user_id = p_uid or (p_include_managed and public.is_manager_of(p_uid, tp.user_id)))
  )
$$;

create or replace function public.can_read_transaction(p_tx uuid)
returns boolean
language sql
stable
security definer
set search_path = pg_catalog, public
as $$
  select exists (
    select 1 from public.transactions t
    where t.id = p_tx
      and (
        public.is_admin(auth.uid())
        or t.created_by = auth.uid()
        or public.is_manager_of(auth.uid(), t.created_by)
        or public.transaction_has_participant(t.id, auth.uid(), true)
      )
  )
$$;

-- Admin toujours ; créateur ou participant tant que la transaction n'est pas validée
create or replace function public.can_edit_transaction(p_tx uuid)
returns boolean
language sql
stable
security definer
set search_path = pg_catalog, public
as $$
  select public.is_admin(auth.uid()) or exists (
    select 1 from public.transactions t
    where t.id = p_tx
      and t.validated_at is null
      and (t.created_by = auth.uid() or public.transaction_has_participant(t.id, auth.uid(), false))
  )
$$;

-- Bien modifiable : admin, lié à une transaction modifiable, ou créé par moi et pas encore lié
create or replace function public.can_edit_property(p_property uuid)
returns boolean
language sql
stable
security definer
set search_path = pg_catalog, public
as $$
  select public.is_admin(auth.uid())
    or exists (
      select 1 from public.transactions t
      where t.property_id = p_property and public.can_edit_transaction(t.id)
    )
    or exists (
      select 1 from public.properties pr
      where pr.id = p_property
        and pr.created_by = auth.uid()
        and not exists (select 1 from public.transactions t where t.property_id = pr.id)
    )
$$;

revoke all on function public.is_manager_of(uuid, uuid) from public, anon;
revoke all on function public.transaction_has_participant(uuid, uuid, boolean) from public, anon;
revoke all on function public.can_read_transaction(uuid) from public, anon;
revoke all on function public.can_edit_transaction(uuid) from public, anon;
revoke all on function public.can_edit_property(uuid) from public, anon;
grant execute on function public.is_manager_of(uuid, uuid) to authenticated;
grant execute on function public.transaction_has_participant(uuid, uuid, boolean) to authenticated;
grant execute on function public.can_read_transaction(uuid) to authenticated;
grant execute on function public.can_edit_transaction(uuid) to authenticated;
grant execute on function public.can_edit_property(uuid) to authenticated;

-- =====================================================================
-- 7. Trigger : validated_at / validated_by réservés aux admins
--    (même modèle que protect_profile_fields : opérations serveur non concernées)
-- =====================================================================

create or replace function public.protect_transaction_fields()
returns trigger
language plpgsql
set search_path = pg_catalog, public
as $$
begin
  if tg_op = 'UPDATE' then
    new.updated_at := now();
  end if;

  -- Opérations serveur (service_role, postgres, fonctions SECURITY DEFINER) : pas de restriction
  if current_user not in ('authenticated', 'anon') then
    return new;
  end if;

  if public.is_admin(auth.uid()) then
    return new;
  end if;

  if tg_op = 'INSERT' then
    new.validated_at := null;
    new.validated_by := null;
    new.created_by := auth.uid();
    return new;
  end if;

  -- UPDATE
  if new.validated_at is distinct from old.validated_at
     or new.validated_by is distinct from old.validated_by then
    raise exception 'Seul un administrateur peut valider une transaction';
  end if;

  if new.created_by is distinct from old.created_by then
    raise exception 'Le créateur d''une transaction ne peut pas être modifié';
  end if;

  return new;
end;
$$;

drop trigger if exists protect_transaction_fields on public.transactions;
create trigger protect_transaction_fields
  before insert or update on public.transactions
  for each row execute function public.protect_transaction_fields();

-- =====================================================================
-- 7. RLS
-- =====================================================================

alter table public.properties enable row level security;
alter table public.transactions enable row level security;
alter table public.transaction_participants enable row level security;
alter table public.transaction_deductions enable row level security;

revoke all on public.properties, public.transactions,
  public.transaction_participants, public.transaction_deductions,
  public.transaction_totals from anon;
grant select, insert, update, delete on public.properties, public.transactions,
  public.transaction_participants, public.transaction_deductions to authenticated;
grant select on public.transaction_totals to authenticated;

-- transactions
-- (conditions écrites en ligne et non via can_read_transaction : la ligne qu'on vient
--  d'insérer doit être lisible par son créateur pour INSERT ... RETURNING)
drop policy if exists "transactions read" on public.transactions;
drop policy if exists "transactions insert" on public.transactions;
drop policy if exists "transactions update" on public.transactions;
drop policy if exists "transactions delete" on public.transactions;

create policy "transactions read" on public.transactions
  for select to authenticated
  using (
    public.is_admin(auth.uid())
    or created_by = auth.uid()
    or public.is_manager_of(auth.uid(), created_by)
    or public.transaction_has_participant(id, auth.uid(), true)
  );

create policy "transactions insert" on public.transactions
  for insert to authenticated
  with check (created_by = auth.uid());

create policy "transactions update" on public.transactions
  for update to authenticated
  using (
    public.is_admin(auth.uid())
    or (validated_at is null
        and (created_by = auth.uid() or public.transaction_has_participant(id, auth.uid(), false)))
  )
  with check (
    public.is_admin(auth.uid())
    or (validated_at is null
        and (created_by = auth.uid() or public.transaction_has_participant(id, auth.uid(), false)))
  );

create policy "transactions delete" on public.transactions
  for delete to authenticated
  using (
    public.is_admin(auth.uid())
    or (created_by = auth.uid() and validated_at is null)
  );

-- transaction_participants
drop policy if exists "participants read" on public.transaction_participants;
drop policy if exists "participants insert" on public.transaction_participants;
drop policy if exists "participants update" on public.transaction_participants;
drop policy if exists "participants delete" on public.transaction_participants;

create policy "participants read" on public.transaction_participants
  for select to authenticated
  using (public.can_read_transaction(transaction_id));

create policy "participants insert" on public.transaction_participants
  for insert to authenticated
  with check (public.can_edit_transaction(transaction_id));

create policy "participants update" on public.transaction_participants
  for update to authenticated
  using (public.can_edit_transaction(transaction_id))
  with check (public.can_edit_transaction(transaction_id));

create policy "participants delete" on public.transaction_participants
  for delete to authenticated
  using (public.can_edit_transaction(transaction_id));

-- transaction_deductions
drop policy if exists "deductions read" on public.transaction_deductions;
drop policy if exists "deductions insert" on public.transaction_deductions;
drop policy if exists "deductions update" on public.transaction_deductions;
drop policy if exists "deductions delete" on public.transaction_deductions;

create policy "deductions read" on public.transaction_deductions
  for select to authenticated
  using (public.can_read_transaction(transaction_id));

create policy "deductions insert" on public.transaction_deductions
  for insert to authenticated
  with check (created_by = auth.uid() and public.can_edit_transaction(transaction_id));

create policy "deductions update" on public.transaction_deductions
  for update to authenticated
  using (public.can_edit_transaction(transaction_id))
  with check (public.can_edit_transaction(transaction_id));

create policy "deductions delete" on public.transaction_deductions
  for delete to authenticated
  using (public.can_edit_transaction(transaction_id));

-- properties
drop policy if exists "properties read" on public.properties;
drop policy if exists "properties insert" on public.properties;
drop policy if exists "properties update" on public.properties;
drop policy if exists "properties delete" on public.properties;

create policy "properties read" on public.properties
  for select to authenticated
  using (
    public.is_admin(auth.uid())
    or created_by = auth.uid()
    -- sous-requête soumise aux RLS de transactions : bien lié à une transaction visible
    or exists (select 1 from public.transactions t where t.property_id = properties.id)
  );

create policy "properties insert" on public.properties
  for insert to authenticated
  with check (created_by = auth.uid());

create policy "properties update" on public.properties
  for update to authenticated
  using (public.can_edit_property(id))
  with check (public.can_edit_property(id));

create policy "properties delete" on public.properties
  for delete to authenticated
  using (
    public.is_admin(auth.uid())
    or (created_by = auth.uid()
        and not exists (select 1 from public.transactions t where t.property_id = properties.id))
  );

-- =====================================================================
-- 7. RPC validate_transaction (admin uniquement)
-- =====================================================================

create or replace function public.validate_transaction(p_id uuid)
returns public.transactions
language plpgsql
security definer
set search_path = pg_catalog, public
as $$
declare
  v_tx     public.transactions;
  v_shares numeric;
  v_ded    numeric;
begin
  if not public.is_admin(auth.uid()) then
    raise exception 'Seul un administrateur peut valider une transaction' using errcode = '42501';
  end if;

  select * into v_tx from public.transactions where id = p_id for update;
  if not found then
    raise exception 'Transaction introuvable';
  end if;

  if v_tx.validated_at is not null then
    raise exception 'Transaction déjà validée le %', to_char(v_tx.validated_at at time zone 'Europe/Paris', 'DD/MM/YYYY');
  end if;

  if v_tx.status = 'cancelled' then
    raise exception 'Une transaction annulée ne peut pas être validée';
  end if;

  if v_tx.fees_ht is null then
    raise exception 'Les honoraires TTC ne sont pas renseignés';
  end if;

  select coalesce(sum(share_pct), 0) into v_shares
  from public.transaction_participants where transaction_id = p_id;

  if v_shares <> 100 then
    raise exception 'La somme des parts des participants vaut % %% au lieu de 100 %%', v_shares;
  end if;

  select coalesce(sum(amount_ht), 0) into v_ded
  from public.transaction_deductions where transaction_id = p_id;

  if v_ded > v_tx.fees_ht then
    raise exception 'Les déductions (% € HT) dépassent les honoraires (% € HT)', v_ded, v_tx.fees_ht;
  end if;

  update public.transactions
     set validated_at = now(), validated_by = auth.uid()
   where id = p_id
  returning * into v_tx;

  return v_tx;
end;
$$;

revoke all on function public.validate_transaction(uuid) from public, anon;
grant execute on function public.validate_transaction(uuid) to authenticated;

-- =====================================================================
-- RPC save_transaction (SECURITY INVOKER : RLS appliquées, tout ou rien)
-- Crée ou met à jour bien + transaction, synchronise participants et déductions.
-- p = { id?, kind, property: {id?, address, postal_code, city, property_type, surface},
--       seller_client_id, seller_label, buyer_client_id, buyer_label, price, fees_ttc, vat_rate,
--       status, preliminary_date, deed_date, move_in_date, fees_received_at, notes,
--       participants: [{user_id, side, share_pct}],
--       deductions?: [{id?, label, beneficiary, amount_ht, reason}] }
-- =====================================================================

create or replace function public.save_transaction(p jsonb)
returns uuid
language plpgsql
security invoker
set search_path = pg_catalog, public
as $$
declare
  v_id      uuid := nullif(p->>'id', '')::uuid;
  v_prop    jsonb := coalesce(p->'property', '{}'::jsonb);
  v_prop_id uuid := nullif(v_prop->>'id', '')::uuid;
  v_kind    text := p->>'kind';
  v_status  text := coalesce(nullif(p->>'status', ''), 'in_progress');
  v_shares  numeric;
begin
  if v_kind not in ('sale', 'rental') then
    raise exception 'Type de transaction invalide';
  end if;

  if v_status = 'cancelled' then
    raise exception 'Utiliser l''action « Annuler » pour annuler une transaction';
  end if;

  if jsonb_typeof(p->'participants') is distinct from 'array'
     or jsonb_array_length(p->'participants') = 0 then
    raise exception 'Au moins un participant est requis';
  end if;

  if v_id is not null and not public.can_edit_transaction(v_id) then
    raise exception 'Transaction validée ou non modifiable : modification réservée aux administrateurs';
  end if;

  -- Bien
  if v_prop_id is null then
    insert into public.properties (address, postal_code, city, property_type, surface)
    values (
      nullif(btrim(v_prop->>'address'), ''),
      nullif(btrim(v_prop->>'postal_code'), ''),
      nullif(btrim(v_prop->>'city'), ''),
      nullif(v_prop->>'property_type', ''),
      nullif(v_prop->>'surface', '')::numeric
    )
    returning id into v_prop_id;
  else
    update public.properties set
      address       = nullif(btrim(v_prop->>'address'), ''),
      postal_code   = nullif(btrim(v_prop->>'postal_code'), ''),
      city          = nullif(btrim(v_prop->>'city'), ''),
      property_type = nullif(v_prop->>'property_type', ''),
      surface       = nullif(v_prop->>'surface', '')::numeric
    where id = v_prop_id;
    if not found then
      raise exception 'Bien introuvable ou non modifiable';
    end if;
  end if;

  -- Transaction
  if v_id is null then
    insert into public.transactions (
      kind, property_id, seller_client_id, seller_label, buyer_client_id, buyer_label,
      price, fees_ttc, vat_rate, status, preliminary_date, deed_date, move_in_date,
      fees_received_at, notes
    ) values (
      v_kind, v_prop_id,
      nullif(p->>'seller_client_id', '')::uuid, nullif(btrim(p->>'seller_label'), ''),
      nullif(p->>'buyer_client_id', '')::uuid, nullif(btrim(p->>'buyer_label'), ''),
      nullif(p->>'price', '')::numeric,
      nullif(p->>'fees_ttc', '')::numeric,
      coalesce(nullif(p->>'vat_rate', '')::numeric, 20),
      v_status,
      case when v_kind = 'sale' then nullif(p->>'preliminary_date', '')::date end,
      nullif(p->>'deed_date', '')::date,
      case when v_kind = 'rental' then nullif(p->>'move_in_date', '')::date end,
      nullif(p->>'fees_received_at', '')::date,
      nullif(btrim(p->>'notes'), '')
    )
    returning id into v_id;
  else
    update public.transactions set
      kind             = v_kind,
      property_id      = v_prop_id,
      seller_client_id = nullif(p->>'seller_client_id', '')::uuid,
      seller_label     = nullif(btrim(p->>'seller_label'), ''),
      buyer_client_id  = nullif(p->>'buyer_client_id', '')::uuid,
      buyer_label      = nullif(btrim(p->>'buyer_label'), ''),
      price            = nullif(p->>'price', '')::numeric,
      fees_ttc         = nullif(p->>'fees_ttc', '')::numeric,
      vat_rate         = coalesce(nullif(p->>'vat_rate', '')::numeric, 20),
      status           = v_status,
      preliminary_date = case when v_kind = 'sale' then nullif(p->>'preliminary_date', '')::date end,
      deed_date        = nullif(p->>'deed_date', '')::date,
      move_in_date     = case when v_kind = 'rental' then nullif(p->>'move_in_date', '')::date end,
      fees_received_at = nullif(p->>'fees_received_at', '')::date,
      notes            = nullif(btrim(p->>'notes'), '')
    where id = v_id and status <> 'cancelled';
    if not found then
      raise exception 'Transaction introuvable, annulée ou non modifiable';
    end if;
  end if;

  -- Participants : ajouts et mises à jour d'abord, suppressions en dernier
  -- (un participant qui modifie la transaction garde ses droits jusqu'au bout)
  insert into public.transaction_participants (transaction_id, user_id, side, share_pct)
  select v_id, (e->>'user_id')::uuid, e->>'side', (e->>'share_pct')::numeric
  from jsonb_array_elements(p->'participants') e
  on conflict (transaction_id, user_id, side) do update set share_pct = excluded.share_pct;

  delete from public.transaction_participants tp
  where tp.transaction_id = v_id
    and not exists (
      select 1 from jsonb_array_elements(p->'participants') e
      where (e->>'user_id')::uuid = tp.user_id and e->>'side' = tp.side
    );

  select coalesce(sum(share_pct), 0) into v_shares
  from public.transaction_participants where transaction_id = v_id;
  if v_shares <> 100 then
    raise exception 'La somme des parts des participants doit faire 100 %% (actuellement % %%)', v_shares;
  end if;

  -- Déductions (si fournies) : nouvelles lignes insérées, lignes absentes supprimées
  if jsonb_typeof(p->'deductions') = 'array' then
    insert into public.transaction_deductions (transaction_id, label, beneficiary, amount_ht, reason)
    select v_id, btrim(e->>'label'), nullif(btrim(e->>'beneficiary'), ''),
           (e->>'amount_ht')::numeric, btrim(e->>'reason')
    from jsonb_array_elements(p->'deductions') e
    where nullif(e->>'id', '') is null;

    delete from public.transaction_deductions d
    where d.transaction_id = v_id
      and d.created_at < now()   -- ne pas supprimer celles insérées ci-dessus
      and not exists (
        select 1 from jsonb_array_elements(p->'deductions') e
        where nullif(e->>'id', '')::uuid = d.id
      );
  end if;

  return v_id;
end;
$$;

revoke all on function public.save_transaction(jsonb) from public, anon;
grant execute on function public.save_transaction(jsonb) to authenticated;

-- =====================================================================
-- RPC record_own_sale (SECURITY INVOKER) : flux « Vendu par moi », tout ou rien
-- 1. transaction (vendeur = fiche d'origine) ; 2. NOUVELLE fiche après-vente pour l'acquéreur ;
-- 3. clôture de la fiche vendeur (jamais transformée) ; 4. commentaires.
-- p_buyer = { first_name, last_name, email, phone, client_birthday, contact_origin,
--             consultant_feeling, context, next_due_date }
-- =====================================================================

create or replace function public.record_own_sale(p_seller_id uuid, p_transaction jsonb, p_buyer jsonb)
returns jsonb
language plpgsql
security invoker
set search_path = pg_catalog, public
as $$
declare
  v_seller    public.clients;
  v_tx        uuid;
  v_after     uuid;
  v_sale_date date;
  v_address   text;
begin
  select * into v_seller from public.clients where id = p_seller_id;
  if not found then
    raise exception 'Fiche vendeur introuvable';
  end if;
  if v_seller.category <> 'seller' then
    raise exception 'Seule une fiche vendeur peut être clôturée en « Vendu par moi »';
  end if;
  if v_seller.status = 'closed' then
    raise exception 'Cette fiche vendeur est déjà clôturée';
  end if;
  if nullif(btrim(p_buyer->>'last_name'), '') is null then
    raise exception 'Le nom de l''acquéreur est obligatoire';
  end if;
  if nullif(btrim(p_buyer->>'phone'), '') is null then
    raise exception 'Le téléphone de l''acquéreur est obligatoire';
  end if;
  if (p_transaction->>'kind') is distinct from 'sale' then
    raise exception '« Vendu par moi » crée une transaction de type vente';
  end if;

  v_tx := public.save_transaction(
    (p_transaction - 'id' - 'buyer_client_id' - 'buyer_label')
    || jsonb_build_object('seller_client_id', p_seller_id)
  );

  v_sale_date := coalesce(
    nullif(p_transaction->>'deed_date', '')::date,
    nullif(p_transaction->>'preliminary_date', '')::date,
    current_date
  );
  v_address := coalesce(
    nullif(btrim(p_transaction->'property'->>'address'), ''),
    v_seller.property_address
  );

  insert into public.clients (
    owner_id, category, status, first_name, last_name, email, phone,
    created_at, after_address, client_birthday, contact_origin, consultant_feeling, context,
    next_due_date, next_due_source, also_owner, source_client_id
  ) values (
    v_seller.owner_id, 'after', 'active',
    nullif(btrim(p_buyer->>'first_name'), ''), btrim(p_buyer->>'last_name'),
    nullif(btrim(p_buyer->>'email'), ''), btrim(p_buyer->>'phone'),
    v_sale_date, v_address,
    nullif(p_buyer->>'client_birthday', '')::date,
    nullif(btrim(p_buyer->>'contact_origin'), ''),
    nullif(btrim(p_buyer->>'consultant_feeling'), ''),
    nullif(btrim(p_buyer->>'context'), ''),
    nullif(p_buyer->>'next_due_date', '')::date, 'auto', false, p_seller_id
  )
  returning id into v_after;

  update public.transactions set buyer_client_id = v_after where id = v_tx;

  -- Clôture de la fiche vendeur (M2) ; mandat_at forcé s'il était vide (M6)
  update public.clients set
    status            = 'closed',
    closure_reason    = 'vendu_avec_nous',
    sale_result       = 'vendu_avec_nous',
    sale_completed_at = v_sale_date,
    sold_at           = v_sale_date,
    mandat_at         = coalesce(mandat_at, now()),
    closed_at         = now(),
    closed_by         = auth.uid(),
    next_due_date     = null,
    next_due_note     = null,
    next_due_source   = null,
    next_followup_at  = null
  where id = p_seller_id;
  if not found then
    raise exception 'Clôture de la fiche vendeur refusée (droits insuffisants ?)';
  end if;

  insert into public.client_comments (client_id, body, author_id) values
    (p_seller_id,
     'Vendu par moi le ' || to_char(v_sale_date, 'DD/MM/YYYY')
       || '. Fiche clôturée, transaction et fiche après-vente de l''acquéreur créées.',
     auth.uid()),
    (v_after,
     'Fiche après-vente créée suite à la vente du bien de '
       || coalesce(nullif(btrim(concat_ws(' ', v_seller.first_name, v_seller.last_name)), ''), 'la fiche vendeur')
       || ' le ' || to_char(v_sale_date, 'DD/MM/YYYY') || '.',
     auth.uid());

  return jsonb_build_object('transaction_id', v_tx, 'after_client_id', v_after);
end;
$$;

revoke all on function public.record_own_sale(uuid, jsonb, jsonb) from public, anon;
grant execute on function public.record_own_sale(uuid, jsonb, jsonb) to authenticated;

-- =====================================================================
-- 8. Reprise de l'historique : clients.commission_ttc → transactions
-- Rejouable : marqueur [reprise-historique client:<id>] dans notes + contrôle d'existence.
-- Exécutée en tant que postgres : RLS et trigger de validation ne s'appliquent pas.
-- =====================================================================

do $$
declare
  c          record;
  v_prop     uuid;
  v_tx       uuid;
  v_received date;
begin
  for c in
    select cl.*
    from public.clients cl
    where cl.commission_ttc is not null
      and not exists (
        select 1 from public.transactions t
        where (t.buyer_client_id = cl.id and t.kind = 'sale')
           or t.notes like '%[reprise-historique client:' || cl.id::text || ']%'
      )
  loop
    v_received := c.commission_received_at::date;

    insert into public.properties (address, created_by)
    values (
      coalesce(nullif(btrim(c.property_address), ''), nullif(btrim(c.after_address), '')),
      c.owner_id
    )
    returning id into v_prop;

    insert into public.transactions (
      kind, property_id, buyer_client_id, fees_ttc, vat_rate, status,
      deed_date, fees_received_at, notes, created_by, validated_at
    ) values (
      'sale', v_prop, c.id, c.commission_ttc, coalesce(c.commission_vat_rate, 20),
      case when v_received is not null then 'cashed' else 'signed' end,
      coalesce(c.sale_completed_at::date, v_received), v_received,
      'Reprise de l''historique (commission de la fiche client) [reprise-historique client:' || c.id::text || ']',
      c.owner_id, now()
    )
    returning id into v_tx;

    if c.owner_id is not null then
      insert into public.transaction_participants (transaction_id, user_id, side, share_pct)
      values (v_tx, c.owner_id, 'entree', 50), (v_tx, c.owner_id, 'sortie', 50);
    end if;
  end loop;
end;
$$;

commit;


-- =====================================================================================
-- Migration 2/17 : 20261030100000_transactions_buyer_fiche.sql
-- =====================================================================================
do $notice$ begin raise notice 'Migration 2/17 : 20261030100000_transactions_buyer_fiche.sql'; end $notice$;

-- 2026-10-30 : Transactions — fiche après-vente de l'acquéreur créée dans le même enregistrement
-- Aucune modification de table : fonctions uniquement (create or replace), rejouable.
begin;

-- Libellé « numéro rue, code postal ville » du bien (champ texte unique des fiches clients)
create or replace function public.property_address_label(p_property jsonb)
returns text
language sql
immutable
set search_path = pg_catalog, public
as $$
  select nullif(concat_ws(', ',
    nullif(btrim(p_property->>'address'), ''),
    nullif(btrim(concat_ws(' ', nullif(btrim(p_property->>'postal_code'), ''), nullif(btrim(p_property->>'city'), ''))), '')
  ), '')
$$;

revoke all on function public.property_address_label(jsonb) from public, anon;
grant execute on function public.property_address_label(jsonb) to authenticated;

-- =====================================================================
-- save_transaction_with_buyer (SECURITY INVOKER : RLS appliquées, tout ou rien)
-- Enregistre la transaction (save_transaction) puis, si p_buyer est fourni (vente uniquement),
-- crée la fiche après-vente de l'acquéreur (owner = commercial connecté) et la relie via buyer_client_id.
-- p_buyer = { first_name, last_name, email, phone, next_due_date }
-- =====================================================================

create or replace function public.save_transaction_with_buyer(p jsonb, p_buyer jsonb default null)
returns jsonb
language plpgsql
security invoker
set search_path = pg_catalog, public
as $$
declare
  v_tx        uuid;
  v_after     uuid;
  v_sale_date date;
begin
  if p_buyer is not null then
    if (p->>'kind') is distinct from 'sale' then
      raise exception 'La fiche après-vente ne peut être créée que pour une vente';
    end if;
    if nullif(btrim(p_buyer->>'last_name'), '') is null then
      raise exception 'Le nom de l''acquéreur est obligatoire pour créer sa fiche après-vente';
    end if;
  end if;

  v_tx := public.save_transaction(p);

  if p_buyer is not null then
    v_sale_date := coalesce(
      nullif(p->>'deed_date', '')::date,
      nullif(p->>'preliminary_date', '')::date,
      current_date
    );

    insert into public.clients (
      owner_id, category, status, first_name, last_name, email, phone,
      created_at, after_address, next_due_date, next_due_source, also_owner, source_client_id
    ) values (
      auth.uid(), 'after', 'active',
      nullif(btrim(p_buyer->>'first_name'), ''), btrim(p_buyer->>'last_name'),
      nullif(btrim(p_buyer->>'email'), ''), nullif(btrim(p_buyer->>'phone'), ''),
      v_sale_date, public.property_address_label(p->'property'),
      nullif(p_buyer->>'next_due_date', '')::date, 'auto', false,
      nullif(p->>'seller_client_id', '')::uuid
    )
    returning id into v_after;

    update public.transactions
       set buyer_client_id = v_after, buyer_label = null
     where id = v_tx;

    insert into public.client_comments (client_id, body, author_id) values (
      v_after,
      'Fiche après-vente créée depuis la transaction du ' || to_char(v_sale_date, 'DD/MM/YYYY') || '.',
      auth.uid()
    );
  end if;

  return jsonb_build_object('transaction_id', v_tx, 'after_client_id', v_after);
end;
$$;

revoke all on function public.save_transaction_with_buyer(jsonb, jsonb) from public, anon;
grant execute on function public.save_transaction_with_buyer(jsonb, jsonb) to authenticated;

-- =====================================================================
-- record_own_sale : identique à la version du 29/10, sauf after_address qui reprend désormais
-- le libellé complet du bien (adresse, code postal, ville) au lieu du seul « numéro + rue ».
-- =====================================================================

create or replace function public.record_own_sale(p_seller_id uuid, p_transaction jsonb, p_buyer jsonb)
returns jsonb
language plpgsql
security invoker
set search_path = pg_catalog, public
as $$
declare
  v_seller    public.clients;
  v_tx        uuid;
  v_after     uuid;
  v_sale_date date;
  v_address   text;
begin
  select * into v_seller from public.clients where id = p_seller_id;
  if not found then
    raise exception 'Fiche vendeur introuvable';
  end if;
  if v_seller.category <> 'seller' then
    raise exception 'Seule une fiche vendeur peut être clôturée en « Vendu par moi »';
  end if;
  if v_seller.status = 'closed' then
    raise exception 'Cette fiche vendeur est déjà clôturée';
  end if;
  if nullif(btrim(p_buyer->>'last_name'), '') is null then
    raise exception 'Le nom de l''acquéreur est obligatoire';
  end if;
  if nullif(btrim(p_buyer->>'phone'), '') is null then
    raise exception 'Le téléphone de l''acquéreur est obligatoire';
  end if;
  if (p_transaction->>'kind') is distinct from 'sale' then
    raise exception '« Vendu par moi » crée une transaction de type vente';
  end if;

  v_tx := public.save_transaction(
    (p_transaction - 'id' - 'buyer_client_id' - 'buyer_label')
    || jsonb_build_object('seller_client_id', p_seller_id)
  );

  v_sale_date := coalesce(
    nullif(p_transaction->>'deed_date', '')::date,
    nullif(p_transaction->>'preliminary_date', '')::date,
    current_date
  );
  v_address := coalesce(
    public.property_address_label(p_transaction->'property'),
    v_seller.property_address
  );

  insert into public.clients (
    owner_id, category, status, first_name, last_name, email, phone,
    created_at, after_address, client_birthday, contact_origin, consultant_feeling, context,
    next_due_date, next_due_source, also_owner, source_client_id
  ) values (
    v_seller.owner_id, 'after', 'active',
    nullif(btrim(p_buyer->>'first_name'), ''), btrim(p_buyer->>'last_name'),
    nullif(btrim(p_buyer->>'email'), ''), btrim(p_buyer->>'phone'),
    v_sale_date, v_address,
    nullif(p_buyer->>'client_birthday', '')::date,
    nullif(btrim(p_buyer->>'contact_origin'), ''),
    nullif(btrim(p_buyer->>'consultant_feeling'), ''),
    nullif(btrim(p_buyer->>'context'), ''),
    nullif(p_buyer->>'next_due_date', '')::date, 'auto', false, p_seller_id
  )
  returning id into v_after;

  update public.transactions set buyer_client_id = v_after where id = v_tx;

  -- Clôture de la fiche vendeur (M2) ; mandat_at forcé s'il était vide (M6)
  update public.clients set
    status            = 'closed',
    closure_reason    = 'vendu_avec_nous',
    sale_result       = 'vendu_avec_nous',
    sale_completed_at = v_sale_date,
    sold_at           = v_sale_date,
    mandat_at         = coalesce(mandat_at, now()),
    closed_at         = now(),
    closed_by         = auth.uid(),
    next_due_date     = null,
    next_due_note     = null,
    next_due_source   = null,
    next_followup_at  = null
  where id = p_seller_id;
  if not found then
    raise exception 'Clôture de la fiche vendeur refusée (droits insuffisants ?)';
  end if;

  insert into public.client_comments (client_id, body, author_id) values
    (p_seller_id,
     'Vendu par moi le ' || to_char(v_sale_date, 'DD/MM/YYYY')
       || '. Fiche clôturée, transaction et fiche après-vente de l''acquéreur créées.',
     auth.uid()),
    (v_after,
     'Fiche après-vente créée suite à la vente du bien de '
       || coalesce(nullif(btrim(concat_ws(' ', v_seller.first_name, v_seller.last_name)), ''), 'la fiche vendeur')
       || ' le ' || to_char(v_sale_date, 'DD/MM/YYYY') || '.',
     auth.uid());

  return jsonb_build_object('transaction_id', v_tx, 'after_client_id', v_after);
end;
$$;

revoke all on function public.record_own_sale(uuid, jsonb, jsonb) from public, anon;
grant execute on function public.record_own_sale(uuid, jsonb, jsonb) to authenticated;

commit;


-- =====================================================================================
-- Migration 3/17 : 20261031100000_transactions_promesse.sql
-- =====================================================================================
do $notice$ begin raise notice 'Migration 3/17 : 20261031100000_transactions_promesse.sql'; end $notice$;

-- 2026-10-31 : Phase vendeur « Sous promesse », vente signée en un clic, visibilité des parts par rôle,
-- mémorisation des nouveautés vues. Rejouable : add column if not exists, create or replace, drop ... if exists.
begin;

-- =====================================================================
-- 1. Schéma
-- =====================================================================

-- Acquéreur saisi à la promesse, conservé jusqu'à la vente (création de la fiche après-vente)
alter table public.transactions add column if not exists buyer_draft jsonb;

-- Dernière version des nouveautés vue par l'utilisateur
alter table public.profiles add column if not exists release_notes_seen text;

-- deal_stage : ajoute 'sous_promesse'. Une éventuelle contrainte CHECK portant sur deal_stage
-- (créée hors migrations) est remplacée ; si des valeurs inattendues existent, la migration échoue
-- sans rien modifier.
do $$
declare
  c record;
begin
  for c in
    select con.conname, pg_get_constraintdef(con.oid) as def
    from pg_constraint con
    where con.conrelid = 'public.clients'::regclass
      and con.contype = 'c'
      and pg_get_constraintdef(con.oid) ilike '%deal_stage%'
  loop
    if c.def not ilike '%sous_promesse%' then
      execute format('alter table public.clients drop constraint %I', c.conname);
    end if;
  end loop;

  if not exists (
    select 1 from pg_constraint con
    where con.conrelid = 'public.clients'::regclass
      and con.contype = 'c'
      and pg_get_constraintdef(con.oid) ilike '%deal_stage%'
  ) then
    alter table public.clients add constraint clients_deal_stage_check
      check (deal_stage is null or deal_stage in ('pre_mandat', 'mandat', 'sous_promesse'));
  end if;
end;
$$;

-- =====================================================================
-- 2. Visibilité des parts : un commercial ne voit que SA ligne de participation.
--    Admin : tout ; manager : les lignes de son équipe. Les montants des autres commerciaux
--    ne sont donc jamais transmis au navigateur d'un commercial.
-- =====================================================================

drop policy if exists "participants read" on public.transaction_participants;
create policy "participants read" on public.transaction_participants
  for select to authenticated
  using (
    public.can_read_transaction(transaction_id)
    and (
      public.is_admin(auth.uid())
      or user_id = auth.uid()
      or public.is_manager_of(auth.uid(), user_id)
    )
  );

-- Total des parts calculé sur toutes les lignes (y compris celles que l'appelant ne voit pas)
create or replace function public.transaction_shares_total(p_tx uuid)
returns numeric
language sql
stable
security definer
set search_path = pg_catalog, public
as $$
  select coalesce(sum(share_pct), 0) from public.transaction_participants where transaction_id = p_tx
$$;

revoke all on function public.transaction_shares_total(uuid) from public, anon;
grant execute on function public.transaction_shares_total(uuid) to authenticated;

-- Libellé « numéro rue, code postal ville » d'un bien enregistré
create or replace function public.property_label(p_property_id uuid)
returns text
language sql
stable
set search_path = pg_catalog, public
as $$
  select public.property_address_label(jsonb_build_object(
    'address', pr.address, 'postal_code', pr.postal_code, 'city', pr.city))
  from public.properties pr
  where pr.id = p_property_id
$$;

revoke all on function public.property_label(uuid) from public, anon;
grant execute on function public.property_label(uuid) to authenticated;

-- =====================================================================
-- 3. save_transaction : participants facultatifs en modification (la répartition n'est alors pas
--    touchée), contrôle des 100 % sur toutes les lignes. Le reste est identique au 29/10.
-- =====================================================================

create or replace function public.save_transaction(p jsonb)
returns uuid
language plpgsql
security invoker
set search_path = pg_catalog, public
as $$
declare
  v_id      uuid := nullif(p->>'id', '')::uuid;
  v_prop    jsonb := coalesce(p->'property', '{}'::jsonb);
  v_prop_id uuid := nullif(v_prop->>'id', '')::uuid;
  v_kind    text := p->>'kind';
  v_status  text := coalesce(nullif(p->>'status', ''), 'in_progress');
  v_sync    boolean := jsonb_typeof(p->'participants') = 'array';
  v_shares  numeric;
begin
  if v_kind not in ('sale', 'rental') then
    raise exception 'Type de transaction invalide';
  end if;

  if v_status = 'cancelled' then
    raise exception 'Utiliser l''action « Annuler » pour annuler une transaction';
  end if;

  if (v_id is null or v_sync) and (not v_sync or jsonb_array_length(p->'participants') = 0) then
    raise exception 'Au moins un participant est requis';
  end if;

  if v_id is not null and not public.can_edit_transaction(v_id) then
    raise exception 'Transaction validée ou non modifiable : modification réservée aux administrateurs';
  end if;

  -- Bien
  if v_prop_id is null then
    insert into public.properties (address, postal_code, city, property_type, surface)
    values (
      nullif(btrim(v_prop->>'address'), ''),
      nullif(btrim(v_prop->>'postal_code'), ''),
      nullif(btrim(v_prop->>'city'), ''),
      nullif(v_prop->>'property_type', ''),
      nullif(v_prop->>'surface', '')::numeric
    )
    returning id into v_prop_id;
  else
    update public.properties set
      address       = nullif(btrim(v_prop->>'address'), ''),
      postal_code   = nullif(btrim(v_prop->>'postal_code'), ''),
      city          = nullif(btrim(v_prop->>'city'), ''),
      property_type = nullif(v_prop->>'property_type', ''),
      surface       = nullif(v_prop->>'surface', '')::numeric
    where id = v_prop_id;
    if not found then
      raise exception 'Bien introuvable ou non modifiable';
    end if;
  end if;

  -- Transaction
  if v_id is null then
    insert into public.transactions (
      kind, property_id, seller_client_id, seller_label, buyer_client_id, buyer_label,
      price, fees_ttc, vat_rate, status, preliminary_date, deed_date, move_in_date,
      fees_received_at, notes
    ) values (
      v_kind, v_prop_id,
      nullif(p->>'seller_client_id', '')::uuid, nullif(btrim(p->>'seller_label'), ''),
      nullif(p->>'buyer_client_id', '')::uuid, nullif(btrim(p->>'buyer_label'), ''),
      nullif(p->>'price', '')::numeric,
      nullif(p->>'fees_ttc', '')::numeric,
      coalesce(nullif(p->>'vat_rate', '')::numeric, 20),
      v_status,
      case when v_kind = 'sale' then nullif(p->>'preliminary_date', '')::date end,
      nullif(p->>'deed_date', '')::date,
      case when v_kind = 'rental' then nullif(p->>'move_in_date', '')::date end,
      nullif(p->>'fees_received_at', '')::date,
      nullif(btrim(p->>'notes'), '')
    )
    returning id into v_id;
  else
    update public.transactions set
      kind             = v_kind,
      property_id      = v_prop_id,
      seller_client_id = nullif(p->>'seller_client_id', '')::uuid,
      seller_label     = nullif(btrim(p->>'seller_label'), ''),
      buyer_client_id  = nullif(p->>'buyer_client_id', '')::uuid,
      buyer_label      = nullif(btrim(p->>'buyer_label'), ''),
      price            = nullif(p->>'price', '')::numeric,
      fees_ttc         = nullif(p->>'fees_ttc', '')::numeric,
      vat_rate         = coalesce(nullif(p->>'vat_rate', '')::numeric, 20),
      status           = v_status,
      preliminary_date = case when v_kind = 'sale' then nullif(p->>'preliminary_date', '')::date end,
      deed_date        = nullif(p->>'deed_date', '')::date,
      move_in_date     = case when v_kind = 'rental' then nullif(p->>'move_in_date', '')::date end,
      fees_received_at = nullif(p->>'fees_received_at', '')::date,
      notes            = nullif(btrim(p->>'notes'), '')
    where id = v_id and status <> 'cancelled';
    if not found then
      raise exception 'Transaction introuvable, annulée ou non modifiable';
    end if;
  end if;

  -- Participants : ajouts et mises à jour d'abord, suppressions en dernier
  if v_sync then
    insert into public.transaction_participants (transaction_id, user_id, side, share_pct)
    select v_id, (e->>'user_id')::uuid, e->>'side', (e->>'share_pct')::numeric
    from jsonb_array_elements(p->'participants') e
    on conflict (transaction_id, user_id, side) do update set share_pct = excluded.share_pct;

    delete from public.transaction_participants tp
    where tp.transaction_id = v_id
      and not exists (
        select 1 from jsonb_array_elements(p->'participants') e
        where (e->>'user_id')::uuid = tp.user_id and e->>'side' = tp.side
      );
  end if;

  v_shares := public.transaction_shares_total(v_id);
  if v_shares <> 100 then
    raise exception 'La somme des parts des participants doit faire 100 %% (actuellement % %%)', v_shares;
  end if;

  -- Déductions (si fournies) : nouvelles lignes insérées, lignes absentes supprimées
  if jsonb_typeof(p->'deductions') = 'array' then
    insert into public.transaction_deductions (transaction_id, label, beneficiary, amount_ht, reason)
    select v_id, btrim(e->>'label'), nullif(btrim(e->>'beneficiary'), ''),
           (e->>'amount_ht')::numeric, btrim(e->>'reason')
    from jsonb_array_elements(p->'deductions') e
    where nullif(e->>'id', '') is null;

    delete from public.transaction_deductions d
    where d.transaction_id = v_id
      and d.created_at < now()
      and not exists (
        select 1 from jsonb_array_elements(p->'deductions') e
        where nullif(e->>'id', '')::uuid = d.id
      );
  end if;

  return v_id;
end;
$$;

-- =====================================================================
-- 4. Fiche après-vente à partir du bloc acquéreur (fonction interne, droits de l'appelant)
-- p_buyer = { first_name, last_name, phone, email, client_birthday, contact_origin, context, next_due_date }
-- =====================================================================

create or replace function public.create_after_sale_client(
  p_buyer jsonb, p_owner uuid, p_sale_date date, p_address text, p_source uuid
)
returns uuid
language plpgsql
security invoker
set search_path = pg_catalog, public
as $$
declare
  v_id uuid;
begin
  if nullif(btrim(p_buyer->>'first_name'), '') is null or nullif(btrim(p_buyer->>'last_name'), '') is null then
    raise exception 'Le prénom et le nom de l''acquéreur sont obligatoires';
  end if;

  insert into public.clients (
    owner_id, category, status, first_name, last_name, email, phone,
    created_at, after_address, client_birthday, contact_origin, context,
    next_due_date, next_due_source, also_owner, source_client_id
  ) values (
    coalesce(p_owner, auth.uid()), 'after', 'active',
    btrim(p_buyer->>'first_name'), btrim(p_buyer->>'last_name'),
    nullif(btrim(p_buyer->>'email'), ''), nullif(btrim(p_buyer->>'phone'), ''),
    p_sale_date, p_address,
    nullif(p_buyer->>'client_birthday', '')::date,
    nullif(btrim(p_buyer->>'contact_origin'), ''),
    nullif(btrim(p_buyer->>'context'), ''),
    nullif(p_buyer->>'next_due_date', '')::date, 'auto', false, p_source
  )
  returning id into v_id;

  insert into public.client_comments (client_id, body, author_id) values (
    v_id,
    'Fiche après-vente créée automatiquement suite à la vente du ' || to_char(p_sale_date, 'DD/MM/YYYY') || '.',
    auth.uid()
  );

  return v_id;
end;
$$;

revoke all on function public.create_after_sale_client(jsonb, uuid, date, text, uuid) from public, anon;
grant execute on function public.create_after_sale_client(jsonb, uuid, date, text, uuid) to authenticated;

-- Clôture « vendu avec nous » d'une fiche vendeur (fonction interne, droits de l'appelant)
create or replace function public.close_seller_as_sold(p_seller_id uuid, p_sale_date date)
returns void
language plpgsql
security invoker
set search_path = pg_catalog, public
as $$
begin
  update public.clients set
    status            = 'closed',
    closure_reason    = 'vendu_avec_nous',
    sale_result       = 'vendu_avec_nous',
    sale_completed_at = p_sale_date,
    sold_at           = p_sale_date,
    mandat_at         = coalesce(mandat_at, now()),
    closed_at         = now(),
    closed_by         = auth.uid(),
    next_due_date     = null,
    next_due_note     = null,
    next_due_source   = null,
    next_followup_at  = null
  where id = p_seller_id;
  if not found then
    raise exception 'Clôture de la fiche vendeur refusée (droits insuffisants ?)';
  end if;

  insert into public.client_comments (client_id, body, author_id) values (
    p_seller_id,
    'Vente signée le ' || to_char(p_sale_date, 'DD/MM/YYYY') || '. Fiche clôturée (vendu avec nous).',
    auth.uid()
  );
end;
$$;

revoke all on function public.close_seller_as_sold(uuid, date) from public, anon;
grant execute on function public.close_seller_as_sold(uuid, date) to authenticated;

-- =====================================================================
-- 5. record_promise : passage d'une fiche vendeur en « Sous promesse », tout ou rien
-- Transaction in_progress reliée au vendeur, acquéreur conservé dans buyer_draft,
-- deal_stage = sous_promesse, mandat_at renseigné s'il est vide. Les relances continuent.
-- =====================================================================

create or replace function public.record_promise(p_seller_id uuid, p_transaction jsonb, p_buyer jsonb)
returns uuid
language plpgsql
security invoker
set search_path = pg_catalog, public
as $$
declare
  v_seller public.clients;
  v_tx     uuid;
  v_date   date := nullif(p_transaction->>'preliminary_date', '')::date;
begin
  select * into v_seller from public.clients where id = p_seller_id;
  if not found then
    raise exception 'Fiche vendeur introuvable';
  end if;
  if v_seller.category <> 'seller' or v_seller.status = 'closed' then
    raise exception 'Seule une fiche vendeur active peut passer « Sous promesse »';
  end if;
  if v_seller.deal_stage = 'sous_promesse' then
    raise exception 'Cette fiche est déjà sous promesse';
  end if;
  if v_date is null then
    raise exception 'La date de promesse est obligatoire';
  end if;
  if nullif(btrim(p_buyer->>'first_name'), '') is null or nullif(btrim(p_buyer->>'last_name'), '') is null then
    raise exception 'Le prénom et le nom de l''acquéreur sont obligatoires';
  end if;

  v_tx := public.save_transaction(
    (p_transaction - 'id' - 'buyer_client_id' - 'deed_date' - 'fees_received_at')
    || jsonb_build_object(
      'kind', 'sale',
      'status', 'in_progress',
      'seller_client_id', p_seller_id,
      'buyer_label', btrim(concat_ws(' ', btrim(p_buyer->>'first_name'), btrim(p_buyer->>'last_name')))
    )
  );

  update public.transactions set buyer_draft = p_buyer - 'next_due_date' where id = v_tx;

  update public.clients set
    deal_stage = 'sous_promesse',
    mandat_at  = coalesce(mandat_at, now())
  where id = p_seller_id;
  if not found then
    raise exception 'Mise à jour de la fiche vendeur refusée (droits insuffisants ?)';
  end if;

  insert into public.client_comments (client_id, body, author_id) values (
    p_seller_id,
    'Sous promesse depuis le ' || to_char(v_date, 'DD/MM/YYYY') || ' (acquéreur : '
      || btrim(concat_ws(' ', p_buyer->>'first_name', p_buyer->>'last_name')) || ').',
    auth.uid()
  );

  return v_tx;
end;
$$;

revoke all on function public.record_promise(uuid, jsonb, jsonb) from public, anon;
grant execute on function public.record_promise(uuid, jsonb, jsonb) to authenticated;

-- =====================================================================
-- 6. sign_promise_sale : « Vente signée » / « Marquer comme vendue », tout ou rien
-- Transaction → cashed (fees_received_at = deed_date) ; fiche vendeur liée clôturée ;
-- fiche après-vente créée depuis buyer_draft et reliée via buyer_client_id.
-- =====================================================================

create or replace function public.sign_promise_sale(p_id uuid, p_deed_date date, p_next_due_date date default null)
returns jsonb
language plpgsql
security invoker
set search_path = pg_catalog, public
as $$
declare
  v_tx     public.transactions;
  v_seller public.clients;
  v_after  uuid;
begin
  if p_deed_date is null then
    raise exception 'La date de vente est obligatoire';
  end if;

  select * into v_tx from public.transactions where id = p_id;
  if not found then
    raise exception 'Transaction introuvable';
  end if;
  if v_tx.kind <> 'sale' or v_tx.status <> 'in_progress' then
    raise exception 'Seule une vente sous promesse peut être marquée comme vendue';
  end if;

  update public.transactions
     set deed_date = p_deed_date, fees_received_at = p_deed_date, status = 'cashed'
   where id = p_id;
  if not found then
    raise exception 'Transaction non modifiable (validée ou droits insuffisants)';
  end if;

  if v_tx.seller_client_id is not null then
    select * into v_seller from public.clients where id = v_tx.seller_client_id;
    if found and v_seller.category = 'seller' and v_seller.status <> 'closed' then
      perform public.close_seller_as_sold(v_seller.id, p_deed_date);
    end if;
  end if;

  if v_tx.buyer_client_id is null and v_tx.buyer_draft is not null then
    v_after := public.create_after_sale_client(
      v_tx.buyer_draft || jsonb_build_object('next_due_date', p_next_due_date),
      coalesce(v_seller.owner_id, auth.uid()),
      p_deed_date,
      coalesce(public.property_label(v_tx.property_id), v_seller.property_address),
      v_tx.seller_client_id
    );
    update public.transactions set buyer_client_id = v_after, buyer_draft = null where id = p_id;
  end if;

  return jsonb_build_object('transaction_id', p_id, 'after_client_id', v_after);
end;
$$;

revoke all on function public.sign_promise_sale(uuid, date, date) from public, anon;
grant execute on function public.sign_promise_sale(uuid, date, date) to authenticated;

-- =====================================================================
-- 7. cancel_transaction : annulation avec motif ; une fiche vendeur « Sous promesse » sans autre
--    promesse en cours repasse « Sous mandat ».
-- =====================================================================

create or replace function public.cancel_transaction(p_id uuid, p_reason text)
returns void
language plpgsql
security invoker
set search_path = pg_catalog, public
as $$
declare
  v_tx public.transactions;
begin
  if nullif(btrim(p_reason), '') is null then
    raise exception 'Le motif d''annulation est obligatoire';
  end if;

  select * into v_tx from public.transactions where id = p_id;
  if not found then
    raise exception 'Transaction introuvable';
  end if;
  if v_tx.status = 'cancelled' then
    raise exception 'Transaction déjà annulée';
  end if;

  update public.transactions
     set status = 'cancelled', cancelled_at = now(), cancel_reason = btrim(p_reason)
   where id = p_id;
  if not found then
    raise exception 'Annulation refusée (transaction validée ou droits insuffisants)';
  end if;

  if v_tx.seller_client_id is not null
     and v_tx.status = 'in_progress'
     and not exists (
       select 1 from public.transactions t
       where t.seller_client_id = v_tx.seller_client_id and t.status = 'in_progress' and t.id <> p_id
     ) then
    update public.clients set deal_stage = 'mandat'
     where id = v_tx.seller_client_id and deal_stage = 'sous_promesse';
    if found then
      insert into public.client_comments (client_id, body, author_id) values (
        v_tx.seller_client_id,
        'Promesse annulée : ' || btrim(p_reason) || '. Retour en phase « Sous mandat ».',
        auth.uid()
      );
    end if;
  end if;
end;
$$;

revoke all on function public.cancel_transaction(uuid, text) from public, anon;
grant execute on function public.cancel_transaction(uuid, text) to authenticated;

-- =====================================================================
-- 8. save_transaction_with_buyer : vente sous promesse → acquéreur conservé dans buyer_draft
--    (fiche créée à la vente) ; vente avec date de vente → fiche après-vente créée tout de suite.
-- =====================================================================

create or replace function public.save_transaction_with_buyer(p jsonb, p_buyer jsonb default null)
returns jsonb
language plpgsql
security invoker
set search_path = pg_catalog, public
as $$
declare
  v_tx    uuid;
  v_after uuid;
  v_deed  date := nullif(p->>'deed_date', '')::date;
begin
  if p_buyer is not null and (p->>'kind') is distinct from 'sale' then
    raise exception 'La fiche après-vente ne peut être créée que pour une vente';
  end if;

  v_tx := public.save_transaction(p);

  if p_buyer is not null then
    if v_deed is null then
      if nullif(btrim(p_buyer->>'last_name'), '') is null then
        raise exception 'Le nom de l''acquéreur est obligatoire';
      end if;
      update public.transactions set buyer_draft = p_buyer - 'next_due_date', buyer_client_id = null where id = v_tx;
    else
      v_after := public.create_after_sale_client(
        p_buyer, auth.uid(), v_deed, public.property_address_label(p->'property'),
        nullif(p->>'seller_client_id', '')::uuid
      );
      update public.transactions
         set buyer_client_id = v_after, buyer_label = null, buyer_draft = null
       where id = v_tx;
    end if;
  end if;

  return jsonb_build_object('transaction_id', v_tx, 'after_client_id', v_after);
end;
$$;

revoke all on function public.save_transaction_with_buyer(jsonb, jsonb) from public, anon;
grant execute on function public.save_transaction_with_buyer(jsonb, jsonb) to authenticated;

-- =====================================================================
-- 9. record_own_sale (vente directe sans promesse) : même bloc acquéreur, seuls prénom et nom
--    sont obligatoires ; s'appuie sur les fonctions communes.
-- =====================================================================

create or replace function public.record_own_sale(p_seller_id uuid, p_transaction jsonb, p_buyer jsonb)
returns jsonb
language plpgsql
security invoker
set search_path = pg_catalog, public
as $$
declare
  v_seller    public.clients;
  v_tx        uuid;
  v_after     uuid;
  v_sale_date date;
begin
  select * into v_seller from public.clients where id = p_seller_id;
  if not found then
    raise exception 'Fiche vendeur introuvable';
  end if;
  if v_seller.category <> 'seller' then
    raise exception 'Seule une fiche vendeur peut être clôturée en « Vendu par moi »';
  end if;
  if v_seller.status = 'closed' then
    raise exception 'Cette fiche vendeur est déjà clôturée';
  end if;
  if (p_transaction->>'kind') is distinct from 'sale' then
    raise exception '« Vendu par moi » crée une transaction de type vente';
  end if;

  v_tx := public.save_transaction(
    (p_transaction - 'id' - 'buyer_client_id' - 'buyer_label')
    || jsonb_build_object('seller_client_id', p_seller_id)
  );

  v_sale_date := coalesce(
    nullif(p_transaction->>'deed_date', '')::date,
    nullif(p_transaction->>'preliminary_date', '')::date,
    current_date
  );

  v_after := public.create_after_sale_client(
    p_buyer, v_seller.owner_id, v_sale_date,
    coalesce(public.property_address_label(p_transaction->'property'), v_seller.property_address),
    p_seller_id
  );

  update public.transactions set buyer_client_id = v_after where id = v_tx;

  perform public.close_seller_as_sold(p_seller_id, v_sale_date);

  return jsonb_build_object('transaction_id', v_tx, 'after_client_id', v_after);
end;
$$;

revoke all on function public.record_own_sale(uuid, jsonb, jsonb) from public, anon;
grant execute on function public.record_own_sale(uuid, jsonb, jsonb) to authenticated;

commit;


-- =====================================================================================
-- Migration 4/17 : 20261101100000_promesse_finitions.sql
-- =====================================================================================
do $notice$ begin raise notice 'Migration 4/17 : 20261101100000_promesse_finitions.sql'; end $notice$;

-- 2026-11-01 : Finitions « Sous promesse »
-- 1. Délai de relance sous promesse paramétrable (app_settings.seller_promise_days ; vide → 30 jours côté front).
-- 2. record_promise fixe la prochaine relance (date de promesse + délai).
-- 3. close_seller_with_promise : clôture d'une fiche sous promesse pour un autre motif, tout ou rien.
-- 4. record_own_sale : une promesse en cours sur la fiche est annulée dans le même enregistrement.
-- Rejouable : add column if not exists, drop function if exists, create or replace.
begin;

alter table public.app_settings
  add column if not exists seller_promise_days integer check (seller_promise_days is null or seller_promise_days >= 0);

-- =====================================================================
-- record_promise : ajout du paramètre p_next_due_date (ancienne signature supprimée)
-- =====================================================================

drop function if exists public.record_promise(uuid, jsonb, jsonb);

create or replace function public.record_promise(
  p_seller_id uuid, p_transaction jsonb, p_buyer jsonb, p_next_due_date date default null
)
returns uuid
language plpgsql
security invoker
set search_path = pg_catalog, public
as $$
declare
  v_seller public.clients;
  v_tx     uuid;
  v_date   date := nullif(p_transaction->>'preliminary_date', '')::date;
begin
  select * into v_seller from public.clients where id = p_seller_id;
  if not found then
    raise exception 'Fiche vendeur introuvable';
  end if;
  if v_seller.category <> 'seller' or v_seller.status = 'closed' then
    raise exception 'Seule une fiche vendeur active peut passer « Sous promesse »';
  end if;
  if v_seller.deal_stage = 'sous_promesse' then
    raise exception 'Cette fiche est déjà sous promesse';
  end if;
  if v_date is null then
    raise exception 'La date de promesse est obligatoire';
  end if;
  if nullif(btrim(p_buyer->>'first_name'), '') is null or nullif(btrim(p_buyer->>'last_name'), '') is null then
    raise exception 'Le prénom et le nom de l''acquéreur sont obligatoires';
  end if;

  v_tx := public.save_transaction(
    (p_transaction - 'id' - 'buyer_client_id' - 'deed_date' - 'fees_received_at')
    || jsonb_build_object(
      'kind', 'sale',
      'status', 'in_progress',
      'seller_client_id', p_seller_id,
      'buyer_label', btrim(concat_ws(' ', btrim(p_buyer->>'first_name'), btrim(p_buyer->>'last_name')))
    )
  );

  update public.transactions set buyer_draft = p_buyer - 'next_due_date' where id = v_tx;

  -- Phase « Sous promesse » ; prochaine relance = date de promesse + délai sous promesse
  update public.clients set
    deal_stage      = 'sous_promesse',
    mandat_at       = coalesce(mandat_at, now()),
    next_due_date   = coalesce(p_next_due_date, next_due_date),
    next_due_source = case when p_next_due_date is not null then 'auto' else next_due_source end
  where id = p_seller_id;
  if not found then
    raise exception 'Mise à jour de la fiche vendeur refusée (droits insuffisants ?)';
  end if;

  insert into public.client_comments (client_id, body, author_id) values (
    p_seller_id,
    'Sous promesse depuis le ' || to_char(v_date, 'DD/MM/YYYY') || ' (acquéreur : '
      || btrim(concat_ws(' ', p_buyer->>'first_name', p_buyer->>'last_name')) || ').',
    auth.uid()
  );

  return v_tx;
end;
$$;

revoke all on function public.record_promise(uuid, jsonb, jsonb, date) from public, anon;
grant execute on function public.record_promise(uuid, jsonb, jsonb, date) to authenticated;

-- =====================================================================
-- close_seller_with_promise : annule la (les) promesse(s) en cours avec le motif, clôture la fiche
-- et ajoute le commentaire. Tout ou rien.
-- =====================================================================

create or replace function public.close_seller_with_promise(p_client_id uuid, p_reason text)
returns void
language plpgsql
security invoker
set search_path = pg_catalog, public
as $$
declare
  v_client    public.clients;
  v_cancelled integer;
begin
  if nullif(btrim(p_reason), '') is null then
    raise exception 'Le motif de clôture est obligatoire';
  end if;
  if p_reason = 'vendu_avec_nous' then
    raise exception 'Une vente avec nous passe par « Vente signée » ou « Vendu par moi »';
  end if;

  select * into v_client from public.clients where id = p_client_id;
  if not found then
    raise exception 'Fiche introuvable';
  end if;
  if v_client.category <> 'seller' or v_client.status = 'closed' then
    raise exception 'Seule une fiche vendeur active peut être clôturée ainsi';
  end if;

  update public.transactions
     set status = 'cancelled', cancelled_at = now(), cancel_reason = 'Fiche clôturée : ' || btrim(p_reason)
   where seller_client_id = p_client_id and kind = 'sale' and status = 'in_progress';
  get diagnostics v_cancelled = row_count;

  update public.clients set
    status            = 'closed',
    closure_reason    = btrim(p_reason),
    sale_result       = btrim(p_reason),
    sale_completed_at = case when p_reason in ('vendu_autre_agence', 'vendu_seul') then current_date else sale_completed_at end,
    deal_stage        = case when deal_stage = 'sous_promesse' then 'mandat' else deal_stage end,
    next_due_date     = null,
    next_due_note     = null,
    next_due_source   = null,
    next_followup_at  = null,
    closed_at         = now(),
    closed_by         = auth.uid()
  where id = p_client_id;
  if not found then
    raise exception 'Clôture refusée (droits insuffisants ?)';
  end if;

  insert into public.client_comments (client_id, body, author_id) values (
    p_client_id,
    'Client clôturé : ' || btrim(p_reason)
      || case when v_cancelled > 0 then '. Promesse en cours annulée.' else '.' end,
    auth.uid()
  );
end;
$$;

revoke all on function public.close_seller_with_promise(uuid, text) from public, anon;
grant execute on function public.close_seller_with_promise(uuid, text) to authenticated;

-- =====================================================================
-- record_own_sale : identique au 31/10, avec annulation des promesses en cours de la fiche
-- (vente directe à un autre acquéreur après une promesse non aboutie).
-- =====================================================================

create or replace function public.record_own_sale(p_seller_id uuid, p_transaction jsonb, p_buyer jsonb)
returns jsonb
language plpgsql
security invoker
set search_path = pg_catalog, public
as $$
declare
  v_seller    public.clients;
  v_tx        uuid;
  v_after     uuid;
  v_sale_date date;
begin
  select * into v_seller from public.clients where id = p_seller_id;
  if not found then
    raise exception 'Fiche vendeur introuvable';
  end if;
  if v_seller.category <> 'seller' then
    raise exception 'Seule une fiche vendeur peut être clôturée en « Vendu par moi »';
  end if;
  if v_seller.status = 'closed' then
    raise exception 'Cette fiche vendeur est déjà clôturée';
  end if;
  if (p_transaction->>'kind') is distinct from 'sale' then
    raise exception '« Vendu par moi » crée une transaction de type vente';
  end if;

  update public.transactions
     set status = 'cancelled', cancelled_at = now(),
         cancel_reason = 'Remplacée par une vente directe (« Vendu par moi »)'
   where seller_client_id = p_seller_id and kind = 'sale' and status = 'in_progress';

  v_tx := public.save_transaction(
    (p_transaction - 'id' - 'buyer_client_id' - 'buyer_label')
    || jsonb_build_object('seller_client_id', p_seller_id)
  );

  v_sale_date := coalesce(
    nullif(p_transaction->>'deed_date', '')::date,
    nullif(p_transaction->>'preliminary_date', '')::date,
    current_date
  );

  v_after := public.create_after_sale_client(
    p_buyer, v_seller.owner_id, v_sale_date,
    coalesce(public.property_address_label(p_transaction->'property'), v_seller.property_address),
    p_seller_id
  );

  update public.transactions set buyer_client_id = v_after where id = v_tx;

  perform public.close_seller_as_sold(p_seller_id, v_sale_date);

  return jsonb_build_object('transaction_id', v_tx, 'after_client_id', v_after);
end;
$$;

revoke all on function public.record_own_sale(uuid, jsonb, jsonb) from public, anon;
grant execute on function public.record_own_sale(uuid, jsonb, jsonb) to authenticated;

commit;


-- =====================================================================================
-- Migration 5/17 : 20261102100000_phase_vendu_relances.sql
-- =====================================================================================
do $notice$ begin raise notice 'Migration 5/17 : 20261102100000_phase_vendu_relances.sql'; end $notice$;

-- 2026-11-02 : Phase vendeur « vendu », relances remises à zéro à chaque changement de phase
-- (un seul commentaire par action), vente sans promesse depuis la page Transactions (fiche vendeur
-- liée clôturée), réparation des fiches déjà vendues restées en « sous_promesse ».
-- Rejouable : create or replace, drop ... if exists, contrainte recréée seulement si nécessaire.
begin;

-- =====================================================================
-- 1. deal_stage : ajoute 'vendu'
-- =====================================================================

do $$
declare
  c record;
begin
  for c in
    select con.conname, pg_get_constraintdef(con.oid) as def
    from pg_constraint con
    where con.conrelid = 'public.clients'::regclass
      and con.contype = 'c'
      and pg_get_constraintdef(con.oid) ilike '%deal_stage%'
  loop
    if c.def not ilike '%''vendu''%' then
      execute format('alter table public.clients drop constraint %I', c.conname);
    end if;
  end loop;

  if not exists (
    select 1 from pg_constraint con
    where con.conrelid = 'public.clients'::regclass
      and con.contype = 'c'
      and pg_get_constraintdef(con.oid) ilike '%deal_stage%'
  ) then
    alter table public.clients add constraint clients_deal_stage_check
      check (deal_stage is null or deal_stage in ('pre_mandat', 'mandat', 'sous_promesse', 'vendu'));
  end if;
end;
$$;

-- =====================================================================
-- 2. Règle unique « changement de phase = relance » (même règle que relance.js : phaseChangeFollowUp)
--    → Pré-mandat / Sous mandat : aujourd'hui + relance par défaut vendeur (seller_repeat_days, 21 j)
--    → Sous promesse : date de promesse + relance sous promesse (seller_promise_days, 30 j)
--    → Vendu (ou fiche clôturée) : plus de relance
--    Une date de relance fournie dans le même UPDATE (saisie utilisateur ou RPC) l'emporte.
-- =====================================================================

create or replace function public.seller_phase_label(p_stage text)
returns text
language sql
immutable
set search_path = pg_catalog, public
as $$
  select case coalesce(p_stage, 'pre_mandat')
    when 'mandat' then 'Sous mandat'
    when 'sous_promesse' then 'Sous promesse'
    when 'vendu' then 'Vendu'
    else 'Pré-mandat'
  end
$$;

create or replace function public.seller_phase_next_due(p_stage text, p_promise_date date)
returns date
language sql
stable
security definer
set search_path = pg_catalog, public
as $$
  select case coalesce(p_stage, 'pre_mandat')
    when 'vendu' then null::date
    when 'sous_promesse' then
      coalesce(p_promise_date, (now() at time zone 'Europe/Paris')::date)
        + coalesce((select s.seller_promise_days from public.app_settings s order by s.id limit 1), 30)
    else
      (now() at time zone 'Europe/Paris')::date
        + coalesce((select s.seller_repeat_days from public.app_settings s order by s.id limit 1), 21)
  end
$$;

revoke all on function public.seller_phase_next_due(text, date) from public, anon;
grant execute on function public.seller_phase_next_due(text, date) to authenticated;

-- BEFORE UPDATE : recalcul de la prochaine relance (tous les chemins : boutons, « Modifier », RPC)
create or replace function public.on_seller_phase_change()
returns trigger
language plpgsql
security definer
set search_path = pg_catalog, public
as $$
declare
  v_promise date;
begin
  if new.category is distinct from 'seller'
     or coalesce(new.deal_stage, 'pre_mandat') = coalesce(old.deal_stage, 'pre_mandat') then
    return new;
  end if;

  if new.status = 'closed' or new.deal_stage = 'vendu' then
    new.next_due_date := null;
    new.next_due_source := null;
    new.next_followup_at := null;
    return new;
  end if;

  if new.next_due_date is not distinct from old.next_due_date then
    if new.deal_stage = 'sous_promesse' then
      select max(t.preliminary_date) into v_promise
      from public.transactions t
      where t.seller_client_id = new.id and t.kind = 'sale' and t.status = 'in_progress';
    end if;
    new.next_due_date := public.seller_phase_next_due(new.deal_stage, v_promise);
    new.next_due_source := 'auto';
  end if;
  new.next_followup_at := null;
  return new;
end;
$$;

drop trigger if exists on_seller_phase_change on public.clients;
create trigger on_seller_phase_change
  before update of deal_stage on public.clients
  for each row execute function public.on_seller_phase_change();

-- AFTER UPDATE : commentaire daté « Phase : … » (il compte comme dernière relance), seulement pour un
-- changement de phase sans commentaire d'action (bouton « Passer sous mandat », formulaire « Modifier »).
-- Un seul commentaire par action : une RPC qui écrit son propre commentaire (promesse avec acquéreur,
-- promesse annulée avec motif, acte signé) pose kit.phase_action_comment = on juste avant son UPDATE,
-- et ce trigger s'abstient. set_config(..., true) est appelé directement dans la RPC : une fonction
-- déclarée avec « set search_path » annule à sa sortie les réglages locaux faits en elle, ce qui borne
-- aussi le drapeau à la RPC qui le pose.
-- Pas de commentaire pour une clôture pour un autre motif, ni pour les opérations serveur (auth.uid() nul).
create or replace function public.on_seller_phase_comment()
returns trigger
language plpgsql
security definer
set search_path = pg_catalog, public
as $$
begin
  if new.category = 'seller'
     and coalesce(new.deal_stage, 'pre_mandat') <> coalesce(old.deal_stage, 'pre_mandat')
     and (new.status <> 'closed' or new.deal_stage = 'vendu')
     and auth.uid() is not null
     and coalesce(current_setting('kit.phase_action_comment', true), '') <> 'on' then
    insert into public.client_comments (client_id, body, author_id)
    values (new.id, 'Phase : ' || public.seller_phase_label(new.deal_stage), auth.uid());
  end if;
  return null;
end;
$$;

drop trigger if exists on_seller_phase_comment on public.clients;
create trigger on_seller_phase_comment
  after update of deal_stage on public.clients
  for each row execute function public.on_seller_phase_comment();

-- =====================================================================
-- 3. Clôture « vendu avec nous » : deal_stage = vendu, plus de relance
-- =====================================================================

create or replace function public.close_seller_as_sold(p_seller_id uuid, p_sale_date date)
returns void
language plpgsql
security invoker
set search_path = pg_catalog, public
as $$
begin
  perform set_config('kit.phase_action_comment', 'on', true);

  update public.clients set
    status            = 'closed',
    deal_stage        = 'vendu',
    closure_reason    = 'vendu_avec_nous',
    sale_result       = 'vendu_avec_nous',
    sale_completed_at = p_sale_date,
    sold_at           = p_sale_date,
    mandat_at         = coalesce(mandat_at, now()),
    closed_at         = now(),
    closed_by         = auth.uid(),
    next_due_date     = null,
    next_due_note     = null,
    next_due_source   = null,
    next_followup_at  = null
  where id = p_seller_id;
  if not found then
    raise exception 'Clôture de la fiche vendeur refusée (droits insuffisants ?)';
  end if;

  insert into public.client_comments (client_id, body, author_id) values (
    p_seller_id,
    'Acte signé le ' || to_char(p_sale_date, 'DD/MM/YYYY') || '. Fiche clôturée (vendu avec nous).',
    auth.uid()
  );
end;
$$;

-- =====================================================================
-- 4. cancel_transaction : le retour « Sous mandat » (et sa relance) est géré par le trigger
-- =====================================================================

create or replace function public.cancel_transaction(p_id uuid, p_reason text)
returns void
language plpgsql
security invoker
set search_path = pg_catalog, public
as $$
declare
  v_tx public.transactions;
begin
  if nullif(btrim(p_reason), '') is null then
    raise exception 'Le motif d''annulation est obligatoire';
  end if;

  select * into v_tx from public.transactions where id = p_id;
  if not found then
    raise exception 'Transaction introuvable';
  end if;
  if v_tx.status = 'cancelled' then
    raise exception 'Transaction déjà annulée';
  end if;

  update public.transactions
     set status = 'cancelled', cancelled_at = now(), cancel_reason = btrim(p_reason)
   where id = p_id;
  if not found then
    raise exception 'Annulation refusée (transaction validée ou droits insuffisants)';
  end if;

  if v_tx.seller_client_id is not null
     and v_tx.status = 'in_progress'
     and not exists (
       select 1 from public.transactions t
       where t.seller_client_id = v_tx.seller_client_id and t.status = 'in_progress' and t.id <> p_id
     ) then
    insert into public.client_comments (client_id, body, author_id)
    select v_tx.seller_client_id, 'Promesse annulée : ' || btrim(p_reason) || '.', auth.uid()
    from public.clients c
    where c.id = v_tx.seller_client_id and c.deal_stage = 'sous_promesse' and c.status <> 'closed';

    -- Trigger : relance = aujourd'hui + délai vendeur (le commentaire ci-dessus suffit)
    perform set_config('kit.phase_action_comment', 'on', true);
    update public.clients set deal_stage = 'mandat'
     where id = v_tx.seller_client_id and deal_stage = 'sous_promesse' and status <> 'closed';
  end if;
end;
$$;

-- =====================================================================
-- 4 bis. record_promise : identique au 01/11 ; son commentaire (date + acquéreur) est le seul ajouté.
--        La relance est fixée par p_next_due_date, sinon par le trigger (promesse + délai).
-- =====================================================================

create or replace function public.record_promise(
  p_seller_id uuid, p_transaction jsonb, p_buyer jsonb, p_next_due_date date default null
)
returns uuid
language plpgsql
security invoker
set search_path = pg_catalog, public
as $$
declare
  v_seller public.clients;
  v_tx     uuid;
  v_date   date := nullif(p_transaction->>'preliminary_date', '')::date;
begin
  select * into v_seller from public.clients where id = p_seller_id;
  if not found then
    raise exception 'Fiche vendeur introuvable';
  end if;
  if v_seller.category <> 'seller' or v_seller.status = 'closed' then
    raise exception 'Seule une fiche vendeur active peut passer « Sous promesse »';
  end if;
  if v_seller.deal_stage = 'sous_promesse' then
    raise exception 'Cette fiche est déjà sous promesse';
  end if;
  if v_date is null then
    raise exception 'La date de promesse est obligatoire';
  end if;
  if nullif(btrim(p_buyer->>'first_name'), '') is null or nullif(btrim(p_buyer->>'last_name'), '') is null then
    raise exception 'Le prénom et le nom de l''acquéreur sont obligatoires';
  end if;

  v_tx := public.save_transaction(
    (p_transaction - 'id' - 'buyer_client_id' - 'deed_date' - 'fees_received_at')
    || jsonb_build_object(
      'kind', 'sale',
      'status', 'in_progress',
      'seller_client_id', p_seller_id,
      'buyer_label', btrim(concat_ws(' ', btrim(p_buyer->>'first_name'), btrim(p_buyer->>'last_name')))
    )
  );

  update public.transactions set buyer_draft = p_buyer - 'next_due_date' where id = v_tx;

  perform set_config('kit.phase_action_comment', 'on', true);

  update public.clients set
    deal_stage      = 'sous_promesse',
    mandat_at       = coalesce(mandat_at, now()),
    next_due_date   = coalesce(p_next_due_date, next_due_date),
    next_due_source = case when p_next_due_date is not null then 'auto' else next_due_source end
  where id = p_seller_id;
  if not found then
    raise exception 'Mise à jour de la fiche vendeur refusée (droits insuffisants ?)';
  end if;

  insert into public.client_comments (client_id, body, author_id) values (
    p_seller_id,
    'Sous promesse depuis le ' || to_char(v_date, 'DD/MM/YYYY') || ' (acquéreur : '
      || btrim(concat_ws(' ', p_buyer->>'first_name', p_buyer->>'last_name')) || ').',
    auth.uid()
  );

  return v_tx;
end;
$$;

revoke all on function public.record_promise(uuid, jsonb, jsonb, date) from public, anon;
grant execute on function public.record_promise(uuid, jsonb, jsonb, date) to authenticated;

-- =====================================================================
-- 5. save_transaction_with_buyer : vendeur existant relié (vente sans promesse depuis la page
--    Transactions). Vente avec date → fiche vendeur clôturée en « vendu » (promesses en cours annulées) ;
--    promesse → fiche vendeur « Sous promesse ». Fiche après-vente au nom du propriétaire du vendeur.
-- =====================================================================

create or replace function public.save_transaction_with_buyer(p jsonb, p_buyer jsonb default null)
returns jsonb
language plpgsql
security invoker
set search_path = pg_catalog, public
as $$
declare
  v_tx        uuid;
  v_after     uuid;
  v_deed      date := nullif(p->>'deed_date', '')::date;
  v_seller_id uuid := nullif(p->>'seller_client_id', '')::uuid;
  v_seller    public.clients;
begin
  if p_buyer is not null and (p->>'kind') is distinct from 'sale' then
    raise exception 'La fiche après-vente ne peut être créée que pour une vente';
  end if;

  v_tx := public.save_transaction(p);

  if v_seller_id is not null and (p->>'kind') = 'sale' then
    select * into v_seller from public.clients where id = v_seller_id;
    if found and v_seller.category = 'seller' and v_seller.status <> 'closed' then
      if v_deed is not null then
        update public.transactions
           set status = 'cancelled', cancelled_at = now(),
               cancel_reason = 'Remplacée par la vente du ' || to_char(v_deed, 'DD/MM/YYYY')
         where seller_client_id = v_seller_id and kind = 'sale' and status = 'in_progress' and id <> v_tx;
        perform public.close_seller_as_sold(v_seller_id, v_deed);
      elsif coalesce(v_seller.deal_stage, 'pre_mandat') <> 'sous_promesse' then
        update public.clients
           set deal_stage = 'sous_promesse', mandat_at = coalesce(mandat_at, now())
         where id = v_seller_id;
      end if;
    end if;
  end if;

  if p_buyer is not null then
    if v_deed is null then
      if nullif(btrim(p_buyer->>'last_name'), '') is null then
        raise exception 'Le nom de l''acquéreur est obligatoire';
      end if;
      update public.transactions set buyer_draft = p_buyer - 'next_due_date', buyer_client_id = null where id = v_tx;
    else
      v_after := public.create_after_sale_client(
        p_buyer, coalesce(v_seller.owner_id, auth.uid()), v_deed,
        coalesce(public.property_address_label(p->'property'), v_seller.property_address),
        v_seller_id
      );
      update public.transactions
         set buyer_client_id = v_after, buyer_label = null, buyer_draft = null
       where id = v_tx;
    end if;
  end if;

  return jsonb_build_object('transaction_id', v_tx, 'after_client_id', v_after);
end;
$$;

-- =====================================================================
-- 6. Réparation : fiches vendeur vendues avec nous restées dans une autre phase
--    (cas observé après « Vente signée » : status closed mais deal_stage sous_promesse).
--    Exécuté en tant que postgres : le trigger vide la relance, sans commentaire.
-- =====================================================================

update public.clients
   set deal_stage = 'vendu'
 where category = 'seller'
   and status = 'closed'
   and sale_result = 'vendu_avec_nous'
   and deal_stage is distinct from 'vendu';

commit;


-- =====================================================================================
-- Migration 6/17 : 20261103100000_acquereur_existant.sql
-- =====================================================================================
do $notice$ begin raise notice 'Migration 6/17 : 20261103100000_acquereur_existant.sql'; end $notice$;

-- 2026-11-03 : Acquéreur existant. Une transaction de vente peut être reliée à une fiche client déjà
-- présente (buyer_client_id) au lieu d'un acquéreur saisi en libre :
--   promesse  → la fiche acquéreur passe « Sous promesse » (relance = promesse + délai sous promesse) ;
--   acte      → LA MÊME fiche devient après-vente (historique conservé, source = fiche vendeur,
--               1re relance = acte + délai après-vente) ; aucune nouvelle fiche ;
--   annulation→ la fiche redevient acquéreur actif (deal_stage null, relance = aujourd'hui + délai acquéreur).
-- Seule une fiche de catégorie « buyer » change de phase ; une fiche vendeur ou après-vente choisie
-- comme acquéreur est simplement reliée à la transaction.
-- Acquéreur saisi en libre : comportement inchangé (buyer_draft puis fiche après-vente créée à l'acte).
-- Les RPC restent tout ou rien. Rejouable : create or replace uniquement, aucune modification de schéma
-- (la contrainte deal_stage accepte déjà 'sous_promesse' quelle que soit la catégorie).
begin;

-- =====================================================================
-- 1. Transition de la fiche acquéreur reliée à une transaction (fonction interne)
--    SECURITY DEFINER : la fiche acquéreur peut appartenir à un autre commercial que l'appelant
--    (acquéreur d'un collègue). Garde-fous : l'appelant doit pouvoir modifier la transaction, la fiche
--    doit être celle reliée à la transaction, et seuls deal_stage / catégorie / relance sont touchés.
--    Les RPC appelantes (droits de l'appelant) vérifient en plus que la fiche lui est visible.
-- =====================================================================

create or replace function public.buyer_fiche_transition(
  p_tx uuid, p_action text, p_date date default null, p_next_due date default null, p_reason text default null
)
returns void
language plpgsql
security definer
set search_path = pg_catalog, public
as $$
declare
  v_tx    public.transactions;
  v_buyer public.clients;
  v_today date := (now() at time zone 'Europe/Paris')::date;
  v_label text;
  v_days  integer;
begin
  if p_action not in ('promise', 'deed', 'cancel') then
    raise exception 'Action inconnue : %', p_action;
  end if;

  select * into v_tx from public.transactions where id = p_tx;
  if not found or v_tx.kind <> 'sale' or v_tx.buyer_client_id is null then
    return;
  end if;
  if not public.can_edit_transaction(p_tx) then
    raise exception 'Fiche acquéreur non modifiable (transaction validée ou droits insuffisants)';
  end if;

  select * into v_buyer from public.clients where id = v_tx.buyer_client_id for update;
  if not found or v_buyer.category <> 'buyer' then
    return;
  end if;

  v_label := public.property_label(v_tx.property_id);

  if p_action = 'promise' then
    if v_buyer.status = 'closed' or v_buyer.deal_stage = 'sous_promesse' then
      return;
    end if;
    select s.seller_promise_days into v_days from public.app_settings s order by s.id limit 1;
    update public.clients set
      deal_stage       = 'sous_promesse',
      next_due_date    = coalesce(p_next_due, coalesce(p_date, v_today) + coalesce(v_days, 30)),
      next_due_source  = 'auto',
      next_followup_at = null
    where id = v_buyer.id;
    insert into public.client_comments (client_id, body, author_id) values (
      v_buyer.id,
      'Sous promesse depuis le ' || to_char(coalesce(p_date, v_today), 'DD/MM/YYYY')
        || coalesce(' (' || v_label || ')', '') || '.',
      auth.uid()
    );

  elsif p_action = 'deed' then
    if p_date is null then
      raise exception 'La date de l''acte est obligatoire';
    end if;
    select s.after_first_days into v_days from public.app_settings s order by s.id limit 1;
    update public.clients set
      category          = 'after',
      status            = 'active',
      deal_stage        = null,
      source_client_id  = coalesce(v_tx.seller_client_id, source_client_id),
      after_address     = coalesce(v_label, after_address),
      sale_completed_at = p_date,
      next_due_date     = coalesce(p_next_due, p_date + coalesce(v_days, 45)),
      next_due_source   = 'auto',
      next_followup_at  = null
    where id = v_buyer.id;
    insert into public.client_comments (client_id, body, author_id) values (
      v_buyer.id,
      'Acte signé le ' || to_char(p_date, 'DD/MM/YYYY') || coalesce(' (' || v_label || ')', '')
        || ' : fiche passée en après-vente.',
      auth.uid()
    );

  else -- cancel
    if v_buyer.deal_stage is distinct from 'sous_promesse'
       or exists (
         select 1 from public.transactions t
         where t.buyer_client_id = v_buyer.id and t.status = 'in_progress' and t.id <> p_tx
       ) then
      return;
    end if;
    select s.buyer_repeat_days into v_days from public.app_settings s order by s.id limit 1;
    update public.clients set
      deal_stage       = null,
      next_due_date    = v_today + coalesce(v_days, 21),
      next_due_source  = 'auto',
      next_followup_at = null
    where id = v_buyer.id;
    insert into public.client_comments (client_id, body, author_id) values (
      v_buyer.id,
      'Promesse annulée' || coalesce(' : ' || nullif(btrim(p_reason), ''), '') || '.',
      auth.uid()
    );
  end if;
end;
$$;

revoke all on function public.buyer_fiche_transition(uuid, text, date, date, text) from public, anon;
grant execute on function public.buyer_fiche_transition(uuid, text, date, date, text) to authenticated;

-- Fiche acquéreur choisie : doit être visible de l'appelant (RLS de l'appelant), sinon erreur.
create or replace function public.assert_client_visible(p_client_id uuid)
returns text
language plpgsql
stable
security invoker
set search_path = pg_catalog, public
as $$
declare
  v_name text;
begin
  select btrim(concat_ws(' ', c.first_name, c.last_name)) into v_name from public.clients c where c.id = p_client_id;
  if not found then
    raise exception 'Fiche acquéreur introuvable';
  end if;
  return v_name;
end;
$$;

revoke all on function public.assert_client_visible(uuid) from public, anon;
grant execute on function public.assert_client_visible(uuid) to authenticated;

-- =====================================================================
-- 2. record_promise : acquéreur libre (inchangé) ou fiche existante (buyer_client_id)
-- =====================================================================

create or replace function public.record_promise(
  p_seller_id uuid, p_transaction jsonb, p_buyer jsonb, p_next_due_date date default null
)
returns uuid
language plpgsql
security invoker
set search_path = pg_catalog, public
as $$
declare
  v_seller     public.clients;
  v_tx         uuid;
  v_date       date := nullif(p_transaction->>'preliminary_date', '')::date;
  v_buyer_id   uuid := nullif(p_transaction->>'buyer_client_id', '')::uuid;
  v_buyer_name text;
begin
  select * into v_seller from public.clients where id = p_seller_id;
  if not found then
    raise exception 'Fiche vendeur introuvable';
  end if;
  if v_seller.category <> 'seller' or v_seller.status = 'closed' then
    raise exception 'Seule une fiche vendeur active peut passer « Sous promesse »';
  end if;
  if v_seller.deal_stage = 'sous_promesse' then
    raise exception 'Cette fiche est déjà sous promesse';
  end if;
  if v_date is null then
    raise exception 'La date de promesse est obligatoire';
  end if;

  if v_buyer_id is not null then
    if v_buyer_id = p_seller_id then
      raise exception 'L''acquéreur ne peut pas être la fiche vendeur';
    end if;
    v_buyer_name := public.assert_client_visible(v_buyer_id);
  else
    if nullif(btrim(p_buyer->>'first_name'), '') is null or nullif(btrim(p_buyer->>'last_name'), '') is null then
      raise exception 'Le prénom et le nom de l''acquéreur sont obligatoires';
    end if;
    v_buyer_name := btrim(concat_ws(' ', btrim(p_buyer->>'first_name'), btrim(p_buyer->>'last_name')));
  end if;

  v_tx := public.save_transaction(
    (p_transaction - 'id' - 'buyer_client_id' - 'buyer_label' - 'deed_date' - 'fees_received_at')
    || jsonb_build_object(
      'kind', 'sale',
      'status', 'in_progress',
      'seller_client_id', p_seller_id,
      'buyer_client_id', v_buyer_id,
      'buyer_label', case when v_buyer_id is null then v_buyer_name end
    )
  );

  if v_buyer_id is null then
    update public.transactions set buyer_draft = p_buyer - 'next_due_date' where id = v_tx;
  else
    perform public.buyer_fiche_transition(v_tx, 'promise', v_date);
  end if;

  perform set_config('kit.phase_action_comment', 'on', true);

  update public.clients set
    deal_stage      = 'sous_promesse',
    mandat_at       = coalesce(mandat_at, now()),
    next_due_date   = coalesce(p_next_due_date, next_due_date),
    next_due_source = case when p_next_due_date is not null then 'auto' else next_due_source end
  where id = p_seller_id;
  if not found then
    raise exception 'Mise à jour de la fiche vendeur refusée (droits insuffisants ?)';
  end if;

  insert into public.client_comments (client_id, body, author_id) values (
    p_seller_id,
    'Sous promesse depuis le ' || to_char(v_date, 'DD/MM/YYYY') || ' (acquéreur : '
      || coalesce(nullif(v_buyer_name, ''), 'fiche existante') || ').',
    auth.uid()
  );

  return v_tx;
end;
$$;

revoke all on function public.record_promise(uuid, jsonb, jsonb, date) from public, anon;
grant execute on function public.record_promise(uuid, jsonb, jsonb, date) to authenticated;

-- =====================================================================
-- 3. sign_promise_sale : fiche acquéreur reliée → après-vente ; sinon création depuis buyer_draft
-- =====================================================================

create or replace function public.sign_promise_sale(p_id uuid, p_deed_date date, p_next_due_date date default null)
returns jsonb
language plpgsql
security invoker
set search_path = pg_catalog, public
as $$
declare
  v_tx     public.transactions;
  v_seller public.clients;
  v_after  uuid;
begin
  if p_deed_date is null then
    raise exception 'La date de vente est obligatoire';
  end if;

  select * into v_tx from public.transactions where id = p_id;
  if not found then
    raise exception 'Transaction introuvable';
  end if;
  if v_tx.kind <> 'sale' or v_tx.status <> 'in_progress' then
    raise exception 'Seule une vente sous promesse peut être marquée comme vendue';
  end if;

  update public.transactions
     set deed_date = p_deed_date, fees_received_at = p_deed_date, status = 'cashed'
   where id = p_id;
  if not found then
    raise exception 'Transaction non modifiable (validée ou droits insuffisants)';
  end if;

  if v_tx.seller_client_id is not null then
    select * into v_seller from public.clients where id = v_tx.seller_client_id;
    if found and v_seller.category = 'seller' and v_seller.status <> 'closed' then
      perform public.close_seller_as_sold(v_seller.id, p_deed_date);
    end if;
  end if;

  if v_tx.buyer_client_id is not null then
    perform public.buyer_fiche_transition(p_id, 'deed', p_deed_date, p_next_due_date);
    v_after := v_tx.buyer_client_id;
  elsif v_tx.buyer_draft is not null then
    v_after := public.create_after_sale_client(
      v_tx.buyer_draft || jsonb_build_object('next_due_date', p_next_due_date),
      coalesce(v_seller.owner_id, auth.uid()),
      p_deed_date,
      coalesce(public.property_label(v_tx.property_id), v_seller.property_address),
      v_tx.seller_client_id
    );
    update public.transactions set buyer_client_id = v_after, buyer_draft = null where id = p_id;
  end if;

  return jsonb_build_object('transaction_id', p_id, 'after_client_id', v_after);
end;
$$;

revoke all on function public.sign_promise_sale(uuid, date, date) from public, anon;
grant execute on function public.sign_promise_sale(uuid, date, date) to authenticated;

-- =====================================================================
-- 4. cancel_transaction : identique au 02/11, plus le retour de la fiche acquéreur en acquéreur actif
-- =====================================================================

create or replace function public.cancel_transaction(p_id uuid, p_reason text)
returns void
language plpgsql
security invoker
set search_path = pg_catalog, public
as $$
declare
  v_tx public.transactions;
begin
  if nullif(btrim(p_reason), '') is null then
    raise exception 'Le motif d''annulation est obligatoire';
  end if;

  select * into v_tx from public.transactions where id = p_id;
  if not found then
    raise exception 'Transaction introuvable';
  end if;
  if v_tx.status = 'cancelled' then
    raise exception 'Transaction déjà annulée';
  end if;

  update public.transactions
     set status = 'cancelled', cancelled_at = now(), cancel_reason = btrim(p_reason)
   where id = p_id;
  if not found then
    raise exception 'Annulation refusée (transaction validée ou droits insuffisants)';
  end if;

  if v_tx.seller_client_id is not null
     and v_tx.status = 'in_progress'
     and not exists (
       select 1 from public.transactions t
       where t.seller_client_id = v_tx.seller_client_id and t.status = 'in_progress' and t.id <> p_id
     ) then
    insert into public.client_comments (client_id, body, author_id)
    select v_tx.seller_client_id, 'Promesse annulée : ' || btrim(p_reason) || '.', auth.uid()
    from public.clients c
    where c.id = v_tx.seller_client_id and c.deal_stage = 'sous_promesse' and c.status <> 'closed';

    -- Trigger : relance = aujourd'hui + délai vendeur (le commentaire ci-dessus suffit)
    perform set_config('kit.phase_action_comment', 'on', true);
    update public.clients set deal_stage = 'mandat'
     where id = v_tx.seller_client_id and deal_stage = 'sous_promesse' and status <> 'closed';
  end if;

  if v_tx.status = 'in_progress' then
    perform public.buyer_fiche_transition(p_id, 'cancel', null, null, p_reason);
  end if;
end;
$$;

-- =====================================================================
-- 5. close_seller_with_promise : identique au 01/11 ; les fiches acquéreur des promesses annulées
--    redeviennent acquéreurs actifs.
-- =====================================================================

create or replace function public.close_seller_with_promise(p_client_id uuid, p_reason text)
returns void
language plpgsql
security invoker
set search_path = pg_catalog, public
as $$
declare
  v_client    public.clients;
  v_cancelled integer;
  v_tx_id     uuid;
begin
  if nullif(btrim(p_reason), '') is null then
    raise exception 'Le motif de clôture est obligatoire';
  end if;
  if p_reason = 'vendu_avec_nous' then
    raise exception 'Une vente avec nous passe par « Vente signée » ou « Vendu par moi »';
  end if;

  select * into v_client from public.clients where id = p_client_id;
  if not found then
    raise exception 'Fiche introuvable';
  end if;
  if v_client.category <> 'seller' or v_client.status = 'closed' then
    raise exception 'Seule une fiche vendeur active peut être clôturée ainsi';
  end if;

  v_cancelled := 0;
  for v_tx_id in
    update public.transactions
       set status = 'cancelled', cancelled_at = now(), cancel_reason = 'Fiche clôturée : ' || btrim(p_reason)
     where seller_client_id = p_client_id and kind = 'sale' and status = 'in_progress'
    returning id
  loop
    v_cancelled := v_cancelled + 1;
    perform public.buyer_fiche_transition(v_tx_id, 'cancel', null, null, 'fiche vendeur clôturée');
  end loop;

  update public.clients set
    status            = 'closed',
    closure_reason    = btrim(p_reason),
    sale_result       = btrim(p_reason),
    sale_completed_at = case when p_reason in ('vendu_autre_agence', 'vendu_seul') then current_date else sale_completed_at end,
    deal_stage        = case when deal_stage = 'sous_promesse' then 'mandat' else deal_stage end,
    next_due_date     = null,
    next_due_note     = null,
    next_due_source   = null,
    next_followup_at  = null,
    closed_at         = now(),
    closed_by         = auth.uid()
  where id = p_client_id;
  if not found then
    raise exception 'Clôture refusée (droits insuffisants ?)';
  end if;

  insert into public.client_comments (client_id, body, author_id) values (
    p_client_id,
    'Client clôturé : ' || btrim(p_reason)
      || case when v_cancelled > 0 then '. Promesse en cours annulée.' else '.' end,
    auth.uid()
  );
end;
$$;

-- =====================================================================
-- 6. save_transaction_with_buyer : identique au 02/11, plus la fiche acquéreur existante
--    (promesse → « Sous promesse », vente → après-vente) ; les fiches acquéreur des promesses
--    remplacées par la vente redeviennent acquéreurs actifs.
-- =====================================================================

create or replace function public.save_transaction_with_buyer(p jsonb, p_buyer jsonb default null)
returns jsonb
language plpgsql
security invoker
set search_path = pg_catalog, public
as $$
declare
  v_tx        uuid;
  v_after     uuid;
  v_old_tx    uuid;
  v_deed      date := nullif(p->>'deed_date', '')::date;
  v_promise   date := nullif(p->>'preliminary_date', '')::date;
  v_seller_id uuid := nullif(p->>'seller_client_id', '')::uuid;
  v_buyer_id  uuid := nullif(p->>'buyer_client_id', '')::uuid;
  v_seller    public.clients;
begin
  if p_buyer is not null and (p->>'kind') is distinct from 'sale' then
    raise exception 'La fiche après-vente ne peut être créée que pour une vente';
  end if;
  if v_buyer_id is not null then
    if v_buyer_id = v_seller_id then
      raise exception 'L''acquéreur ne peut pas être la fiche vendeur';
    end if;
    perform public.assert_client_visible(v_buyer_id);
  end if;

  v_tx := public.save_transaction(p);

  if v_seller_id is not null and (p->>'kind') = 'sale' then
    select * into v_seller from public.clients where id = v_seller_id;
    if found and v_seller.category = 'seller' and v_seller.status <> 'closed' then
      if v_deed is not null then
        for v_old_tx in
          update public.transactions
             set status = 'cancelled', cancelled_at = now(),
                 cancel_reason = 'Remplacée par la vente du ' || to_char(v_deed, 'DD/MM/YYYY')
           where seller_client_id = v_seller_id and kind = 'sale' and status = 'in_progress' and id <> v_tx
          returning id
        loop
          perform public.buyer_fiche_transition(v_old_tx, 'cancel', null, null, 'vente signée avec un autre acquéreur');
        end loop;
        perform public.close_seller_as_sold(v_seller_id, v_deed);
      elsif coalesce(v_seller.deal_stage, 'pre_mandat') <> 'sous_promesse' then
        update public.clients
           set deal_stage = 'sous_promesse', mandat_at = coalesce(mandat_at, now())
         where id = v_seller_id;
      end if;
    end if;
  end if;

  if v_buyer_id is not null and (p->>'kind') = 'sale' then
    -- Fiche existante : pas de nouvelle fiche après-vente
    if v_deed is not null then
      perform public.buyer_fiche_transition(v_tx, 'deed', v_deed, nullif(p_buyer->>'next_due_date', '')::date);
    else
      perform public.buyer_fiche_transition(v_tx, 'promise', v_promise);
    end if;
  elsif p_buyer is not null then
    if v_deed is null then
      if nullif(btrim(p_buyer->>'last_name'), '') is null then
        raise exception 'Le nom de l''acquéreur est obligatoire';
      end if;
      update public.transactions set buyer_draft = p_buyer - 'next_due_date', buyer_client_id = null where id = v_tx;
    else
      v_after := public.create_after_sale_client(
        p_buyer, coalesce(v_seller.owner_id, auth.uid()), v_deed,
        coalesce(public.property_address_label(p->'property'), v_seller.property_address),
        v_seller_id
      );
      update public.transactions
         set buyer_client_id = v_after, buyer_label = null, buyer_draft = null
       where id = v_tx;
    end if;
  end if;

  return jsonb_build_object('transaction_id', v_tx, 'after_client_id', coalesce(v_after, v_buyer_id));
end;
$$;

commit;


-- =====================================================================================
-- Migration 7/17 : 20261104100000_remuneration.sql
-- =====================================================================================
do $notice$ begin raise notice 'Migration 7/17 : 20261104100000_remuneration.sql'; end $notice$;

-- 2026-11-04 : Module Rémunération (commissions, salaires, factures des agents, soldes).
--   A. Réglages par commercial sur profiles (admin uniquement ; lisibles par l'intéressé, son manager, l'admin)
--   B. commission_entries calculées par la base dès qu'une transaction est encaissée (taux figés)
--   C. payments : salaires et paiements de factures ; seule la part imputée diminue le solde
--   D. invoices + bucket privé « invoices »
--   E. Vue compensation_balances (security_invoker)
--   F. Verrouillage des ventes actées (admin uniquement), en RLS et par triggers
-- Rejouable : add column if not exists, create table if not exists, create or replace,
-- drop ... if exists, insert ... on conflict.
begin;

-- =====================================================================
-- A. Réglages de rémunération sur profiles
-- =====================================================================

alter table public.profiles
  add column if not exists compensation_type    text,
  add column if not exists rate_entree          numeric,
  add column if not exists rate_sortie          numeric,
  add column if not exists agent_vat_rate       numeric not null default 20,
  add column if not exists opening_balance      numeric not null default 0,
  add column if not exists opening_balance_date date;

do $$
begin
  if not exists (select 1 from pg_constraint where conname = 'profiles_compensation_check'
                 and conrelid = 'public.profiles'::regclass) then
    alter table public.profiles add constraint profiles_compensation_check check (
      (compensation_type is null or compensation_type in ('salarie', 'agent_micro', 'agent_tva'))
      and (rate_entree is null or (rate_entree >= 0 and rate_entree <= 100))
      and (rate_sortie is null or (rate_sortie >= 0 and rate_sortie <= 100))
      and agent_vat_rate >= 0 and agent_vat_rate <= 100
    );
  end if;
end;
$$;

-- Lecture : les règles SELECT de profiles diffèrent selon les bases (PROD : soi-même + admin ;
-- DEV : aussi l'équipe et le manager). Quelle que soit la règle, les colonnes de rémunération sont
-- retirées du droit SELECT des rôles clients (ce droit s'applique avant les règles RLS) et exposées
-- par public.compensation_settings() (soi-même, son équipe pour un manager, tout pour l'admin).
-- Aucune règle RLS de profiles n'est créée, modifiée ou supposée par cette migration.
-- ATTENTION : une future colonne de profiles devra être ajoutée à ce GRANT (rejouer ce bloc suffit).
do $$
declare
  v_cols text;
  v_role text;
begin
  select string_agg(quote_ident(column_name), ', ' order by ordinal_position) into v_cols
  from information_schema.columns
  where table_schema = 'public' and table_name = 'profiles'
    and column_name not in ('compensation_type', 'rate_entree', 'rate_sortie', 'agent_vat_rate',
                            'opening_balance', 'opening_balance_date');

  foreach v_role in array array['authenticated', 'anon'] loop
    if has_table_privilege(v_role, 'public.profiles', 'select')
       or has_any_column_privilege(v_role, 'public.profiles', 'select') then
      execute format('revoke select on public.profiles from %I', v_role);
      execute format('grant select (%s) on public.profiles to %I', v_cols, v_role);
    end if;
  end loop;
end;
$$;

-- protect_profile_fields : + réglages de rémunération réservés à l'admin
create or replace function public.protect_profile_fields()
returns trigger
language plpgsql
set search_path = pg_catalog, public
as $$
begin
  -- Opérations serveur (service_role, création de compte, postgres) : pas de restriction
  if current_user not in ('authenticated', 'anon') then
    return new;
  end if;

  if tg_op = 'INSERT' then
    if not public.is_admin(auth.uid()) then
      new.role := 'user';
      new.team_id := null;
      new.is_active := true;
      new.compensation_type := null;
      new.rate_entree := null;
      new.rate_sortie := null;
      new.agent_vat_rate := 20;
      new.opening_balance := 0;
      new.opening_balance_date := null;
    end if;
    return new;
  end if;

  -- UPDATE
  if new.id is distinct from old.id or new.email is distinct from old.email then
    raise exception 'Modification de l''identifiant ou de l''email interdite';
  end if;

  if new.role is distinct from old.role
     or new.is_active is distinct from old.is_active
     or new.team_id is distinct from old.team_id then

    if not public.is_admin(auth.uid()) then
      raise exception 'Seul un administrateur peut modifier le rôle, le statut ou l''équipe';
    end if;

    if old.id = auth.uid()
       and (new.role is distinct from old.role or new.is_active is distinct from old.is_active) then
      raise exception 'Un administrateur ne peut pas modifier son propre rôle ou statut';
    end if;
  end if;

  if (new.compensation_type is distinct from old.compensation_type
      or new.rate_entree is distinct from old.rate_entree
      or new.rate_sortie is distinct from old.rate_sortie
      or new.agent_vat_rate is distinct from old.agent_vat_rate
      or new.opening_balance is distinct from old.opening_balance
      or new.opening_balance_date is distinct from old.opening_balance_date)
     and not public.is_admin(auth.uid()) then
    raise exception 'Seul un administrateur peut modifier les réglages de rémunération';
  end if;

  return new;
end;
$$;

drop trigger if exists protect_profile_fields on public.profiles;
create trigger protect_profile_fields
  before insert or update on public.profiles
  for each row execute function public.protect_profile_fields();

-- Rémunération d'un utilisateur visible : soi-même, son équipe (manager), tout (admin)
create or replace function public.can_read_compensation(p_user uuid)
returns boolean
language sql
stable
security definer
set search_path = pg_catalog, public
as $$
  select p_user is not null and auth.uid() is not null and (
    p_user = auth.uid()
    or public.is_admin(auth.uid())
    or public.is_manager_of(auth.uid(), p_user)
  )
$$;

revoke all on function public.can_read_compensation(uuid) from public, anon;
grant execute on function public.can_read_compensation(uuid) to authenticated;

-- Renvoie aussi nom, email et statut : en PROD, un manager ne lit pas les profils de son équipe.
-- Type de retour élargi : suppression préalable (la vue compensation_balances en dépend).
drop view if exists public.compensation_balances;
drop function if exists public.compensation_settings();

create function public.compensation_settings()
returns table (
  user_id uuid, compensation_type text, rate_entree numeric, rate_sortie numeric,
  agent_vat_rate numeric, opening_balance numeric, opening_balance_date date,
  email text, first_name text, last_name text, is_active boolean
)
language sql
stable
security definer
set search_path = pg_catalog, public
as $$
  select p.id, p.compensation_type, p.rate_entree, p.rate_sortie,
         p.agent_vat_rate, p.opening_balance, p.opening_balance_date,
         p.email::text, p.first_name::text, p.last_name::text, coalesce(p.is_active, true)
  from public.profiles p
  where public.can_read_compensation(p.id)
$$;

revoke all on function public.compensation_settings() from public, anon;
grant execute on function public.compensation_settings() to authenticated;

-- Type de rémunération d'un utilisateur (politiques RLS : la colonne n'est pas lisible directement)
create or replace function public.compensation_type_of(p_user uuid)
returns text
language sql
stable
security definer
set search_path = pg_catalog, public
as $$
  select p.compensation_type from public.profiles p where p.id = p_user
$$;

revoke all on function public.compensation_type_of(uuid) from public, anon;
grant execute on function public.compensation_type_of(uuid) to authenticated;

-- =====================================================================
-- B. Commissions
-- =====================================================================

alter table public.transaction_participants add column if not exists rate_override numeric;

do $$
begin
  if not exists (select 1 from pg_constraint where conname = 'transaction_participants_rate_override_check'
                 and conrelid = 'public.transaction_participants'::regclass) then
    alter table public.transaction_participants add constraint transaction_participants_rate_override_check
      check (rate_override is null or (rate_override >= 0 and rate_override <= 100));
  end if;
end;
$$;

-- Taux exceptionnel : admin uniquement (opérations serveur et fonctions SECURITY DEFINER non concernées)
create or replace function public.protect_participant_rate()
returns trigger
language plpgsql
set search_path = pg_catalog, public
as $$
begin
  if current_user not in ('authenticated', 'anon') or public.is_admin(auth.uid()) then
    return new;
  end if;
  if tg_op = 'INSERT' then
    new.rate_override := null;
  elsif new.rate_override is distinct from old.rate_override then
    raise exception 'Seul un administrateur peut fixer un taux exceptionnel';
  end if;
  return new;
end;
$$;

drop trigger if exists protect_participant_rate on public.transaction_participants;
create trigger protect_participant_rate
  before insert or update on public.transaction_participants
  for each row execute function public.protect_participant_rate();

create table if not exists public.commission_entries (
  id                uuid primary key default gen_random_uuid(),
  user_id           uuid not null references public.profiles(id) on delete restrict,
  transaction_id    uuid not null references public.transactions(id) on delete cascade,
  participant_id    uuid not null unique references public.transaction_participants(id) on delete cascade,
  side              text not null check (side in ('entree', 'sortie')),
  base_ht           numeric not null,   -- base nette HT × share_pct / 100
  rate              numeric not null check (rate >= 0 and rate <= 100),   -- figé
  amount_ht         numeric not null,
  vat_rate          numeric not null default 0,   -- 0 pour micro et salarié
  amount_due        numeric not null,   -- HT + TVA (agent_tva) ; sinon HT (salaire brut pour un salarié)
  compensation_type text not null check (compensation_type in ('salarie', 'agent_micro', 'agent_tva')),   -- figé
  earned_at         date not null,      -- date de l'acte (ou du bail)
  created_at        timestamptz not null default now(),
  updated_at        timestamptz not null default now()
);

create index if not exists commission_entries_user_idx on public.commission_entries (user_id, earned_at);
create index if not exists commission_entries_tx_idx on public.commission_entries (transaction_id);

alter table public.commission_entries enable row level security;

drop policy if exists "commission entries read" on public.commission_entries;
create policy "commission entries read" on public.commission_entries
  for select to authenticated
  using (public.can_read_compensation(user_id));
-- Aucune politique d'écriture : seules les fonctions de la base écrivent dans cette table.

-- Recalcul des commissions d'une transaction (fonction interne).
--   Transaction non encaissée (promesse, annulée) → aucune ligne.
--   Encaissée → une ligne par participant, si son type et son taux sont connus et que la date de
--   l'acte n'est pas antérieure à sa date d'ouverture.
--   Taux, type et TVA sont figés à la création de la ligne ; les montants suivent les honoraires,
--   déductions et parts. p_reprice : reprendre les taux actuels (recalcul explicite par l'admin),
--   pour tous les participants ou seulement p_only_participant / p_only_user.
--   Un taux exceptionnel (rate_override) l'emporte toujours.
create or replace function public.refresh_commissions(
  p_tx uuid, p_reprice boolean default false, p_only_participant uuid default null, p_only_user uuid default null
)
returns void
language plpgsql
security definer
set search_path = pg_catalog, public
as $$
declare
  v_tx     public.transactions;
  v_net    numeric;
  v_earned date;
  r        record;
  v_old    public.commission_entries;
  v_has    boolean;
  v_rate   numeric;
  v_type   text;
  v_vat    numeric;
  v_base   numeric;
  v_ht     numeric;
begin
  select * into v_tx from public.transactions where id = p_tx;
  if not found or v_tx.status not in ('cashed', 'signed') then
    delete from public.commission_entries where transaction_id = p_tx;
    return;
  end if;

  v_earned := coalesce(v_tx.deed_date, v_tx.fees_received_at, v_tx.created_at::date);
  v_net := coalesce(v_tx.fees_ht, 0)
    - coalesce((select sum(d.amount_ht) from public.transaction_deductions d where d.transaction_id = p_tx), 0);

  for r in
    select tp.id, tp.user_id, tp.side, tp.share_pct, tp.rate_override,
           pr.compensation_type, pr.rate_entree, pr.rate_sortie, pr.agent_vat_rate, pr.opening_balance_date
    from public.transaction_participants tp
    join public.profiles pr on pr.id = tp.user_id
    where tp.transaction_id = p_tx
  loop
    if r.opening_balance_date is not null and v_earned < r.opening_balance_date then
      delete from public.commission_entries where participant_id = r.id;
      continue;
    end if;

    select * into v_old from public.commission_entries where participant_id = r.id;
    v_has := found;

    if v_has and not (
      p_reprice
      and (p_only_participant is null or p_only_participant = r.id)
      and (p_only_user is null or p_only_user = r.user_id)
    ) then
      v_type := v_old.compensation_type;
      v_rate := coalesce(r.rate_override, v_old.rate);
      v_vat  := v_old.vat_rate;
    else
      v_type := r.compensation_type;
      v_rate := coalesce(r.rate_override, case r.side when 'entree' then r.rate_entree else r.rate_sortie end);
      v_vat  := case when r.compensation_type = 'agent_tva' then coalesce(r.agent_vat_rate, 20) else 0 end;
    end if;

    if v_type is null or v_rate is null then
      delete from public.commission_entries where participant_id = r.id;
      continue;
    end if;

    v_base := round(v_net * r.share_pct / 100, 2);
    v_ht   := round(v_base * v_rate / 100, 2);

    insert into public.commission_entries (
      user_id, transaction_id, participant_id, side, base_ht, rate, amount_ht, vat_rate, amount_due,
      compensation_type, earned_at
    ) values (
      r.user_id, p_tx, r.id, r.side, v_base, v_rate, v_ht, v_vat, round(v_ht * (1 + v_vat / 100), 2),
      v_type, v_earned
    )
    on conflict (participant_id) do update set
      user_id           = excluded.user_id,
      side              = excluded.side,
      base_ht           = excluded.base_ht,
      rate              = excluded.rate,
      amount_ht         = excluded.amount_ht,
      vat_rate          = excluded.vat_rate,
      amount_due        = excluded.amount_due,
      compensation_type = excluded.compensation_type,
      earned_at         = excluded.earned_at,
      updated_at        = now();
  end loop;
end;
$$;

revoke all on function public.refresh_commissions(uuid, boolean, uuid, uuid) from public, anon, authenticated;

-- Triggers : toute écriture sur une transaction, ses participants ou ses déductions recalcule ses
-- commissions (taux figés). Chaque écriture recalcule tout : la dernière voit l'état final.
create or replace function public.on_transaction_commissions()
returns trigger
language plpgsql
security definer
set search_path = pg_catalog, public
as $$
begin
  if tg_table_name = 'transactions' then
    perform public.refresh_commissions(new.id);
  else
    perform public.refresh_commissions(coalesce(new.transaction_id, old.transaction_id));
  end if;
  return null;
end;
$$;

drop trigger if exists on_transaction_commissions on public.transactions;
create trigger on_transaction_commissions
  after insert or update on public.transactions
  for each row execute function public.on_transaction_commissions();

drop trigger if exists on_participant_commissions on public.transaction_participants;
create trigger on_participant_commissions
  after insert or update or delete on public.transaction_participants
  for each row execute function public.on_transaction_commissions();

drop trigger if exists on_deduction_commissions on public.transaction_deductions;
create trigger on_deduction_commissions
  after insert or update or delete on public.transaction_deductions
  for each row execute function public.on_transaction_commissions();

-- Admin : recalcul explicite d'une transaction aux taux actuels des commerciaux
create or replace function public.recalculate_transaction_commissions(p_tx uuid)
returns void
language plpgsql
security definer
set search_path = pg_catalog, public
as $$
begin
  if not public.is_admin(auth.uid()) then
    raise exception 'Réservé aux administrateurs';
  end if;
  perform public.refresh_commissions(p_tx, true);
end;
$$;

revoke all on function public.recalculate_transaction_commissions(uuid) from public, anon;
grant execute on function public.recalculate_transaction_commissions(uuid) to authenticated;

-- Admin : taux exceptionnel d'un participant (null = taux du profil), appliqué immédiatement
create or replace function public.set_participant_rate(p_participant_id uuid, p_rate numeric)
returns void
language plpgsql
security definer
set search_path = pg_catalog, public
as $$
declare
  v_tx uuid;
begin
  if not public.is_admin(auth.uid()) then
    raise exception 'Réservé aux administrateurs';
  end if;
  update public.transaction_participants set rate_override = p_rate
   where id = p_participant_id
  returning transaction_id into v_tx;
  if v_tx is null then
    raise exception 'Participant introuvable';
  end if;
  perform public.refresh_commissions(v_tx, true, p_participant_id);
end;
$$;

revoke all on function public.set_participant_rate(uuid, numeric) from public, anon;
grant execute on function public.set_participant_rate(uuid, numeric) to authenticated;

-- Admin : réglages d'un commercial. Les commissions manquantes sont générées aux nouveaux taux,
-- celles antérieures à la date d'ouverture retirées ; les commissions existantes gardent leur taux
-- sauf si p_reprice (recalcul explicite).
create or replace function public.save_compensation_settings(
  p_user_id uuid,
  p_compensation_type text,
  p_rate_entree numeric,
  p_rate_sortie numeric,
  p_agent_vat_rate numeric,
  p_opening_balance numeric,
  p_opening_balance_date date,
  p_reprice boolean default false
)
returns void
language plpgsql
security definer
set search_path = pg_catalog, public
as $$
declare
  v_tx uuid;
begin
  if not public.is_admin(auth.uid()) then
    raise exception 'Réservé aux administrateurs';
  end if;

  update public.profiles set
    compensation_type    = nullif(p_compensation_type, ''),
    rate_entree          = p_rate_entree,
    rate_sortie          = p_rate_sortie,
    agent_vat_rate       = coalesce(p_agent_vat_rate, 20),
    opening_balance      = coalesce(p_opening_balance, 0),
    opening_balance_date = p_opening_balance_date
  where id = p_user_id;
  if not found then
    raise exception 'Utilisateur introuvable';
  end if;

  for v_tx in
    select distinct tp.transaction_id
    from public.transaction_participants tp
    join public.transactions t on t.id = tp.transaction_id
    where tp.user_id = p_user_id and t.status in ('cashed', 'signed')
  loop
    perform public.refresh_commissions(v_tx, p_reprice, null, p_user_id);
  end loop;
end;
$$;

revoke all on function public.save_compensation_settings(uuid, text, numeric, numeric, numeric, numeric, date, boolean)
  from public, anon;
grant execute on function public.save_compensation_settings(uuid, text, numeric, numeric, numeric, numeric, date, boolean)
  to authenticated;

-- =====================================================================
-- D. Factures des agents (avant payments, qui y fait référence)
-- =====================================================================

create table if not exists public.invoices (
  id          uuid primary key default gen_random_uuid(),
  user_id     uuid not null references public.profiles(id) on delete restrict,
  number      text not null check (btrim(number) <> ''),
  issued_at   date not null,
  amount_ht   numeric not null check (amount_ht >= 0),
  vat_rate    numeric not null default 0 check (vat_rate >= 0 and vat_rate <= 100),
  amount_ttc  numeric generated always as (round(amount_ht * (1 + vat_rate / 100), 2)) stored,
  file_path   text,
  note        text,
  created_by  uuid default auth.uid() references public.profiles(id) on delete set null,
  created_at  timestamptz not null default now()
);

create index if not exists invoices_user_idx on public.invoices (user_id, issued_at);

alter table public.invoices enable row level security;

drop policy if exists "invoices read" on public.invoices;
create policy "invoices read" on public.invoices
  for select to authenticated
  using (public.can_read_compensation(user_id));

-- Un agent dépose ses propres factures ; l'admin pour tout le monde
drop policy if exists "invoices insert" on public.invoices;
create policy "invoices insert" on public.invoices
  for insert to authenticated
  with check (
    public.is_admin(auth.uid())
    or (user_id = auth.uid() and public.compensation_type_of(auth.uid()) in ('agent_micro', 'agent_tva'))
  );

drop policy if exists "invoices update" on public.invoices;
create policy "invoices update" on public.invoices
  for update to authenticated
  using (public.is_admin(auth.uid()))
  with check (public.is_admin(auth.uid()));

-- =====================================================================
-- C. Salaires et paiements
-- =====================================================================

create table if not exists public.payments (
  id             uuid primary key default gen_random_uuid(),
  user_id        uuid not null references public.profiles(id) on delete restrict,
  kind           text not null check (kind in ('salary', 'invoice_payment')),
  paid_at        date not null,
  period_month   date,   -- salaire : premier jour du mois
  amount         numeric not null check (amount >= 0),   -- brut total (salaire) ou montant viré
  fixed_part     numeric not null default 0 check (fixed_part >= 0),
  bonus_part     numeric not null default 0 check (bonus_part >= 0),
  imputed_amount numeric generated always as (amount - fixed_part - bonus_part) stored,
  invoice_id     uuid references public.invoices(id) on delete restrict,
  note           text,
  created_by     uuid default auth.uid() references public.profiles(id) on delete set null,
  created_at     timestamptz not null default now(),
  constraint payments_parts_check check (fixed_part + bonus_part <= amount),
  constraint payments_salary_check check (
    (kind = 'salary' and period_month is not null and invoice_id is null)
    or (kind = 'invoice_payment' and fixed_part = 0 and bonus_part = 0)
  )
);

create index if not exists payments_user_idx on public.payments (user_id, paid_at);
create index if not exists payments_invoice_idx on public.payments (invoice_id);

-- Mois du salaire ramené au 1er ; facture payée = facture du même commercial
create or replace function public.check_payment()
returns trigger
language plpgsql
security definer
set search_path = pg_catalog, public
as $$
begin
  if new.period_month is not null then
    new.period_month := date_trunc('month', new.period_month)::date;
  end if;
  if new.invoice_id is not null
     and not exists (select 1 from public.invoices i where i.id = new.invoice_id and i.user_id = new.user_id) then
    raise exception 'La facture ne correspond pas à ce commercial';
  end if;
  return new;
end;
$$;

drop trigger if exists check_payment on public.payments;
create trigger check_payment
  before insert or update on public.payments
  for each row execute function public.check_payment();

alter table public.payments enable row level security;

drop policy if exists "payments read" on public.payments;
create policy "payments read" on public.payments
  for select to authenticated
  using (public.can_read_compensation(user_id));

drop policy if exists "payments admin write" on public.payments;
create policy "payments admin write" on public.payments
  for all to authenticated
  using (public.is_admin(auth.uid()))
  with check (public.is_admin(auth.uid()));

-- Facture supprimable par l'admin, ou par son agent tant qu'aucun paiement n'y est rattaché
drop policy if exists "invoices delete" on public.invoices;
create policy "invoices delete" on public.invoices
  for delete to authenticated
  using (
    public.is_admin(auth.uid())
    or (user_id = auth.uid() and not exists (select 1 from public.payments p where p.invoice_id = invoices.id))
  );

-- =====================================================================
-- D bis. Stockage des factures : bucket privé « invoices », chemin {user_id}/{fichier}
-- =====================================================================

insert into storage.buckets (id, name, public, file_size_limit, allowed_mime_types)
values (
  'invoices', 'invoices', false, 10485760,
  array['application/pdf', 'image/png', 'image/jpeg', 'image/webp', 'image/heic']
)
on conflict (id) do update set
  public             = false,
  file_size_limit    = excluded.file_size_limit,
  allowed_mime_types = excluded.allowed_mime_types;

-- Dossier {user_id} lisible par l'intéressé, son manager et l'admin
create or replace function public.can_read_invoice_folder(p_folder text)
returns boolean
language sql
stable
security definer
set search_path = pg_catalog, public
as $$
  select auth.uid() is not null and (
    p_folder = auth.uid()::text
    or public.is_admin(auth.uid())
    or exists (
      select 1 from public.manager_assignments ma
      where ma.manager_id = auth.uid() and ma.user_id::text = p_folder
    )
  )
$$;

revoke all on function public.can_read_invoice_folder(text) from public, anon;
grant execute on function public.can_read_invoice_folder(text) to authenticated;

drop policy if exists "invoices files read" on storage.objects;
create policy "invoices files read" on storage.objects
  for select to authenticated
  using (bucket_id = 'invoices' and public.can_read_invoice_folder((storage.foldername(name))[1]));

drop policy if exists "invoices files insert" on storage.objects;
create policy "invoices files insert" on storage.objects
  for insert to authenticated
  with check (
    bucket_id = 'invoices'
    and ((storage.foldername(name))[1] = auth.uid()::text or public.is_admin(auth.uid()))
  );

-- Suppression : admin, ou l'agent dans son dossier (fichier d'un dépôt qui n'a pas abouti)
drop policy if exists "invoices files delete" on storage.objects;
create policy "invoices files delete" on storage.objects
  for delete to authenticated
  using (
    bucket_id = 'invoices'
    and ((storage.foldername(name))[1] = auth.uid()::text or public.is_admin(auth.uid()))
  );

-- =====================================================================
-- E. Solde par commercial : ouverture + commissions dues − parts imputées (depuis l'ouverture)
-- =====================================================================

create view public.compensation_balances
with (security_invoker = true) as
select
  s.user_id,
  s.compensation_type,
  s.opening_balance,
  s.opening_balance_date,
  coalesce(c.total, 0) as commissions_due,
  coalesce(p.total, 0) as imputed_paid,
  round(coalesce(s.opening_balance, 0) + coalesce(c.total, 0) - coalesce(p.total, 0), 2) as balance
from public.compensation_settings() s
left join lateral (
  select sum(e.amount_due) as total from public.commission_entries e where e.user_id = s.user_id
) c on true
left join lateral (
  select sum(pm.imputed_amount) as total from public.payments pm
  where pm.user_id = s.user_id
    and (s.opening_balance_date is null or pm.paid_at >= s.opening_balance_date)
) p on true;

grant select on public.compensation_balances to authenticated;
grant select on public.commission_entries, public.payments, public.invoices to authenticated;
grant insert, update, delete on public.payments, public.invoices to authenticated;

-- =====================================================================
-- F. Verrouillage des ventes actées : une transaction cashed (ou « signed », reprise historique)
--    n'est modifiable que par un admin, validée ou non : transaction, participants, déductions
--    (et, par can_edit_property, son bien). Une promesse (in_progress) reste modifiable par le
--    créateur et les participants tant qu'elle n'est pas validée. « Acte signé » et
--    « Promesse annulée » restent possibles sur une promesse.
--    Deux niveaux : règles RLS (via can_edit_transaction) et triggers, qui s'appliquent aussi
--    aux fonctions SECURITY DEFINER exécutées pour un non-admin (auth.uid() renseigné).
-- =====================================================================

-- Transactions passées à l'acte pendant l'opération en cours (acte signé, saisie d'une vente déjà
-- actée) : leurs participants, déductions et fiches liées restent modifiables jusqu'à la fin de
-- cette opération. Liste locale à la transaction SQL, alimentée uniquement par le trigger
-- protect_acted_transaction (set_config n'est pas exposé par l'API).
create or replace function public.transaction_acted_now(p_tx uuid)
returns boolean
language sql
stable
set search_path = pg_catalog, public
as $$
  select p_tx is not null and p_tx::text = any (
    string_to_array(coalesce(current_setting('kit.tx_acted_now', true), ''), ',')
  )
$$;

-- Statut verrouillé pour un non-admin
create or replace function public.transaction_status_locked(p_status text, p_tx uuid)
returns boolean
language sql
stable
set search_path = pg_catalog, public
as $$
  select coalesce(p_status in ('cashed', 'signed'), false) and not public.transaction_acted_now(p_tx)
$$;

create or replace function public.transaction_locked(p_tx uuid)
returns boolean
language sql
stable
security definer
set search_path = pg_catalog, public
as $$
  select exists (
    select 1 from public.transactions t
    where t.id = p_tx and public.transaction_status_locked(t.status, t.id)
  )
$$;

revoke all on function public.transaction_acted_now(uuid) from public, anon;
revoke all on function public.transaction_status_locked(text, uuid) from public, anon;
revoke all on function public.transaction_locked(uuid) from public, anon;
grant execute on function public.transaction_acted_now(uuid) to authenticated;
grant execute on function public.transaction_status_locked(text, uuid) to authenticated;
grant execute on function public.transaction_locked(uuid) to authenticated;

-- Admin toujours ; créateur ou participant tant que la transaction n'est ni validée ni actée
create or replace function public.can_edit_transaction(p_tx uuid)
returns boolean
language sql
stable
security definer
set search_path = pg_catalog, public
as $$
  select public.is_admin(auth.uid()) or exists (
    select 1 from public.transactions t
    where t.id = p_tx
      and t.validated_at is null
      and not public.transaction_status_locked(t.status, t.id)
      and (t.created_by = auth.uid() or public.transaction_has_participant(t.id, auth.uid(), false))
  )
$$;

-- RLS transactions (participants et déductions passent par can_edit_transaction)
drop policy if exists "transactions update" on public.transactions;
create policy "transactions update" on public.transactions
  for update to authenticated
  using (
    public.is_admin(auth.uid())
    or (validated_at is null
        and not public.transaction_status_locked(status, id)
        and (created_by = auth.uid() or public.transaction_has_participant(id, auth.uid(), false)))
  )
  with check (
    public.is_admin(auth.uid())
    or (validated_at is null
        and (status not in ('cashed', 'signed') or public.transaction_acted_now(id))
        and (created_by = auth.uid() or public.transaction_has_participant(id, auth.uid(), false)))
  );

drop policy if exists "transactions delete" on public.transactions;
create policy "transactions delete" on public.transactions
  for delete to authenticated
  using (
    public.is_admin(auth.uid())
    or (created_by = auth.uid() and validated_at is null and status not in ('cashed', 'signed'))
  );

-- Trigger transactions : mémorise le passage à l'acte, refuse toute autre écriture non-admin sur
-- une vente actée. Seule exception : la mise à null de seller_client_id / buyer_client_id par la
-- suppression d'une fiche client (clé étrangère on delete set null).
create or replace function public.protect_acted_transaction()
returns trigger
language plpgsql
set search_path = pg_catalog, public
as $$
declare
  v_skip text[] := array['updated_at', 'fees_ht', 'seller_client_id', 'buyer_client_id'];
begin
  if tg_op <> 'DELETE' and new.status in ('cashed', 'signed')
     and (tg_op = 'INSERT' or old.status not in ('cashed', 'signed')) then
    perform set_config(
      'kit.tx_acted_now',
      concat_ws(',', nullif(current_setting('kit.tx_acted_now', true), ''), new.id::text),
      true
    );
  end if;

  if tg_op = 'INSERT' or auth.uid() is null or public.is_admin(auth.uid())
     or not public.transaction_status_locked(old.status, old.id) then
    if tg_op = 'DELETE' then
      return old;
    end if;
    return new;
  end if;

  if tg_op = 'UPDATE'
     and (to_jsonb(new) - v_skip) = (to_jsonb(old) - v_skip)
     and (new.seller_client_id is null or new.seller_client_id = old.seller_client_id)
     and (new.buyer_client_id is null or new.buyer_client_id = old.buyer_client_id) then
    return new;
  end if;

  raise exception 'Vente actée : modification réservée à l''administrateur';
end;
$$;

drop trigger if exists protect_acted_transaction on public.transactions;
create trigger protect_acted_transaction
  before insert or update or delete on public.transactions
  for each row execute function public.protect_acted_transaction();

-- Trigger participants et déductions : aucune écriture non-admin sur une vente actée
create or replace function public.protect_acted_transaction_children()
returns trigger
language plpgsql
set search_path = pg_catalog, public
as $$
begin
  if auth.uid() is not null and not public.is_admin(auth.uid())
     and ((tg_op <> 'INSERT' and public.transaction_locked(old.transaction_id))
          or (tg_op <> 'DELETE' and public.transaction_locked(new.transaction_id))) then
    raise exception 'Vente actée : modification réservée à l''administrateur';
  end if;
  if tg_op = 'DELETE' then
    return old;
  end if;
  return new;
end;
$$;

drop trigger if exists protect_acted_participants on public.transaction_participants;
create trigger protect_acted_participants
  before insert or update or delete on public.transaction_participants
  for each row execute function public.protect_acted_transaction_children();

drop trigger if exists protect_acted_deductions on public.transaction_deductions;
create trigger protect_acted_deductions
  before insert or update or delete on public.transaction_deductions
  for each row execute function public.protect_acted_transaction_children();

-- save_transaction : identique au 31/10, plus le message explicite sur une vente actée
-- (save_transaction_with_buyer l'appelle avant toute autre écriture)
create or replace function public.save_transaction(p jsonb)
returns uuid
language plpgsql
security invoker
set search_path = pg_catalog, public
as $$
declare
  v_id      uuid := nullif(p->>'id', '')::uuid;
  v_prop    jsonb := coalesce(p->'property', '{}'::jsonb);
  v_prop_id uuid := nullif(v_prop->>'id', '')::uuid;
  v_kind    text := p->>'kind';
  v_status  text := coalesce(nullif(p->>'status', ''), 'in_progress');
  v_sync    boolean := jsonb_typeof(p->'participants') = 'array';
  v_shares  numeric;
begin
  if v_kind not in ('sale', 'rental') then
    raise exception 'Type de transaction invalide';
  end if;

  if v_status = 'cancelled' then
    raise exception 'Utiliser l''action « Annuler » pour annuler une transaction';
  end if;

  if (v_id is null or v_sync) and (not v_sync or jsonb_array_length(p->'participants') = 0) then
    raise exception 'Au moins un participant est requis';
  end if;

  if v_id is not null and not public.is_admin(auth.uid()) and public.transaction_locked(v_id) then
    raise exception 'Vente actée : modification réservée à l''administrateur';
  end if;

  if v_id is not null and not public.can_edit_transaction(v_id) then
    raise exception 'Transaction validée ou non modifiable : modification réservée aux administrateurs';
  end if;

  -- Bien
  if v_prop_id is null then
    insert into public.properties (address, postal_code, city, property_type, surface)
    values (
      nullif(btrim(v_prop->>'address'), ''),
      nullif(btrim(v_prop->>'postal_code'), ''),
      nullif(btrim(v_prop->>'city'), ''),
      nullif(v_prop->>'property_type', ''),
      nullif(v_prop->>'surface', '')::numeric
    )
    returning id into v_prop_id;
  else
    update public.properties set
      address       = nullif(btrim(v_prop->>'address'), ''),
      postal_code   = nullif(btrim(v_prop->>'postal_code'), ''),
      city          = nullif(btrim(v_prop->>'city'), ''),
      property_type = nullif(v_prop->>'property_type', ''),
      surface       = nullif(v_prop->>'surface', '')::numeric
    where id = v_prop_id;
    if not found then
      raise exception 'Bien introuvable ou non modifiable';
    end if;
  end if;

  -- Transaction
  if v_id is null then
    insert into public.transactions (
      kind, property_id, seller_client_id, seller_label, buyer_client_id, buyer_label,
      price, fees_ttc, vat_rate, status, preliminary_date, deed_date, move_in_date,
      fees_received_at, notes
    ) values (
      v_kind, v_prop_id,
      nullif(p->>'seller_client_id', '')::uuid, nullif(btrim(p->>'seller_label'), ''),
      nullif(p->>'buyer_client_id', '')::uuid, nullif(btrim(p->>'buyer_label'), ''),
      nullif(p->>'price', '')::numeric,
      nullif(p->>'fees_ttc', '')::numeric,
      coalesce(nullif(p->>'vat_rate', '')::numeric, 20),
      v_status,
      case when v_kind = 'sale' then nullif(p->>'preliminary_date', '')::date end,
      nullif(p->>'deed_date', '')::date,
      case when v_kind = 'rental' then nullif(p->>'move_in_date', '')::date end,
      nullif(p->>'fees_received_at', '')::date,
      nullif(btrim(p->>'notes'), '')
    )
    returning id into v_id;
  else
    update public.transactions set
      kind             = v_kind,
      property_id      = v_prop_id,
      seller_client_id = nullif(p->>'seller_client_id', '')::uuid,
      seller_label     = nullif(btrim(p->>'seller_label'), ''),
      buyer_client_id  = nullif(p->>'buyer_client_id', '')::uuid,
      buyer_label      = nullif(btrim(p->>'buyer_label'), ''),
      price            = nullif(p->>'price', '')::numeric,
      fees_ttc         = nullif(p->>'fees_ttc', '')::numeric,
      vat_rate         = coalesce(nullif(p->>'vat_rate', '')::numeric, 20),
      status           = v_status,
      preliminary_date = case when v_kind = 'sale' then nullif(p->>'preliminary_date', '')::date end,
      deed_date        = nullif(p->>'deed_date', '')::date,
      move_in_date     = case when v_kind = 'rental' then nullif(p->>'move_in_date', '')::date end,
      fees_received_at = nullif(p->>'fees_received_at', '')::date,
      notes            = nullif(btrim(p->>'notes'), '')
    where id = v_id and status <> 'cancelled';
    if not found then
      raise exception 'Transaction introuvable, annulée ou non modifiable';
    end if;
  end if;

  -- Participants : ajouts et mises à jour d'abord, suppressions en dernier
  if v_sync then
    insert into public.transaction_participants (transaction_id, user_id, side, share_pct)
    select v_id, (e->>'user_id')::uuid, e->>'side', (e->>'share_pct')::numeric
    from jsonb_array_elements(p->'participants') e
    on conflict (transaction_id, user_id, side) do update set share_pct = excluded.share_pct;

    delete from public.transaction_participants tp
    where tp.transaction_id = v_id
      and not exists (
        select 1 from jsonb_array_elements(p->'participants') e
        where (e->>'user_id')::uuid = tp.user_id and e->>'side' = tp.side
      );
  end if;

  v_shares := public.transaction_shares_total(v_id);
  if v_shares <> 100 then
    raise exception 'La somme des parts des participants doit faire 100 %% (actuellement % %%)', v_shares;
  end if;

  -- Déductions (si fournies) : nouvelles lignes insérées, lignes absentes supprimées
  if jsonb_typeof(p->'deductions') = 'array' then
    insert into public.transaction_deductions (transaction_id, label, beneficiary, amount_ht, reason)
    select v_id, btrim(e->>'label'), nullif(btrim(e->>'beneficiary'), ''),
           (e->>'amount_ht')::numeric, btrim(e->>'reason')
    from jsonb_array_elements(p->'deductions') e
    where nullif(e->>'id', '') is null;

    delete from public.transaction_deductions d
    where d.transaction_id = v_id
      and d.created_at < now()
      and not exists (
        select 1 from jsonb_array_elements(p->'deductions') e
        where nullif(e->>'id', '')::uuid = d.id
      );
  end if;

  return v_id;
end;
$$;

revoke all on function public.save_transaction(jsonb) from public, anon;
grant execute on function public.save_transaction(jsonb) to authenticated;

-- cancel_transaction : identique au 03/11, plus le message explicite. « Promesse annulée » reste
-- possible ; l'annulation d'une vente actée est réservée à l'admin.
create or replace function public.cancel_transaction(p_id uuid, p_reason text)
returns void
language plpgsql
security invoker
set search_path = pg_catalog, public
as $$
declare
  v_tx public.transactions;
begin
  if nullif(btrim(p_reason), '') is null then
    raise exception 'Le motif d''annulation est obligatoire';
  end if;

  select * into v_tx from public.transactions where id = p_id;
  if not found then
    raise exception 'Transaction introuvable';
  end if;
  if p_id is not null and not public.is_admin(auth.uid()) and public.transaction_locked(p_id) then
    raise exception 'Vente actée : modification réservée à l''administrateur';
  end if;

  if v_tx.status = 'cancelled' then
    raise exception 'Transaction déjà annulée';
  end if;

  update public.transactions
     set status = 'cancelled', cancelled_at = now(), cancel_reason = btrim(p_reason)
   where id = p_id;
  if not found then
    raise exception 'Annulation refusée (transaction validée ou droits insuffisants)';
  end if;

  if v_tx.seller_client_id is not null
     and v_tx.status = 'in_progress'
     and not exists (
       select 1 from public.transactions t
       where t.seller_client_id = v_tx.seller_client_id and t.status = 'in_progress' and t.id <> p_id
     ) then
    insert into public.client_comments (client_id, body, author_id)
    select v_tx.seller_client_id, 'Promesse annulée : ' || btrim(p_reason) || '.', auth.uid()
    from public.clients c
    where c.id = v_tx.seller_client_id and c.deal_stage = 'sous_promesse' and c.status <> 'closed';

    -- Trigger : relance = aujourd'hui + délai vendeur (le commentaire ci-dessus suffit)
    perform set_config('kit.phase_action_comment', 'on', true);
    update public.clients set deal_stage = 'mandat'
     where id = v_tx.seller_client_id and deal_stage = 'sous_promesse' and status <> 'closed';
  end if;

  if v_tx.status = 'in_progress' then
    perform public.buyer_fiche_transition(p_id, 'cancel', null, null, p_reason);
  end if;
end;
$$;

revoke all on function public.cancel_transaction(uuid, text) from public, anon;
grant execute on function public.cancel_transaction(uuid, text) to authenticated;

-- Autres fonctions SECURITY DEFINER qui écrivent sur ces tables : set_participant_rate,
-- recalculate_transaction_commissions, save_compensation_settings et validate_transaction sont
-- réservées à l'admin ; buyer_fiche_transition passe par can_edit_transaction ; refresh_commissions
-- n'écrit que commission_entries ; le trigger de phase vendeur ne touche que les promesses.
-- Les triggers ci-dessus couvrent de toute façon tout appel non-admin.

commit;


-- =====================================================================================
-- Migration 8/17 : 20261105100000_dossiers_clos.sql
-- =====================================================================================
do $notice$ begin raise notice 'Migration 8/17 : 20261105100000_dossiers_clos.sql'; end $notice$;

-- 2026-11-05 : Dossiers clos (v4, lot A).
--   1. Libellés des motifs de clôture (mêmes libellés que src/lib/clientStatus.js)
--   2. close_client : clôture d'une fiche en un appel, refusée si la fiche est déjà close
--   3. Trigger : un dossier clos ne peut pas être clôturé à nouveau ; seul un admin le rouvre
--   4. reopen_client (admin) : motif obligatoire, relance recalculée selon la phase
-- Rejouable : create or replace, drop ... if exists.
begin;

-- =====================================================================
-- 1. Libellés des motifs de clôture
-- =====================================================================

create or replace function public.closure_reason_label(p_reason text)
returns text
language sql
immutable
set search_path = pg_catalog, public
as $$
  select case p_reason
    when 'vendu_avec_nous' then 'Vendu avec nous'
    when 'vendu_autre_agence' then 'Vendu par une autre agence'
    when 'vendu_seul' then 'Vendu par le vendeur en direct'
    when 'projet_abandonne' then 'Projet abandonné'
    when 'ne_souhaite_plus_vendre' then 'Ne souhaite plus vendre / louer'
    when 'achete_avec_nous' then 'A acheté avec nous'
    when 'achete_autre_agence' then 'A acheté avec une autre agence'
    when 'achete_seul' then 'A trouvé seul'
    when 'n_achete_plus' then 'N’achète plus'
    when 'ne_repond_plus' then 'Ne répond plus'
    when 'suivi_termine' then 'Suivi après-vente terminé'
    when 'ne_souhaite_plus' then 'Ne souhaite plus de suivi'
    else coalesce(nullif(btrim(p_reason), ''), 'Motif non renseigné')
  end
$$;

create or replace function public.client_already_closed_message(p_closed_at timestamptz)
returns text
language sql
immutable
set search_path = pg_catalog, public
as $$
  select 'Dossier déjà clos'
    || coalesce(' le ' || to_char(p_closed_at at time zone 'Europe/Paris', 'DD/MM/YYYY'), '')
    || ' : il ne peut pas être clôturé à nouveau.'
$$;

grant execute on function public.closure_reason_label(text) to authenticated;
grant execute on function public.client_already_closed_message(timestamptz) to authenticated;

-- =====================================================================
-- 2. close_client (SECURITY INVOKER : RLS de l'appelant) : remplace la mise à jour directe du front.
--    Fiche vendeur sous promesse (ou promesse en cours) : close_seller_with_promise (annulation de
--    la promesse + clôture). La vente avec nous passe par « Acte signé » ou la page Transactions.
-- =====================================================================

create or replace function public.close_client(p_client_id uuid, p_reason text)
returns void
language plpgsql
security invoker
set search_path = pg_catalog, public
as $$
declare
  v_client public.clients;
  v_today  date := (now() at time zone 'Europe/Paris')::date;
begin
  if nullif(btrim(p_reason), '') is null then
    raise exception 'Le motif de clôture est obligatoire';
  end if;

  select * into v_client from public.clients where id = p_client_id;
  if not found then
    raise exception 'Fiche introuvable';
  end if;
  if v_client.status = 'closed' then
    raise exception '%', public.client_already_closed_message(v_client.closed_at);
  end if;
  if p_reason = 'vendu_avec_nous' then
    raise exception 'Une vente avec nous passe par « Acte signé » ou la page Transactions';
  end if;

  if v_client.category = 'seller'
     and (v_client.deal_stage = 'sous_promesse'
          or exists (
            select 1 from public.transactions t
            where t.seller_client_id = p_client_id and t.kind = 'sale' and t.status = 'in_progress'
          )) then
    perform public.close_seller_with_promise(p_client_id, btrim(p_reason));
    return;
  end if;

  update public.clients set
    status            = 'closed',
    closure_reason    = btrim(p_reason),
    sale_result       = case when category = 'seller' then btrim(p_reason) else sale_result end,
    sale_completed_at = case
                          when category = 'seller' and p_reason in ('vendu_autre_agence', 'vendu_seul') then v_today
                          else sale_completed_at
                        end,
    next_due_date     = null,
    next_due_note     = null,
    next_due_source   = null,
    next_followup_at  = null,
    closed_at         = now(),
    closed_by         = auth.uid()
  where id = p_client_id;
  if not found then
    raise exception 'Clôture refusée (droits insuffisants ?)';
  end if;

  insert into public.client_comments (client_id, body, author_id)
  values (p_client_id, 'Dossier clos : ' || public.closure_reason_label(btrim(p_reason)) || '.', auth.uid());
end;
$$;

revoke all on function public.close_client(uuid, text) from public, anon;
grant execute on function public.close_client(uuid, text) to authenticated;

-- =====================================================================
-- 3. Trigger : dossier clos
--    - une nouvelle clôture (date ou motif de clôture modifié sur une fiche déjà close) est refusée,
--      quel que soit le chemin (mise à jour directe, RPC, fonction SECURITY DEFINER) ;
--    - la réouverture (closed → autre statut) est réservée à l'admin pour les rôles clients ; les
--      fonctions serveur et SECURITY DEFINER (reopen_client, transitions de fiche) ne sont pas concernées.
-- =====================================================================

create or replace function public.protect_closed_client()
returns trigger
language plpgsql
set search_path = pg_catalog, public
as $$
begin
  if old.status = 'closed' and new.status = 'closed'
     and (new.closed_at is distinct from old.closed_at
          or new.closure_reason is distinct from old.closure_reason) then
    raise exception '%', public.client_already_closed_message(old.closed_at);
  end if;

  if old.status = 'closed' and new.status is distinct from 'closed'
     and current_user in ('authenticated', 'anon')
     and not public.is_admin(auth.uid()) then
    raise exception 'Seul un administrateur peut rouvrir un dossier clos';
  end if;

  return new;
end;
$$;

drop trigger if exists protect_closed_client on public.clients;
create trigger protect_closed_client
  before update on public.clients
  for each row execute function public.protect_closed_client();

-- =====================================================================
-- 4. reopen_client (admin) : corrige une clôture faite par erreur.
--    Phase vendeur : conservée, sauf « Vendu » ou « Sous promesse » sans promesse en cours, qui
--    repassent « Sous mandat ». Relance : règle de changement de phase pour un vendeur
--    (seller_phase_next_due), délai par défaut de la catégorie sinon. Un seul commentaire.
-- =====================================================================

create or replace function public.reopen_client(p_client_id uuid, p_reason text)
returns date
language plpgsql
security definer
set search_path = pg_catalog, public
as $$
declare
  v_client  public.clients;
  v_stage   text;
  v_promise date;
  v_next    date;
  v_days    integer;
  v_today   date := (now() at time zone 'Europe/Paris')::date;
begin
  if not public.is_admin(auth.uid()) then
    raise exception 'Seul un administrateur peut rouvrir un dossier clos';
  end if;
  if nullif(btrim(p_reason), '') is null then
    raise exception 'Le motif de réouverture est obligatoire';
  end if;

  select * into v_client from public.clients where id = p_client_id for update;
  if not found then
    raise exception 'Fiche introuvable';
  end if;
  if v_client.status is distinct from 'closed' then
    raise exception 'Ce dossier n''est pas clos';
  end if;

  if v_client.category = 'seller' then
    select max(t.preliminary_date) into v_promise
    from public.transactions t
    where t.seller_client_id = v_client.id and t.kind = 'sale' and t.status = 'in_progress';

    v_stage := coalesce(v_client.deal_stage, 'pre_mandat');
    if v_stage = 'vendu' or (v_stage = 'sous_promesse' and v_promise is null) then
      v_stage := 'mandat';
    end if;
    v_next := public.seller_phase_next_due(v_stage, v_promise);
  else
    v_stage := case when v_client.deal_stage = 'sous_promesse' then 'sous_promesse' else null end;
    select case
             when v_stage = 'sous_promesse' then s.seller_promise_days
             when v_client.category = 'buyer' then s.buyer_repeat_days
             else s.after_repeat1_days
           end
      into v_days
    from public.app_settings s order by s.id limit 1;
    v_next := v_today + coalesce(
      v_days,
      case when v_stage = 'sous_promesse' then 30 when v_client.category = 'buyer' then 21 else 90 end
    );
  end if;

  -- Commentaire unique écrit ci-dessous : pas de « Phase : … » ajouté par trigger
  perform set_config('kit.phase_action_comment', 'on', true);

  update public.clients set
    status            = 'active',
    deal_stage        = v_stage,
    closure_reason    = null,
    sale_result       = case when category = 'seller' then null else sale_result end,
    sale_completed_at = case when category = 'seller' then null else sale_completed_at end,
    sold_at           = case when category = 'seller' then null else sold_at end,
    closed_at         = null,
    closed_by         = null,
    next_due_date     = v_next,
    next_due_note     = null,
    next_due_source   = 'auto',
    next_followup_at  = null
  where id = p_client_id;

  insert into public.client_comments (client_id, body, author_id) values (
    p_client_id,
    'Dossier rouvert (clos le '
      || coalesce(to_char(v_client.closed_at at time zone 'Europe/Paris', 'DD/MM/YYYY'), 'date inconnue')
      || ', ' || public.closure_reason_label(v_client.closure_reason) || ') : ' || btrim(p_reason)
      || '. Prochaine relance le ' || to_char(v_next, 'DD/MM/YYYY') || '.',
    auth.uid()
  );

  return v_next;
end;
$$;

revoke all on function public.reopen_client(uuid, text) from public, anon;
grant execute on function public.reopen_client(uuid, text) to authenticated;

commit;


-- =====================================================================================
-- Migration 9/17 : 20261106100000_fiche_etapes.sql
-- =====================================================================================
do $notice$ begin raise notice 'Migration 9/17 : 20261106100000_fiche_etapes.sql'; end $notice$;

-- 2026-11-06 : v4 lot B — fiche vendeur par étapes, création par type, réouverture d'une fiche vendue.
--   1. clients : valeur estimée, prix de mise en vente, honoraires prévus TTC, type de mandat (fiche
--      vendeur) et nombre de pièces (projet acquéreur). Toutes facultatives.
--   2. reopen_client : une fiche vendue avec nous liée à une transaction actée ne se rouvre qu'avec
--      p_cancel_sale = true ; la transaction est alors annulée dans le même appel (tout ou rien),
--      ce qui supprime ses commissions (trigger on_transaction_commissions).
-- Rejouable : add column if not exists, contraintes ajoutées si absentes, drop/create function.
begin;

-- =====================================================================
-- 1. Nouvelles colonnes clients
-- =====================================================================

alter table public.clients
  add column if not exists estimation_value numeric,
  add column if not exists listing_price    numeric,
  add column if not exists planned_fees_ttc numeric,
  add column if not exists mandate_type     text,
  add column if not exists rooms            integer;

do $$
begin
  if not exists (select 1 from pg_constraint where conname = 'clients_lot_b_check'
                 and conrelid = 'public.clients'::regclass) then
    alter table public.clients add constraint clients_lot_b_check check (
      (estimation_value is null or estimation_value >= 0)
      and (listing_price is null or listing_price >= 0)
      and (planned_fees_ttc is null or planned_fees_ttc >= 0)
      and (mandate_type is null or mandate_type in ('simple', 'exclusif'))
      and (rooms is null or (rooms >= 0 and rooms <= 50))
    );
  end if;
end;
$$;

-- =====================================================================
-- 2. reopen_client (admin) : + annulation de la vente actée liée, sur confirmation
--    Sans confirmation, refus explicite : aucune réouverture ne laisse une transaction actée
--    rattachée à une fiche vendeur qui n'est plus « Vendu ».
-- =====================================================================

drop function if exists public.reopen_client(uuid, text);

create or replace function public.reopen_client(p_client_id uuid, p_reason text, p_cancel_sale boolean default false)
returns date
language plpgsql
security definer
set search_path = pg_catalog, public
as $$
declare
  v_client  public.clients;
  v_stage   text;
  v_promise date;
  v_next    date;
  v_days    integer;
  v_today   date := (now() at time zone 'Europe/Paris')::date;
  v_sales   integer := 0;
  v_tx      record;
begin
  if not public.is_admin(auth.uid()) then
    raise exception 'Seul un administrateur peut rouvrir un dossier clos';
  end if;
  if nullif(btrim(p_reason), '') is null then
    raise exception 'Le motif de réouverture est obligatoire';
  end if;

  select * into v_client from public.clients where id = p_client_id for update;
  if not found then
    raise exception 'Fiche introuvable';
  end if;
  if v_client.status is distinct from 'closed' then
    raise exception 'Ce dossier n''est pas clos';
  end if;

  if v_client.category = 'seller' then
    -- Ventes actées liées : annulées sur confirmation, sinon refus
    if exists (
      select 1 from public.transactions t
      where t.seller_client_id = v_client.id and t.status in ('cashed', 'signed')
    ) then
      if not coalesce(p_cancel_sale, false) then
        raise exception 'Une vente actée est liée à cette fiche : confirmez son annulation pour rouvrir le dossier';
      end if;
      for v_tx in
        update public.transactions
           set status        = 'cancelled',
               cancelled_at  = now(),
               cancel_reason = 'Dossier vendeur rouvert : ' || btrim(p_reason)
         where seller_client_id = v_client.id and status in ('cashed', 'signed')
        returning id, deed_date, fees_ttc
      loop
        v_sales := v_sales + 1;
      end loop;
    end if;

    select max(t.preliminary_date) into v_promise
    from public.transactions t
    where t.seller_client_id = v_client.id and t.kind = 'sale' and t.status = 'in_progress';

    v_stage := coalesce(v_client.deal_stage, 'pre_mandat');
    if v_stage = 'vendu' or (v_stage = 'sous_promesse' and v_promise is null) then
      v_stage := 'mandat';
    end if;
    v_next := public.seller_phase_next_due(v_stage, v_promise);
  else
    v_stage := case when v_client.deal_stage = 'sous_promesse' then 'sous_promesse' else null end;
    select case
             when v_stage = 'sous_promesse' then s.seller_promise_days
             when v_client.category = 'buyer' then s.buyer_repeat_days
             else s.after_repeat1_days
           end
      into v_days
    from public.app_settings s order by s.id limit 1;
    v_next := v_today + coalesce(
      v_days,
      case when v_stage = 'sous_promesse' then 30 when v_client.category = 'buyer' then 21 else 90 end
    );
  end if;

  -- Commentaire unique écrit ci-dessous : pas de « Phase : … » ajouté par trigger
  perform set_config('kit.phase_action_comment', 'on', true);

  update public.clients set
    status            = 'active',
    deal_stage        = v_stage,
    closure_reason    = null,
    sale_result       = case when category = 'seller' then null else sale_result end,
    sale_completed_at = case when category = 'seller' then null else sale_completed_at end,
    sold_at           = case when category = 'seller' then null else sold_at end,
    closed_at         = null,
    closed_by         = null,
    next_due_date     = v_next,
    next_due_note     = null,
    next_due_source   = 'auto',
    next_followup_at  = null
  where id = p_client_id;

  insert into public.client_comments (client_id, body, author_id) values (
    p_client_id,
    'Dossier rouvert (clos le '
      || coalesce(to_char(v_client.closed_at at time zone 'Europe/Paris', 'DD/MM/YYYY'), 'date inconnue')
      || ', ' || public.closure_reason_label(v_client.closure_reason) || ') : ' || btrim(p_reason)
      || case when v_sales > 0 then '. Vente actée annulée, commissions supprimées' else '' end
      || '. Prochaine relance le ' || to_char(v_next, 'DD/MM/YYYY') || '.',
    auth.uid()
  );

  return v_next;
end;
$$;

revoke all on function public.reopen_client(uuid, text, boolean) from public, anon;
grant execute on function public.reopen_client(uuid, text, boolean) to authenticated;

commit;


-- =====================================================================================
-- Migration 10/17 : 20261107100000_reouverture_apres_vente.sql
-- =====================================================================================
do $notice$ begin raise notice 'Migration 10/17 : 20261107100000_reouverture_apres_vente.sql'; end $notice$;

-- 2026-11-07 : v4 lot B (correction) — réouverture d'une vente avec nous : la fiche de l'acquéreur
-- issue de la vente est traitée dans le même appel (tout ou rien) :
--   - fiche après-vente créée par la vente (create_after_sale_client) → close, motif « Vente annulée » ;
--   - fiche acquéreur existante convertie en après-vente à l'acte (buyer_fiche_transition 'deed')
--     → redevient acquéreur active, avec une relance au délai par défaut acquéreur.
-- Rejouable : create or replace.
begin;

-- Libellés des motifs : + « Vente annulée » (même liste que src/lib/clientStatus.js)
create or replace function public.closure_reason_label(p_reason text)
returns text
language sql
immutable
set search_path = pg_catalog, public
as $$
  select case p_reason
    when 'vendu_avec_nous' then 'Vendu avec nous'
    when 'vendu_autre_agence' then 'Vendu par une autre agence'
    when 'vendu_seul' then 'Vendu par le vendeur en direct'
    when 'projet_abandonne' then 'Projet abandonné'
    when 'ne_souhaite_plus_vendre' then 'Ne souhaite plus vendre / louer'
    when 'achete_avec_nous' then 'A acheté avec nous'
    when 'achete_autre_agence' then 'A acheté avec une autre agence'
    when 'achete_seul' then 'A trouvé seul'
    when 'n_achete_plus' then 'N’achète plus'
    when 'ne_repond_plus' then 'Ne répond plus'
    when 'suivi_termine' then 'Suivi après-vente terminé'
    when 'ne_souhaite_plus' then 'Ne souhaite plus de suivi'
    when 'vente_annulee' then 'Vente annulée'
    else coalesce(nullif(btrim(p_reason), ''), 'Motif non renseigné')
  end
$$;

-- Fiche de l'acquéreur d'une vente annulée par réouverture du dossier vendeur (fonction interne,
-- appelée par reopen_client ; non exposée aux utilisateurs).
create or replace function public.undo_sale_buyer_fiche(p_buyer uuid, p_seller uuid)
returns void
language plpgsql
security definer
set search_path = pg_catalog, public
as $$
declare
  v_buyer public.clients;
  v_days  integer;
  v_today date := (now() at time zone 'Europe/Paris')::date;
begin
  if p_buyer is null then
    return;
  end if;
  select * into v_buyer from public.clients where id = p_buyer for update;
  if not found or v_buyer.category is distinct from 'after' then
    return;
  end if;

  -- Fiche acquéreur existante convertie à l'acte (commentaire posé par buyer_fiche_transition)
  if exists (
    select 1 from public.client_comments cc
    where cc.client_id = v_buyer.id and cc.body like '%: fiche passée en après-vente.%'
  ) then
    select s.buyer_repeat_days into v_days from public.app_settings s order by s.id limit 1;
    update public.clients set
      category          = 'buyer',
      status            = 'active',
      deal_stage        = null,
      sale_completed_at = null,
      closure_reason    = null,
      closed_at         = null,
      closed_by         = null,
      next_due_date     = v_today + coalesce(v_days, 21),
      next_due_note     = null,
      next_due_source   = 'auto',
      next_followup_at  = null
    where id = v_buyer.id;
    insert into public.client_comments (client_id, body, author_id)
    values (v_buyer.id, 'Vente annulée (dossier vendeur rouvert) : fiche redevenue acquéreur active.', auth.uid());
    return;
  end if;

  -- Fiche après-vente créée par la vente : close (si elle ne l'est pas déjà)
  if v_buyer.status is distinct from 'closed' then
    update public.clients set
      status           = 'closed',
      closure_reason   = 'vente_annulee',
      closed_at        = now(),
      closed_by        = auth.uid(),
      next_due_date    = null,
      next_due_note    = null,
      next_due_source  = null,
      next_followup_at = null
    where id = v_buyer.id;
    insert into public.client_comments (client_id, body, author_id)
    values (v_buyer.id, 'Dossier clos : Vente annulée (dossier vendeur rouvert).', auth.uid());
  end if;
end;
$$;

revoke all on function public.undo_sale_buyer_fiche(uuid, uuid) from public, anon, authenticated;

-- reopen_client : identique au 06/11, plus la fiche de l'acquéreur
create or replace function public.reopen_client(p_client_id uuid, p_reason text, p_cancel_sale boolean default false)
returns date
language plpgsql
security definer
set search_path = pg_catalog, public
as $$
declare
  v_client  public.clients;
  v_stage   text;
  v_promise date;
  v_next    date;
  v_days    integer;
  v_today   date := (now() at time zone 'Europe/Paris')::date;
  v_sales   integer := 0;
  v_tx      record;
begin
  if not public.is_admin(auth.uid()) then
    raise exception 'Seul un administrateur peut rouvrir un dossier clos';
  end if;
  if nullif(btrim(p_reason), '') is null then
    raise exception 'Le motif de réouverture est obligatoire';
  end if;

  select * into v_client from public.clients where id = p_client_id for update;
  if not found then
    raise exception 'Fiche introuvable';
  end if;
  if v_client.status is distinct from 'closed' then
    raise exception 'Ce dossier n''est pas clos';
  end if;

  if v_client.category = 'seller' then
    -- Ventes actées liées : annulées sur confirmation, sinon refus
    if exists (
      select 1 from public.transactions t
      where t.seller_client_id = v_client.id and t.status in ('cashed', 'signed')
    ) then
      if not coalesce(p_cancel_sale, false) then
        raise exception 'Une vente actée est liée à cette fiche : confirmez son annulation pour rouvrir le dossier';
      end if;
      for v_tx in
        update public.transactions
           set status        = 'cancelled',
               cancelled_at  = now(),
               cancel_reason = 'Dossier vendeur rouvert : ' || btrim(p_reason)
         where seller_client_id = v_client.id and status in ('cashed', 'signed')
        returning id, deed_date, fees_ttc, buyer_client_id
      loop
        v_sales := v_sales + 1;
        -- Fiche de l'acquéreur issue de cette vente : annulée avec elle
        perform public.undo_sale_buyer_fiche(v_tx.buyer_client_id, v_client.id);
      end loop;
    end if;

    select max(t.preliminary_date) into v_promise
    from public.transactions t
    where t.seller_client_id = v_client.id and t.kind = 'sale' and t.status = 'in_progress';

    v_stage := coalesce(v_client.deal_stage, 'pre_mandat');
    if v_stage = 'vendu' or (v_stage = 'sous_promesse' and v_promise is null) then
      v_stage := 'mandat';
    end if;
    v_next := public.seller_phase_next_due(v_stage, v_promise);
  else
    v_stage := case when v_client.deal_stage = 'sous_promesse' then 'sous_promesse' else null end;
    select case
             when v_stage = 'sous_promesse' then s.seller_promise_days
             when v_client.category = 'buyer' then s.buyer_repeat_days
             else s.after_repeat1_days
           end
      into v_days
    from public.app_settings s order by s.id limit 1;
    v_next := v_today + coalesce(
      v_days,
      case when v_stage = 'sous_promesse' then 30 when v_client.category = 'buyer' then 21 else 90 end
    );
  end if;

  -- Commentaire unique écrit ci-dessous : pas de « Phase : … » ajouté par trigger
  perform set_config('kit.phase_action_comment', 'on', true);

  update public.clients set
    status            = 'active',
    deal_stage        = v_stage,
    closure_reason    = null,
    sale_result       = case when category = 'seller' then null else sale_result end,
    sale_completed_at = case when category = 'seller' then null else sale_completed_at end,
    sold_at           = case when category = 'seller' then null else sold_at end,
    closed_at         = null,
    closed_by         = null,
    next_due_date     = v_next,
    next_due_note     = null,
    next_due_source   = 'auto',
    next_followup_at  = null
  where id = p_client_id;

  insert into public.client_comments (client_id, body, author_id) values (
    p_client_id,
    'Dossier rouvert (clos le '
      || coalesce(to_char(v_client.closed_at at time zone 'Europe/Paris', 'DD/MM/YYYY'), 'date inconnue')
      || ', ' || public.closure_reason_label(v_client.closure_reason) || ') : ' || btrim(p_reason)
      || case when v_sales > 0 then '. Vente actée annulée, commissions supprimées, fiche de l''acquéreur mise à jour' else '' end
      || '. Prochaine relance le ' || to_char(v_next, 'DD/MM/YYYY') || '.',
    auth.uid()
  );

  return v_next;
end;
$$;

revoke all on function public.reopen_client(uuid, text, boolean) from public, anon;
grant execute on function public.reopen_client(uuid, text, boolean) to authenticated;

commit;


-- =====================================================================================
-- Migration 11/17 : 20261108100000_verrouillage_validation.sql
-- =====================================================================================
do $notice$ begin raise notice 'Migration 11/17 : 20261108100000_verrouillage_validation.sql'; end $notice$;

-- 2026-11-08 : v4 — la VALIDATION par l'admin verrouille une transaction, plus l'acte signé.
--   Remplace la règle de la section F de 20261104 (vente actée réservée à l'admin) :
--   - non validée : le créateur et les participants la modifient (montants, prix, honoraires,
--     déductions, répartition), qu'elle soit sous promesse, actée ou louée ;
--   - validée : seul l'admin la modifie, l'annule ou la supprime ; l'admin peut tout, à tout moment.
--   Appliqué aux règles RLS, aux triggers et aux fonctions qui écrivent sur ces tables.
--   + seule une transaction actée ou louée (cashed / signed) peut être validée, jamais une promesse ;
--   + « Acte signé » : prix et honoraires TTC confirmés ou corrigés dans le même appel.
-- CA, commissions et soldes ne dépendent pas de la validation (inchangé) : la validation ne change
-- aucun montant, elle verrouille seulement.
-- Rejouable : create or replace, drop ... if exists.
begin;

-- =====================================================================
-- 1. Fonctions de verrouillage
-- =====================================================================

-- Le statut (promesse, actée, louée) ne verrouille plus rien. Conservée pour compatibilité.
create or replace function public.transaction_status_locked(p_status text, p_tx uuid)
returns boolean
language sql
stable
set search_path = pg_catalog, public
as $$
  select false
$$;

-- Verrouillée = validée par l'admin
create or replace function public.transaction_locked(p_tx uuid)
returns boolean
language sql
stable
security definer
set search_path = pg_catalog, public
as $$
  select exists (select 1 from public.transactions t where t.id = p_tx and t.validated_at is not null)
$$;

revoke all on function public.transaction_locked(uuid) from public, anon;
grant execute on function public.transaction_locked(uuid) to authenticated;

-- Admin toujours ; créateur ou participant tant que la transaction n'est pas validée
create or replace function public.can_edit_transaction(p_tx uuid)
returns boolean
language sql
stable
security definer
set search_path = pg_catalog, public
as $$
  select public.is_admin(auth.uid()) or exists (
    select 1 from public.transactions t
    where t.id = p_tx
      and t.validated_at is null
      and (t.created_by = auth.uid() or public.transaction_has_participant(t.id, auth.uid(), false))
  )
$$;

-- =====================================================================
-- 2. RLS transactions (participants et déductions passent par can_edit_transaction)
-- =====================================================================

drop policy if exists "transactions update" on public.transactions;
create policy "transactions update" on public.transactions
  for update to authenticated
  using (
    public.is_admin(auth.uid())
    or (validated_at is null
        and (created_by = auth.uid() or public.transaction_has_participant(id, auth.uid(), false)))
  )
  with check (
    public.is_admin(auth.uid())
    or (validated_at is null
        and (created_by = auth.uid() or public.transaction_has_participant(id, auth.uid(), false)))
  );

drop policy if exists "transactions delete" on public.transactions;
create policy "transactions delete" on public.transactions
  for delete to authenticated
  using (
    public.is_admin(auth.uid())
    or (created_by = auth.uid() and validated_at is null)
  );

-- =====================================================================
-- 3. Triggers : aucune écriture non-admin sur une transaction validée, même par une fonction
--    SECURITY DEFINER (auth.uid() renseigné). Seule exception : la mise à null de
--    seller_client_id / buyer_client_id par la suppression d'une fiche client.
--    (La validation elle-même est réservée à l'admin par protect_transaction_fields.)
-- =====================================================================

create or replace function public.protect_acted_transaction()
returns trigger
language plpgsql
set search_path = pg_catalog, public
as $$
declare
  v_skip text[] := array['updated_at', 'fees_ht', 'seller_client_id', 'buyer_client_id'];
begin
  if tg_op <> 'DELETE' and new.validated_at is not null
     and (tg_op = 'INSERT' or old.validated_at is null)
     and new.status not in ('cashed', 'signed') then
    raise exception 'Une promesse ne peut pas être validée : la validation se fait après l''acte signé (ou la signature du bail)';
  end if;

  if tg_op = 'INSERT' or auth.uid() is null or public.is_admin(auth.uid()) or old.validated_at is null then
    if tg_op = 'DELETE' then
      return old;
    end if;
    return new;
  end if;

  if tg_op = 'UPDATE'
     and (to_jsonb(new) - v_skip) = (to_jsonb(old) - v_skip)
     and (new.seller_client_id is null or new.seller_client_id = old.seller_client_id)
     and (new.buyer_client_id is null or new.buyer_client_id = old.buyer_client_id) then
    return new;
  end if;

  raise exception 'Transaction validée par l''administrateur : modification réservée à l''administrateur';
end;
$$;

drop trigger if exists protect_acted_transaction on public.transactions;
create trigger protect_acted_transaction
  before insert or update or delete on public.transactions
  for each row execute function public.protect_acted_transaction();

create or replace function public.protect_acted_transaction_children()
returns trigger
language plpgsql
set search_path = pg_catalog, public
as $$
begin
  if auth.uid() is not null and not public.is_admin(auth.uid())
     and ((tg_op <> 'INSERT' and public.transaction_locked(old.transaction_id))
          or (tg_op <> 'DELETE' and public.transaction_locked(new.transaction_id))) then
    raise exception 'Transaction validée par l''administrateur : modification réservée à l''administrateur';
  end if;
  if tg_op = 'DELETE' then
    return old;
  end if;
  return new;
end;
$$;

drop trigger if exists protect_acted_participants on public.transaction_participants;
create trigger protect_acted_participants
  before insert or update or delete on public.transaction_participants
  for each row execute function public.protect_acted_transaction_children();

drop trigger if exists protect_acted_deductions on public.transaction_deductions;
create trigger protect_acted_deductions
  before insert or update or delete on public.transaction_deductions
  for each row execute function public.protect_acted_transaction_children();

-- =====================================================================
-- 4. save_transaction (et donc save_transaction_with_buyer) et cancel_transaction :
--    identiques au 04/11, message de verrouillage par validation
-- =====================================================================

create or replace function public.save_transaction(p jsonb)
returns uuid
language plpgsql
security invoker
set search_path = pg_catalog, public
as $$
declare
  v_id      uuid := nullif(p->>'id', '')::uuid;
  v_prop    jsonb := coalesce(p->'property', '{}'::jsonb);
  v_prop_id uuid := nullif(v_prop->>'id', '')::uuid;
  v_kind    text := p->>'kind';
  v_status  text := coalesce(nullif(p->>'status', ''), 'in_progress');
  v_sync    boolean := jsonb_typeof(p->'participants') = 'array';
  v_shares  numeric;
begin
  if v_kind not in ('sale', 'rental') then
    raise exception 'Type de transaction invalide';
  end if;

  if v_status = 'cancelled' then
    raise exception 'Utiliser l''action « Annuler » pour annuler une transaction';
  end if;

  if (v_id is null or v_sync) and (not v_sync or jsonb_array_length(p->'participants') = 0) then
    raise exception 'Au moins un participant est requis';
  end if;

  if v_id is not null and not public.is_admin(auth.uid()) and public.transaction_locked(v_id) then
    raise exception 'Transaction validée par l''administrateur : modification réservée à l''administrateur';
  end if;

  if v_id is not null and not public.can_edit_transaction(v_id) then
    raise exception 'Transaction validée ou non modifiable : modification réservée aux administrateurs';
  end if;

  -- Bien
  if v_prop_id is null then
    insert into public.properties (address, postal_code, city, property_type, surface)
    values (
      nullif(btrim(v_prop->>'address'), ''),
      nullif(btrim(v_prop->>'postal_code'), ''),
      nullif(btrim(v_prop->>'city'), ''),
      nullif(v_prop->>'property_type', ''),
      nullif(v_prop->>'surface', '')::numeric
    )
    returning id into v_prop_id;
  else
    update public.properties set
      address       = nullif(btrim(v_prop->>'address'), ''),
      postal_code   = nullif(btrim(v_prop->>'postal_code'), ''),
      city          = nullif(btrim(v_prop->>'city'), ''),
      property_type = nullif(v_prop->>'property_type', ''),
      surface       = nullif(v_prop->>'surface', '')::numeric
    where id = v_prop_id;
    if not found then
      raise exception 'Bien introuvable ou non modifiable';
    end if;
  end if;

  -- Transaction
  if v_id is null then
    insert into public.transactions (
      kind, property_id, seller_client_id, seller_label, buyer_client_id, buyer_label,
      price, fees_ttc, vat_rate, status, preliminary_date, deed_date, move_in_date,
      fees_received_at, notes
    ) values (
      v_kind, v_prop_id,
      nullif(p->>'seller_client_id', '')::uuid, nullif(btrim(p->>'seller_label'), ''),
      nullif(p->>'buyer_client_id', '')::uuid, nullif(btrim(p->>'buyer_label'), ''),
      nullif(p->>'price', '')::numeric,
      nullif(p->>'fees_ttc', '')::numeric,
      coalesce(nullif(p->>'vat_rate', '')::numeric, 20),
      v_status,
      case when v_kind = 'sale' then nullif(p->>'preliminary_date', '')::date end,
      nullif(p->>'deed_date', '')::date,
      case when v_kind = 'rental' then nullif(p->>'move_in_date', '')::date end,
      nullif(p->>'fees_received_at', '')::date,
      nullif(btrim(p->>'notes'), '')
    )
    returning id into v_id;
  else
    update public.transactions set
      kind             = v_kind,
      property_id      = v_prop_id,
      seller_client_id = nullif(p->>'seller_client_id', '')::uuid,
      seller_label     = nullif(btrim(p->>'seller_label'), ''),
      buyer_client_id  = nullif(p->>'buyer_client_id', '')::uuid,
      buyer_label      = nullif(btrim(p->>'buyer_label'), ''),
      price            = nullif(p->>'price', '')::numeric,
      fees_ttc         = nullif(p->>'fees_ttc', '')::numeric,
      vat_rate         = coalesce(nullif(p->>'vat_rate', '')::numeric, 20),
      status           = v_status,
      preliminary_date = case when v_kind = 'sale' then nullif(p->>'preliminary_date', '')::date end,
      deed_date        = nullif(p->>'deed_date', '')::date,
      move_in_date     = case when v_kind = 'rental' then nullif(p->>'move_in_date', '')::date end,
      fees_received_at = nullif(p->>'fees_received_at', '')::date,
      notes            = nullif(btrim(p->>'notes'), '')
    where id = v_id and status <> 'cancelled';
    if not found then
      raise exception 'Transaction introuvable, annulée ou non modifiable';
    end if;
  end if;

  -- Participants : ajouts et mises à jour d'abord, suppressions en dernier
  if v_sync then
    insert into public.transaction_participants (transaction_id, user_id, side, share_pct)
    select v_id, (e->>'user_id')::uuid, e->>'side', (e->>'share_pct')::numeric
    from jsonb_array_elements(p->'participants') e
    on conflict (transaction_id, user_id, side) do update set share_pct = excluded.share_pct;

    delete from public.transaction_participants tp
    where tp.transaction_id = v_id
      and not exists (
        select 1 from jsonb_array_elements(p->'participants') e
        where (e->>'user_id')::uuid = tp.user_id and e->>'side' = tp.side
      );
  end if;

  v_shares := public.transaction_shares_total(v_id);
  if v_shares <> 100 then
    raise exception 'La somme des parts des participants doit faire 100 %% (actuellement % %%)', v_shares;
  end if;

  -- Déductions (si fournies) : nouvelles lignes insérées, lignes absentes supprimées
  if jsonb_typeof(p->'deductions') = 'array' then
    insert into public.transaction_deductions (transaction_id, label, beneficiary, amount_ht, reason)
    select v_id, btrim(e->>'label'), nullif(btrim(e->>'beneficiary'), ''),
           (e->>'amount_ht')::numeric, btrim(e->>'reason')
    from jsonb_array_elements(p->'deductions') e
    where nullif(e->>'id', '') is null;

    delete from public.transaction_deductions d
    where d.transaction_id = v_id
      and d.created_at < now()
      and not exists (
        select 1 from jsonb_array_elements(p->'deductions') e
        where nullif(e->>'id', '')::uuid = d.id
      );
  end if;

  return v_id;
end;
$$;

revoke all on function public.save_transaction(jsonb) from public, anon;
grant execute on function public.save_transaction(jsonb) to authenticated;

create or replace function public.cancel_transaction(p_id uuid, p_reason text)
returns void
language plpgsql
security invoker
set search_path = pg_catalog, public
as $$
declare
  v_tx public.transactions;
begin
  if nullif(btrim(p_reason), '') is null then
    raise exception 'Le motif d''annulation est obligatoire';
  end if;

  select * into v_tx from public.transactions where id = p_id;
  if not found then
    raise exception 'Transaction introuvable';
  end if;
  if p_id is not null and not public.is_admin(auth.uid()) and public.transaction_locked(p_id) then
    raise exception 'Transaction validée par l''administrateur : modification réservée à l''administrateur';
  end if;

  if v_tx.status = 'cancelled' then
    raise exception 'Transaction déjà annulée';
  end if;

  update public.transactions
     set status = 'cancelled', cancelled_at = now(), cancel_reason = btrim(p_reason)
   where id = p_id;
  if not found then
    raise exception 'Annulation refusée (transaction validée ou droits insuffisants)';
  end if;

  if v_tx.seller_client_id is not null
     and v_tx.status = 'in_progress'
     and not exists (
       select 1 from public.transactions t
       where t.seller_client_id = v_tx.seller_client_id and t.status = 'in_progress' and t.id <> p_id
     ) then
    insert into public.client_comments (client_id, body, author_id)
    select v_tx.seller_client_id, 'Promesse annulée : ' || btrim(p_reason) || '.', auth.uid()
    from public.clients c
    where c.id = v_tx.seller_client_id and c.deal_stage = 'sous_promesse' and c.status <> 'closed';

    -- Trigger : relance = aujourd'hui + délai vendeur (le commentaire ci-dessus suffit)
    perform set_config('kit.phase_action_comment', 'on', true);
    update public.clients set deal_stage = 'mandat'
     where id = v_tx.seller_client_id and deal_stage = 'sous_promesse' and status <> 'closed';
  end if;

  if v_tx.status = 'in_progress' then
    perform public.buyer_fiche_transition(p_id, 'cancel', null, null, p_reason);
  end if;
end;
$$;

revoke all on function public.cancel_transaction(uuid, text) from public, anon;
grant execute on function public.cancel_transaction(uuid, text) to authenticated;

-- =====================================================================
-- 5. sign_promise_sale : identique au 03/11, plus prix et honoraires TTC confirmés à l'acte
--    (tout ou rien). L'ancienne signature à 3 paramètres est remplacée.
-- =====================================================================

drop function if exists public.sign_promise_sale(uuid, date, date);

create or replace function public.sign_promise_sale(
  p_id uuid,
  p_deed_date date,
  p_next_due_date date default null,
  p_price numeric default null,
  p_fees_ttc numeric default null
)
returns jsonb
language plpgsql
security invoker
set search_path = pg_catalog, public
as $$
declare
  v_tx     public.transactions;
  v_seller public.clients;
  v_after  uuid;
begin
  if p_deed_date is null then
    raise exception 'La date de vente est obligatoire';
  end if;
  if p_price is not null and p_price < 0 then
    raise exception 'Le prix de vente ne peut pas être négatif';
  end if;
  if p_fees_ttc is not null and p_fees_ttc <= 0 then
    raise exception 'Les honoraires TTC doivent être supérieurs à 0';
  end if;

  select * into v_tx from public.transactions where id = p_id;
  if not found then
    raise exception 'Transaction introuvable';
  end if;
  if v_tx.kind <> 'sale' or v_tx.status <> 'in_progress' then
    raise exception 'Seule une vente sous promesse peut être marquée comme vendue';
  end if;

  -- Montants confirmés (ou corrigés) à l'acte, dans le même appel ; vides = montants de la promesse
  update public.transactions
     set deed_date        = p_deed_date,
         fees_received_at = p_deed_date,
         status           = 'cashed',
         price            = coalesce(p_price, price),
         fees_ttc         = coalesce(p_fees_ttc, fees_ttc)
   where id = p_id;
  if not found then
    raise exception 'Transaction non modifiable (validée ou droits insuffisants)';
  end if;

  if v_tx.seller_client_id is not null then
    select * into v_seller from public.clients where id = v_tx.seller_client_id;
    if found and v_seller.category = 'seller' and v_seller.status <> 'closed' then
      perform public.close_seller_as_sold(v_seller.id, p_deed_date);
    end if;
  end if;

  if v_tx.buyer_client_id is not null then
    perform public.buyer_fiche_transition(p_id, 'deed', p_deed_date, p_next_due_date);
    v_after := v_tx.buyer_client_id;
  elsif v_tx.buyer_draft is not null then
    v_after := public.create_after_sale_client(
      v_tx.buyer_draft || jsonb_build_object('next_due_date', p_next_due_date),
      coalesce(v_seller.owner_id, auth.uid()),
      p_deed_date,
      coalesce(public.property_label(v_tx.property_id), v_seller.property_address),
      v_tx.seller_client_id
    );
    update public.transactions set buyer_client_id = v_after, buyer_draft = null where id = p_id;
  end if;

  return jsonb_build_object('transaction_id', p_id, 'after_client_id', v_after);
end;
$$;

revoke all on function public.sign_promise_sale(uuid, date, date, numeric, numeric) from public, anon;
grant execute on function public.sign_promise_sale(uuid, date, date, numeric, numeric) to authenticated;

-- =====================================================================
-- 6. validate_transaction : identique au 29/10, refuse une promesse (in_progress)
-- =====================================================================

create or replace function public.validate_transaction(p_id uuid)
returns public.transactions
language plpgsql
security definer
set search_path = pg_catalog, public
as $$
declare
  v_tx     public.transactions;
  v_shares numeric;
  v_ded    numeric;
begin
  if not public.is_admin(auth.uid()) then
    raise exception 'Seul un administrateur peut valider une transaction' using errcode = '42501';
  end if;

  select * into v_tx from public.transactions where id = p_id for update;
  if not found then
    raise exception 'Transaction introuvable';
  end if;

  if v_tx.validated_at is not null then
    raise exception 'Transaction déjà validée le %', to_char(v_tx.validated_at at time zone 'Europe/Paris', 'DD/MM/YYYY');
  end if;

  if v_tx.status = 'cancelled' then
    raise exception 'Une transaction annulée ne peut pas être validée';
  end if;

  if v_tx.status not in ('cashed', 'signed') then
    raise exception 'Une promesse ne peut pas être validée : la validation se fait après l''acte signé (ou la signature du bail)';
  end if;

  if v_tx.fees_ht is null then
    raise exception 'Les honoraires TTC ne sont pas renseignés';
  end if;

  select coalesce(sum(share_pct), 0) into v_shares
  from public.transaction_participants where transaction_id = p_id;

  if v_shares <> 100 then
    raise exception 'La somme des parts des participants vaut % %% au lieu de 100 %%', v_shares;
  end if;

  select coalesce(sum(amount_ht), 0) into v_ded
  from public.transaction_deductions where transaction_id = p_id;

  if v_ded > v_tx.fees_ht then
    raise exception 'Les déductions (% € HT) dépassent les honoraires (% € HT)', v_ded, v_tx.fees_ht;
  end if;

  update public.transactions
     set validated_at = now(), validated_by = auth.uid()
   where id = p_id
  returning * into v_tx;

  return v_tx;
end;
$$;

revoke all on function public.validate_transaction(uuid) from public, anon;
grant execute on function public.validate_transaction(uuid) to authenticated;

commit;


-- =====================================================================================
-- Migration 12/17 : 20261110100000_saisie_rapide_ia.sql
-- =====================================================================================
do $notice$ begin raise notice 'Migration 12/17 : 20261110100000_saisie_rapide_ia.sql'; end $notice$;

-- 2026-11-10 : v4 lot C — saisie rapide d'une fiche par l'IA (fonction parse-client-description).
--   Journal des appels pour la limite de 30 appels par heure et par utilisateur.
--   Ne stocke NI le texte envoyé NI la réponse : seulement l'utilisateur, la date et les tokens.
--   Lu et écrit uniquement par la fonction serveur (service_role) : RLS activée, aucune règle
--   pour les rôles authenticated / anon.
-- Rejouable : create table if not exists, create index if not exists, revoke.
begin;

create table if not exists public.ai_parse_logs (
  id            bigint generated always as identity primary key,
  user_id       uuid not null references auth.users(id) on delete cascade,
  created_at    timestamptz not null default now(),
  input_tokens  integer not null default 0,
  output_tokens integer not null default 0
);

create index if not exists ai_parse_logs_user_created_idx
  on public.ai_parse_logs (user_id, created_at desc);

alter table public.ai_parse_logs enable row level security;

revoke all on table public.ai_parse_logs from anon, authenticated;

comment on table public.ai_parse_logs is
  'Saisie rapide IA : un enregistrement par appel (utilisateur, date, tokens). Aucun contenu client.';

commit;


-- =====================================================================================
-- Migration 13/17 : 20261115100000_agences_remerciements.sql
-- =====================================================================================
do $notice$ begin raise notice 'Migration 13/17 : 20261115100000_agences_remerciements.sql'; end $notice$;

-- 2026-11-15 : v4 lot D — agences et message de remerciement après découverte.
--   agencies        : agences (nom, lien d'avis Google, adresse, téléphone), archivables.
--                     Prévue pour recevoir plus tard une colonne organization_id (multi-clients) :
--                     aucune contrainte d'unicité globale sur le nom, clé primaire uuid.
--   agency_members  : appartenance d'un utilisateur à une ou plusieurs agences.
--   client_outreach : journal des remerciements (canal, modèle, statut). Ne stocke jamais le texte.
--   Les équipes existantes (profiles.team_id, manager_assignments) ne sont pas des agences.
-- Rejouable : create table if not exists, add constraint protégé, create or replace, drop policy if exists.
begin;

-- =====================================================================
-- 1. Utilisateur actif (lecture des agences)
-- =====================================================================

create or replace function public.is_active_user(uid uuid)
returns boolean
language sql
stable
security definer
set search_path = pg_catalog, public
as $$
  select uid is not null and coalesce(
    (select p.is_active from public.profiles p where p.id = uid),
    false
  )
$$;

revoke all on function public.is_active_user(uuid) from public, anon;
grant execute on function public.is_active_user(uuid) to authenticated;

-- =====================================================================
-- 2. Agences
-- =====================================================================

create table if not exists public.agencies (
  id                uuid primary key default gen_random_uuid(),
  name              text not null,
  google_review_url text,
  address           text,
  phone             text,
  archived_at       timestamptz,
  created_at        timestamptz not null default now(),
  updated_at        timestamptz not null default now()
);

do $$
begin
  if not exists (select 1 from pg_constraint where conname = 'agencies_name_not_blank') then
    alter table public.agencies add constraint agencies_name_not_blank check (btrim(name) <> '');
  end if;
  if not exists (select 1 from pg_constraint where conname = 'agencies_google_review_url_https') then
    alter table public.agencies add constraint agencies_google_review_url_https
      check (google_review_url is null or google_review_url ~ '^https://\S+$');
  end if;
end;
$$;

create or replace function public.touch_agency()
returns trigger
language plpgsql
set search_path = pg_catalog, public
as $$
begin
  new.updated_at := now();
  return new;
end;
$$;

drop trigger if exists touch_agency on public.agencies;
create trigger touch_agency
  before update on public.agencies
  for each row execute function public.touch_agency();

alter table public.agencies enable row level security;

drop policy if exists "agencies read" on public.agencies;
drop policy if exists "agencies admin insert" on public.agencies;
drop policy if exists "agencies admin update" on public.agencies;
drop policy if exists "agencies admin delete" on public.agencies;

create policy "agencies read" on public.agencies
  for select to authenticated
  using (public.is_active_user(auth.uid()));

create policy "agencies admin insert" on public.agencies
  for insert to authenticated
  with check (public.is_admin(auth.uid()));

create policy "agencies admin update" on public.agencies
  for update to authenticated
  using (public.is_admin(auth.uid()))
  with check (public.is_admin(auth.uid()));

create policy "agencies admin delete" on public.agencies
  for delete to authenticated
  using (public.is_admin(auth.uid()));

revoke all on table public.agencies from anon;
grant select, insert, update, delete on table public.agencies to authenticated;

-- =====================================================================
-- 3. Membres des agences
-- =====================================================================

create table if not exists public.agency_members (
  agency_id  uuid not null references public.agencies(id) on delete cascade,
  user_id    uuid not null references public.profiles(id) on delete cascade,
  created_at timestamptz not null default now(),
  primary key (agency_id, user_id)
);

create index if not exists agency_members_user_idx on public.agency_members (user_id);

alter table public.agency_members enable row level security;

drop policy if exists "agency members read" on public.agency_members;
drop policy if exists "agency members admin insert" on public.agency_members;
drop policy if exists "agency members admin delete" on public.agency_members;

create policy "agency members read" on public.agency_members
  for select to authenticated
  using (public.is_active_user(auth.uid()));

create policy "agency members admin insert" on public.agency_members
  for insert to authenticated
  with check (public.is_admin(auth.uid()));

create policy "agency members admin delete" on public.agency_members
  for delete to authenticated
  using (public.is_admin(auth.uid()));

revoke all on table public.agency_members from anon;
grant select, insert, delete on table public.agency_members to authenticated;

-- =====================================================================
-- 4. Journal des remerciements (aucun texte de message)
-- =====================================================================

create table if not exists public.client_outreach (
  id         uuid primary key default gen_random_uuid(),
  client_id  uuid not null references public.clients(id) on delete cascade,
  user_id    uuid not null default auth.uid() references public.profiles(id) on delete cascade,
  agency_id  uuid references public.agencies(id) on delete set null,
  channel    text not null,
  template   text not null,
  status     text not null,
  created_at timestamptz not null default now()
);

do $$
begin
  if not exists (select 1 from pg_constraint where conname = 'client_outreach_channel_check') then
    alter table public.client_outreach add constraint client_outreach_channel_check
      check (channel in ('whatsapp', 'sms', 'email', 'email_app'));
  end if;
  if not exists (select 1 from pg_constraint where conname = 'client_outreach_template_check') then
    alter table public.client_outreach add constraint client_outreach_template_check
      check (template in ('acquereur', 'vendeur_estimation'));
  end if;
  -- 'prepare' : WhatsApp, SMS, messagerie (email) ; 'envoye' / 'echec' : email envoyé par l'application
  if not exists (select 1 from pg_constraint where conname = 'client_outreach_status_check') then
    alter table public.client_outreach add constraint client_outreach_status_check
      check (
        (channel in ('whatsapp', 'sms', 'email') and status = 'prepare')
        or (channel = 'email_app' and status in ('envoye', 'echec'))
      );
  end if;
end;
$$;

create index if not exists client_outreach_client_idx on public.client_outreach (client_id, created_at desc);
create index if not exists client_outreach_user_channel_idx on public.client_outreach (user_id, channel, created_at desc);

alter table public.client_outreach enable row level security;

drop policy if exists "outreach read" on public.client_outreach;
drop policy if exists "outreach insert" on public.client_outreach;

-- Même règle que client_comments : visible si le client l'est pour l'utilisateur (RLS de clients)
create policy "outreach read" on public.client_outreach
  for select to authenticated
  using (exists (select 1 from public.clients c where c.id = client_outreach.client_id));

-- L'email envoyé par l'application (email_app) n'est journalisé que par la fonction
-- send-client-message (service_role) : un utilisateur ne peut pas déclarer un envoi.
create policy "outreach insert" on public.client_outreach
  for insert to authenticated
  with check (
    user_id = auth.uid()
    and channel <> 'email_app'
    and public.is_active_user(auth.uid())
    and exists (select 1 from public.clients c where c.id = client_outreach.client_id)
  );

-- Pas de modification ni de suppression : aucune règle UPDATE / DELETE, droits retirés
revoke all on table public.client_outreach from anon;
revoke update, delete, truncate on table public.client_outreach from authenticated;
grant select, insert on table public.client_outreach to authenticated;

comment on table public.client_outreach is
  'Remerciements client : canal, modèle et statut seulement. Le texte du message n''est jamais stocké.';

commit;


-- =====================================================================================
-- Migration 14/17 : 20261115110000_circonstance_echange.sql
-- =====================================================================================
do $notice$ begin raise notice 'Migration 14/17 : 20261115110000_circonstance_echange.sql'; end $notice$;

-- 2026-11-15 : v4 lot D (suite) — circonstance du premier échange et message vendeur « rendez-vous ».
--   clients.contact_circumstance : 'visite' | 'agence' | 'telephone' | null (non précisé).
--   client_outreach.template : ajoute 'vendeur_rdv' (confirmation du rendez-vous d'estimation).
-- Rejouable : add column if not exists, contraintes supprimées puis recréées.
begin;

alter table public.clients add column if not exists contact_circumstance text;

alter table public.clients drop constraint if exists clients_contact_circumstance_check;
alter table public.clients add constraint clients_contact_circumstance_check
  check (contact_circumstance is null or contact_circumstance in ('visite', 'agence', 'telephone'));

comment on column public.clients.contact_circumstance is
  'Circonstance du premier échange : visite d''un bien, passage à l''agence, téléphone ; null = non précisé.';

alter table public.client_outreach drop constraint if exists client_outreach_template_check;
alter table public.client_outreach add constraint client_outreach_template_check
  check (template in ('acquereur', 'vendeur_rdv', 'vendeur_estimation'));

commit;


-- =====================================================================================
-- Migration 15/17 : 20261118100000_mise_en_service.sql
-- =====================================================================================
do $notice$ begin raise notice 'Migration 15/17 : 20261118100000_mise_en_service.sql'; end $notice$;

-- 2026-11-18 : Interrupteurs de mise en service (Keepintouch 4.0).
--   A. app_settings.modules_transactions_visible (défaut false) : module Transactions visible par les
--      commerciaux. Seul un admin peut le modifier (trigger). La règle elle-même est appliquée par
--      l'interface : les fiches vendeur (« Sous promesse », « Acte signé ») écrivent et relisent des
--      transactions ; les fermer en base (RLS) bloquerait le suivi des fiches.
--   B. profiles.compensation_visible (défaut false), par commercial : appliqué EN BASE.
--      can_read_compensation() exige désormais que la rémunération du commercial soit ouverte
--      (l'admin lit toujours tout). Cette fonction porte déjà toutes les lectures : commission_entries,
--      payments, invoices, compensation_settings(), compensation_balances, fichiers de factures.
--      L'ouverture exige type, taux entrée et sortie et date d'ouverture (contrainte + fonction).
-- Aucune donnée existante n'est modifiée : deux colonnes ajoutées avec leur valeur par défaut (false).
-- Rejouable : add column if not exists, create or replace, drop ... if exists puis recréation.
begin;

-- =====================================================================
-- A. Module Transactions
-- =====================================================================

alter table public.app_settings
  add column if not exists modules_transactions_visible boolean not null default false;

comment on column public.app_settings.modules_transactions_visible is
  'Mise en service : false = onglet, pages et chiffres issus des transactions réservés à l''admin.';

-- Seul un admin ouvre ou ferme le module, quelles que soient les règles RLS de app_settings
-- (opérations serveur et éditeur SQL non concernés).
create or replace function public.protect_app_settings_modules()
returns trigger
language plpgsql
set search_path = pg_catalog, public
as $$
begin
  if current_user not in ('authenticated', 'anon') or public.is_admin(auth.uid()) then
    return new;
  end if;
  if tg_op = 'INSERT' then
    new.modules_transactions_visible := false;
  elsif new.modules_transactions_visible is distinct from old.modules_transactions_visible then
    raise exception 'Seul un administrateur peut ouvrir ou fermer un module';
  end if;
  return new;
end;
$$;

drop trigger if exists protect_app_settings_modules on public.app_settings;
create trigger protect_app_settings_modules
  before insert or update on public.app_settings
  for each row execute function public.protect_app_settings_modules();

-- =====================================================================
-- B. Rémunération : visible par le commercial
-- =====================================================================

alter table public.profiles
  add column if not exists compensation_visible boolean not null default false;

comment on column public.profiles.compensation_visible is
  'Mise en service : true = le commercial (et son manager) voit sa page Rémunération. Admin uniquement.';

-- La colonne n'est pas ajoutée au droit SELECT des rôles clients (droits par colonne posés le 04/11) :
-- elle se lit par public.compensation_settings().

-- Ouverture impossible tant que les réglages sont incomplets
do $$
begin
  if not exists (select 1 from pg_constraint where conname = 'profiles_compensation_visible_check'
                 and conrelid = 'public.profiles'::regclass) then
    alter table public.profiles add constraint profiles_compensation_visible_check check (
      not compensation_visible
      or (compensation_type is not null and rate_entree is not null and rate_sortie is not null
          and opening_balance_date is not null)
    );
  end if;
end;
$$;

-- Réglages redevenus incomplets (type, taux ou date effacés) : la page se referme d'elle-même
create or replace function public.close_incomplete_compensation()
returns trigger
language plpgsql
set search_path = pg_catalog, public
as $$
begin
  if new.compensation_visible
     and (new.compensation_type is null or new.rate_entree is null or new.rate_sortie is null
          or new.opening_balance_date is null) then
    new.compensation_visible := false;
  end if;
  return new;
end;
$$;

drop trigger if exists close_incomplete_compensation on public.profiles;
create trigger close_incomplete_compensation
  before insert or update on public.profiles
  for each row execute function public.close_incomplete_compensation();

-- protect_profile_fields : identique au 04/11, plus compensation_visible réservé à l'admin
create or replace function public.protect_profile_fields()
returns trigger
language plpgsql
set search_path = pg_catalog, public
as $$
begin
  -- Opérations serveur (service_role, création de compte, postgres) : pas de restriction
  if current_user not in ('authenticated', 'anon') then
    return new;
  end if;

  if tg_op = 'INSERT' then
    if not public.is_admin(auth.uid()) then
      new.role := 'user';
      new.team_id := null;
      new.is_active := true;
      new.compensation_type := null;
      new.rate_entree := null;
      new.rate_sortie := null;
      new.agent_vat_rate := 20;
      new.opening_balance := 0;
      new.opening_balance_date := null;
      new.compensation_visible := false;
    end if;
    return new;
  end if;

  -- UPDATE
  if new.id is distinct from old.id or new.email is distinct from old.email then
    raise exception 'Modification de l''identifiant ou de l''email interdite';
  end if;

  if new.role is distinct from old.role
     or new.is_active is distinct from old.is_active
     or new.team_id is distinct from old.team_id then

    if not public.is_admin(auth.uid()) then
      raise exception 'Seul un administrateur peut modifier le rôle, le statut ou l''équipe';
    end if;

    if old.id = auth.uid()
       and (new.role is distinct from old.role or new.is_active is distinct from old.is_active) then
      raise exception 'Un administrateur ne peut pas modifier son propre rôle ou statut';
    end if;
  end if;

  if (new.compensation_type is distinct from old.compensation_type
      or new.rate_entree is distinct from old.rate_entree
      or new.rate_sortie is distinct from old.rate_sortie
      or new.agent_vat_rate is distinct from old.agent_vat_rate
      or new.opening_balance is distinct from old.opening_balance
      or new.opening_balance_date is distinct from old.opening_balance_date
      or new.compensation_visible is distinct from old.compensation_visible)
     and not public.is_admin(auth.uid()) then
    raise exception 'Seul un administrateur peut modifier les réglages de rémunération';
  end if;

  return new;
end;
$$;

-- Rémunération d'un utilisateur lisible : tout pour l'admin ; soi-même ou son équipe (manager)
-- seulement si la rémunération de ce commercial est ouverte.
create or replace function public.can_read_compensation(p_user uuid)
returns boolean
language sql
stable
security definer
set search_path = pg_catalog, public
as $$
  select p_user is not null and auth.uid() is not null and (
    public.is_admin(auth.uid())
    or (
      (p_user = auth.uid() or public.is_manager_of(auth.uid(), p_user))
      and exists (select 1 from public.profiles p where p.id = p_user and p.compensation_visible)
    )
  )
$$;

revoke all on function public.can_read_compensation(uuid) from public, anon;
grant execute on function public.can_read_compensation(uuid) to authenticated;

-- compensation_settings() renvoie aussi compensation_visible. Type de retour élargi : suppression
-- préalable (la vue compensation_balances en dépend), puis recréation à l'identique du 04/11.
drop view if exists public.compensation_balances;
drop function if exists public.compensation_settings();

create function public.compensation_settings()
returns table (
  user_id uuid, compensation_type text, rate_entree numeric, rate_sortie numeric,
  agent_vat_rate numeric, opening_balance numeric, opening_balance_date date,
  email text, first_name text, last_name text, is_active boolean, compensation_visible boolean
)
language sql
stable
security definer
set search_path = pg_catalog, public
as $$
  select p.id, p.compensation_type, p.rate_entree, p.rate_sortie,
         p.agent_vat_rate, p.opening_balance, p.opening_balance_date,
         p.email::text, p.first_name::text, p.last_name::text, coalesce(p.is_active, true),
         p.compensation_visible
  from public.profiles p
  where public.can_read_compensation(p.id)
$$;

revoke all on function public.compensation_settings() from public, anon;
grant execute on function public.compensation_settings() to authenticated;

create view public.compensation_balances
with (security_invoker = true) as
select
  s.user_id,
  s.compensation_type,
  s.opening_balance,
  s.opening_balance_date,
  coalesce(c.total, 0) as commissions_due,
  coalesce(p.total, 0) as imputed_paid,
  round(coalesce(s.opening_balance, 0) + coalesce(c.total, 0) - coalesce(p.total, 0), 2) as balance
from public.compensation_settings() s
left join lateral (
  select sum(e.amount_due) as total from public.commission_entries e where e.user_id = s.user_id
) c on true
left join lateral (
  select sum(pm.imputed_amount) as total from public.payments pm
  where pm.user_id = s.user_id
    and (s.opening_balance_date is null or pm.paid_at >= s.opening_balance_date)
) p on true;

grant select on public.compensation_balances to authenticated;

-- Admin : ouvrir ou fermer la page Rémunération d'un commercial
create or replace function public.set_compensation_visible(p_user_id uuid, p_visible boolean)
returns void
language plpgsql
security definer
set search_path = pg_catalog, public
as $$
declare
  v_profile public.profiles;
begin
  if not public.is_admin(auth.uid()) then
    raise exception 'Réservé aux administrateurs';
  end if;

  select * into v_profile from public.profiles where id = p_user_id;
  if not found then
    raise exception 'Utilisateur introuvable';
  end if;

  if coalesce(p_visible, false)
     and (v_profile.compensation_type is null or v_profile.rate_entree is null
          or v_profile.rate_sortie is null or v_profile.opening_balance_date is null) then
    raise exception 'Renseignez d''abord le type, les taux entrée et sortie et la date d''ouverture';
  end if;

  update public.profiles set compensation_visible = coalesce(p_visible, false) where id = p_user_id;
end;
$$;

revoke all on function public.set_compensation_visible(uuid, boolean) from public, anon;
grant execute on function public.set_compensation_visible(uuid, boolean) to authenticated;

-- Factures : un agent ne dépose une facture que si sa rémunération est ouverte
drop policy if exists "invoices insert" on public.invoices;
create policy "invoices insert" on public.invoices
  for insert to authenticated
  with check (
    public.is_admin(auth.uid())
    or (user_id = auth.uid()
        and public.can_read_compensation(auth.uid())
        and public.compensation_type_of(auth.uid()) in ('agent_micro', 'agent_tva'))
  );

-- Fichiers de factures : dossier {user_id} lisible selon la même règle que la rémunération
create or replace function public.can_read_invoice_folder(p_folder text)
returns boolean
language sql
stable
security definer
set search_path = pg_catalog, public
as $$
  select auth.uid() is not null and (
    public.is_admin(auth.uid())
    or (
      p_folder ~* '^[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}$'
      and public.can_read_compensation(p_folder::uuid)
    )
  )
$$;

revoke all on function public.can_read_invoice_folder(text) from public, anon;
grant execute on function public.can_read_invoice_folder(text) to authenticated;

drop policy if exists "invoices files insert" on storage.objects;
create policy "invoices files insert" on storage.objects
  for insert to authenticated
  with check (
    bucket_id = 'invoices'
    and (
      public.is_admin(auth.uid())
      or ((storage.foldername(name))[1] = auth.uid()::text and public.can_read_compensation(auth.uid()))
    )
  );

commit;


-- =====================================================================================
-- Migration 16/17 : 20261118110000_securite_avant_prod.sql
-- =====================================================================================
do $notice$ begin raise notice 'Migration 16/17 : 20261118110000_securite_avant_prod.sql'; end $notice$;

-- 2026-11-18 : Corrections de sécurité avant la mise en production (suite de l'audit, DEPLOY.md § 1.6).
--   1. buyer_fiche_transition : la fiche acquéreur n'est modifiée que si l'appelant en a le droit
--      (propriétaire de la fiche, son manager, ou admin) et si l'action correspond à l'état réel de
--      la transaction. Sinon : refus explicite.
--   2. Vente actée (vente « cashed » ou « signed ») : annulation réservée à l'admin, qui remet la
--      fiche de l'acquéreur en état ; suppression seulement après annulation ; retour en promesse et
--      changement de type interdits. Appliqué par trigger (tous les chemins), RLS et cancel_transaction.
--   3. save_compensation_settings : type ou taux refusés sans date d'ouverture.
--   4. compensation_type_of et transaction_shares_total : contrôle de l'appelant.
--   5. Droit d'exécution retiré à public et anon sur toutes les fonctions SECURITY DEFINER de la v4.
-- Aucune donnée existante n'est modifiée. Rejouable : create or replace, drop policy if exists.
-- À appliquer après 20261118100000_mise_en_service.sql.
begin;

-- =====================================================================
-- 1. Fiche acquéreur reliée à une transaction
--    SECURITY DEFINER conservé (commentaires et relance écrits quelle que soit la RLS de clients),
--    mais la fonction n'agit plus pour le compte de quelqu'un qui n'a pas de droit sur la fiche.
-- =====================================================================

-- L'appelant peut-il modifier cette fiche ? Propriétaire, son manager, ou admin.
-- Hors session utilisateur (éditeur SQL, service_role) : oui.
create or replace function public.can_manage_client_fiche(p_owner uuid)
returns boolean
language sql
stable
security definer
set search_path = pg_catalog, public
as $$
  select auth.uid() is null
      or public.is_admin(auth.uid())
      or (p_owner is not null and (p_owner = auth.uid() or public.is_manager_of(auth.uid(), p_owner)))
$$;

revoke all on function public.can_manage_client_fiche(uuid) from public, anon;
grant execute on function public.can_manage_client_fiche(uuid) to authenticated;

create or replace function public.buyer_fiche_transition(
  p_tx uuid, p_action text, p_date date default null, p_next_due date default null, p_reason text default null
)
returns void
language plpgsql
security definer
set search_path = pg_catalog, public
as $$
declare
  v_tx    public.transactions;
  v_buyer public.clients;
  v_today date := (now() at time zone 'Europe/Paris')::date;
  v_label text;
  v_days  integer;
begin
  if p_action not in ('promise', 'deed', 'cancel') then
    raise exception 'Action inconnue : %', p_action;
  end if;

  select * into v_tx from public.transactions where id = p_tx;
  if not found or v_tx.kind <> 'sale' or v_tx.buyer_client_id is null then
    return;
  end if;
  if not public.can_edit_transaction(p_tx) then
    raise exception 'Fiche acquéreur non modifiable (transaction validée ou droits insuffisants)';
  end if;

  -- L'action doit correspondre à l'état réel de la transaction : un appel direct ne peut pas
  -- « signer » une promesse ni annuler une fiche dont la transaction est toujours en cours.
  if (p_action = 'promise' and v_tx.status <> 'in_progress')
     or (p_action = 'deed' and v_tx.status not in ('cashed', 'signed'))
     or (p_action = 'cancel' and v_tx.status <> 'cancelled') then
    raise exception 'Action impossible : elle ne correspond pas à l''état de la transaction';
  end if;

  select * into v_buyer from public.clients where id = v_tx.buyer_client_id for update;
  if not found or v_buyer.category <> 'buyer' then
    return;
  end if;

  v_label := public.property_label(v_tx.property_id);

  if p_action = 'promise' then
    if v_buyer.status = 'closed' or v_buyer.deal_stage = 'sous_promesse' then
      return;
    end if;
    if not public.can_manage_client_fiche(v_buyer.owner_id) then
      raise exception 'La fiche de cet acquéreur est suivie par un autre commercial : seul son propriétaire, son manager ou un administrateur peut la relier à une vente';
    end if;
    select s.seller_promise_days into v_days from public.app_settings s order by s.id limit 1;
    update public.clients set
      deal_stage       = 'sous_promesse',
      next_due_date    = coalesce(p_next_due, coalesce(p_date, v_today) + coalesce(v_days, 30)),
      next_due_source  = 'auto',
      next_followup_at = null
    where id = v_buyer.id;
    insert into public.client_comments (client_id, body, author_id) values (
      v_buyer.id,
      'Sous promesse depuis le ' || to_char(coalesce(p_date, v_today), 'DD/MM/YYYY')
        || coalesce(' (' || v_label || ')', '') || '.',
      auth.uid()
    );

  elsif p_action = 'deed' then
    if p_date is null then
      raise exception 'La date de l''acte est obligatoire';
    end if;
    if not public.can_manage_client_fiche(v_buyer.owner_id) then
      raise exception 'La fiche de cet acquéreur est suivie par un autre commercial : seul son propriétaire, son manager ou un administrateur peut enregistrer l''acte';
    end if;
    select s.after_first_days into v_days from public.app_settings s order by s.id limit 1;
    -- Fiche acquéreur close choisie comme acquéreur : rouverte en après-vente, clôture effacée
    update public.clients set
      category          = 'after',
      status            = 'active',
      deal_stage        = null,
      closure_reason    = case when status = 'closed' then null else closure_reason end,
      closed_at         = case when status = 'closed' then null else closed_at end,
      closed_by         = case when status = 'closed' then null else closed_by end,
      source_client_id  = coalesce(v_tx.seller_client_id, source_client_id),
      after_address     = coalesce(v_label, after_address),
      sale_completed_at = p_date,
      next_due_date     = coalesce(p_next_due, p_date + coalesce(v_days, 45)),
      next_due_source   = 'auto',
      next_followup_at  = null
    where id = v_buyer.id;
    insert into public.client_comments (client_id, body, author_id) values (
      v_buyer.id,
      'Acte signé le ' || to_char(p_date, 'DD/MM/YYYY') || coalesce(' (' || v_label || ')', '')
        || ' : fiche passée en après-vente.',
      auth.uid()
    );

  else -- cancel
    if v_buyer.deal_stage is distinct from 'sous_promesse'
       or exists (
         select 1 from public.transactions t
         where t.buyer_client_id = v_buyer.id and t.status = 'in_progress' and t.id <> p_tx
       ) then
      return;
    end if;
    if not public.can_manage_client_fiche(v_buyer.owner_id) then
      raise exception 'La fiche de cet acquéreur est suivie par un autre commercial : seul son propriétaire, son manager ou un administrateur peut annuler cette promesse';
    end if;
    select s.buyer_repeat_days into v_days from public.app_settings s order by s.id limit 1;
    update public.clients set
      deal_stage       = null,
      next_due_date    = v_today + coalesce(v_days, 21),
      next_due_source  = 'auto',
      next_followup_at = null
    where id = v_buyer.id;
    insert into public.client_comments (client_id, body, author_id) values (
      v_buyer.id,
      'Promesse annulée' || coalesce(' : ' || nullif(btrim(p_reason), ''), '') || '.',
      auth.uid()
    );
  end if;
end;
$$;

revoke all on function public.buyer_fiche_transition(uuid, text, date, date, text) from public, anon;
grant execute on function public.buyer_fiche_transition(uuid, text, date, date, text) to authenticated;

-- =====================================================================
-- 2. Vente actée : annulation réservée à l'admin, fiches remises en état, pas de commission orpheline
--    Les commissions suivent le statut : refresh_commissions les supprime dès que la transaction
--    n'est plus « cashed » / « signed », et la suppression d'une transaction les supprime en cascade.
--    Une location n'engage aucune fiche : son annulation par son créateur reste possible.
-- =====================================================================

-- Trigger transactions : identique au 08/11, plus les règles de la vente actée (tous les chemins :
-- mise à jour directe, RPC, fonctions SECURITY DEFINER exécutées pour un utilisateur connecté).
create or replace function public.protect_acted_transaction()
returns trigger
language plpgsql
set search_path = pg_catalog, public
as $$
declare
  v_skip text[] := array['updated_at', 'fees_ht', 'seller_client_id', 'buyer_client_id'];
begin
  if tg_op <> 'DELETE' and new.validated_at is not null
     and (tg_op = 'INSERT' or old.validated_at is null)
     and new.status not in ('cashed', 'signed') then
    raise exception 'Une promesse ne peut pas être validée : la validation se fait après l''acte signé (ou la signature du bail)';
  end if;

  -- Vente actée, pour tout utilisateur connecté (opérations serveur et éditeur SQL non concernés)
  if auth.uid() is not null and tg_op in ('UPDATE', 'DELETE')
     and old.kind = 'sale' and old.status in ('cashed', 'signed') then
    if tg_op = 'DELETE' then
      raise exception 'Vente actée : annulez-la d''abord (ou rouvrez le dossier vendeur) avant de la supprimer';
    end if;
    if new.kind is distinct from old.kind then
      raise exception 'Le type d''une vente actée ne peut pas être modifié';
    end if;
    if new.status = 'in_progress' then
      raise exception 'Une vente actée ne peut pas redevenir une promesse : demandez son annulation à l''administrateur';
    end if;
    if new.status = 'cancelled' and not public.is_admin(auth.uid()) then
      raise exception 'Vente actée : l''annulation est réservée à l''administrateur (elle remet les fiches du vendeur et de l''acquéreur en état)';
    end if;
  end if;

  if tg_op = 'INSERT' or auth.uid() is null or public.is_admin(auth.uid()) or old.validated_at is null then
    if tg_op = 'DELETE' then
      return old;
    end if;
    return new;
  end if;

  if tg_op = 'UPDATE'
     and (to_jsonb(new) - v_skip) = (to_jsonb(old) - v_skip)
     and (new.seller_client_id is null or new.seller_client_id = old.seller_client_id)
     and (new.buyer_client_id is null or new.buyer_client_id = old.buyer_client_id) then
    return new;
  end if;

  raise exception 'Transaction validée par l''administrateur : modification réservée à l''administrateur';
end;
$$;

drop trigger if exists protect_acted_transaction on public.transactions;
create trigger protect_acted_transaction
  before insert or update or delete on public.transactions
  for each row execute function public.protect_acted_transaction();

-- Suppression : admin, ou créateur tant que la transaction n'est ni validée ni une vente actée
drop policy if exists "transactions delete" on public.transactions;
create policy "transactions delete" on public.transactions
  for delete to authenticated
  using (
    public.is_admin(auth.uid())
    or (created_by = auth.uid() and validated_at is null
        and not (kind = 'sale' and status in ('cashed', 'signed')))
  );

-- Admin : fiche de l'acquéreur d'une vente actée qui vient d'être annulée (même traitement que la
-- réouverture du dossier vendeur). Les reprises d'historique sont ignorées : leur « acquéreur » est
-- la fiche d'origine de la commission, qui ne doit pas être close.
create or replace function public.undo_cancelled_sale_buyer(p_tx uuid)
returns void
language plpgsql
security definer
set search_path = pg_catalog, public
as $$
declare
  v_tx public.transactions;
begin
  if not public.is_admin(auth.uid()) then
    raise exception 'Réservé aux administrateurs';
  end if;
  select * into v_tx from public.transactions where id = p_tx;
  if not found or v_tx.kind <> 'sale' or v_tx.status <> 'cancelled' or v_tx.buyer_client_id is null
     or coalesce(v_tx.notes, '') like '%[reprise-historique client:%' then
    return;
  end if;
  perform public.undo_sale_buyer_fiche(v_tx.buyer_client_id, v_tx.seller_client_id);
end;
$$;

revoke all on function public.undo_cancelled_sale_buyer(uuid) from public, anon;
grant execute on function public.undo_cancelled_sale_buyer(uuid) to authenticated;

-- cancel_transaction : identique au 08/11 pour une promesse ou une location ; vente actée :
--   non-admin → refus ;
--   admin, fiche vendeur close par cette vente → renvoi vers « Rouvrir le dossier » (reopen_client),
--     seul parcours qui rouvre le vendeur, annule la vente et traite l'acquéreur ensemble ;
--   admin, sinon → annulation et remise en état de la fiche de l'acquéreur.
create or replace function public.cancel_transaction(p_id uuid, p_reason text)
returns void
language plpgsql
security invoker
set search_path = pg_catalog, public
as $$
declare
  v_tx    public.transactions;
  v_acted boolean;
begin
  if nullif(btrim(p_reason), '') is null then
    raise exception 'Le motif d''annulation est obligatoire';
  end if;

  select * into v_tx from public.transactions where id = p_id;
  if not found then
    raise exception 'Transaction introuvable';
  end if;
  if p_id is not null and not public.is_admin(auth.uid()) and public.transaction_locked(p_id) then
    raise exception 'Transaction validée par l''administrateur : modification réservée à l''administrateur';
  end if;

  if v_tx.status = 'cancelled' then
    raise exception 'Transaction déjà annulée';
  end if;

  v_acted := v_tx.kind = 'sale' and v_tx.status in ('cashed', 'signed');

  if v_acted then
    if not public.is_admin(auth.uid()) then
      raise exception 'Vente actée : l''annulation est réservée à l''administrateur (elle remet les fiches du vendeur et de l''acquéreur en état)';
    end if;
    if v_tx.seller_client_id is not null and exists (
         select 1 from public.clients c
         where c.id = v_tx.seller_client_id and c.category = 'seller' and c.status = 'closed'
           and (c.deal_stage = 'vendu' or c.sale_result = 'vendu_avec_nous')
       ) then
      raise exception 'Cette vente a clôturé la fiche du vendeur : utilisez « Rouvrir le dossier » sur la fiche vendeur, qui annule la vente et remet les fiches en état';
    end if;
  end if;

  update public.transactions
     set status = 'cancelled', cancelled_at = now(), cancel_reason = btrim(p_reason)
   where id = p_id;
  if not found then
    raise exception 'Annulation refusée (transaction validée ou droits insuffisants)';
  end if;

  if v_acted then
    perform public.undo_cancelled_sale_buyer(p_id);
    return;
  end if;

  if v_tx.seller_client_id is not null
     and v_tx.status = 'in_progress'
     and not exists (
       select 1 from public.transactions t
       where t.seller_client_id = v_tx.seller_client_id and t.status = 'in_progress' and t.id <> p_id
     ) then
    insert into public.client_comments (client_id, body, author_id)
    select v_tx.seller_client_id, 'Promesse annulée : ' || btrim(p_reason) || '.', auth.uid()
    from public.clients c
    where c.id = v_tx.seller_client_id and c.deal_stage = 'sous_promesse' and c.status <> 'closed';

    -- Trigger : relance = aujourd'hui + délai vendeur (le commentaire ci-dessus suffit)
    perform set_config('kit.phase_action_comment', 'on', true);
    update public.clients set deal_stage = 'mandat'
     where id = v_tx.seller_client_id and deal_stage = 'sous_promesse' and status <> 'closed';
  end if;

  if v_tx.status = 'in_progress' then
    perform public.buyer_fiche_transition(p_id, 'cancel', null, null, p_reason);
  end if;
end;
$$;

revoke all on function public.cancel_transaction(uuid, text) from public, anon;
grant execute on function public.cancel_transaction(uuid, text) to authenticated;

-- =====================================================================
-- 3. Réglages de rémunération : pas de type ni de taux sans date d'ouverture
--    (sans date, toutes les ventes passées du commercial ouvriraient une commission)
-- =====================================================================

create or replace function public.save_compensation_settings(
  p_user_id uuid,
  p_compensation_type text,
  p_rate_entree numeric,
  p_rate_sortie numeric,
  p_agent_vat_rate numeric,
  p_opening_balance numeric,
  p_opening_balance_date date,
  p_reprice boolean default false
)
returns void
language plpgsql
security definer
set search_path = pg_catalog, public
as $$
declare
  v_tx uuid;
begin
  if not public.is_admin(auth.uid()) then
    raise exception 'Réservé aux administrateurs';
  end if;

  if p_opening_balance_date is null
     and (nullif(p_compensation_type, '') is not null or p_rate_entree is not null or p_rate_sortie is not null) then
    raise exception 'La date d''ouverture est obligatoire dès qu''un type ou un taux est renseigné : sans elle, toutes les ventes passées du commercial ouvriraient une commission';
  end if;

  update public.profiles set
    compensation_type    = nullif(p_compensation_type, ''),
    rate_entree          = p_rate_entree,
    rate_sortie          = p_rate_sortie,
    agent_vat_rate       = coalesce(p_agent_vat_rate, 20),
    opening_balance      = coalesce(p_opening_balance, 0),
    opening_balance_date = p_opening_balance_date
  where id = p_user_id;
  if not found then
    raise exception 'Utilisateur introuvable';
  end if;

  for v_tx in
    select distinct tp.transaction_id
    from public.transaction_participants tp
    join public.transactions t on t.id = tp.transaction_id
    where tp.user_id = p_user_id and t.status in ('cashed', 'signed')
  loop
    perform public.refresh_commissions(v_tx, p_reprice, null, p_user_id);
  end loop;
end;
$$;

revoke all on function public.save_compensation_settings(uuid, text, numeric, numeric, numeric, numeric, date, boolean)
  from public, anon;
grant execute on function public.save_compensation_settings(uuid, text, numeric, numeric, numeric, numeric, date, boolean)
  to authenticated;

-- =====================================================================
-- 4. Fonctions de lecture : contrôle de l'appelant
-- =====================================================================

-- Type de rémunération : le sien, ou celui d'un commercial dont on peut lire la rémunération
create or replace function public.compensation_type_of(p_user uuid)
returns text
language sql
stable
security definer
set search_path = pg_catalog, public
as $$
  select p.compensation_type from public.profiles p
  where p.id = p_user
    and (auth.uid() is null or p_user = auth.uid() or public.can_read_compensation(p_user))
$$;

revoke all on function public.compensation_type_of(uuid) from public, anon;
grant execute on function public.compensation_type_of(uuid) to authenticated;

-- Total des parts (y compris les lignes que l'appelant ne voit pas) : transaction lisible seulement
create or replace function public.transaction_shares_total(p_tx uuid)
returns numeric
language sql
stable
security definer
set search_path = pg_catalog, public
as $$
  select coalesce(sum(tp.share_pct), 0) from public.transaction_participants tp
  where tp.transaction_id = p_tx
    and (auth.uid() is null or public.can_read_transaction(p_tx))
$$;

revoke all on function public.transaction_shares_total(uuid) from public, anon;
grant execute on function public.transaction_shares_total(uuid) to authenticated;

-- =====================================================================
-- 5. Droit d'exécution : ni public ni anon sur les fonctions SECURITY DEFINER de la v4
--    (déjà posé par chaque migration, répété ici pour toutes ; les quatre fonctions de trigger
--    n'avaient pas de révocation). Les droits de « authenticated » ne sont pas modifiés.
-- =====================================================================

revoke all on function public.on_seller_phase_change() from public, anon;
revoke all on function public.on_seller_phase_comment() from public, anon;
revoke all on function public.on_transaction_commissions() from public, anon;
revoke all on function public.check_payment() from public, anon;

revoke all on function public.is_manager_of(uuid, uuid) from public, anon;
revoke all on function public.transaction_has_participant(uuid, uuid, boolean) from public, anon;
revoke all on function public.can_read_transaction(uuid) from public, anon;
revoke all on function public.can_edit_transaction(uuid) from public, anon;
revoke all on function public.can_edit_property(uuid) from public, anon;
revoke all on function public.transaction_locked(uuid) from public, anon;
revoke all on function public.seller_phase_next_due(text, date) from public, anon;
revoke all on function public.is_active_user(uuid) from public, anon;
revoke all on function public.validate_transaction(uuid) from public, anon;
revoke all on function public.recalculate_transaction_commissions(uuid) from public, anon;
revoke all on function public.set_participant_rate(uuid, numeric) from public, anon;
revoke all on function public.set_compensation_visible(uuid, boolean) from public, anon;
revoke all on function public.reopen_client(uuid, text, boolean) from public, anon;
revoke all on function public.can_read_compensation(uuid) from public, anon;
revoke all on function public.compensation_settings() from public, anon;
revoke all on function public.can_read_invoice_folder(text) from public, anon;
-- Fonctions internes : jamais appelables par un utilisateur
revoke all on function public.refresh_commissions(uuid, boolean, uuid, uuid) from public, anon, authenticated;
revoke all on function public.undo_sale_buyer_fiche(uuid, uuid) from public, anon, authenticated;

commit;


-- =====================================================================================
-- Migration 17/17 : 20261120100000_arrondis_parts.sql
-- =====================================================================================
do $notice$ begin raise notice 'Migration 17/17 : 20261120100000_arrondis_parts.sql'; end $notice$;

-- 2026-11-20 : Arrondi des parts d'une transaction.
--   Avant : chaque part était arrondie séparément (round(base × part / 100, 2)). Une base de
--   12 966,67 € répartie 50/50 donnait deux parts de 6 483,34 €, soit 12 966,68 € au total.
--   Après : chaque part est arrondie au centime, puis l'écart avec le total attendu
--   (base × somme des parts / 100, donc la base elle-même à 100 %) est attribué à UNE ligne :
--   la plus grande part ; à égalité, la sortie avant l'entrée, puis le plus grand user_id.
--   Les parts (commission_entries.base_ht) totalisent ainsi toujours exactement la base.
--   La commission reste calculée sur la part ainsi répartie : round(base_ht × taux / 100, 2).
--   Même règle que le front : src/lib/transactions.js, participantAmounts.
--
--   A. refresh_commissions : seul le calcul de la part change (le reste est identique au 04/11).
--   B. Recalcul des transactions qui ont déjà des commissions (taux, type et TVA figés conservés ;
--      seuls les montants peuvent bouger, d'un centime). Aucune ligne n'est créée pour une
--      transaction qui n'en avait pas.
-- Rejouable : create or replace ; le recalcul donne le même résultat à chaque passage.
-- Doit passer après 20261118110000_securite_avant_prod.sql.
begin;

-- =====================================================================
-- A. Recalcul des commissions d'une transaction (fonction interne)
-- =====================================================================

create or replace function public.refresh_commissions(
  p_tx uuid, p_reprice boolean default false, p_only_participant uuid default null, p_only_user uuid default null
)
returns void
language plpgsql
security definer
set search_path = pg_catalog, public
as $$
declare
  v_tx     public.transactions;
  v_net    numeric;
  v_earned date;
  r        record;
  v_old    public.commission_entries;
  v_has    boolean;
  v_rate   numeric;
  v_type   text;
  v_vat    numeric;
  v_base   numeric;
  v_ht     numeric;
begin
  select * into v_tx from public.transactions where id = p_tx;
  if not found or v_tx.status not in ('cashed', 'signed') then
    delete from public.commission_entries where transaction_id = p_tx;
    return;
  end if;

  v_earned := coalesce(v_tx.deed_date, v_tx.fees_received_at, v_tx.created_at::date);
  v_net := round(
    coalesce(v_tx.fees_ht, 0)
    - coalesce((select sum(d.amount_ht) from public.transaction_deductions d where d.transaction_id = p_tx), 0),
    2
  );

  for r in
    -- Parts de TOUS les participants de la transaction (même ceux sans type ni taux), pour que
    -- l'écart de centimes soit attribué de la même façon quel que soit le participant recalculé.
    with parts as (
      select
        tp.id,
        round(v_net * tp.share_pct / 100, 2) as part,
        round(v_net * sum(tp.share_pct) over () / 100, 2)
          - sum(round(v_net * tp.share_pct / 100, 2)) over () as ecart,
        row_number() over (order by tp.share_pct desc, tp.side desc, tp.user_id desc, tp.id desc) as rang
      from public.transaction_participants tp
      where tp.transaction_id = p_tx
    )
    select tp.id, tp.user_id, tp.side, tp.share_pct, tp.rate_override,
           pr.compensation_type, pr.rate_entree, pr.rate_sortie, pr.agent_vat_rate, pr.opening_balance_date,
           pa.part + case when pa.rang = 1 then pa.ecart else 0 end as base_ht
    from public.transaction_participants tp
    join parts pa on pa.id = tp.id
    join public.profiles pr on pr.id = tp.user_id
    where tp.transaction_id = p_tx
  loop
    if r.opening_balance_date is not null and v_earned < r.opening_balance_date then
      delete from public.commission_entries where participant_id = r.id;
      continue;
    end if;

    select * into v_old from public.commission_entries where participant_id = r.id;
    v_has := found;

    if v_has and not (
      p_reprice
      and (p_only_participant is null or p_only_participant = r.id)
      and (p_only_user is null or p_only_user = r.user_id)
    ) then
      v_type := v_old.compensation_type;
      v_rate := coalesce(r.rate_override, v_old.rate);
      v_vat  := v_old.vat_rate;
    else
      v_type := r.compensation_type;
      v_rate := coalesce(r.rate_override, case r.side when 'entree' then r.rate_entree else r.rate_sortie end);
      v_vat  := case when r.compensation_type = 'agent_tva' then coalesce(r.agent_vat_rate, 20) else 0 end;
    end if;

    if v_type is null or v_rate is null then
      delete from public.commission_entries where participant_id = r.id;
      continue;
    end if;

    v_base := r.base_ht;
    v_ht   := round(v_base * v_rate / 100, 2);

    insert into public.commission_entries (
      user_id, transaction_id, participant_id, side, base_ht, rate, amount_ht, vat_rate, amount_due,
      compensation_type, earned_at
    ) values (
      r.user_id, p_tx, r.id, r.side, v_base, v_rate, v_ht, v_vat, round(v_ht * (1 + v_vat / 100), 2),
      v_type, v_earned
    )
    on conflict (participant_id) do update set
      user_id           = excluded.user_id,
      side              = excluded.side,
      base_ht           = excluded.base_ht,
      rate              = excluded.rate,
      amount_ht         = excluded.amount_ht,
      vat_rate          = excluded.vat_rate,
      amount_due        = excluded.amount_due,
      compensation_type = excluded.compensation_type,
      earned_at         = excluded.earned_at,
      updated_at        = now();
  end loop;
end;
$$;

-- Fonction interne : jamais appelable par un utilisateur (inchangé)
revoke all on function public.refresh_commissions(uuid, boolean, uuid, uuid) from public, anon, authenticated;

-- =====================================================================
-- B. Recalcul des commissions existantes avec la nouvelle répartition (taux figés conservés)
-- =====================================================================

do $$
declare
  v_tx uuid;
begin
  for v_tx in select distinct e.transaction_id from public.commission_entries e loop
    perform public.refresh_commissions(v_tx);
  end loop;
end;
$$;

commit;


-- =====================================================================================
-- Fin : cette ligne ne s'affiche que si les 17 migrations sont passées.
-- =====================================================================================
select 'Les 17 migrations sont appliquées' as resultat;
