-- =====================================================================
-- FeatClash : schéma Supabase (comptes facultatifs, stats par rappeur,
-- amis, invitations de duel)
-- À coller tel quel dans Supabase > SQL Editor > New query > Run
-- =====================================================================

-- 1) TABLES ------------------------------------------------------------

-- Un profil par compte (créé automatiquement à l'inscription, voir trigger plus bas)
create table if not exists public.profiles (
  id          uuid primary key references auth.users(id) on delete cascade,
  pseudo      text not null unique,
  friend_code text not null unique,          -- code ami à partager (6 caractères)
  avatar      jsonb not null default '{}'::jsonb,  -- {c,b,h,g,ch,gr,hp} : couleurs et accessoires
  created_at  timestamptz not null default now()
);

-- Stats d'un joueur sur un rappeur (une ligne par joueur et par rappeur)
-- Les niveaux (Initié, Connaisseur, Expert, GOAT) et les rappeurs préférés
-- sont calculés par le site à partir de ces chiffres.
create table if not exists public.rapper_stats (
  user_id    uuid not null references public.profiles(id) on delete cascade,
  rapper     text not null,
  played     int  not null default 0,        -- extraits joués (Blind Clash, Classé, Révisions, duel en ligne)
  correct    int  not null default 0,        -- bonnes réponses
  ms_total   bigint not null default 0,      -- somme des temps de réponse des bonnes réponses (ms)
  duel_wins  int  not null default 0,        -- points gagnés en Duel de sons (1 à 3 par vote)
  duel_seen  int  not null default 0,        -- nombre de duels où le rappeur est apparu
  tier       smallint check (tier between 0 and 4),  -- Tier List : 0 GOAT, 1 très bon, 2 bon, 3 mauvais, 4 nul, null = non classé
  updated_at timestamptz not null default now(),
  primary key (user_id, rapper)
);

-- Amitiés : une ligne par paire (demande en attente, puis acceptée)
create table if not exists public.friendships (
  id         uuid primary key default gen_random_uuid(),
  requester  uuid not null references public.profiles(id) on delete cascade,
  addressee  uuid not null references public.profiles(id) on delete cascade,
  status     text not null default 'pending' check (status in ('pending','accepted')),
  created_at timestamptz not null default now(),
  check (requester <> addressee)
);
-- empêche les doublons dans un sens ou dans l'autre
create unique index if not exists friendships_pair
  on public.friendships (least(requester, addressee), greatest(requester, addressee));

-- Invitations à un duel en ligne envoyées à un ami
create table if not exists public.invites (
  id         uuid primary key default gen_random_uuid(),
  from_user  uuid not null references public.profiles(id) on delete cascade,
  to_user    uuid not null references public.profiles(id) on delete cascade,
  room_code  text not null,
  status     text not null default 'pending' check (status in ('pending','accepted','declined')),
  created_at timestamptz not null default now()
);

-- 2) FONCTIONS ---------------------------------------------------------

-- Vrai si a et b sont amis (amitié acceptée)
create or replace function public.are_friends(a uuid, b uuid)
returns boolean language sql security definer set search_path = public stable as $$
  select exists (
    select 1 from public.friendships
    where status = 'accepted'
      and ((requester = a and addressee = b) or (requester = b and addressee = a))
  );
$$;

-- Crée le profil dès qu'un compte est créé (pseudo passé à l'inscription)
create or replace function public.handle_new_user()
returns trigger language plpgsql security definer set search_path = public as $$
declare p text := left(coalesce(nullif(trim(new.raw_user_meta_data->>'pseudo'), ''), 'Joueur'), 16);
begin
  begin
    insert into public.profiles (id, pseudo, friend_code)
    values (new.id, p, upper(substr(md5(random()::text || new.id::text), 1, 6)));
  exception when unique_violation then
    insert into public.profiles (id, pseudo, friend_code)
    values (new.id, left(p, 12) || floor(random() * 1000)::int,
            upper(substr(md5(random()::text || new.id::text || 'x'), 1, 6)));
  end;
  return new;
end $$;

drop trigger if exists on_auth_user_created on auth.users;
create trigger on_auth_user_created
  after insert on auth.users
  for each row execute function public.handle_new_user();

-- Le pseudo est-il libre ? (utilisé avant l'inscription)
create or replace function public.pseudo_available(p text)
returns boolean language sql security definer set search_path = public stable as $$
  select not exists (select 1 from public.profiles where lower(pseudo) = lower(trim(p)));
$$;
grant execute on function public.pseudo_available(text) to anon, authenticated;

-- Recherche d'un joueur par code ami exact ou début de pseudo (3 lettres minimum)
create or replace function public.find_profile(q text)
returns table (id uuid, pseudo text, avatar jsonb, friend_code text)
language sql security definer set search_path = public stable as $$
  select p.id, p.pseudo, p.avatar, p.friend_code
  from public.profiles p
  where p.id <> auth.uid()
    and (p.friend_code = upper(trim(q))
         or (length(trim(q)) >= 3 and lower(p.pseudo) like lower(trim(q)) || '%'))
  limit 10;
$$;
grant execute on function public.find_profile(text) to authenticated;

-- Ajoute des stats à un rappeur (le site envoie des différences, pas des totaux)
create or replace function public.merge_stats(
  p_rapper text, p_dp int, p_dc int, p_dms bigint, p_ddw int, p_ddn int,
  p_tier_set boolean, p_tier_val smallint
) returns void language plpgsql security invoker set search_path = public as $$
begin
  insert into public.rapper_stats (user_id, rapper, played, correct, ms_total, duel_wins, duel_seen, tier)
  values (auth.uid(), left(p_rapper, 60), greatest(p_dp,0), greatest(p_dc,0), greatest(p_dms,0),
          greatest(p_ddw,0), greatest(p_ddn,0), case when p_tier_set then p_tier_val else null end)
  on conflict (user_id, rapper) do update set
    played     = rapper_stats.played     + greatest(p_dp,0),
    correct    = rapper_stats.correct    + greatest(p_dc,0),
    ms_total   = rapper_stats.ms_total   + greatest(p_dms,0),
    duel_wins  = rapper_stats.duel_wins  + greatest(p_ddw,0),
    duel_seen  = rapper_stats.duel_seen  + greatest(p_ddn,0),
    tier       = case when p_tier_set then p_tier_val else rapper_stats.tier end,
    updated_at = now();
end $$;
grant execute on function public.merge_stats(text,int,int,bigint,int,int,boolean,smallint) to authenticated;

-- 3) SÉCURITÉ (Row Level Security) -------------------------------------
-- Règle de base : sans compte, aucun accès. Avec un compte :
--   - profils : pseudo, avatar et code ami visibles par les joueurs connectés
--   - stats   : visibles uniquement par leur propriétaire et par ses amis
--   - amitiés et invitations : visibles uniquement par les deux personnes concernées

alter table public.profiles     enable row level security;
alter table public.rapper_stats enable row level security;
alter table public.friendships  enable row level security;
alter table public.invites      enable row level security;

drop policy if exists "profils visibles" on public.profiles;
create policy "profils visibles" on public.profiles
  for select to authenticated using (true);
drop policy if exists "je modifie mon profil" on public.profiles;
create policy "je modifie mon profil" on public.profiles
  for update to authenticated using (id = auth.uid()) with check (id = auth.uid());

drop policy if exists "stats visibles par moi et mes amis" on public.rapper_stats;
create policy "stats visibles par moi et mes amis" on public.rapper_stats
  for select to authenticated using (user_id = auth.uid() or public.are_friends(auth.uid(), user_id));
drop policy if exists "j'ajoute mes stats" on public.rapper_stats;
create policy "j'ajoute mes stats" on public.rapper_stats
  for insert to authenticated with check (user_id = auth.uid());
drop policy if exists "je modifie mes stats" on public.rapper_stats;
create policy "je modifie mes stats" on public.rapper_stats
  for update to authenticated using (user_id = auth.uid()) with check (user_id = auth.uid());

drop policy if exists "mes amitiés visibles" on public.friendships;
create policy "mes amitiés visibles" on public.friendships
  for select to authenticated using (requester = auth.uid() or addressee = auth.uid());
drop policy if exists "je demande un ami" on public.friendships;
create policy "je demande un ami" on public.friendships
  for insert to authenticated with check (requester = auth.uid() and status = 'pending');
drop policy if exists "j'accepte une demande reçue" on public.friendships;
create policy "j'accepte une demande reçue" on public.friendships
  for update to authenticated using (addressee = auth.uid()) with check (addressee = auth.uid());
drop policy if exists "je retire une amitié" on public.friendships;
create policy "je retire une amitié" on public.friendships
  for delete to authenticated using (requester = auth.uid() or addressee = auth.uid());

drop policy if exists "mes invitations visibles" on public.invites;
create policy "mes invitations visibles" on public.invites
  for select to authenticated using (from_user = auth.uid() or to_user = auth.uid());
drop policy if exists "j'invite un ami" on public.invites;
create policy "j'invite un ami" on public.invites
  for insert to authenticated with check (from_user = auth.uid() and public.are_friends(from_user, to_user));
drop policy if exists "je réponds à une invitation" on public.invites;
create policy "je réponds à une invitation" on public.invites
  for update to authenticated using (to_user = auth.uid()) with check (to_user = auth.uid());

-- 4) TEMPS RÉEL : prévenir un ami dès qu'il reçoit une invitation ------
do $$ begin
  alter publication supabase_realtime add table public.invites;
exception when duplicate_object then null;
end $$;
