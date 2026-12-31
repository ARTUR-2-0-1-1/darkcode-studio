-- Выполнить один раз: Supabase → SQL Editor
do $$
declare t text;
begin
  -- тип channel_id берётся из channels.id
  select format_type(atttypid, atttypmod) into t from pg_attribute
   where attrelid = 'public.channels'::regclass and attname = 'id';

  execute format($q$
    create table public.community_posts (
      id uuid primary key default gen_random_uuid(),
      channel_id %s not null references public.channels(id) on delete cascade,
      content text not null check (char_length(content) between 1 and 2000),
      image_url text,
      created_at timestamptz not null default now()
    )$q$, t);

  execute format($q$
    create table public.community_post_likes (
      post_id uuid not null references public.community_posts(id) on delete cascade,
      channel_id %s not null references public.channels(id) on delete cascade,
      primary key (post_id, channel_id)
    )$q$, t);
end $$;

create index on public.community_posts (channel_id, created_at desc);

alter table public.community_posts enable row level security;
alter table public.community_post_likes enable row level security;

grant select on public.community_posts, public.community_post_likes to anon, authenticated;
grant insert, delete on public.community_posts, public.community_post_likes to authenticated;

create policy "posts read" on public.community_posts for select using (true);
create policy "likes read" on public.community_post_likes for select using (true);

-- писать и удалять можно только от имени своего канала
create policy "posts insert own" on public.community_posts for insert to authenticated
  with check (exists (select 1 from public.channels c where c.id = community_posts.channel_id
    and lower(c.email) = lower(auth.jwt() ->> 'email')));
create policy "posts delete own" on public.community_posts for delete to authenticated
  using (exists (select 1 from public.channels c where c.id = community_posts.channel_id
    and lower(c.email) = lower(auth.jwt() ->> 'email')));
create policy "likes insert own" on public.community_post_likes for insert to authenticated
  with check (exists (select 1 from public.channels c where c.id = community_post_likes.channel_id
    and lower(c.email) = lower(auth.jwt() ->> 'email')));
create policy "likes delete own" on public.community_post_likes for delete to authenticated
  using (exists (select 1 from public.channels c where c.id = community_post_likes.channel_id
    and lower(c.email) = lower(auth.jwt() ->> 'email')));
