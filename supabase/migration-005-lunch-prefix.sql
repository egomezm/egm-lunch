-- Prefix every table with "lunch_" so this project's tables are easy to tell apart in a shared Supabase project.
-- Safe to re-run. Run it BEFORE deploying the matching app version.

-- Renames only; no rows are deleted or changed. "if exists" makes it a no-op for tables already renamed.
alter table if exists public.sessions rename to lunch_sessions;
alter table if exists public.participants rename to lunch_participants;
alter table if exists public.options rename to lunch_options;
alter table if exists public.vetoes rename to lunch_vetoes;
alter table if exists public.ballots rename to lunch_ballots;
alter table if exists public.reviews rename to lunch_reviews;

-- Function bodies refer to tables by name, so they are recreated against the new names.
create or replace function public.session_phase(s public.lunch_sessions)
returns text language sql stable as $$
  select case
    when now() < s.suggest_ends_at then 'suggest'
    when now() < s.suggest_ends_at + make_interval(secs => s.veto_seconds) then 'veto'
    when now() < s.suggest_ends_at + make_interval(secs => s.veto_seconds + s.rank_seconds) then 'rank'
    else 'results'
  end
$$;

create or replace function public.server_now()
returns timestamptz language sql stable as $$ select now() $$;

create or replace function public.create_session(
  p_name text, p_creator_id text, p_suggest_minutes int, p_veto_seconds int, p_rank_seconds int
) returns text
language plpgsql security definer set search_path = public as $$
declare
  v_code text;
  v_alphabet constant text := 'abcdefghjkmnpqrstuvwxyz23456789';
begin
  if p_name is null or char_length(trim(p_name)) not between 1 and 80 then
    raise exception 'Session name must be 1-80 characters';
  end if;
  if p_creator_id is null or char_length(p_creator_id) < 8 then
    raise exception 'Invalid client id';
  end if;
  if p_suggest_minutes not between 1 and 720 then
    raise exception 'Suggestion timer must be 1-720 minutes';
  end if;
  if p_veto_seconds not between 30 and 3600 then
    raise exception 'Veto timer must be 30-3600 seconds';
  end if;
  if p_rank_seconds not between 30 and 3600 then
    raise exception 'Ranking timer must be 30-3600 seconds';
  end if;
  loop
    v_code := '';
    for i in 1..6 loop
      v_code := v_code || substr(v_alphabet, 1 + floor(random() * length(v_alphabet))::int, 1);
    end loop;
    begin
      insert into lunch_sessions (code, name, creator_id, suggest_ends_at, rank_seconds,
                            suggest_minutes, rank_base_seconds, veto_seconds, veto_base_seconds)
      values (v_code, trim(p_name), p_creator_id,
              now() + make_interval(mins => p_suggest_minutes), p_rank_seconds,
              p_suggest_minutes, p_rank_seconds, p_veto_seconds, p_veto_seconds);
      return v_code;
    exception when unique_violation then
      -- try another code
    end;
  end loop;
end $$;

create or replace function public.join_session(p_code text, p_client_id text, p_name text)
returns uuid
language plpgsql security definer set search_path = public as $$
declare
  s lunch_sessions;
  v_id uuid;
begin
  select * into s from lunch_sessions where code = lower(p_code);
  if not found then raise exception 'Session not found'; end if;
  if p_client_id is null or char_length(p_client_id) < 8 then raise exception 'Invalid client id'; end if;
  if p_name is null or char_length(trim(p_name)) not between 1 and 40 then
    raise exception 'Name must be 1-40 characters';
  end if;

  select id into v_id from lunch_participants where session_id = s.id and client_id = p_client_id;
  if found then
    update lunch_participants set name = trim(p_name) where id = v_id;
    return v_id;
  end if;
  if session_phase(s) <> 'suggest' then
    raise exception 'This session is no longer accepting new people';
  end if;
  insert into lunch_participants (session_id, client_id, name)
  values (s.id, p_client_id, trim(p_name)) returning id into v_id;
  return v_id;
end $$;

create or replace function public.add_option(
  p_code text, p_client_id text, p_name text, p_url text
) returns uuid
language plpgsql security definer set search_path = public as $$
declare
  s lunch_sessions;
  p lunch_participants;
  v_id uuid;
begin
  select * into s from lunch_sessions where code = lower(p_code);
  if not found then raise exception 'Session not found'; end if;
  select * into p from lunch_participants where session_id = s.id and client_id = p_client_id;
  if not found then raise exception 'Join the session first'; end if;
  if session_phase(s) <> 'suggest' then raise exception 'Suggestions are closed'; end if;
  if p_name is null or char_length(trim(p_name)) not between 1 and 80 then
    raise exception 'Place name must be 1-80 characters';
  end if;
  if (select count(*) from lunch_options where participant_id = p.id) >= 3 then
    raise exception 'You can suggest up to 3 places';
  end if;
  insert into lunch_options (session_id, participant_id, name, url)
  values (s.id, p.id, trim(p_name), nullif(trim(coalesce(p_url, '')), ''))
  returning id into v_id;
  return v_id;
end $$;

create or replace function public.remove_option(p_option_id uuid, p_client_id text)
returns void
language plpgsql security definer set search_path = public as $$
declare
  s lunch_sessions;
  o lunch_options;
begin
  select * into o from lunch_options where id = p_option_id;
  if not found then return; end if;
  select * into s from lunch_sessions where id = o.session_id;
  if session_phase(s) <> 'suggest' then raise exception 'Suggestions are closed'; end if;
  if not exists (select 1 from lunch_participants where id = o.participant_id and client_id = p_client_id) then
    raise exception 'You can only remove your own suggestions';
  end if;
  delete from lunch_options where id = p_option_id;
end $$;

create or replace function public.toggle_veto(p_option_id uuid, p_client_id text)
returns boolean
language plpgsql security definer set search_path = public as $$
declare
  s lunch_sessions;
  o lunch_options;
  p lunch_participants;
  v_limit int;
  v_used int;
begin
  select * into o from lunch_options where id = p_option_id;
  if not found then raise exception 'Option not found'; end if;
  select * into s from lunch_sessions where id = o.session_id;
  select * into p from lunch_participants where session_id = s.id and client_id = p_client_id;
  if not found then raise exception 'Join the session first'; end if;
  if session_phase(s) <> 'veto' then raise exception 'Vetoing is not open'; end if;

  if exists (select 1 from lunch_vetoes where option_id = o.id and participant_id = p.id) then
    delete from lunch_vetoes where option_id = o.id and participant_id = p.id;
    return false;
  end if;
  select count(*) - 1 into v_limit from lunch_participants where session_id = s.id;
  select count(*) into v_used from lunch_vetoes where session_id = s.id and participant_id = p.id;
  if v_used >= v_limit then raise exception 'No vetoes left'; end if;
  insert into lunch_vetoes (option_id, participant_id, session_id) values (o.id, p.id, s.id);
  return true;
end $$;

create or replace function public.save_ballot(
  p_code text, p_client_id text, p_ranking uuid[], p_locked boolean
) returns void
language plpgsql security definer set search_path = public as $$
declare
  s lunch_sessions;
  p lunch_participants;
begin
  select * into s from lunch_sessions where code = lower(p_code);
  if not found then raise exception 'Session not found'; end if;
  select * into p from lunch_participants where session_id = s.id and client_id = p_client_id;
  if not found then raise exception 'Join the session first'; end if;
  if session_phase(s) <> 'rank' then raise exception 'Ranking is not open'; end if;
  if exists (select 1 from lunch_ballots where participant_id = p.id and locked) then
    raise exception 'Your ranking is already locked';
  end if;
  insert into lunch_ballots (participant_id, session_id, ranking, locked)
  values (p.id, s.id, p_ranking, coalesce(p_locked, false))
  on conflict (participant_id)
  do update set ranking = excluded.ranking, locked = excluded.locked, updated_at = now();
end $$;

create or replace function public.extend_phase(p_code text, p_client_id text, p_seconds int)
returns void
language plpgsql security definer set search_path = public as $$
declare
  s lunch_sessions;
  v_phase text;
begin
  select * into s from lunch_sessions where code = lower(p_code);
  if not found then raise exception 'Session not found'; end if;
  if s.creator_id <> p_client_id then raise exception 'Only the creator can change timers'; end if;
  if p_seconds not between 30 and 10800 then raise exception 'Invalid extension'; end if;
  v_phase := session_phase(s);
  if v_phase = 'suggest' then
    update lunch_sessions set suggest_ends_at = suggest_ends_at + make_interval(secs => p_seconds) where id = s.id;
  elsif v_phase = 'veto' then
    update lunch_sessions set veto_seconds = least(86400, veto_seconds + p_seconds) where id = s.id;
  elsif v_phase = 'rank' then
    update lunch_sessions set rank_seconds = least(86400, rank_seconds + p_seconds) where id = s.id;
  else
    raise exception 'Session has finished';
  end if;
end $$;

create or replace function public.end_phase_early(p_code text, p_client_id text)
returns void
language plpgsql security definer set search_path = public as $$
declare
  s lunch_sessions;
  v_phase text;
begin
  select * into s from lunch_sessions where code = lower(p_code);
  if not found then raise exception 'Session not found'; end if;
  if s.creator_id <> p_client_id then raise exception 'Only the creator can change timers'; end if;
  v_phase := session_phase(s);
  if v_phase = 'suggest' then
    update lunch_sessions set suggest_ends_at = now() where id = s.id;
  elsif v_phase = 'veto' then
    update lunch_sessions
      set veto_seconds = floor(extract(epoch from (now() - suggest_ends_at)))::int
      where id = s.id;
  elsif v_phase = 'rank' then
    update lunch_sessions
      set rank_seconds = floor(extract(epoch from (now() - suggest_ends_at)))::int - veto_seconds
      where id = s.id;
  end if;
end $$;

create or replace function public.reset_phase_timer(p_code text, p_client_id text)
returns void
language plpgsql security definer set search_path = public as $$
declare
  s lunch_sessions;
  v_phase text;
begin
  select * into s from lunch_sessions where code = lower(p_code);
  if not found then raise exception 'Session not found'; end if;
  if s.creator_id <> p_client_id then raise exception 'Only the creator can change timers'; end if;
  v_phase := session_phase(s);
  if v_phase = 'suggest' then
    update lunch_sessions
      set suggest_ends_at = now() + make_interval(mins => suggest_minutes)
      where id = s.id;
  elsif v_phase = 'veto' then
    update lunch_sessions
      set veto_seconds = floor(extract(epoch from (now() - suggest_ends_at)))::int + veto_base_seconds
      where id = s.id;
  elsif v_phase = 'rank' then
    update lunch_sessions
      set rank_seconds = floor(extract(epoch from (now() - suggest_ends_at)))::int
                         - veto_seconds + rank_base_seconds
      where id = s.id;
  else
    raise exception 'Session has finished';
  end if;
end $$;

create or replace function public.edit_option(
  p_option_id uuid, p_client_id text, p_name text, p_url text
) returns void
language plpgsql security definer set search_path = public as $$
declare
  s lunch_sessions;
  o lunch_options;
begin
  select * into o from lunch_options where id = p_option_id;
  if not found then raise exception 'Option not found'; end if;
  select * into s from lunch_sessions where id = o.session_id;
  if session_phase(s) <> 'suggest' then raise exception 'Suggestions are closed'; end if;
  if not exists (select 1 from lunch_participants where id = o.participant_id and client_id = p_client_id) then
    raise exception 'You can only edit your own suggestions';
  end if;
  if p_name is null or char_length(trim(p_name)) not between 1 and 80 then
    raise exception 'Place name must be 1-80 characters';
  end if;
  update lunch_options
    set name = trim(p_name), url = nullif(trim(coalesce(p_url, '')), '')
    where id = p_option_id;
end $$;

create or replace function public.submit_review(
  p_code text, p_client_id text, p_option_id uuid,
  p_food_quality int, p_ambience int, p_price int, p_location_parking int, p_repeatable int,
  p_comment text
) returns void
language plpgsql security definer set search_path = public as $$
declare
  s lunch_sessions;
  p lunch_participants;
  v_option uuid;
begin
  select * into s from lunch_sessions where code = lower(p_code);
  if not found then raise exception 'Session not found'; end if;
  select * into p from lunch_participants where session_id = s.id and client_id = p_client_id;
  if not found then raise exception 'Join the session first'; end if;
  if session_phase(s) <> 'results' then raise exception 'Reviews open when results are out'; end if;
  if least(p_food_quality, p_ambience, p_price, p_location_parking, p_repeatable) < 1
     or greatest(p_food_quality, p_ambience, p_price, p_location_parking, p_repeatable) > 5 then
    raise exception 'Ratings must be between 1 and 5 stars';
  end if;
  if char_length(coalesce(p_comment, '')) > 100 then
    raise exception 'Comments are limited to 100 characters';
  end if;
  select id into v_option from lunch_options where id = p_option_id and session_id = s.id;

  insert into lunch_reviews (participant_id, session_id, option_id, food_quality, ambience, price,
                       location_parking, repeatable, comment)
  values (p.id, s.id, v_option, p_food_quality, p_ambience, p_price, p_location_parking,
          p_repeatable, trim(coalesce(p_comment, '')))
  on conflict (participant_id)
  do update set option_id = excluded.option_id,
                food_quality = excluded.food_quality,
                ambience = excluded.ambience,
                price = excluded.price,
                location_parking = excluded.location_parking,
                repeatable = excluded.repeatable,
                comment = excluded.comment,
                updated_at = now();
end $$;
