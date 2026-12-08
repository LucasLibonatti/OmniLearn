-- Migration 002: RLS e contexto de usuário para Neon PostgreSQL com Better Auth.
-- Para bancos existentes, aplique na mesma janela da publicação do backend com withUserContext.

begin;

create or replace function public.start_session(
  p_user_id text,
  p_subject_id uuid,
  p_mode text default 'smart',
  p_topic_filter text default null,
  p_planned int default 18
) returns uuid
language plpgsql
security invoker
set search_path = pg_catalog, pg_temp as $$
declare
  v_id uuid;
begin
  if (p_user_id::text = nullif(current_setting('app.current_user_id', true), '')) is not true then
    raise exception 'unauthorized: user context mismatch' using errcode = '42501';
  end if;

  if not exists (select 1 from public.subjects s where s.id = p_subject_id and s.user_id = p_user_id) then
    raise exception 'subject not found';
  end if;
  insert into public.sessions (user_id, subject_id, mode, topic_filter, planned_questions)
  values (p_user_id, p_subject_id, p_mode, p_topic_filter, p_planned)
  returning id into v_id;
  return v_id;
end $$;

create or replace function public.record_answer(
  p_user_id text,
  p_session_id uuid,
  p_question_id uuid,
  p_correct boolean,
  p_attempt_text text default null,
  p_time_ms int default null
) returns table (xp_gained int, streak_bonus boolean, session_correct int, session_total int, session_xp int)
language plpgsql
security invoker
set search_path = pg_catalog, pg_temp as $$
declare
  v_owner text;
  v_streak int := 0;
  v_xp int;
  v_bonus boolean := false;
  v_prow record;
  v_rec record;
  v_box int;
  v_next timestamptz;
begin
  if (p_user_id::text = nullif(current_setting('app.current_user_id', true), '')) is not true then
    raise exception 'unauthorized: user context mismatch' using errcode = '42501';
  end if;

  select user_id into v_owner from public.sessions where id = p_session_id;
  if v_owner is null or v_owner <> p_user_id then raise exception 'session not found'; end if;
  if not exists (select 1 from public.questions q where q.id = p_question_id and q.user_id = p_user_id) then
    raise exception 'question not found';
  end if;

  for v_rec in
    select correct from public.answers a
    where a.session_id = p_session_id and a.user_id = p_user_id
    order by a.answered_at desc, a.id desc
  loop
    exit when not v_rec.correct;
    v_streak := v_streak + 1;
  end loop;

  v_xp := case when p_correct then 10 else 3 end;
  if p_correct and v_streak >= 2 then
    v_xp := v_xp + 5;
    v_bonus := true;
  end if;

  insert into public.answers (user_id, question_id, session_id, correct, xp_gained, streak_bonus, attempt_text, time_ms)
  values (p_user_id, p_question_id, p_session_id, p_correct, v_xp, v_bonus, p_attempt_text, p_time_ms);

  select * into v_prow from public.question_progress where user_id = p_user_id and question_id = p_question_id;
  if v_prow is null then
    insert into public.question_progress (user_id, question_id, box, times_correct, times_wrong, last_answered_at, next_review_at)
    values (p_user_id, p_question_id, 1,
            case when p_correct then 1 else 0 end,
            case when p_correct then 0 else 1 end,
            now(), now() + interval '1 day');
  else
    v_box := case when p_correct then least(v_prow.box + 1, 5) else 1 end;
    v_next := now() + case v_box when 1 then interval '1 day' when 2 then interval '3 days'
                              when 3 then interval '7 days' when 4 then interval '14 days'
                              else interval '30 days' end;
    update public.question_progress set
      box = v_box,
      times_correct = times_correct + case when p_correct then 1 else 0 end,
      times_wrong = times_wrong + case when p_correct then 0 else 1 end,
      last_answered_at = now(),
      next_review_at = v_next
      where user_id = p_user_id and question_id = p_question_id;
  end if;

  update public.sessions s set
    correct = s.correct + case when p_correct then 1 else 0 end,
    total = s.total + 1,
    xp_gained = s.xp_gained + v_xp
  where s.id = p_session_id;

  return query select v_xp, v_bonus,
    (select s.correct from public.sessions s where s.id = p_session_id),
    (select s.total from public.sessions s where s.id = p_session_id),
    (select s.xp_gained from public.sessions s where s.id = p_session_id);
end $$;

create or replace function public.complete_session(
  p_user_id text,
  p_session_id uuid
) returns table (session_correct int, session_total int, session_xp int, new_xp int, streak int, level int, new_achievements jsonb)
language plpgsql
security invoker
set search_path = pg_catalog, pg_temp as $$
declare
  v_owner text;
  v_correct int; v_total int; v_sxp int;
  v_streak int; v_last date;
  v_today date := (now() at time zone 'America/Sao_Paulo')::date;
  v_yesterday date := v_today - 1;
  v_profile_xp int;
  v_level int;
  v_masters int;
  v_new_ach jsonb := '[]'::jsonb;
begin
  if (p_user_id::text = nullif(current_setting('app.current_user_id', true), '')) is not true then
    raise exception 'unauthorized: user context mismatch' using errcode = '42501';
  end if;

  select s.user_id, s.correct, s.total, s.xp_gained into v_owner, v_correct, v_total, v_sxp
  from public.sessions s where s.id = p_session_id;
  if v_owner is null or v_owner <> p_user_id then raise exception 'session not found'; end if;

  update public.sessions set finished_at = now() where id = p_session_id;

  select p.streak, p.last_study_date into v_streak, v_last from public.profiles p where p.id = p_user_id;
  if v_last is null or v_last < v_yesterday then v_streak := 1;
  elsif v_last = v_yesterday then v_streak := v_streak + 1;
  end if;
  update public.profiles p set
    streak = v_streak,
    last_study_date = v_today,
    xp = p.xp + v_sxp
  where p.id = p_user_id;

  select p.xp into v_profile_xp from public.profiles p where p.id = p_user_id;
  v_level := floor(v_profile_xp / 1000.0)::int + 1;

  if not exists (select 1 from public.user_achievements where user_id = p_user_id and achievement_id = 'first_session')
     and (select count(*) from public.sessions where user_id = p_user_id and finished_at is not null) >= 1 then
    insert into public.user_achievements (user_id, achievement_id) values (p_user_id, 'first_session');
    v_new_ach := v_new_ach || jsonb_build_object('id','first_session','unlocked_at', now());
  end if;
  if not exists (select 1 from public.user_achievements where user_id = p_user_id and achievement_id = 'perfect_week')
     and v_streak >= 7 then
    insert into public.user_achievements (user_id, achievement_id) values (p_user_id, 'perfect_week');
    v_new_ach := v_new_ach || jsonb_build_object('id','perfect_week','unlocked_at', now());
  end if;
  if not exists (select 1 from public.user_achievements where user_id = p_user_id and achievement_id = 'hundred_questions')
     and (select count(*) from public.answers where user_id = p_user_id) >= 100 then
    insert into public.user_achievements (user_id, achievement_id) values (p_user_id, 'hundred_questions');
    v_new_ach := v_new_ach || jsonb_build_object('id','hundred_questions','unlocked_at', now());
  end if;
  if not exists (select 1 from public.user_achievements where user_id = p_user_id and achievement_id = 'consistent_30')
     and v_streak >= 30 then
    insert into public.user_achievements (user_id, achievement_id) values (p_user_id, 'consistent_30');
    v_new_ach := v_new_ach || jsonb_build_object('id','consistent_30','unlocked_at', now());
  end if;
  if not exists (select 1 from public.user_achievements where user_id = p_user_id and achievement_id = 'perfect_session')
     and v_total >= 10 and v_correct = v_total then
    insert into public.user_achievements (user_id, achievement_id) values (p_user_id, 'perfect_session');
    v_new_ach := v_new_ach || jsonb_build_object('id','perfect_session','unlocked_at', now());
  end if;
  if not exists (select 1 from public.user_achievements where user_id = p_user_id and achievement_id = 'ten_sessions')
     and (select count(*) from public.sessions where user_id = p_user_id and finished_at is not null) >= 10 then
    insert into public.user_achievements (user_id, achievement_id) values (p_user_id, 'ten_sessions');
    v_new_ach := v_new_ach || jsonb_build_object('id','ten_sessions','unlocked_at', now());
  end if;

  select count(*) into v_masters from (
    select su.id from public.subjects su
    join public.questions qu on qu.subject_id = su.id
    join public.answers an on an.question_id = qu.id and an.user_id = p_user_id
    where su.archived = false
    group by su.id
    having count(*) >= 20 and (avg((an.correct)::int) >= 0.9)
  ) as m;
  if not exists (select 1 from public.user_achievements where user_id = p_user_id and achievement_id = 'subject_master')
     and v_masters >= 1 then
    insert into public.user_achievements (user_id, achievement_id) values (p_user_id, 'subject_master');
    v_new_ach := v_new_ach || jsonb_build_object('id','subject_master','unlocked_at', now());
  end if;
  if not exists (select 1 from public.user_achievements where user_id = p_user_id and achievement_id = 'subject_master_x3')
     and v_masters >= 3 then
    insert into public.user_achievements (user_id, achievement_id) values (p_user_id, 'subject_master_x3');
    v_new_ach := v_new_ach || jsonb_build_object('id','subject_master_x3','unlocked_at', now());
  end if;

  return query select v_correct, v_total, v_sxp, v_profile_xp, v_streak, v_level, v_new_ach;
end $$;

create or replace function public.review_flashcard(
  p_user_id text,
  p_question_id uuid,
  p_correct boolean
) returns table (box int, xp_gained int)
language plpgsql
security invoker
set search_path = pg_catalog, pg_temp as $$
declare
  v_prow record;
  v_box int;
  v_xp int := case when p_correct then 10 else 3 end;
begin
  if (p_user_id::text = nullif(current_setting('app.current_user_id', true), '')) is not true then
    raise exception 'unauthorized: user context mismatch' using errcode = '42501';
  end if;

  if not exists (select 1 from public.questions q where q.id = p_question_id and q.user_id = p_user_id) then
    raise exception 'question not found';
  end if;

  insert into public.answers (user_id, question_id, session_id, correct, xp_gained, streak_bonus, attempt_text, time_ms)
  values (p_user_id, p_question_id, null, p_correct, v_xp, false, null, null);

  select * into v_prow from public.question_progress where user_id = p_user_id and question_id = p_question_id;
  if v_prow is null then
    v_box := case when p_correct then 2 else 1 end;
    insert into public.question_progress (user_id, question_id, box, times_correct, times_wrong, last_answered_at, next_review_at)
    values (p_user_id, p_question_id, v_box,
            case when p_correct then 1 else 0 end,
            case when p_correct then 0 else 1 end,
            now(), now() + case v_box when 1 then interval '1 day' when 2 then interval '3 days'
                          when 3 then interval '7 days' when 4 then interval '14 days' else interval '30 days' end);
  else
    v_box := case when p_correct then least(v_prow.box + 1, 5) else 1 end;
    update public.question_progress set
      box = v_box,
      times_correct = times_correct + case when p_correct then 1 else 0 end,
      times_wrong = times_wrong + case when p_correct then 0 else 1 end,
      last_answered_at = now(),
      next_review_at = now() + case v_box when 1 then interval '1 day' when 2 then interval '3 days'
                          when 3 then interval '7 days' when 4 then interval '14 days' else interval '30 days' end
      where user_id = p_user_id and question_id = p_question_id;
  end if;

  update public.profiles p set xp = p.xp + v_xp where p.id = p_user_id;

  return query select v_box, v_xp;
end $$;

-- Papel usado pelo backend após validar a sessão do Better Auth.
do $$
begin
  if not exists (select 1 from pg_catalog.pg_roles where rolname = 'omnilearn_app') then
    create role omnilearn_app nologin nosuperuser nobypassrls nocreatedb nocreaterole noreplication noinherit;
  elsif exists (
    select 1 from pg_catalog.pg_roles r
    where r.rolname = 'omnilearn_app'
      and (r.rolcanlogin or r.rolsuper or r.rolbypassrls or r.rolcreatedb or r.rolcreaterole
           or r.rolreplication or exists (select 1 from pg_catalog.pg_auth_members m where m.member = r.oid))
  ) then
    raise exception 'omnilearn_app já existe com privilégios incompatíveis com RLS';
  end if;
end $$;

-- Execute como proprietário das tabelas com permissão de criar roles.
-- Se DATABASE_URL usar outro login, conceda omnilearn_app também a esse login para SET LOCAL ROLE.
grant omnilearn_app to current_user;

grant usage on schema public to omnilearn_app;
grant select, insert, update, delete on table
  public.profiles,
  public.subjects,
  public.materials,
  public.questions,
  public.answers,
  public.sessions,
  public.question_progress,
  public.user_achievements,
  public.generation_log,
  public.ai_log,
  public.support_messages
to omnilearn_app;
grant select on table public.achievements to omnilearn_app;
grant usage, select on all sequences in schema public to omnilearn_app;
revoke all on table public."user", public."session", public."account", public."verification" from omnilearn_app;

revoke execute on function public.start_session(text, uuid, text, text, int) from public;
grant execute on function public.start_session(text, uuid, text, text, int) to omnilearn_app;
revoke execute on function public.record_answer(text, uuid, uuid, boolean, text, int) from public;
grant execute on function public.record_answer(text, uuid, uuid, boolean, text, int) to omnilearn_app;
revoke execute on function public.complete_session(text, uuid) from public;
grant execute on function public.complete_session(text, uuid) to omnilearn_app;
revoke execute on function public.review_flashcard(text, uuid, boolean) from public;
grant execute on function public.review_flashcard(text, uuid, boolean) to omnilearn_app;

alter table public.profiles enable row level security;
alter table public.profiles force row level security;
drop policy if exists profiles_user_isolation on public.profiles;
create policy profiles_user_isolation on public.profiles
  for all to omnilearn_app
  using (id::text = nullif(current_setting('app.current_user_id', true), ''))
  with check (id::text = nullif(current_setting('app.current_user_id', true), ''));

alter table public.subjects enable row level security;
alter table public.subjects force row level security;
drop policy if exists subjects_user_isolation on public.subjects;
create policy subjects_user_isolation on public.subjects
  for all to omnilearn_app
  using (user_id::text = nullif(current_setting('app.current_user_id', true), ''))
  with check (user_id::text = nullif(current_setting('app.current_user_id', true), ''));

alter table public.materials enable row level security;
alter table public.materials force row level security;
drop policy if exists materials_user_isolation on public.materials;
create policy materials_user_isolation on public.materials
  for all to omnilearn_app
  using (user_id::text = nullif(current_setting('app.current_user_id', true), ''))
  with check (user_id::text = nullif(current_setting('app.current_user_id', true), ''));

alter table public.questions enable row level security;
alter table public.questions force row level security;
drop policy if exists questions_user_isolation on public.questions;
create policy questions_user_isolation on public.questions
  for all to omnilearn_app
  using (user_id::text = nullif(current_setting('app.current_user_id', true), ''))
  with check (user_id::text = nullif(current_setting('app.current_user_id', true), ''));

alter table public.answers enable row level security;
alter table public.answers force row level security;
drop policy if exists answers_user_isolation on public.answers;
create policy answers_user_isolation on public.answers
  for all to omnilearn_app
  using (user_id::text = nullif(current_setting('app.current_user_id', true), ''))
  with check (user_id::text = nullif(current_setting('app.current_user_id', true), ''));

alter table public.sessions enable row level security;
alter table public.sessions force row level security;
drop policy if exists sessions_user_isolation on public.sessions;
create policy sessions_user_isolation on public.sessions
  for all to omnilearn_app
  using (user_id::text = nullif(current_setting('app.current_user_id', true), ''))
  with check (user_id::text = nullif(current_setting('app.current_user_id', true), ''));

alter table public.question_progress enable row level security;
alter table public.question_progress force row level security;
drop policy if exists question_progress_user_isolation on public.question_progress;
create policy question_progress_user_isolation on public.question_progress
  for all to omnilearn_app
  using (user_id::text = nullif(current_setting('app.current_user_id', true), ''))
  with check (user_id::text = nullif(current_setting('app.current_user_id', true), ''));

alter table public.user_achievements enable row level security;
alter table public.user_achievements force row level security;
drop policy if exists user_achievements_user_isolation on public.user_achievements;
create policy user_achievements_user_isolation on public.user_achievements
  for all to omnilearn_app
  using (user_id::text = nullif(current_setting('app.current_user_id', true), ''))
  with check (user_id::text = nullif(current_setting('app.current_user_id', true), ''));

alter table public.generation_log enable row level security;
alter table public.generation_log force row level security;
drop policy if exists generation_log_user_isolation on public.generation_log;
create policy generation_log_user_isolation on public.generation_log
  for all to omnilearn_app
  using (user_id::text = nullif(current_setting('app.current_user_id', true), ''))
  with check (user_id::text = nullif(current_setting('app.current_user_id', true), ''));

alter table public.ai_log enable row level security;
alter table public.ai_log force row level security;
drop policy if exists ai_log_user_isolation on public.ai_log;
create policy ai_log_user_isolation on public.ai_log
  for all to omnilearn_app
  using (user_id::text = nullif(current_setting('app.current_user_id', true), ''))
  with check (user_id::text = nullif(current_setting('app.current_user_id', true), ''));

alter table public.support_messages enable row level security;
alter table public.support_messages force row level security;
drop policy if exists support_messages_user_isolation on public.support_messages;
create policy support_messages_user_isolation on public.support_messages
  for all to omnilearn_app
  using (user_id::text = nullif(current_setting('app.current_user_id', true), ''))
  with check (user_id::text = nullif(current_setting('app.current_user_id', true), ''));

-- Mensagens anônimas podem ser enviadas, mas ficam fora das leituras e alterações da aplicação.
drop policy if exists support_messages_anonymous_insert on public.support_messages;
create policy support_messages_anonymous_insert on public.support_messages
  for insert to omnilearn_app
  with check (user_id is null and nullif(current_setting('app.current_user_id', true), '') is null);

commit;
