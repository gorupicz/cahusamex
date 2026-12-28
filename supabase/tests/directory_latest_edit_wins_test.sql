-- Claimed on both directories: the latest edit wins (20261228150000_directory_latest_edit_wins.sql).

create function pg_temp.check(ok boolean, what text) returns void language plpgsql as $$
begin
  if ok is not true then raise exception 'FAILED: %', what; end if;
end $$;

do $$
declare
  res jsonb;
  stamp timestamptz;
  ctd_photo constant text := 'https://mmpdnezqnwcfjjguvdcw.supabase.co/storage/v1/object/public/directory-photos/abc/1.webp';
  own_photo constant text := 'https://xfkicfgxznzvuffnufts.supabase.co/storage/v1/object/public/directory-photos/own/2.webp';
begin
  insert into directory_profiles (email, slug, name, company, status, claimed_at, published, categories, whatsapp, photo_path) values
    ('ambos@edit.mx', 'ambos-edit', 'Ambos', 'Aquí', 'claimed', now(), true, '{vacation-rentals}', '5219981112233', 'own/2.webp');
  insert into directory_profiles (email, slug, name, company, source_events, published) values
    ('suelto@edit.mx', 'suelto-edit', 'Suelto', 'Luma', '{luma-mexico-hospitalidad}', true);

  -- What stamps an edit.
  update directory_profiles set connect_opt_out = false, whatsapp = '5219981112244', source_events = '{x}' where email = 'ambos@edit.mx';
  perform pg_temp.check((select edited_at is null from directory_profiles where email = 'ambos@edit.mx'), 'nothing of the profile changed: no edit');
  update directory_profiles set company = 'Import' where email = 'suelto@edit.mx';
  perform pg_temp.check((select edited_at is null from directory_profiles where email = 'suelto@edit.mx'), 'an import is not an edit');

  -- Their profile without a date (nobody edited since): the old rule, each keeps its own.
  res := directory_ctd_sync('[{"email": "ambos@edit.mx", "status": "claimed", "name": "Ambos", "company": "Allá"}]');
  perform pg_temp.check((select company = 'Aquí' from directory_profiles where email = 'ambos@edit.mx'), 'no edit date: nothing copied');

  -- Edited there: comes whole, with its date, without WhatsApp; our photo and finer category stay.
  res := directory_ctd_sync(jsonb_build_array(jsonb_build_object('email', 'ambos@edit.mx', 'status', 'claimed', 'name', 'Ambos Allá',
    'company', 'Allá', 'headline', 'Nueva', 'linkedin_url', 'https://www.linkedin.com/in/ambos', 'categories', '["hospitality"]'::jsonb,
    'photo_url', own_photo, 'edited_at', '2026-12-28T10:00:00.123456+00:00')));
  perform pg_temp.check((select name = 'Ambos Allá' and company = 'Allá' and headline = 'Nueva' and linkedin_url like '%/ambos'
                                and categories = '{vacation-rentals}' and photo_path = 'own/2.webp' and whatsapp = '5219981112244'
                                and edited_at = '2026-12-28T10:00:00.123456+00:00' and slug = 'ambos-edit'
                           from directory_profiles where email = 'ambos@edit.mx'), 'edited there: copied here');
  perform pg_temp.check((res->>'updated')::int = 1, format('one update: %s', res));

  -- The same edit again changes nothing.
  res := directory_ctd_sync(jsonb_build_array(jsonb_build_object('email', 'ambos@edit.mx', 'status', 'claimed', 'name', 'Ambos Allá',
    'company', 'Allá', 'headline', 'Nueva', 'linkedin_url', 'https://www.linkedin.com/in/ambos', 'categories', '["hospitality"]'::jsonb,
    'photo_url', own_photo, 'edited_at', '2026-12-28T10:00:00.123456+00:00')));
  perform pg_temp.check((res->>'updated')::int = 0, format('idempotent: %s', res));

  -- Edited here afterwards: stamped, and their older version no longer applies.
  update directory_profiles set company = 'Aquí Otra Vez' where email = 'ambos@edit.mx' returning edited_at into stamp;
  perform pg_temp.check(stamp > '2026-12-28T10:00:00.123456+00:00', 'an edit here is stamped');
  res := directory_ctd_sync('[{"email": "ambos@edit.mx", "status": "claimed", "name": "Ambos Allá", "company": "Allá", "edited_at": "2026-12-28T10:00:00.123456+00:00"}]');
  perform pg_temp.check((select company = 'Aquí Otra Vez' and edited_at = stamp from directory_profiles where email = 'ambos@edit.mx'), 'older there: ignored');

  -- A newer edit there: emptied fields, a new photo and other categories come too.
  res := directory_ctd_sync(jsonb_build_array(jsonb_build_object('email', 'ambos@edit.mx', 'status', 'claimed', 'name', 'Ambos',
    'categories', '["software"]'::jsonb, 'photo_url', ctd_photo, 'edited_at', stamp + interval '1 second')));
  perform pg_temp.check((select company is null and headline is null and linkedin_url is null and categories = '{technology}' and photo_path = ctd_photo
                           from directory_profiles where email = 'ambos@edit.mx'), 'newer there: emptied fields and photo too');

  -- Taking it down is not an edit; publishing it again is.
  update directory_profiles set published = false, photo_path = null where email = 'ambos@edit.mx';
  perform pg_temp.check((select edited_at = stamp + interval '1 second' from directory_profiles where email = 'ambos@edit.mx'), 'leaving is not an edit');
  update directory_profiles set edited_at = '2026-01-01', published = true where email = 'ambos@edit.mx';
  perform pg_temp.check((select edited_at > '2026-12-01' from directory_profiles where email = 'ambos@edit.mx'), 'publishing again is an edit');

  -- An unclaimed copy takes the date along, so claiming it later does not make it look older or newer.
  res := directory_ctd_sync('[{"email": "suelto@edit.mx", "status": "claimed", "name": "Suelto", "company": "Allá", "edited_at": "2026-12-28T10:00:00+00:00"},
                              {"email": "nuevo@edit.mx", "status": "claimed", "name": "Nuevo Allá", "edited_at": "2026-12-28T11:00:00+00:00"}]');
  update directory_profiles set status = 'claimed', claimed_at = now() where email in ('suelto@edit.mx', 'nuevo@edit.mx');
  perform pg_temp.check((select bool_and(edited_at = case email when 'suelto@edit.mx' then '2026-12-28T10:00:00+00:00'::timestamptz else '2026-12-28T11:00:00+00:00' end)
                           from directory_profiles where email in ('suelto@edit.mx', 'nuevo@edit.mx')), 'claiming a copy keeps its date');

  perform pg_temp.check(not has_column_privilege('anon', 'directory_profiles', 'edited_at', 'select'), 'edited_at is private');
  perform pg_temp.check(has_function_privilege('service_role', 'directory_ctd_sync(jsonb, boolean)', 'execute')
                        and not has_function_privilege('anon', 'directory_ctd_sync(jsonb, boolean)', 'execute'), 'grants kept');
end $$;

-- As the cron runs it.
set role service_role;
select pg_temp.check((directory_ctd_sync('[{"email": "nuevo@edit.mx", "status": "claimed", "name": "Nuevo", "categories": ["software"],
                                            "edited_at": "2099-01-01T00:00:00+00:00"}]')->>'updated')::int = 1, 'service role runs it') \g /dev/null
reset role;

delete from directory_profiles where email in ('ambos@edit.mx', 'suelto@edit.mx', 'nuevo@edit.mx');
do $$ begin raise notice 'All latest-edit tests passed.'; end $$;
