-- =====================================================================================================================
-- Cockpit appels (FICLI) : statuts d'appel administrables (ajout, modification, suppression) — réservé aux administrateurs.
-- À exécuter UNE fois dans Supabase > SQL Editor. Migration additive : aucune fiche n'est modifiée par ce script.
--
-- 1. Table public.fificli_statuts : la liste des statuts de l'écran « Résultat de l'appel », reprise à l'identique
--    (mêmes valeurs stockées, même ordre). La « valeur » est la clé stockée dans suivi.statut : elle ne change jamais ;
--    l'administrateur modifie le LIBELLÉ affiché, la couleur et, pour un statut ajouté, s'il clôt la fiche.
-- 2. Garde-fou côté base : clé étrangère suivi.statut -> fificli_statuts.valeur. Un statut encore porté par des fiches
--    ne peut pas disparaître ; la suppression passe par fificli_statut_supprimer, qui exige un statut de remplacement.
-- 3. Les 5 statuts qui portent une règle du cockpit (À appeler = défaut, À rappeler = date de rappel, Fait, Doublon,
--    Ancien client = motif de sortie) sont « système » : renommables et recolorables, jamais supprimables.
-- 4. Fonctions appelées par la fonction Edge AVEC le jeton de la personne : la base vérifie elle-même le rôle admin
--    (auth.jwt()), trace au journal du cockpit et à l'historique des actions du portail.
-- =====================================================================================================================
begin;

-- ---------- 1. table des statuts ----------
create table if not exists public.fificli_statuts (
  valeur    text primary key check (char_length(valeur) between 1 and 60),
  libelle   text not null check (char_length(btrim(libelle)) between 2 and 40),
  ordre     integer not null default 0,
  ton       text not null default 'appeler' check (ton in ('appeler', 'rappeler', 'injoignable', 'fait', 'termine')),
  termine   boolean not null default false,          -- la fiche compte comme traitée (objectif, avancement)
  systeme   boolean not null default false,          -- porte une règle du cockpit : non supprimable, « termine » figé
  cree_le   timestamptz not null default now(),
  maj_le    timestamptz not null default now()
);
create unique index if not exists fificli_statuts_libelle_unique on public.fificli_statuts (lower(btrim(libelle)));

insert into public.fificli_statuts (valeur, libelle, ordre, ton, termine, systeme) values
  ('À appeler',                'À appeler',                1, 'appeler',     false, true),
  ('À rappeler',               'À rappeler',               2, 'rappeler',    false, true),
  ('Injoignable',              'Injoignable',              3, 'injoignable', false, false),
  ('Boudret',                  'Boudret',                  4, 'injoignable', false, false),
  ('Fait ✅',                  'Fait',                     5, 'fait',        true,  true),
  ('Doublon',                  'Doublon',                  6, 'termine',     true,  true),
  ('Ancien client (à sortir)', 'Ancien client (à sortir)', 7, 'termine',     true,  true)
on conflict (valeur) do nothing;

-- Même modèle que les autres tables du cockpit : aucun accès direct, tout passe par la fonction Edge.
alter table public.fificli_statuts enable row level security;
revoke all on public.fificli_statuts from anon, authenticated;

-- ---------- 2. garde-fou : une fiche ne peut porter qu'un statut existant ----------
-- Sécurité : un statut inconnu présent en base (saisie SQL manuelle) est ajouté à la liste au lieu de faire échouer le script.
insert into public.fificli_statuts (valeur, libelle, ordre, ton)
select distinct s.statut, left(s.statut, 40), 100, 'appeler'
  from public.suivi s
 where coalesce(s.statut, '') <> ''
   and not exists (select 1 from public.fificli_statuts f where f.valeur = s.statut)
on conflict do nothing;
update public.suivi set statut = null where statut = '';

do $$ begin
  if not exists (select 1 from pg_constraint where conname = 'suivi_statut_connu') then
    alter table public.suivi add constraint suivi_statut_connu
      foreign key (statut) references public.fificli_statuts (valeur) on update cascade on delete restrict;
  end if;
end $$;
create index if not exists suivi_statut_idx on public.suivi (statut);

-- ---------- 3. aides internes ----------
-- Administrateur du cockpit qui appelle (jeton validé par Supabase) ; sinon refus 42501.
create or replace function public.fificli_statuts_admin()
returns public.fificli_membres
language plpgsql stable security definer set search_path = '' as $$
declare v public.fificli_membres;
begin
  select m.* into v from public.fificli_membres m
   where m.email = lower(coalesce(auth.jwt() ->> 'email', '')) and m.actif limit 1;
  if v.email is null then raise exception 'Ce compte n''est pas autorisé à utiliser le cockpit.' using errcode = '42501'; end if;
  if v.role <> 'admin' then raise exception 'Seul un administrateur peut gérer les statuts.' using errcode = '42501'; end if;
  return v;
end $$;
revoke all on function public.fificli_statuts_admin() from public, anon, authenticated;

create or replace function public.fificli_statuts_liste()
returns jsonb language sql stable security definer set search_path = '' as $$
  select coalesce(jsonb_agg(jsonb_build_object('valeur', s.valeur, 'libelle', s.libelle, 'ordre', s.ordre, 'ton', s.ton,
                                               'termine', s.termine, 'systeme', s.systeme) order by s.ordre, s.libelle), '[]'::jsonb)
    from public.fificli_statuts s;
$$;
revoke all on function public.fificli_statuts_liste() from public, anon, authenticated;

-- Trace dans l'historique des actions du portail (si le portail est installé). origine 'outil' : action faite depuis le cockpit.
create or replace function public.fificli_statuts_tracer(p_action text, p_detail jsonb, p_avant jsonb, p_apres jsonb)
returns void language plpgsql security definer set search_path = '' as $$
begin
  if to_regclass('public.portail_admin_journal') is not null then
    insert into public.portail_admin_journal (action, cible_email, detail, avant, apres, origine)
    values (p_action, null, jsonb_strip_nulls(jsonb_build_object('outil', 'cockpit_appels') || coalesce(p_detail, '{}'::jsonb)),
            p_avant, p_apres, 'outil');
  end if;
end $$;
revoke all on function public.fificli_statuts_tracer(text, jsonb, jsonb, jsonb) from public, anon, authenticated;

-- ---------- 4. ajout / modification ----------
-- p_valeur null = nouveau statut (sa valeur stockée = son libellé). Sinon : modification du statut p_valeur.
create or replace function public.fificli_statut_enregistrer(p_valeur text, p_libelle text, p_ton text, p_termine boolean)
returns jsonb
language plpgsql security definer set search_path = '' as $$
declare
  v_moi     public.fificli_membres := public.fificli_statuts_admin();
  v_now     text := public.fificli_maintenant();
  v_lib     text := regexp_replace(btrim(coalesce(p_libelle, '')), '\s+', ' ', 'g');
  v_ton     text := coalesce(nullif(btrim(p_ton), ''), 'appeler');
  v_old     public.fificli_statuts;
  v_new     public.fificli_statuts;
begin
  if char_length(v_lib) < 2 or char_length(v_lib) > 40 then
    raise exception 'Le libellé doit contenir entre 2 et 40 caractères.' using errcode = '22023';
  end if;
  if v_ton not in ('appeler', 'rappeler', 'injoignable', 'fait', 'termine') then
    raise exception 'Couleur inconnue.' using errcode = '22023';
  end if;

  if p_valeur is null then
    -- création
    if exists (select 1 from public.fificli_statuts s where lower(btrim(s.libelle)) = lower(v_lib) or lower(s.valeur) = lower(v_lib)) then
      raise exception 'Un statut « % » existe déjà.', v_lib using errcode = '23505';
    end if;
    if (select count(*) from public.fificli_statuts) >= 20 then
      raise exception 'Vingt statuts au maximum : supprimez-en un avant d''en ajouter.' using errcode = '22023';
    end if;
    insert into public.fificli_statuts (valeur, libelle, ordre, ton, termine, systeme)
    values (v_lib, v_lib, coalesce((select max(ordre) from public.fificli_statuts), 0) + 1, v_ton, coalesce(p_termine, false), false)
    returning * into v_new;

    insert into public.journal (horodatage, auteur, action, cible, detail)
    values (v_now, v_moi.nom, 'Statut ajouté', v_lib, case when v_new.termine then 'clôt la fiche' else 'fiche à suivre' end);
    perform public.fificli_statuts_tracer('statut_appel_ajoute', jsonb_build_object('statut', v_lib), null,
                                          jsonb_build_object('libelle', v_lib, 'ton', v_ton, 'termine', v_new.termine));
  else
    -- modification
    select * into v_old from public.fificli_statuts s where s.valeur = p_valeur for update;
    if v_old.valeur is null then raise exception 'Ce statut n''existe plus.' using errcode = '22023'; end if;
    if exists (select 1 from public.fificli_statuts s
                where s.valeur <> p_valeur and (lower(btrim(s.libelle)) = lower(v_lib) or lower(s.valeur) = lower(v_lib))) then
      raise exception 'Un autre statut s''appelle déjà « % ».', v_lib using errcode = '23505';
    end if;
    update public.fificli_statuts s
       set libelle = v_lib, ton = v_ton,
           termine = case when s.systeme then s.termine else coalesce(p_termine, s.termine) end,   -- règle du cockpit : figée
           maj_le = now()
     where s.valeur = p_valeur
     returning * into v_new;

    if (v_old.libelle, v_old.ton, v_old.termine) is distinct from (v_new.libelle, v_new.ton, v_new.termine) then
      insert into public.journal (horodatage, auteur, action, cible, detail)
      values (v_now, v_moi.nom, 'Statut modifié', v_new.libelle,
              concat_ws(' ; ',
                case when v_old.libelle <> v_new.libelle then format('libellé « %s » → « %s »', v_old.libelle, v_new.libelle) end,
                case when v_old.ton <> v_new.ton then format('couleur %s → %s', v_old.ton, v_new.ton) end,
                case when v_old.termine <> v_new.termine then case when v_new.termine then 'clôt désormais la fiche' else 'ne clôt plus la fiche' end end));
      perform public.fificli_statuts_tracer('statut_appel_modifie', jsonb_build_object('statut', v_new.libelle),
        jsonb_build_object('libelle', v_old.libelle, 'ton', v_old.ton, 'termine', v_old.termine),
        jsonb_build_object('libelle', v_new.libelle, 'ton', v_new.ton, 'termine', v_new.termine));
    end if;
  end if;

  return jsonb_build_object('statut', to_jsonb(v_new), 'statuts', public.fificli_statuts_liste(), 'serveur_le', v_now);
end $$;

-- ---------- 5. suppression (avec remplacement si des fiches portent le statut) ----------
create or replace function public.fificli_statut_supprimer(p_valeur text, p_remplacement text default null)
returns jsonb
language plpgsql security definer set search_path = '' as $$
declare
  v_moi   public.fificli_membres := public.fificli_statuts_admin();
  v_now   text := public.fificli_maintenant();
  v_st    public.fificli_statuts;
  v_rep   public.fificli_statuts;
  v_n     integer;
begin
  select * into v_st from public.fificli_statuts s where s.valeur = p_valeur for update;
  if v_st.valeur is null then raise exception 'Ce statut n''existe plus.' using errcode = '22023'; end if;
  if v_st.systeme then
    raise exception 'Le statut « % » porte une règle du cockpit : il peut être renommé, pas supprimé.', v_st.libelle using errcode = '22023';
  end if;

  -- fiches concernées, verrouillées le temps de la transaction (aucune saisie concurrente ne peut s'intercaler)
  perform 1 from public.suivi s where s.statut = p_valeur for update;
  get diagnostics v_n = row_count;

  if v_n > 0 then
    if p_remplacement is null then
      raise exception 'Le statut « % » est porté par % fiche(s) : choisissez un statut de remplacement.', v_st.libelle, v_n
        using errcode = '23503', detail = v_n::text;
    end if;
    select * into v_rep from public.fificli_statuts s where s.valeur = p_remplacement;
    if v_rep.valeur is null or v_rep.valeur = p_valeur then
      raise exception 'Statut de remplacement invalide.' using errcode = '22023';
    end if;
    -- ces statuts exigent une information complémentaire (date, n° de doublon, motif) : pas de remplacement en masse
    if v_rep.valeur in ('À rappeler', 'Doublon', 'Ancien client (à sortir)') then
      raise exception 'Le statut « % » demande une information complémentaire : choisissez-en un autre pour le remplacement.', v_rep.libelle
        using errcode = '22023';
    end if;

    with maj as (
      update public.suivi s set statut = v_rep.valeur, maj_le = v_now
       where s.statut = p_valeur
       returning s.*
    )
    insert into public.historique (horodatage, auteur, type_fiche, code, donnees)
    select v_now, v_moi.nom, 'client', maj.code_client, to_jsonb(maj)::text from maj;
  end if;

  delete from public.fificli_statuts s where s.valeur = p_valeur;
  -- ordre recompacté (1, 2, 3…)
  update public.fificli_statuts s set ordre = r.n
    from (select valeur, row_number() over (order by ordre, libelle) as n from public.fificli_statuts) r
   where r.valeur = s.valeur and s.ordre <> r.n;

  insert into public.journal (horodatage, auteur, action, cible, detail)
  values (v_now, v_moi.nom, 'Statut supprimé', v_st.libelle,
          case when v_n > 0 then format('%s fiche%s passée%s à « %s »', v_n, case when v_n > 1 then 's' else '' end,
                                        case when v_n > 1 then 's' else '' end, v_rep.libelle)
               else 'aucune fiche concernée' end);
  perform public.fificli_statuts_tracer('statut_appel_supprime',
    jsonb_build_object('statut', v_st.libelle, 'fiches', v_n, 'remplacement', v_rep.libelle),
    jsonb_build_object('libelle', v_st.libelle), null);

  return jsonb_build_object('supprime', v_st.valeur, 'fiches', v_n, 'remplacement', v_rep.valeur,
                            'statuts', public.fificli_statuts_liste(), 'serveur_le', v_now);
end $$;

-- ---------- 6. ordre d'affichage ----------
create or replace function public.fificli_statuts_ordonner(p_valeurs text[])
returns jsonb
language plpgsql security definer set search_path = '' as $$
declare
  v_moi public.fificli_membres := public.fificli_statuts_admin();
  v_n   integer;
begin
  select count(*) into v_n from public.fificli_statuts;
  if cardinality(coalesce(p_valeurs, '{}')) <> v_n
     or (select count(distinct v) from unnest(p_valeurs) v where exists (select 1 from public.fificli_statuts s where s.valeur = v)) <> v_n then
    raise exception 'La liste a changé entre-temps : rechargez la page.' using errcode = '22023';
  end if;
  update public.fificli_statuts s set ordre = o.n, maj_le = now()
    from unnest(p_valeurs) with ordinality as o(v, n)
   where s.valeur = o.v and s.ordre <> o.n;
  insert into public.journal (horodatage, auteur, action, cible, detail)
  values (public.fificli_maintenant(), v_moi.nom, 'Statuts réordonnés', '',
          (select string_agg(s.libelle, ' · ' order by s.ordre) from public.fificli_statuts s));
  return jsonb_build_object('statuts', public.fificli_statuts_liste());
end $$;

-- appelables avec le jeton de la personne connectée (chaque fonction vérifie elle-même le rôle admin)
revoke all on function public.fificli_statut_enregistrer(text, text, text, boolean) from public, anon;
revoke all on function public.fificli_statut_supprimer(text, text) from public, anon;
revoke all on function public.fificli_statuts_ordonner(text[]) from public, anon;
grant execute on function public.fificli_statut_enregistrer(text, text, text, boolean) to authenticated;
grant execute on function public.fificli_statut_supprimer(text, text) to authenticated;
grant execute on function public.fificli_statuts_ordonner(text[]) to authenticated;

commit;

-- Vérification (lecture seule) : 7 statuts, clé étrangère en place, fonctions fermées aux visiteurs anonymes.
select (select count(*) from public.fificli_statuts) as statuts,
       (select count(*) from pg_constraint where conname = 'suivi_statut_connu') as garde_fou,
       (select bool_or(has_function_privilege('anon', p.oid, 'execute')) from pg_proc p
         where p.proname in ('fificli_statut_enregistrer', 'fificli_statut_supprimer', 'fificli_statuts_ordonner')) as anon_peut;
