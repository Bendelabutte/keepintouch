-- supabase/deploy/controles.sql
-- Vérifications finales de la mise en production de Keepintouch 4.0 (DEPLOY.md, § 2.1 étape 5 et § 2.2 étape 3).
-- UNE seule requête, en LECTURE SEULE : elle ne modifie rien. À lancer après supabase/deploy/tout.sql.
--
-- Mode d'emploi : tout sélectionner, copier, coller dans une nouvelle requête de l'éditeur SQL Supabase, « Run ».
-- Résultat : un tableau controle / attendu / obtenu / ok.
--   ok = true  : conforme.
--   ok = false : écart, s'arrêter et diagnostiquer avec les requêtes détaillées V… de l'annexe de DEPLOY.md.
--   ok = vide  : information à lire (pas de valeur attendue simple).
--
-- Si la requête échoue avec « does not exist », les 17 migrations ne sont pas toutes appliquées :
-- lancer la requête V0 de l'annexe de DEPLOY.md pour savoir où l'on en est.
--
-- Valeurs attendues propres à la bascule de production (à adapter pour une autre base, DEV par exemple) :
--   7 reprises d'historique ; CA HT 2026 = 113 246,65 € ; empreinte des relances relevée avant la bascule.

with c (n, controle, attendu, obtenu, ok) as (

  -- ------------------------------------------------------------------ Reprise de l'historique (V2)
  select 10, 'Reprise : transactions « reprise-historique »'::text, '7'::text, v::text, v = 7
  from (select count(*) as v from public.transactions where notes like '%[reprise-historique client:%') s

  union all
  select 11, 'Reprise : fiches reprises en double', '0', v::text, v = 0
  from (
    select count(*) as v from (
      select substring(notes from 'client:([0-9a-f-]{36})') as fiche
      from public.transactions where notes like '%[reprise-historique client:%'
      group by 1 having count(*) > 1
    ) d
  ) s

  union all
  select 12, 'Reprise : transactions non validées', '0', v::text, v = 0
  from (
    select count(*) as v from public.transactions
    where notes like '%[reprise-historique client:%' and validated_at is null
  ) s

  union all
  select 13, 'Reprise : transactions sans date d''acte (information, § 1.3)', null, v::text, null::boolean
  from (
    select count(*) as v from public.transactions
    where notes like '%[reprise-historique client:%' and deed_date is null
  ) s

  -- ------------------------------------------------------------------ CA HT 2026, vue « Tous » (V13)
  union all
  select 20, 'CA HT 2026, vue « Tous »', '113246.65 (à 0,05 € près)', v::text, abs(v - 113246.65) <= 0.05
  from (
    select coalesce(round(sum(fees_ht), 2), 0) as v from public.transactions
    where status <> 'cancelled' and fees_received_at >= '2026-01-01' and fees_received_at < '2027-01-01'
  ) s

  union all
  select 21, 'CA HT 2026 : nombre de transactions comptées (information)', null, v::text, null::boolean
  from (
    select count(*) as v from public.transactions
    where status <> 'cancelled' and fees_received_at >= '2026-01-01' and fees_received_at < '2027-01-01'
  ) s

  -- ------------------------------------------------------------------ Rémunération vide (V7)
  union all
  select 30, 'Rémunération : commissions (commission_entries)', '0', v::text, v = 0
  from (select count(*) as v from public.commission_entries) s

  union all
  select 31, 'Rémunération : salaires et paiements (payments)', '0', v::text, v = 0
  from (select count(*) as v from public.payments) s

  union all
  select 32, 'Rémunération : factures (invoices)', '0', v::text, v = 0
  from (select count(*) as v from public.invoices) s

  union all
  select 33, 'Rémunération : commerciaux déjà paramétrés', '0', v::text, v = 0
  from (
    select count(*) as v from public.profiles
    where compensation_type is not null or opening_balance <> 0 or opening_balance_date is not null
  ) s

  -- ------------------------------------------------------------------ Relances des fiches actives (V5)
  union all
  select 40, 'Relances : empreinte des fiches actives (identique à celle d''avant la bascule)',
         'f81277d49808377373848fdbc5a6af76', v, v = 'f81277d49808377373848fdbc5a6af76'
  from (
    select md5(string_agg(id::text || coalesce(next_due_date::text, ''), ',' order by id)) as v
    from public.clients where status <> 'closed'
  ) s

  union all
  select 41, 'Relances : fiches actives (information, à comparer au pré-contrôle V5)', null,
         actives::text || ' fiches actives, ' || avec::text || ' avec relance, du '
           || coalesce(premiere::text, '—') || ' au ' || coalesce(derniere::text, '—'),
         null::boolean
  from (
    select count(*) as actives, count(next_due_date) as avec,
           min(next_due_date) as premiere, max(next_due_date) as derniere
    from public.clients where status <> 'closed'
  ) s

  -- ------------------------------------------------------------------ Interrupteurs fermés (V12)
  union all
  select 50, 'Interrupteur : module Transactions ouvert', 'false', coalesce(v::text, 'aucune ligne dans app_settings'), v = false
  from (select bool_or(modules_transactions_visible) as v from public.app_settings) s

  union all
  select 51, 'Interrupteur : commerciaux dont la rémunération est visible', '0', v::text, v = 0
  from (select count(*) as v from public.profiles where compensation_visible) s

  union all
  select 52, 'Interrupteur : compensation_settings() renvoie compensation_visible', 'true', coalesce(v::text, 'fonction absente'), v
  from (
    select bool_and(pg_get_function_result(oid) like '%compensation_visible%') as v from pg_proc
    where pronamespace = 'public'::regnamespace and proname = 'compensation_settings'
  ) s

  -- ------------------------------------------------------------------ Corrections de sécurité (V14, V3)
  union all
  select 60, 'Sécurité : fonctions à privilèges exécutables sans être connecté',
         'aucune (une fonction antérieure à la v4, par exemple is_admin, n''est pas une anomalie)',
         coalesce(liste, 'aucune'), case when nb = 0 then true end
  from (
    select count(*) as nb, string_agg(p.oid::regprocedure::text, ', ' order by p.oid::regprocedure::text) as liste
    from pg_proc p
    where p.pronamespace = 'public'::regnamespace and p.prosecdef
      and has_function_privilege('anon', p.oid, 'execute')
  ) s

  union all
  select 61, 'Sécurité : undo_sale_buyer_fiche appelable par un utilisateur connecté', 'false', v::text, v = false
  from (
    select has_function_privilege('authenticated', 'public.undo_sale_buyer_fiche(uuid,uuid)', 'execute') as v
  ) s

  union all
  select 62, 'Sécurité : refresh_commissions appelable par un utilisateur connecté', 'false', v::text, v = false
  from (
    select has_function_privilege('authenticated', 'public.refresh_commissions(uuid,boolean,uuid,uuid)', 'execute') as v
  ) s

  union all
  select 63, 'Sécurité : fiche acquéreur réservée à son propriétaire, son manager ou l''admin', 'true',
         coalesce(v::text, 'fonction absente'), v
  from (
    select bool_and(prosrc like '%can_manage_client_fiche%') as v from pg_proc
    where pronamespace = 'public'::regnamespace and proname = 'buyer_fiche_transition'
  ) s

  union all
  select 64, 'Sécurité : date d''ouverture obligatoire dans les réglages de rémunération', 'true',
         coalesce(v::text, 'fonction absente'), v
  from (
    select bool_and(prosrc like '%ouverture est obligatoire%') as v from pg_proc
    where pronamespace = 'public'::regnamespace and proname = 'save_compensation_settings'
  ) s

  union all
  select 65, 'Sécurité : annulation d''une vente actée réservée à l''admin', 'true',
         coalesce(v::text, 'fonction absente'), v
  from (
    select bool_and(prosrc like '%annulation est réservée%') as v from pg_proc
    where pronamespace = 'public'::regnamespace and proname = 'protect_acted_transaction'
  ) s

  union all
  select 66, 'Sécurité : la règle de suppression exclut les ventes actées (« cashed »)', 'true',
         coalesce(v::text, 'règle absente'), v
  from (
    select bool_and(qual like '%cashed%') as v from pg_policies
    where schemaname = 'public' and tablename = 'transactions' and policyname = 'transactions delete'
  ) s

  union all
  select 67, 'Sécurité : fonctions présentes en double (fichier rejoué hors de l''ordre)', '0',
         case when nb = 0 then '0' else nb::text || ' : ' || liste end, nb = 0
  from (
    select count(*) as nb, string_agg(proname, ', ' order by proname) as liste
    from (
      select proname::text as proname from pg_proc
      where pronamespace = 'public'::regnamespace
        and proname in ('record_promise', 'sign_promise_sale', 'cancel_transaction', 'reopen_client',
                        'save_transaction', 'save_transaction_with_buyer', 'close_client')
      group by proname having count(*) > 1
    ) d
  ) s

  -- ------------------------------------------------------------------ Arrondi des parts (V15)
  union all
  select 70, 'Arrondi : nouvelle répartition au centime en place (refresh_commissions)', 'true',
         coalesce(v::text, 'fonction absente'), v
  from (
    select bool_and(prosrc like '%ecart%') as v from pg_proc
    where pronamespace = 'public'::regnamespace and proname = 'refresh_commissions'
  ) s

  union all
  select 71, 'Arrondi : transactions dont les parts ne totalisent pas la base nette', '0', v::text, v = 0
  from (
    select count(*) as v
    from public.transactions t
    join lateral (
      select sum(e.base_ht) as parts, count(*) as lignes
      from public.commission_entries e where e.transaction_id = t.id
    ) e on e.lignes > 0
    left join lateral (
      select sum(d.amount_ht) as total from public.transaction_deductions d where d.transaction_id = t.id
    ) d on true
    where e.lignes = (select count(*) from public.transaction_participants tp where tp.transaction_id = t.id)
      and (select sum(tp.share_pct) from public.transaction_participants tp where tp.transaction_id = t.id) = 100
      and e.parts <> round(coalesce(t.fees_ht, 0) - coalesce(d.total, 0), 2)
  ) s

  -- ------------------------------------------------------------------ Commissions orphelines (V14)
  union all
  select 80, 'Commissions orphelines (transaction absente, annulée ou non actée)', '0', v::text, v = 0
  from (
    select count(*) as v
    from public.commission_entries e
    left join public.transactions t on t.id = e.transaction_id
    where t.id is null or t.status not in ('cashed', 'signed')
  ) s

  -- ------------------------------------------------------------------ Fiches par phase (information)
  union all
  select 90, 'Fiches en phase « ' || coalesce(deal_stage::text, '(vide)') || ' » (information)', null,
         count(*)::text || ' fiches, dont ' || (count(*) filter (where status <> 'closed'))::text || ' actives',
         null::boolean
  from public.clients
  group by deal_stage
)
select controle, attendu, obtenu, ok
from c
order by n, controle;
