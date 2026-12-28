-- ============================================================================================
-- Claimed on both directories: the latest edit wins (owner's request, 2026-12-28)
-- ============================================================================================
--
-- Until now a profile claimed here AND on cancuntech.day was two profiles: each site kept its own and
-- the owner had to edit both. Now each side records when the owner last edited (edited_at), the
-- date travels with the profile, and the older copy takes the newer one whole. What stays:
--   * leaving: a profile claimed on both is taken down on each;
--   * WhatsApp never travels;
--   * profiles claimed on one side only, or on none: same rules as before.
-- edited_at starts empty, so nothing changes until the owner edits on either side.
-- Its twin: cancuntech.day supabase/migrations/20261228150000_directory_latest_edit_wins.sql.
--
alter table public.directory_profiles add column edited_at timestamptz;

comment on column public.directory_profiles.edited_at is
  'Private. When the owner last edited (or published) this profile, here or on cancuntech.day; what the sync compares. Null: not since 2026-12-28.';

-- Stamped here and not in the editor, so no way of saving can forget it. The sync (which sets
-- directory.syncing) writes the date of the edit it copies: stamped again, it would look new and
-- bounce back. Only published profiles count: taking one down is not an edit to copy.
create function public.directory_profiles_edited() returns trigger
language plpgsql
set search_path = ''
as $$
begin
  if new.status = 'claimed' and new.published
     and coalesce(current_setting('directory.syncing', true), '') <> 'on'
     and (not old.published
          or (new.name, new.kind, new.company, new.job_title, new.headline, new.description, new.services,
              new.categories, new.city, new.website, new.linkedin_url, new.photo_path)
             is distinct from
             (old.name, old.kind, old.company, old.job_title, old.headline, old.description, old.services,
              old.categories, old.city, old.website, old.linkedin_url, old.photo_path)) then
    new.edited_at := clock_timestamp();
  end if;
  return new;
end;
$$;

revoke execute on function public.directory_profiles_edited() from public, anon, authenticated;

create trigger directory_profiles_edited
  before update on public.directory_profiles
  for each row execute function public.directory_profiles_edited();

-- What our categories become on cancuntech.day (its directory_map_cahusamex_categories).
create function public.directory_map_to_ctd_categories(p_categories text[]) returns text[]
language sql
immutable
set search_path = ''
as $$
  select coalesce(array_agg(c order by first), '{}')
    from (
      select c, min(i) as first
        from (
          select case k
                   when 'vacation-rentals' then 'hospitality'
                   when 'hotels' then 'hospitality'
                   when 'tourism' then 'hospitality'
                   when 'property-management' then 'real-estate'
                   when 'real-estate' then 'real-estate'
                   when 'maintenance-cleaning' then 'operations'
                   when 'technology' then 'software'
                   when 'marketing-sales' then 'marketing'
                   when 'finance-legal' then 'finance-legal'
                   when 'consulting' then 'consulting'
                   when 'construction-design' then 'other'
                   when 'other' then 'other'
                 end as c, i
            from unnest(coalesce(p_categories, '{}')) with ordinality u(k, i)
        ) mapped
       where c is not null
       group by c
       order by min(i)
       limit 3
    ) t
$$;

revoke execute on function public.directory_map_to_ctd_categories(text[]) from public, anon, authenticated;
grant execute on function public.directory_map_to_ctd_categories(text[]) to service_role;

-- As in 20261115120000_directory_ctd_sync.sql plus edited_at (create or replace keeps the grants).
create or replace function public.directory_ctd_sync(p_rows jsonb, p_dry_run boolean default false)
returns jsonb
language plpgsql
set search_path = ''
as $$
declare
  v_own_photo_re constant text := '^https://xfkicfgxznzvuffnufts\.supabase\.co/storage/v1/object/public/directory-photos/([A-Za-z0-9/_.-]+)$';
  v_ctd_photo_re constant text := '^https://mmpdnezqnwcfjjguvdcw\.supabase\.co/storage/v1/object/public/directory-photos/[A-Za-z0-9/_.-]+$';
  v_inserted uuid[];
  v_updated uuid[];
  v_hidden uuid[];
  v_pub integer;
  v_unpub integer;
  v_result jsonb;
begin
  if jsonb_typeof(p_rows) is distinct from 'array' or jsonb_array_length(p_rows) > 1000 then
    raise exception 'rows must be an array of at most 1000' using errcode = '22023';
  end if;

  -- These writes are not edits by the owner (directory_profiles_edited).
  perform set_config('directory.syncing', 'on', true);
  begin
    drop table if exists pg_temp.ctd_src;
    create temporary table ctd_src on commit drop as
    select distinct on (email_sha256) *
      from (
        select lower(btrim(r.email)) as email,
               coalesce(case when coalesce(r.hidden, false) then lower(r.email_sha256) end,
                        public.directory_email_sha256(r.email)) as email_sha256,
               coalesce(r.hidden, false) as hidden,
               case when r.status = 'claimed' then 'claimed' else 'imported' end as cstatus,
               public.directory_clean_line(r.name, 120) as name,
               case when r.kind = 'company' then 'company' else 'professional' end as kind,
               public.directory_clean_line(r.company, 120) as company,
               public.directory_clean_line(r.job_title, 120) as job_title,
               public.directory_clean_line(r.headline, 160) as headline,
               left(nullif(btrim(r.description), ''), 2000) as description,
               coalesce((select array_agg(x order by i)
                           from (select public.directory_clean_line(s, 60) as x, i
                                   from unnest(coalesce(r.services, '{}')) with ordinality u(s, i)
                                  where public.directory_clean_line(s, 60) is not null
                                  order by i limit 12) t), '{}') as services,
               public.directory_map_ctd_categories(r.categories) as categories,
               public.directory_clean_line(r.city, 80) as city,
               case when btrim(r.website) ~* '^https?://[^\s/]+\.[^\s]+$' and char_length(btrim(r.website)) <= 300
                    then btrim(r.website) end as website,
               r.edited_at,
               coalesce(r.categories, '{}') as raw_categories,
               case when btrim(r.linkedin_url) ~* '^https://([a-z0-9-]+\.)?linkedin\.com/\S*$'
                         and char_length(btrim(r.linkedin_url)) <= 300
                    then btrim(r.linkedin_url) end as linkedin_url,
               case when char_length(r.photo_url) > 200 then null
                    when r.photo_url ~ v_own_photo_re then substring(r.photo_url from v_own_photo_re)
                    when r.photo_url ~ v_ctd_photo_re then r.photo_url end as photo
          from jsonb_to_recordset(p_rows) as r(email text, email_sha256 text, hidden boolean, held boolean,
                                               status text, name text, kind text, company text, job_title text,
                                               headline text, description text, services text[],
                                               categories text[], city text, website text, linkedin_url text,
                                               photo_url text, edited_at timestamptz)
         where not coalesce(r.held, false)
           and ((coalesce(r.hidden, false) and lower(r.email_sha256) ~ '^[0-9a-f]{64}$')
             or (not coalesce(r.hidden, false)
                 and lower(btrim(r.email)) ~ '^[^\s@]+@[^\s@]+\.[^\s@]{2,}$'
                 and char_length(btrim(r.email)) <= 200
                 and public.directory_clean_line(r.name, 120) is not null))
      ) s
     order by email_sha256, hidden desc;

    -- People who left cancuntech.day: matched by the hash, never by an email we would learn.
    with h as (
      update public.directory_profiles p
         set ctd_status = 'hidden'
        from ctd_src s
       where s.hidden and public.directory_email_sha256(p.email) = s.email_sha256
         and p.ctd_status is distinct from 'hidden'
      returning p.id
    )
    select coalesce(array_agg(id), '{}') into v_hidden from h;

    -- A new email only when it has a name of its own (it would never be published otherwise).
    with ins as (
      insert into public.directory_profiles (email, name, kind, company, job_title, headline, description, services,
                                             categories, city, website, linkedin_url, photo_path, source_events,
                                             ctd_status, edited_at)
      select s.email, s.name, s.kind, s.company, s.job_title, s.headline, s.description, s.services, s.categories,
             s.city, s.website, s.linkedin_url, s.photo, '{cancuntechday}', s.cstatus, s.edited_at
        from ctd_src s
       where not s.hidden
         and public.directory_own_name(s.name, s.email)
         and not exists (select 1 from public.directory_profiles p where p.email = s.email)
      returning id
    )
    select coalesce(array_agg(id), '{}') into v_inserted from ins;

    with merged as (
      select p.id,
             (select array_agg(distinct e order by e) from unnest(p.source_events || '{cancuntechday}'::text[]) e) as source_events,
             s.cstatus as ctd_status,
             p.edited_at as old_edited_at,
             case when n.newer or p.status <> 'claimed' then coalesce(s.edited_at, p.edited_at) else p.edited_at end as edited_at,
             -- Claimed on both: the newest edit wins (n.newer: theirs is).
             -- Claimed only here: the person owns this copy. Claimed only there: what they wrote there wins.
             -- Imported there: only fills what is missing.
             case when n.newer then s.name
                  when p.status = 'claimed' then p.name
                  when s.cstatus = 'claimed' and s.name is not null then s.name
                  when not public.directory_own_name(p.name, p.email) and public.directory_own_name(s.name, s.email) then s.name
                  else p.name end as name,
             case when n.newer then s.kind
                  when p.status = 'claimed' then p.kind
                  when s.cstatus = 'claimed' then s.kind else p.kind end as kind,
             case when n.newer then s.company
                  when p.status = 'claimed' then p.company
                  when s.cstatus = 'claimed' then s.company else coalesce(p.company, s.company) end as company,
             case when n.newer then s.job_title
                  when p.status = 'claimed' then p.job_title
                  when s.cstatus = 'claimed' then s.job_title else coalesce(p.job_title, s.job_title) end as job_title,
             case when n.newer then s.headline
                  when p.status = 'claimed' then p.headline
                  when s.cstatus = 'claimed' then s.headline else coalesce(p.headline, s.headline) end as headline,
             case when n.newer then s.description
                  when p.status = 'claimed' then p.description
                  when s.cstatus = 'claimed' then s.description else coalesce(p.description, s.description) end as description,
             case when n.newer then s.services
                  when p.status = 'claimed' then p.services
                  when s.cstatus = 'claimed' or p.services = '{}' then s.services else p.services end as services,
             -- The two lists of categories differ: ours stay when they already mean what they sent.
             case when n.newer and public.directory_map_to_ctd_categories(p.categories) @> s.raw_categories
                       and public.directory_map_to_ctd_categories(p.categories) <@ s.raw_categories then p.categories
                  when n.newer then s.categories
                  when p.status = 'claimed' then p.categories
                  when s.cstatus = 'claimed' or p.categories = '{}' then s.categories else p.categories end as categories,
             case when n.newer then s.city
                  when p.status = 'claimed' then p.city
                  when s.cstatus = 'claimed' then s.city else coalesce(p.city, s.city) end as city,
             case when n.newer then s.website
                  when p.status = 'claimed' then p.website
                  when s.cstatus = 'claimed' then s.website else coalesce(p.website, s.website) end as website,
             case when n.newer then s.linkedin_url
                  when p.status = 'claimed' then p.linkedin_url else coalesce(p.linkedin_url, s.linkedin_url) end as linkedin_url,
             -- A photo in our own bucket is kept unless they claimed it there and chose another.
             case when n.newer then case when s.photo !~ '^https://' then p.photo_path else s.photo end
                  -- Same edit on both, photo kept there: follow the file if they replaced it.
                  when p.status = 'claimed' and p.edited_at = s.edited_at and p.photo_path ~ '^https://'
                       and (s.photo is null or s.photo ~ '^https://') then s.photo
                  when p.status = 'claimed' then p.photo_path
                  when p.photo_path is null or p.photo_path ~ '^https://' then s.photo
                  when s.cstatus = 'claimed' and s.photo is not null then s.photo
                  else p.photo_path end as photo_path
        from public.directory_profiles p
        join ctd_src s on s.email = p.email and not s.hidden
        cross join lateral (
          select p.status = 'claimed' and s.cstatus = 'claimed' and s.edited_at is not null
                 and s.edited_at > coalesce(p.edited_at, '-infinity') as newer
        ) n
    ),
    upd as (
      update public.directory_profiles p
         set source_events = m.source_events, ctd_status = m.ctd_status, name = m.name, kind = m.kind,
             company = m.company, job_title = m.job_title, headline = m.headline, description = m.description,
             services = m.services, categories = m.categories, city = m.city, website = m.website,
             linkedin_url = m.linkedin_url, photo_path = m.photo_path,
             edited_at = m.edited_at
        from merged m
       where p.id = m.id
         -- The owner saved while this ran: the next run compares again.
         and p.edited_at is not distinct from m.old_edited_at
         and (p.source_events, p.ctd_status, p.name, p.kind, p.company, p.job_title, p.headline, p.description,
              p.services, p.categories, p.city, p.website, p.linkedin_url, p.photo_path, p.edited_at)
             is distinct from
             (m.source_events, m.ctd_status, m.name, m.kind, m.company, m.job_title, m.headline, m.description,
              m.services, m.categories, m.city, m.website, m.linkedin_url, m.photo_path, m.edited_at)
      returning p.id
    )
    select coalesce(array_agg(id), '{}') into v_updated from upd;

    select a.published, a.unpublished into v_pub, v_unpub
      from public.directory_ctd_apply(
             array(select p.id from public.directory_profiles p join ctd_src s on not s.hidden and s.email = p.email
                   union
                   select p.id from public.directory_profiles p join ctd_src s
                     on s.hidden and public.directory_email_sha256(p.email) = s.email_sha256)) a;

    v_result := jsonb_build_object(
      'rows', (select count(*) from ctd_src),
      'inserted', cardinality(v_inserted),
      'updated', (select count(*) from unnest(v_updated) id where id <> all (v_inserted)),
      'skipped', (select count(*) from ctd_src s
                   where not s.hidden and not public.directory_own_name(s.name, s.email)
                     and not exists (select 1 from public.directory_profiles p where p.email = s.email)),
      'hidden', cardinality(v_hidden),
      'published', v_pub,
      'unpublished', v_unpub,
      'dry_run', p_dry_run);

    if p_dry_run then
      raise exception using errcode = 'DRYRN';
    end if;
  exception when sqlstate 'DRYRN' then
    null; -- everything above is rolled back; v_result stays
  end;
  perform set_config('directory.syncing', '', true);

  return v_result;
end;
$$;
