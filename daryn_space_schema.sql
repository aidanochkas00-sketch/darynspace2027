-- DARYN SPACE: Supabase (PostgreSQL) schema + Row Level Security
-- Платформалар: SYNAQ, SANA, BAGDAR, EVENT, TALDAU, ORLEU, SENIM (+ USTAZ как закрытая зона педагогов)
-- Запуск: Supabase -> SQL Editor -> вставить целиком -> Run.
-- Перед запуском: Authentication -> Providers -> Email -> ОТКЛЮЧИТЬ "Allow new users to sign up"
-- (аккаунты создаёт только администратор).

create extension if not exists pgcrypto;

create type user_role as enum ('student','teacher','admin','psychologist','career_advisor');
create type test_kind as enum ('synaq','sana','bagdar');
create type qtype     as enum ('single','multi','tf','num','text');

-- ---------- Справочники и профили ----------
create table classes  (id uuid primary key default gen_random_uuid(), name text not null unique, grade int check (grade between 7 and 11));
create table subjects (id uuid primary key default gen_random_uuid(), name text not null unique);
create table profiles (
  id uuid primary key references auth.users on delete cascade,
  role user_role not null default 'student',
  full_name text not null default '',
  class_id uuid references classes,
  student_code text unique default upper(encode(gen_random_bytes(3),'hex')),
  created_at timestamptz default now());
create index on profiles(class_id);

-- Любой новый пользователь ВСЕГДА student. Роль меняет только администратор (admin_set_user).
create function handle_new_user() returns trigger language plpgsql security definer set search_path=public as $$
begin
  insert into profiles(id, full_name) values (new.id, coalesce(new.raw_user_meta_data->>'full_name',''));
  return new;
end $$;
create trigger on_auth_user_created after insert on auth.users for each row execute function handle_new_user();

-- ---------- Помощники ----------
create function me_role()  returns user_role language sql stable security definer set search_path=public as $$ select role from profiles where id=auth.uid() $$;
create function me_class() returns uuid      language sql stable security definer set search_path=public as $$ select class_id from profiles where id=auth.uid() $$;
-- кто управляет тестами каждой платформы
create function can_manage_kind(k test_kind) returns boolean language sql stable security definer set search_path=public as $$
  select case k when 'synaq'  then me_role() in ('teacher','admin')
                when 'sana'   then me_role() = 'psychologist'
                when 'bagdar' then me_role() in ('career_advisor','admin') end $$;
create function admin_set_user(p_user uuid, p_role user_role, p_class uuid default null) returns void
language plpgsql security definer set search_path=public as $$
begin
  if me_role() <> 'admin' then raise exception 'forbidden'; end if;
  update profiles set role=p_role, class_id=p_class where id=p_user;
end $$;

-- ---------- Тесты (SYNAQ / SANA / BAGDAR) ----------
create table question_bank (
  id uuid primary key default gen_random_uuid(),
  kind test_kind not null default 'synaq',
  subject_id uuid references subjects, grade int, quarter int check (quarter between 1 and 4),
  topic text, objective_code text, difficulty int check (difficulty between 1 and 3),
  type qtype not null, text text not null, options jsonb, max_score numeric not null default 1,
  explanation text, image_path text, author_id uuid references profiles default auth.uid(), created_at timestamptz default now());
-- Ключи ответов лежат отдельно и недоступны ученикам
create table question_keys (question_id uuid primary key references question_bank on delete cascade, answer jsonb not null);

create table tests (
  id uuid primary key default gen_random_uuid(),
  kind test_kind not null default 'synaq', title text not null,
  subject_id uuid references subjects, quarter int,
  duration_min int not null default 30 check (duration_min > 0),
  attempts_allowed int not null default 1 check (attempts_allowed > 0),
  shuffle boolean default true,
  show_key_after timestamptz,            -- до этого момента правильные ответы скрыты
  opens_at timestamptz, closes_at timestamptz,
  published boolean default false,
  created_by uuid references profiles default auth.uid(), created_at timestamptz default now());
create table test_questions (test_id uuid references tests on delete cascade, question_id uuid references question_bank, position int not null, primary key(test_id, question_id));
create table test_assignments (
  id uuid primary key default gen_random_uuid(),
  test_id uuid not null references tests on delete cascade,
  class_id uuid references classes, student_id uuid references profiles,
  check ((class_id is null) <> (student_id is null)));
create index on test_assignments(test_id); create index on test_assignments(class_id); create index on test_assignments(student_id);

create table test_attempts (
  id uuid primary key default gen_random_uuid(),
  test_id uuid not null references tests, student_id uuid not null references profiles,
  started_at timestamptz default now(), deadline timestamptz not null,
  status text not null default 'in_progress' check (status in ('in_progress','finished')));
create index on test_attempts(student_id, test_id);
create table student_answers (attempt_id uuid references test_attempts on delete cascade, question_id uuid references question_bank, answer jsonb, saved_at timestamptz default now(), primary key(attempt_id, question_id));
create table test_results (attempt_id uuid primary key references test_attempts on delete cascade, score numeric not null, max_score numeric not null, pct numeric, details jsonb, finished_at timestamptz default now());

create function can_manage_test(tid uuid) returns boolean language sql stable security definer set search_path=public as $$
  select exists(select 1 from tests t where t.id=tid and can_manage_kind(t.kind) and (t.created_by=auth.uid() or me_role()='admin')) $$;
-- Кто может читать попытку/результат: ученик — свои (кроме SANA), педагог — SYNAQ, психолог — SANA, профориентатор — BAGDAR
create function can_read_attempt(aid uuid) returns boolean language sql stable security definer set search_path=public as $$
  select exists(select 1 from test_attempts a join tests t on t.id=a.test_id where a.id=aid and (
    (a.student_id=auth.uid() and t.kind<>'sana') or
    (t.kind='synaq'  and me_role() in ('teacher','admin')) or
    (t.kind='sana'   and me_role()='psychologist') or
    (t.kind='bagdar' and me_role() in ('career_advisor','admin')))) $$;

-- ---------- Серверная логика прохождения (ключи не уходят клиенту) ----------
create function grade_one(t qtype, a jsonb, k jsonb) returns boolean language plpgsql immutable as $$
begin
  if a is null then return false; end if;
  case t
    when 'single' then return a = k;
    when 'tf'     then return a = k;
    when 'multi'  then return (select coalesce(array_agg(x order by x),'{}') from jsonb_array_elements_text(a) x)
                            = (select coalesce(array_agg(x order by x),'{}') from jsonb_array_elements_text(k) x);
    when 'num'    then return abs(replace(a#>>'{}',',','.')::numeric - replace(k#>>'{}',',','.')::numeric) < 1e-9;
    else return lower(trim(a#>>'{}')) = lower(trim(k#>>'{}'));
  end case;
exception when others then return false;
end $$;

create function start_attempt(p_test uuid) returns uuid language plpgsql security definer set search_path=public as $$
declare t tests; v_id uuid; n int;
begin
  if me_role() <> 'student' then raise exception 'students only'; end if;
  select * into t from tests where tests.id=p_test and published;
  if not found then raise exception 'test unavailable'; end if;
  if not exists (select 1 from test_assignments x where x.test_id=p_test and (x.student_id=auth.uid() or x.class_id=me_class())) then raise exception 'not assigned'; end if;
  if (t.opens_at is not null and now()<t.opens_at) or (t.closes_at is not null and now()>t.closes_at) then raise exception 'outside window'; end if;
  select ta.id into v_id from test_attempts ta where ta.test_id=p_test and ta.student_id=auth.uid() and ta.status='in_progress' and now()<ta.deadline limit 1;
  if found then return v_id; end if;   -- восстановление сессии
  select count(*) into n from test_attempts ta where ta.test_id=p_test and ta.student_id=auth.uid();
  if n >= t.attempts_allowed then raise exception 'no attempts left'; end if;
  insert into test_attempts(test_id, student_id, deadline)
    values (p_test, auth.uid(), least(now()+make_interval(mins=>t.duration_min), coalesce(t.closes_at,'infinity'))) returning id into v_id;
  return v_id;
end $$;

create function get_attempt_questions(p_attempt uuid)
returns table(question_id uuid, "position" int, type qtype, text text, options jsonb, max_score numeric, image_path text)
language sql stable security definer set search_path=public as $$
  select q.id, tq.position, q.type, q.text, q.options, q.max_score, q.image_path
  from test_attempts a join tests t on t.id=a.test_id join test_questions tq on tq.test_id=t.id join question_bank q on q.id=tq.question_id
  where a.id=p_attempt and a.student_id=auth.uid() and a.status='in_progress' and now() <= a.deadline + interval '1 minute'
  order by case when t.shuffle then hashtext(q.id::text || a.id::text) else tq.position end $$;

create function save_answer(p_attempt uuid, p_question uuid, p_answer jsonb) returns void language plpgsql security definer set search_path=public as $$
begin
  if not exists (select 1 from test_attempts a join test_questions tq on tq.test_id=a.test_id
                 where a.id=p_attempt and a.student_id=auth.uid() and a.status='in_progress' and now()<=a.deadline and tq.question_id=p_question)
  then raise exception 'not allowed'; end if;
  insert into student_answers(attempt_id, question_id, answer) values (p_attempt, p_question, p_answer)
  on conflict (attempt_id, question_id) do update set answer=excluded.answer, saved_at=now();
end $$;

create function finish_attempt(p_attempt uuid) returns test_results language plpgsql security definer set search_path=public as $$
declare a test_attempts; m numeric; s numeric; det jsonb; res test_results;
begin
  select * into a from test_attempts where id=p_attempt and student_id=auth.uid() for update;
  if not found then raise exception 'attempt not found'; end if;
  if a.status='finished' then select * into res from test_results where attempt_id=p_attempt; return res; end if;
  select coalesce(sum(q.max_score),0),
         coalesce(sum(case when grade_one(q.type, sa.answer, k.answer) then q.max_score else 0 end),0),
         coalesce(jsonb_agg(jsonb_build_object('question_id',q.id,'topic',q.topic,'objective',q.objective_code,
                  'ok',grade_one(q.type, sa.answer, k.answer),'score',case when grade_one(q.type, sa.answer, k.answer) then q.max_score else 0 end)),'[]'::jsonb)
    into m, s, det
  from test_questions tq join question_bank q on q.id=tq.question_id join question_keys k on k.question_id=q.id
  left join student_answers sa on sa.attempt_id=p_attempt and sa.question_id=q.id
  where tq.test_id=a.test_id;
  update test_attempts set status='finished' where id=p_attempt;
  insert into test_results(attempt_id, score, max_score, pct, details) values (p_attempt, s, m, round(s/nullif(m,0)*100,1), det) returning * into res;
  return res;
end $$;

-- Разбор ошибок: правильные ответы только после finish и после show_key_after; для SANA — никогда
create function get_review(p_attempt uuid)
returns table(question_id uuid, text text, options jsonb, your_answer jsonb, correct_answer jsonb, explanation text)
language sql stable security definer set search_path=public as $$
  select q.id, q.text, q.options, sa.answer, k.answer, q.explanation
  from test_attempts a join tests t on t.id=a.test_id join test_questions tq on tq.test_id=t.id
  join question_bank q on q.id=tq.question_id join question_keys k on k.question_id=q.id
  left join student_answers sa on sa.attempt_id=a.id and sa.question_id=q.id
  where a.id=p_attempt and a.student_id=auth.uid() and a.status='finished' and t.kind<>'sana'
    and (t.show_key_after is null or now()>=t.show_key_after)
  order by tq.position $$;

-- ---------- EVENT ----------
create table events (
  id uuid primary key default gen_random_uuid(), title text not null,
  category text not null check (category in ('bts','olympiad','science','ubt','open_lesson','school','deadline')),
  starts_on date not null, ends_on date, start_time time, place text, description text,
  created_by uuid references profiles default auth.uid(), created_at timestamptz default now(), check (ends_on is null or ends_on >= starts_on));
create index on events(starts_on);

-- ---------- ORLEU (портфолио) ----------
create table portfolios (owner_id uuid primary key references profiles default auth.uid(), bio text, interests text, goals text, updated_at timestamptz default now());
create table achievements (
  id uuid primary key default gen_random_uuid(), owner_id uuid not null references profiles default auth.uid(),
  title text not null, category text, level text, achieved_on date, file_path text, publish_ok boolean default false,
  status text not null default 'pending' check (status in ('pending','confirmed','rejected')),
  confirmed_by uuid references profiles, created_at timestamptz default now());
create index on achievements(owner_id);
create view public_achievements as select id, title, category, level, achieved_on from achievements where status='confirmed' and publish_ok;

-- ---------- USTAZ (только педагоги) ----------
create table teacher_resources (
  id uuid primary key default gen_random_uuid(), author_id uuid not null references profiles default auth.uid(),
  title text not null, kind text, subject_id uuid references subjects, url text, file_path text, description text, created_at timestamptz default now());

-- ---------- BAGDAR (каталоги) ----------
create table career_resources (
  id uuid primary key default gen_random_uuid(),
  kind text not null check (kind in ('profession','university_kz','university_abroad','program','grant')),
  title text not null, country text, url text, description text, payload jsonb, created_by uuid references profiles default auth.uid());

-- ---------- SENIM (отдельный контур) ----------
create table trust_messages (
  id uuid primary key default gen_random_uuid(), code_hash text not null unique,
  category text not null check (category in ('psychologist','administration','bullying','suggestion')),
  body text not null, urgent boolean default false,
  author_id uuid references profiles,          -- NULL для анонимных: автор не хранится вообще
  contact text, status text not null default 'new' check (status in ('new','in_progress','answered','closed')),
  reply text, created_at timestamptz default now());
create function can_handle_trust(cat text) returns boolean language sql stable security definer set search_path=public as $$
  select case cat when 'psychologist' then me_role()='psychologist'
                  when 'bullying'     then me_role() in ('psychologist','admin')
                  else me_role()='admin' end $$;
create function submit_trust_message(p_category text, p_body text, p_anonymous boolean default true, p_contact text default null)
returns text language plpgsql security definer set search_path=public as $$
declare c text := upper(encode(gen_random_bytes(5),'hex'));
begin
  if length(trim(p_body)) < 5 or length(p_body) > 4000 then raise exception 'invalid text'; end if;
  insert into trust_messages(code_hash, category, body, author_id, contact)
  values (encode(digest(c,'sha256'),'hex'), p_category, p_body, case when p_anonymous then null else auth.uid() end, case when p_anonymous then null else p_contact end);
  return c;  -- индивидуальный код для проверки статуса
end $$;
create function trust_status(p_code text) returns table(status text, reply text) language sql stable security definer set search_path=public as $$
  select m.status, m.reply from trust_messages m where m.code_hash = encode(digest(upper(trim(p_code)),'sha256'),'hex') $$;

-- ---------- Журнал действий ----------
create table audit_logs (id bigserial primary key, user_id uuid, table_name text, action text, row_id text, at timestamptz default now());
create function audit() returns trigger language plpgsql security definer set search_path=public as $$
begin insert into audit_logs(user_id, table_name, action, row_id) values (auth.uid(), tg_table_name, tg_op, coalesce((to_jsonb(new)->>'id'),(to_jsonb(old)->>'id'))); return null; end $$;
create trigger a1 after insert or update or delete on tests            for each row execute function audit();
create trigger a2 after insert or update or delete on question_bank    for each row execute function audit();
create trigger a3 after insert or update or delete on events           for each row execute function audit();
create trigger a4 after update or delete           on achievements     for each row execute function audit();
create trigger a5 after update                     on trust_messages   for each row execute function audit();
create trigger a6 after insert or update or delete on teacher_resources for each row execute function audit();

-- ---------- TALDAU: аналитика (RLS применяется от имени вызывающего) ----------
create view v_results with (security_invoker = on) as
  select r.attempt_id, a.test_id, t.title, t.kind, t.subject_id, t.quarter, a.student_id, p.class_id, r.score, r.max_score, r.pct, r.finished_at
  from test_results r join test_attempts a on a.id=r.attempt_id join tests t on t.id=a.test_id join profiles p on p.id=a.student_id;

-- ================== RLS ==================
do $$ declare r record; begin
  for r in select tablename from pg_tables where schemaname='public' loop
    execute format('alter table %I enable row level security', r.tablename);
  end loop; end $$;
-- таблицы без политик недоступны никому, кроме функций выше

revoke update on profiles from authenticated;  grant update (full_name) on profiles to authenticated;
create policy p_sel_self  on profiles for select to authenticated using (id=auth.uid());
create policy p_sel_staff on profiles for select to authenticated using (me_role() in ('teacher','admin','psychologist','career_advisor'));
create policy p_upd_self  on profiles for update to authenticated using (id=auth.uid()) with check (id=auth.uid());

create policy c_sel on classes  for select to authenticated using (true);
create policy s_sel on subjects for select to authenticated using (true);
create policy c_all on classes  for all to authenticated using (me_role()='admin') with check (me_role()='admin');
create policy s_all on subjects for all to authenticated using (me_role()='admin') with check (me_role()='admin');

-- тесты: ученик видит только назначенные ему и опубликованные
create policy t_sel_staff on tests for select to authenticated using (me_role() <> 'student');
create policy t_sel_student on tests for select to authenticated using (published and exists
  (select 1 from test_assignments x where x.test_id=tests.id and (x.student_id=auth.uid() or x.class_id=me_class())));
create policy t_ins on tests for insert to authenticated with check (can_manage_kind(kind) and created_by=auth.uid());
create policy t_upd on tests for update to authenticated using (can_manage_test(id)) with check (can_manage_kind(kind));
create policy t_del on tests for delete to authenticated using (can_manage_test(id));

create policy ta_sel_staff on test_assignments for select to authenticated using (me_role() <> 'student');
create policy ta_sel_own   on test_assignments for select to authenticated using (student_id=auth.uid() or class_id=me_class());
create policy ta_all on test_assignments for all to authenticated using (can_manage_test(test_id)) with check (can_manage_test(test_id));
create policy tq_all on test_questions   for all to authenticated using (can_manage_test(test_id)) with check (can_manage_test(test_id));

create policy qb_sel on question_bank for select to authenticated using (me_role() <> 'student' and (can_manage_kind(kind) or me_role()='admin'));
create policy qb_ins on question_bank for insert to authenticated with check (can_manage_kind(kind) and author_id=auth.uid());
create policy qb_upd on question_bank for update to authenticated using (can_manage_kind(kind) and (author_id=auth.uid() or me_role()='admin')) with check (can_manage_kind(kind));
create policy qb_del on question_bank for delete to authenticated using (can_manage_kind(kind) and (author_id=auth.uid() or me_role()='admin'));
create policy qk_all on question_keys for all to authenticated
  using (exists (select 1 from question_bank q where q.id=question_id and can_manage_kind(q.kind)))
  with check (exists (select 1 from question_bank q where q.id=question_id and can_manage_kind(q.kind)));

-- попытки/ответы/результаты: записи создают ТОЛЬКО функции; читать — по can_read_attempt
create policy att_sel on test_attempts  for select to authenticated using (can_read_attempt(id));
create policy ans_sel on student_answers for select to authenticated using (can_read_attempt(attempt_id));
create policy res_sel on test_results   for select to authenticated using (can_read_attempt(attempt_id));

create policy ev_sel on events for select to anon, authenticated using (true);
create policy ev_ins on events for insert to authenticated with check (me_role() in ('teacher','admin') and created_by=auth.uid());
create policy ev_upd on events for update to authenticated using (me_role() in ('teacher','admin'));
create policy ev_del on events for delete to authenticated using (me_role() in ('teacher','admin'));

-- ORLEU: ученик заполняет только своё; подтверждает педагог
create policy pf_sel_own   on portfolios for select to authenticated using (owner_id=auth.uid());
create policy pf_sel_staff on portfolios for select to authenticated using (me_role() <> 'student');
create policy pf_ins on portfolios for insert to authenticated with check (owner_id=auth.uid());
create policy pf_upd on portfolios for update to authenticated using (owner_id=auth.uid()) with check (owner_id=auth.uid());
create policy ac_sel_own   on achievements for select to authenticated using (owner_id=auth.uid());
create policy ac_sel_staff on achievements for select to authenticated using (me_role() <> 'student');
create policy ac_ins on achievements for insert to authenticated with check (owner_id=auth.uid() and status='pending');
create policy ac_upd_own on achievements for update to authenticated using (owner_id=auth.uid() and status='pending') with check (owner_id=auth.uid() and status='pending');
create policy ac_del_own on achievements for delete to authenticated using (owner_id=auth.uid() and status='pending');
create policy ac_confirm on achievements for update to authenticated using (me_role() in ('teacher','admin') and owner_id<>auth.uid()) with check (me_role() in ('teacher','admin'));
grant select on public_achievements to anon, authenticated;

-- USTAZ: ученикам доступа нет (политик для student нет)
create policy tr_sel on teacher_resources for select to authenticated using (me_role() in ('teacher','admin'));
create policy tr_ins on teacher_resources for insert to authenticated with check (me_role() in ('teacher','admin') and author_id=auth.uid());
create policy tr_upd on teacher_resources for update to authenticated using (author_id=auth.uid() or me_role()='admin');
create policy tr_del on teacher_resources for delete to authenticated using (author_id=auth.uid() or me_role()='admin');

-- BAGDAR: каталоги читают все вошедшие, пополняет профориентатор
create policy cr_sel on career_resources for select to authenticated using (true);
create policy cr_all on career_resources for all to authenticated using (me_role() in ('career_advisor','admin')) with check (me_role() in ('career_advisor','admin'));

-- SENIM: читать/отвечать — только назначенные сотрудники; ученик читает статус лишь по коду через trust_status()
create policy tm_sel on trust_messages for select to authenticated using (can_handle_trust(category));
create policy tm_upd on trust_messages for update to authenticated using (can_handle_trust(category)) with check (can_handle_trust(category));

create policy al_sel on audit_logs for select to authenticated using (me_role()='admin');

-- ---------- Права на функции ----------
revoke execute on all functions in schema public from public, anon;
grant execute on function submit_trust_message(text,text,boolean,text), trust_status(text) to anon, authenticated;

-- ПЕРВЫЙ АДМИНИСТРАТОР: создайте пользователя в Authentication -> Users, затем выполните:
-- update profiles set role='admin', full_name='ФИО' where id = '<uuid пользователя>';
