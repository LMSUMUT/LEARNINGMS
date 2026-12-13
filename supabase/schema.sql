-- =====================================================================
-- UMUTCAN self-study LMS: the whole database (accounts, classes, work)
--
-- Run in a NEW Supabase project: Dashboard → SQL Editor → New query →
-- paste all of this → Run. It is safe to re-run: it keeps the data and
-- recreates the functions and rules.
--
-- Before the first sign-up: Authentication → Sign In / Providers → Email
-- → turn OFF "Confirm email" (accounts use a username, not an e-mail).
--
-- The first account ever created becomes the admin.
-- Roles: student · mentor (sees the students in their classes) · admin
-- The tables live in their own schema (lms), which the website cannot
-- reach directly; the site works only through the public.lms_* functions,
-- and every function checks who is asking.
-- =====================================================================

create extension if not exists pgcrypto with schema extensions;
create schema if not exists lms;
revoke all on schema lms from public;

-- drop the old copies of the functions first, so that a changed signature never leaves an old copy behind
do $$ declare r record; begin
  for r in select p.oid::regprocedure sig from pg_proc p join pg_namespace n on n.oid = p.pronamespace
           where n.nspname = 'public' and p.proname like 'lms\_%'
  loop execute 'drop function if exists ' || r.sig || ' cascade'; end loop;
end $$;

-- ---------------------------------------------------------------------
-- Accounts and classes
-- ---------------------------------------------------------------------
create table if not exists lms.profiles (
  id         uuid primary key references auth.users (id) on delete cascade,
  username   text not null unique check (username ~ '^[a-z0-9_.]{3,20}$'),
  name       text not null,
  role       text not null default 'student' check (role in ('student', 'mentor', 'head', 'admin')),
  requested  text check (requested in ('mentor')),      -- asked to be a mentor; the admin approves
  status     text not null default 'active' check (status in ('active', 'blocked')),
  created_at timestamptz not null default now(),
  last_seen  timestamptz
);

create table if not exists lms.schools (
  id         uuid primary key default gen_random_uuid(),
  name       text not null,
  created_at timestamptz not null default now()
);

create table if not exists lms.classes (
  id         uuid primary key default gen_random_uuid(),
  name       text not null,
  teacher_id uuid not null references lms.profiles (id) on delete cascade,
  join_code  text not null unique,
  created_at timestamptz not null default now()
);

-- roles: student, mentor (teacher), head (school admin: runs one school), admin (runs everything)
alter table lms.profiles drop constraint if exists profiles_role_check;
alter table lms.profiles add constraint profiles_role_check check (role in ('student', 'mentor', 'head', 'admin'));

-- schools: a teacher or student belongs to one school; a class belongs to one school
alter table lms.profiles add column if not exists school_id uuid references lms.schools (id) on delete set null;
alter table lms.classes  add column if not exists school_id uuid references lms.schools (id) on delete set null;

create table if not exists lms.class_members (
  class_id   uuid not null references lms.classes (id) on delete cascade,
  student_id uuid not null references lms.profiles (id) on delete cascade,
  joined_at  timestamptz not null default now(),
  primary key (class_id, student_id)
);

-- ---------------------------------------------------------------------
-- Work
-- ---------------------------------------------------------------------
-- books (PDF in storage) and videos or playlists (YouTube) whose use is tracked
create table if not exists lms.media (
  id         uuid primary key default gen_random_uuid(),
  kind       text not null check (kind in ('book', 'video', 'playlist')),
  title      text not null,
  url        text not null,                   -- book: path in the lms-books bucket; video/playlist: YouTube link
  meta       jsonb not null default '{}'::jsonb,
  created_by uuid references lms.profiles (id) on delete set null,
  created_at timestamptz not null default now()
);

-- assignments: exam, video, reading, practice, other
create table if not exists lms.tasks (
  id          uuid primary key default gen_random_uuid(),
  type        text not null,
  title       text not null,
  subject     text,
  link        text,
  notes       text,
  class_id    uuid references lms.classes (id) on delete cascade,   -- older single-class assignments
  class_ids   uuid[] not null default '{}',   -- the classes it goes to
  all_classes boolean not null default false, -- admin only: every class, also classes created later
  excluded_class_ids uuid[] not null default '{}',  -- classes whose teacher cancelled it
  student_ids uuid[] not null default '{}',  -- when not empty: only these students, instead of the class
  media_id    uuid references lms.media (id) on delete set null,
  due         date,
  mins        int,
  opts        int not null default 4,
  reveal      boolean not null default true,
  key         jsonb not null default '[]'::jsonb,   -- exam: [{a: answer, t: topic, m: marks, q: question, o: [options]}]
  created_by  uuid not null references lms.profiles (id) on delete cascade,
  created_at  timestamptz not null default now(),
  updated_at  timestamptz not null default now()
);
create index if not exists lms_tasks_class on lms.tasks (class_id);
-- for a database made with an earlier version of this file
alter table lms.tasks add column if not exists class_ids uuid[] not null default '{}';
alter table lms.tasks add column if not exists all_classes boolean not null default false;
alter table lms.tasks add column if not exists excluded_class_ids uuid[] not null default '{}';
alter table lms.tasks drop constraint if exists tasks_type_check;
alter table lms.tasks add constraint tasks_type_check check (type in ('exam', 'video', 'reading', 'practice', 'other', 'survey'));
update lms.tasks set class_ids = array[class_id] where class_id is not null and cardinality(class_ids) = 0;

-- exam answers, marked by the server
create table if not exists lms.attempts (
  id      uuid primary key default gen_random_uuid(),
  task_id uuid not null references lms.tasks (id) on delete cascade,
  user_id uuid not null references lms.profiles (id) on delete cascade,
  ans     jsonb not null default '[]'::jsonb,
  ok      jsonb not null default '[]'::jsonb,
  got     numeric not null default 0,
  tot     numeric not null default 0,
  secs    int,
  at      timestamptz not null default now()
);
create index if not exists lms_attempts_user on lms.attempts (user_id, task_id, at);

-- study sessions the student logs (for an assignment or self-study)
create table if not exists lms.logs (
  id      uuid primary key default gen_random_uuid(),
  user_id uuid not null references lms.profiles (id) on delete cascade,
  task_id uuid references lms.tasks (id) on delete set null,
  type    text not null check (type in ('video', 'reading', 'practice', 'other')),
  title   text,
  mins    int not null default 0,
  pages   int not null default 0,
  status  text not null default 'done' check (status in ('done', 'doing')),
  rating  int not null default 0 check (rating between 0 and 5),
  note    text,
  at      timestamptz not null default now()
);
create index if not exists lms_logs_user on lms.logs (user_id, at);

-- mentor notes to a student
create table if not exists lms.notes (
  id         uuid primary key default gen_random_uuid(),
  student_id uuid not null references lms.profiles (id) on delete cascade,
  by_id      uuid references lms.profiles (id) on delete set null,
  task_id    uuid references lms.tasks (id) on delete set null,
  text       text not null,
  at         timestamptz not null default now(),
  read_at    timestamptz
);
create index if not exists lms_notes_student on lms.notes (student_id, at);

-- "I studied this" ticks on missing topics
create table if not exists lms.studied (
  user_id uuid not null references lms.profiles (id) on delete cascade,
  topic   text not null,
  at      timestamptz not null default now(),
  primary key (user_id, topic)
);

-- a study link for each exam topic
create table if not exists lms.resources (
  topic      text primary key,
  url        text not null,
  updated_by uuid references lms.profiles (id) on delete set null,
  updated_at timestamptz not null default now()
);

-- tracking: one row per person, book or video, item (page number or video id) and day
create table if not exists lms.activity (
  user_id  uuid not null references lms.profiles (id) on delete cascade,
  media_id uuid not null references lms.media (id) on delete cascade,
  item     text not null,
  day      date not null default current_date,
  title    text,
  secs     int not null default 0,
  opens    int not null default 0,
  maxpos   numeric,                -- video: furthest second reached
  dur      numeric,                -- video: length in seconds
  first_at timestamptz not null default now(),
  last_at  timestamptz not null default now(),
  primary key (user_id, media_id, item, day)
);

-- outside links opened from the site (exam papers, websites, study links)
create table if not exists lms.clicks (
  id      bigserial primary key,
  user_id uuid not null references lms.profiles (id) on delete cascade,
  task_id uuid references lms.tasks (id) on delete set null,
  url     text not null,
  at      timestamptz not null default now()
);
create index if not exists lms_clicks_user on lms.clicks (user_id, at);

-- ---------------------------------------------------------------------
-- Helpers
-- ---------------------------------------------------------------------
create or replace function public.lms_role() returns text
language sql stable security definer set search_path = public as $$
  select role from lms.profiles where id = auth.uid() and status = 'active'
$$;

create or replace function public.lms_is_admin() returns boolean
language sql stable security definer set search_path = public as $$
  select coalesce(public.lms_role() = 'admin', false)
$$;

-- the school a school admin runs (null for everyone else)
create or replace function public.lms_head_school() returns uuid
language sql stable security definer set search_path = public as $$
  select school_id from lms.profiles where id = auth.uid() and status = 'active' and role = 'head'
$$;

-- a student or teacher of the school this school admin runs
create or replace function public.lms_heads_user(uid uuid) returns boolean
language sql stable security definer set search_path = public as $$
  select exists (select 1 from lms.profiles p where p.id = uid and p.role in ('student', 'mentor')
                 and p.school_id is not null and p.school_id = public.lms_head_school())
$$;

-- the class teacher of a student, or the school admin of the student's school or class
create or replace function public.lms_teaches_student(uid uuid) returns boolean
language sql stable security definer set search_path = public as $$
  select exists (select 1 from lms.class_members m join lms.classes c on c.id = m.class_id
                 where m.student_id = uid and (c.teacher_id = auth.uid() or (c.school_id is not null and c.school_id = public.lms_head_school())))
      or exists (select 1 from lms.profiles p where p.id = uid and p.role = 'student' and p.school_id is not null and p.school_id = public.lms_head_school())
$$;

create or replace function public.lms_teaches_class(cid uuid) returns boolean
language sql stable security definer set search_path = public as $$
  select exists (select 1 from lms.classes c where c.id = cid and (c.teacher_id = auth.uid() or (c.school_id is not null and c.school_id = public.lms_head_school())))
$$;

-- may the person signed in see this user's work?
create or replace function public.lms_sees(uid uuid) returns boolean
language sql stable security definer set search_path = public as $$
  select public.lms_role() is not null and (uid = auth.uid() or public.lms_is_admin() or public.lms_teaches_student(uid) or public.lms_heads_user(uid))
$$;

-- is this assignment for this student? (chosen students, or a class it goes to that has not cancelled it)
create or replace function public.lms_targets(t lms.tasks, uid uuid) returns boolean
language sql stable security definer set search_path = public as $$
  select case when cardinality(t.student_ids) > 0 then uid = any (t.student_ids)
    else exists (select 1 from lms.class_members m where m.student_id = uid
                 and (t.all_classes or m.class_id = any (t.class_ids) or m.class_id = t.class_id)
                 and not (m.class_id = any (t.excluded_class_ids))) end
$$;

-- may the person signed in see this assignment?
create or replace function public.lms_task_visible(t lms.tasks) returns boolean
language sql stable security definer set search_path = public as $$
  select public.lms_is_admin() or t.created_by = auth.uid()
      or (t.all_classes and exists (select 1 from lms.classes c where c.teacher_id = auth.uid() or (c.school_id is not null and c.school_id = public.lms_head_school())))
      or exists (select 1 from unnest(t.class_ids || t.class_id) c where c is not null and public.lms_teaches_class(c))
      or exists (select 1 from unnest(t.student_ids) s where public.lms_teaches_student(s))
      or public.lms_targets(t, auth.uid())
$$;

-- is an answer right? letters and words exactly (ignoring case and spaces), numbers within 0.5%
create or replace function public.lms_right(k text, a text) returns boolean
language sql immutable set search_path = public as $$
  select case
    when coalesce(trim(a), '') = '' then false
    when trim(k) ~ '^[-+]?([0-9]+\.?[0-9]*|\.[0-9]+)$' and trim(a) ~ '^[-+]?([0-9]+\.?[0-9]*|\.[0-9]+)$'
      then abs(trim(a)::numeric - trim(k)::numeric) <= greatest(0.000000001, abs(trim(k)::numeric) * 0.005)
    else lower(regexp_replace(k, '\s', '', 'g')) = lower(regexp_replace(a, '\s', '', 'g'))
  end
$$;

-- the answer key as a student may see it: answers only after an attempt, and only when the exam reveals them
create or replace function public.lms_key_for(t lms.tasks, uid uuid, staff boolean) returns jsonb
language sql stable security definer set search_path = public as $$
  select coalesce(jsonb_agg(
           jsonb_strip_nulls(jsonb_build_object(
             't', e.v ->> 't', 'm', coalesce((e.v ->> 'm')::numeric, 1), 'q', e.v ->> 'q', 'o', e.v -> 'o',
             'min', e.v -> 'min', 'max', e.v -> 'max',
             'k', case when t.type = 'survey' then 'scale' when (e.v ->> 'a') ~ '^[A-E]$' then 'mc' else 'text' end,
             'a', case when staff or (t.reveal and exists (select 1 from lms.attempts x where x.task_id = t.id and x.user_id = uid))
                       then e.v ->> 'a' end))
           order by e.i), '[]'::jsonb)
  from jsonb_array_elements(t.key) with ordinality e(v, i)
$$;

create or replace function public.lms_code(n int) returns text
language sql volatile set search_path = public as $$
  select string_agg(substr('ABCDEFGHJKLMNPQRSTUVWXYZ23456789', 1 + floor(random() * 32)::int, 1), '') from generate_series(1, n)
$$;

-- ---------------------------------------------------------------------
-- New account → profile. The very first account becomes the admin.
-- ---------------------------------------------------------------------
create or replace function public.lms_handle_new_user() returns trigger
language plpgsql security definer set search_path = public as $$
declare m jsonb := coalesce(new.raw_user_meta_data, '{}'::jsonb); first boolean;
begin
  first := not exists (select 1 from lms.profiles);
  insert into lms.profiles (id, username, name, role, requested)
  values (new.id, lower(m ->> 'username'), coalesce(nullif(trim(m ->> 'display_name'), ''), m ->> 'username'),
          case when first then 'admin' else 'student' end,
          case when not first and m ->> 'role' in ('mentor', 'teacher') then 'mentor' end);
  return new;
end $$;

drop trigger if exists lms_on_auth_user_created on auth.users;
create trigger lms_on_auth_user_created after insert on auth.users
  for each row execute function public.lms_handle_new_user();

-- for the sign-up form (also before sign-in)
create or replace function public.lms_username_available(u text) returns boolean
language sql stable security definer set search_path = public as $$
  select lower(u) ~ '^[a-z0-9_.]{3,20}$' and not exists (select 1 from lms.profiles where username = lower(u))
$$;

-- ---------------------------------------------------------------------
-- Everything the page needs after sign-in, in one call
-- ---------------------------------------------------------------------
create or replace function public.lms_bootstrap() returns jsonb
language plpgsql volatile security definer set search_path = public as $$
declare me lms.profiles; r text; staff boolean; ids uuid[]; tids uuid[];
begin
  select * into me from lms.profiles where id = auth.uid();
  if me.id is null then return null; end if;
  if me.status <> 'active' then return jsonb_build_object('me', jsonb_build_object('id', me.id, 'name', me.name, 'blocked', true)); end if;
  r := me.role; staff := r in ('admin', 'mentor', 'head');
  update lms.profiles set last_seen = now() where id = me.id;

  -- people this person may see: admin everyone; school admin their school; mentor their students; student themself
  select array_agg(p.id) into ids from lms.profiles p
  where p.id = me.id or r = 'admin' or (r in ('mentor', 'head') and public.lms_teaches_student(p.id)) or (r = 'head' and public.lms_heads_user(p.id));
  select array_agg(t.id) into tids from lms.tasks t where public.lms_task_visible(t);

  return jsonb_build_object(
    'me', jsonb_build_object('id', me.id, 'name', me.name, 'user', me.username, 'role', r, 'requested', me.requested, 'school', me.school_id),
    'db', 7,   -- database version; the site warns the admin when schema.sql needs re-running
    'schools', (select coalesce(jsonb_agg(jsonb_build_object('id', s.id, 'name', s.name) order by s.name), '[]'::jsonb) from lms.schools s),
    -- for a school admin: active students and teachers not yet in any school (name only), and mentor requests, so they can be added
    'pool', case when r = 'head' then (select coalesce(jsonb_agg(jsonb_build_object('id', p.id, 'name', p.name, 'user', p.username, 'role', p.role,
               'requested', p.requested, 'created_at', p.created_at) order by p.name), '[]'::jsonb)
             from lms.profiles p where p.status = 'active' and p.school_id is null and p.role in ('student', 'mentor')) else '[]'::jsonb end,
    'users', (select coalesce(jsonb_agg(jsonb_build_object(
                'id', p.id, 'name', p.name, 'user', p.username, 'role', p.role, 'status', p.status, 'requested', p.requested, 'school', p.school_id,
                'classes', (select coalesce(jsonb_agg(m.class_id), '[]'::jsonb) from lms.class_members m where m.student_id = p.id),
                'last_seen', p.last_seen, 'created_at', p.created_at)), '[]'::jsonb)
              from lms.profiles p where p.id = any (ids)),
    'names', (select coalesce(jsonb_object_agg(p.id, p.name), '{}'::jsonb) from lms.profiles p
              where p.id = any (ids)
                 or p.id in (select c.teacher_id from lms.classes c join lms.class_members m on m.class_id = c.id where m.student_id = any (ids))
                 or p.id in (select c.teacher_id from lms.classes c where r = 'admin' or (r = 'head' and c.school_id = me.school_id))
                 or p.id in (select n.by_id from lms.notes n where n.student_id = any (ids))
                 or p.id in (select t.created_by from lms.tasks t where t.id = any (tids))),
    'classes', (select coalesce(jsonb_agg(jsonb_build_object('id', c.id, 'name', c.name, 'teacher', c.teacher_id, 'school', c.school_id,
                  'code', case when c.teacher_id = me.id or r = 'admin' or (r = 'head' and c.school_id = me.school_id) then c.join_code end) order by c.name), '[]'::jsonb)
                from lms.classes c
                where c.teacher_id = me.id or r = 'admin' or (r = 'head' and c.school_id = me.school_id)
                   or exists (select 1 from lms.class_members m where m.class_id = c.id and m.student_id = me.id)),
    'tasks', (select coalesce(jsonb_agg(jsonb_build_object(
                'id', t.id, 'type', t.type, 'title', t.title, 'subject', t.subject, 'link', t.link, 'notes', t.notes,
                'class_ids', to_jsonb(array(select distinct c from unnest(t.class_ids || t.class_id) c where c is not null)),
                'all', t.all_classes, 'excluded', to_jsonb(t.excluded_class_ids),
                'to', to_jsonb(t.student_ids), 'media', t.media_id, 'due', t.due, 'mins', t.mins,
                'opts', t.opts, 'reveal', t.reveal, 'by', t.created_by, 'at', t.created_at,
                'key', public.lms_key_for(t, me.id, staff)) order by t.due nulls last, t.created_at), '[]'::jsonb)
              from lms.tasks t where t.id = any (tids)),
    'attempts', (select coalesce(jsonb_agg(jsonb_build_object('id', a.id, 'task', a.task_id, 'user', a.user_id, 'ans', a.ans, 'ok', a.ok,
                   'got', a.got, 'tot', a.tot, 'secs', a.secs, 'at', a.at) order by a.at), '[]'::jsonb)
                 from lms.attempts a where a.user_id = any (ids) and a.task_id = any (tids)),
    'logs', (select coalesce(jsonb_agg(jsonb_build_object('id', l.id, 'task', l.task_id, 'user', l.user_id, 'type', l.type, 'title', l.title,
               'mins', l.mins, 'pages', l.pages, 'status', l.status, 'rating', l.rating, 'note', l.note, 'at', l.at) order by l.at), '[]'::jsonb)
             from lms.logs l where l.user_id = any (ids)),
    'notes', (select coalesce(jsonb_agg(jsonb_build_object('id', n.id, 'user', n.student_id, 'by', n.by_id, 'task', n.task_id,
                'text', n.text, 'at', n.at, 'read', n.read_at is not null) order by n.at), '[]'::jsonb)
              from lms.notes n where n.student_id = any (ids)),
    'studied', (select coalesce(jsonb_agg(jsonb_build_object('user', s.user_id, 'topic', s.topic, 'at', s.at)), '[]'::jsonb)
                from lms.studied s where s.user_id = any (ids)),
    -- tracked reading and viewing time per person, book or video and day (last 12 months, for reports)
    'track', (select coalesce(jsonb_agg(jsonb_build_object('user', z.user_id, 'media', z.media_id, 'day', z.day, 'secs', z.s, 'items', z.n)), '[]'::jsonb)
              from (select user_id, media_id, day, sum(secs)::int s, count(*)::int n from lms.activity
                    where user_id = any (ids) and day > current_date - 366 group by 1, 2, 3) z),
    'res', (select coalesce(jsonb_object_agg(topic, url), '{}'::jsonb) from lms.resources),
    'media', (select coalesce(jsonb_agg(jsonb_build_object('id', m.id, 'kind', m.kind, 'title', m.title, 'url', m.url, 'meta', m.meta,
                'by', m.created_by, 'at', m.created_at) order by m.created_at), '[]'::jsonb) from lms.media m)
  );
end $$;

-- ---------------------------------------------------------------------
-- Classes
-- ---------------------------------------------------------------------
create or replace function public.lms_create_class(p_name text) returns jsonb
language plpgsql security definer set search_path = public as $$
declare c lms.classes; jc text;
begin
  if coalesce(public.lms_role(), '') not in ('mentor', 'head', 'admin') then raise exception 'Only mentors can create classes.'; end if;
  loop jc := public.lms_code(6); exit when not exists (select 1 from lms.classes where join_code = jc); end loop;
  insert into lms.classes (name, teacher_id, join_code, school_id)
  values (coalesce(nullif(trim(p_name), ''), 'My class'), auth.uid(), jc, (select school_id from lms.profiles where id = auth.uid())) returning * into c;
  return jsonb_build_object('id', c.id, 'name', c.name, 'join_code', c.join_code);
end $$;

create or replace function public.lms_join_class(p_code text) returns jsonb
language plpgsql security definer set search_path = public as $$
declare c lms.classes;
begin
  if public.lms_role() is null then raise exception 'Not signed in.'; end if;
  select * into c from lms.classes where join_code = upper(trim(p_code));
  if c.id is null then raise exception 'No class has this code.'; end if;
  insert into lms.class_members (class_id, student_id) values (c.id, auth.uid()) on conflict do nothing;
  update lms.profiles set school_id = c.school_id where id = auth.uid() and role = 'student' and school_id is null and c.school_id is not null;
  return jsonb_build_object('class', c.name, 'teacher', (select name from lms.profiles where id = c.teacher_id));
end $$;

-- schools (admin)
create or replace function public.lms_save_school(p_id uuid, p_name text) returns uuid
language plpgsql security definer set search_path = public as $$
declare sid uuid := p_id;
begin
  if not public.lms_is_admin() then raise exception 'Only the admin can manage schools.'; end if;
  if trim(coalesce(p_name, '')) = '' then raise exception 'The school needs a name.'; end if;
  if sid is null then insert into lms.schools (name) values (trim(p_name)) returning id into sid;
  else update lms.schools set name = trim(p_name) where id = sid; end if;
  return sid;
end $$;

create or replace function public.lms_delete_school(p_id uuid) returns void
language plpgsql security definer set search_path = public as $$
begin
  if not public.lms_is_admin() then raise exception 'Only the admin can manage schools.'; end if;
  delete from lms.schools where id = p_id;   -- its teachers, students and classes stay, without a school
end $$;

-- put people (teachers or students) in a school, or take them out (p_school null)
create or replace function public.lms_set_school(p_users uuid[], p_school uuid) returns int
language plpgsql security definer set search_path = public as $$
declare n int; hs uuid := public.lms_head_school();
begin
  if not public.lms_is_admin() then
    if hs is null then raise exception 'Only the admin can change schools.'; end if;
    if p_school is not null and p_school <> hs then raise exception 'You can only add people to your own school.'; end if;
    if exists (select 1 from lms.profiles where id = any (p_users) and (role not in ('student', 'mentor') or (school_id is not null and school_id <> hs))) then
      raise exception 'Some of these people belong to another school.';
    end if;
  end if;
  update lms.profiles set school_id = p_school where id = any (p_users);
  get diagnostics n = row_count; return n;
end $$;

-- create or change a class: name, teacher, school (admin)
create or replace function public.lms_save_class(p jsonb) returns uuid
language plpgsql security definer set search_path = public as $$
declare cid uuid := nullif(p ->> 'id', '')::uuid; tid uuid := nullif(p ->> 'teacher', '')::uuid; sid uuid := nullif(p ->> 'school', '')::uuid; jc text;
        adm boolean := public.lms_is_admin(); hs uuid := public.lms_head_school();
begin
  if not adm and hs is null then raise exception 'Only the admin or a school admin can do this.'; end if;
  if not adm then
    sid := hs;   -- a school admin's classes are always in their school
    if cid is not null and not exists (select 1 from lms.classes where id = cid and school_id = hs) then raise exception 'This class is not in your school.'; end if;
  end if;
  if trim(coalesce(p ->> 'name', '')) = '' then raise exception 'The class needs a name.'; end if;
  if tid is null or not exists (select 1 from lms.profiles where id = tid and role in ('mentor', 'head', 'admin') and (adm or id = auth.uid() or school_id = hs)) then
    raise exception 'Choose a teacher of the school as the class teacher.';
  end if;
  if cid is null then
    loop jc := public.lms_code(6); exit when not exists (select 1 from lms.classes where join_code = jc); end loop;
    insert into lms.classes (name, teacher_id, school_id, join_code) values (trim(p ->> 'name'), tid, sid, jc) returning id into cid;
  else
    update lms.classes set name = trim(p ->> 'name'), teacher_id = tid, school_id = sid where id = cid;
  end if;
  return cid;
end $$;

-- add several students to a class (admin), or take them out (admin or the class teacher)
create or replace function public.lms_class_members(p_class uuid, p_users uuid[], p_in boolean) returns int
language plpgsql security definer set search_path = public as $$
declare n int;
begin
  if not (public.lms_is_admin() or public.lms_teaches_class(p_class)) then raise exception 'Not your class.'; end if;
  if p_in then
    if not public.lms_is_admin() and public.lms_head_school() is null then raise exception 'Only the admin or the school admin can add students directly; students join with the class code.'; end if;
    insert into lms.class_members (class_id, student_id)
    select p_class, u from unnest(p_users) u
    where exists (select 1 from lms.profiles where id = u and role = 'student' and (public.lms_is_admin() or school_id is null or school_id = public.lms_head_school()))
    on conflict do nothing;
    get diagnostics n = row_count;
    -- a student without a school joins the school of the class
    update lms.profiles set school_id = (select school_id from lms.classes where id = p_class)
    where id = any (p_users) and role = 'student' and school_id is null;
  else
    delete from lms.class_members where class_id = p_class and student_id = any (p_users);
    get diagnostics n = row_count;
  end if;
  return n;
end $$;

create or replace function public.lms_class_member(p_class uuid, p_user uuid, p_in boolean) returns void
language plpgsql security definer set search_path = public as $$
begin
  if not (public.lms_is_admin() or public.lms_teaches_class(p_class)) then raise exception 'Not your class.'; end if;
  if p_in then
    perform public.lms_class_members(p_class, array[p_user], true);
  else
    delete from lms.class_members where class_id = p_class and student_id = p_user;
  end if;
end $$;

create or replace function public.lms_delete_class(p_id uuid) returns void
language plpgsql security definer set search_path = public as $$
begin
  if not (public.lms_is_admin() or public.lms_teaches_class(p_id)) then raise exception 'Not your class.'; end if;
  delete from lms.classes where id = p_id;
end $$;

-- ---------------------------------------------------------------------
-- People (admin), passwords (admin, and mentors for their own students)
-- ---------------------------------------------------------------------
create or replace function public.lms_set_role(p_user uuid, p_role text) returns void
language plpgsql security definer set search_path = public as $$
declare hs uuid := public.lms_head_school(); t lms.profiles;
begin
  select * into t from lms.profiles where id = p_user;
  if t.id is null then raise exception 'Account not found.'; end if;
  if not public.lms_is_admin() then
    -- a school admin may only accept a mentor request; the new mentor joins their school
    if hs is null then raise exception 'Only the admin can change roles.'; end if;
    if p_role <> 'mentor' or t.requested is distinct from 'mentor' or t.role <> 'student' or (t.school_id is not null and t.school_id <> hs) then
      raise exception 'A school admin can only accept mentor requests.';
    end if;
    update lms.profiles set role = 'mentor', requested = null, school_id = hs where id = p_user;
    return;
  end if;
  if p_role not in ('student', 'mentor', 'head', 'admin') then raise exception 'Unknown role.'; end if;
  if p_role = 'head' and t.school_id is null then raise exception 'Put this person in a school first, then make them its school admin.'; end if;
  if p_role <> 'admin' and exists (select 1 from lms.profiles where id = p_user and role = 'admin')
     and (select count(*) from lms.profiles where role = 'admin' and status = 'active') <= 1 then
    raise exception 'There must be at least one admin.';
  end if;
  update lms.profiles set role = p_role, requested = null where id = p_user;
end $$;

-- change a person's display name (admin, or the school admin for their school's students and teachers)
create or replace function public.lms_set_name(p_user uuid, p_name text) returns void
language plpgsql security definer set search_path = public as $$
begin
  if not (public.lms_is_admin() or public.lms_heads_user(p_user)) then raise exception 'Only the admin or the school admin can change names.'; end if;
  if trim(coalesce(p_name, '')) = '' then raise exception 'The name cannot be empty.'; end if;
  if length(trim(p_name)) > 80 then raise exception 'The name is too long: 80 characters at most.'; end if;
  update lms.profiles set name = trim(p_name) where id = p_user;
end $$;

create or replace function public.lms_set_status(p_user uuid, p_status text) returns void
language plpgsql security definer set search_path = public as $$
begin
  if not (public.lms_is_admin() or public.lms_heads_user(p_user)) then raise exception 'Only the admin or the school admin can block accounts.'; end if;
  if p_user = auth.uid() then raise exception 'You cannot block yourself.'; end if;
  if p_status not in ('active', 'blocked') then raise exception 'Unknown status.'; end if;
  update lms.profiles set status = p_status where id = p_user;
end $$;

create or replace function public.lms_decline_request(p_user uuid) returns void
language plpgsql security definer set search_path = public as $$
begin
  if not (public.lms_is_admin() or (public.lms_head_school() is not null
          and exists (select 1 from lms.profiles where id = p_user and (school_id is null or school_id = public.lms_head_school())))) then
    raise exception 'Only the admin can do this.';
  end if;
  update lms.profiles set requested = null where id = p_user;
end $$;

-- a new password set by the admin (anyone) or by a mentor (their own students); the person passes it on in person
create or replace function public.lms_set_password(p_user uuid, p_password text) returns void
language plpgsql security definer set search_path = public, extensions as $$
declare t lms.profiles;
begin
  select * into t from lms.profiles where id = p_user;
  if t.id is null then raise exception 'Account not found.'; end if;
  if not (public.lms_is_admin() or public.lms_heads_user(p_user) or (t.role = 'student' and public.lms_teaches_student(p_user))) then raise exception 'You cannot change this password.'; end if;
  if length(coalesce(p_password, '')) < 6 then raise exception 'The password needs at least 6 characters.'; end if;
  update auth.users set encrypted_password = extensions.crypt(p_password, extensions.gen_salt('bf')) where id = p_user;
end $$;

-- ---------------------------------------------------------------------
-- Mentors and admins: assignments, notes, study links, books and videos
-- ---------------------------------------------------------------------
create or replace function public.lms_save_task(p jsonb) returns uuid
language plpgsql security definer set search_path = public as $$
declare r text := public.lms_role(); tid uuid := nullif(p ->> 'id', '')::uuid; old lms.tasks;
        cids uuid[]; sids uuid[]; allc boolean := coalesce((p ->> 'all_classes')::boolean, false);
        ty text := p ->> 'type'; lk text := trim(coalesce(p ->> 'link', '')); k jsonb := coalesce(p -> 'key', '[]'::jsonb);
begin
  if coalesce(r, '') not in ('admin', 'head', 'mentor') then raise exception 'Only mentors can set assignments.'; end if;
  if ty not in ('exam', 'video', 'reading', 'practice', 'other', 'survey') then raise exception 'Unknown assignment type.'; end if;
  if trim(coalesce(p ->> 'title', '')) = '' then raise exception 'The assignment needs a title.'; end if;
  if lk <> '' and lk !~ '^https://' then raise exception 'The link must start with https://'; end if;
  cids := array(select distinct x::uuid from jsonb_array_elements_text(coalesce(p -> 'class_ids', '[]'::jsonb)) x);
  sids := array(select distinct x::uuid from jsonb_array_elements_text(coalesce(p -> 'to', '[]'::jsonb)) x);
  if allc and r <> 'admin' then raise exception 'Only the admin can send work to every class.'; end if;
  if not allc and cardinality(cids) = 0 and cardinality(sids) = 0 then raise exception 'Choose at least one class or student.'; end if;
  if r <> 'admin' and exists (select 1 from unnest(cids) c where not public.lms_teaches_class(c)) then raise exception 'You can only assign work to your own classes.'; end if;
  if r <> 'admin' and exists (select 1 from unnest(sids) s where not public.lms_teaches_student(s)) then raise exception 'You can only assign work to your own students.'; end if;
  if ty = 'exam' and jsonb_array_length(k) = 0 then raise exception 'An exam needs an answer key.'; end if;
  if ty = 'survey' and jsonb_array_length(k) = 0 then raise exception 'A survey needs at least one question.'; end if;
  if ty not in ('exam', 'survey') then k := '[]'::jsonb; end if;
  if tid is not null then
    select * into old from lms.tasks where id = tid;
    if old.id is null then raise exception 'Assignment not found.'; end if;
    if r <> 'admin' and old.created_by <> auth.uid() then raise exception 'You can only change your own assignments.'; end if;
    update lms.tasks set type = ty, title = trim(p ->> 'title'), subject = nullif(trim(coalesce(p ->> 'subject', '')), ''),
      link = nullif(lk, ''), notes = nullif(trim(coalesce(p ->> 'notes', '')), ''), class_id = null, class_ids = cids, all_classes = allc,
      student_ids = sids, media_id = nullif(p ->> 'media', '')::uuid, due = nullif(p ->> 'due', '')::date, mins = nullif(p ->> 'mins', '')::int,
      opts = case when (p ->> 'opts') = '5' then 5 else 4 end, reveal = coalesce((p ->> 'reveal')::boolean, true), key = k, updated_at = now()
    where id = tid;
  else
    insert into lms.tasks (type, title, subject, link, notes, class_ids, all_classes, student_ids, media_id, due, mins, opts, reveal, key, created_by)
    values (ty, trim(p ->> 'title'), nullif(trim(coalesce(p ->> 'subject', '')), ''), nullif(lk, ''), nullif(trim(coalesce(p ->> 'notes', '')), ''),
            cids, allc, sids, nullif(p ->> 'media', '')::uuid, nullif(p ->> 'due', '')::date, nullif(p ->> 'mins', '')::int,
            case when (p ->> 'opts') = '5' then 5 else 4 end, coalesce((p ->> 'reveal')::boolean, true), k, auth.uid())
    returning id into tid;
  end if;
  return tid;
end $$;

-- a class teacher (or the admin) cancels an assignment for one class, or brings it back
create or replace function public.lms_cancel_for_class(p_task uuid, p_class uuid, p_cancel boolean) returns void
language plpgsql security definer set search_path = public as $$
begin
  if not (public.lms_is_admin() or public.lms_teaches_class(p_class)) then raise exception 'This is not your class.'; end if;
  update lms.tasks set excluded_class_ids = case when p_cancel then array(select distinct x from unnest(excluded_class_ids || p_class) x)
                                                 else array_remove(excluded_class_ids, p_class) end
  where id = p_task;
end $$;

create or replace function public.lms_delete_task(p_id uuid) returns void
language plpgsql security definer set search_path = public as $$
declare t lms.tasks;
begin
  select * into t from lms.tasks where id = p_id;
  if t.id is null then return; end if;
  if not (public.lms_is_admin() or t.created_by = auth.uid()) then raise exception 'You can only delete your own assignments.'; end if;
  delete from lms.tasks where id = p_id;
end $$;

create or replace function public.lms_send_note(p_student uuid, p_text text, p_task uuid default null) returns uuid
language plpgsql security definer set search_path = public as $$
declare nid uuid;
begin
  if coalesce(public.lms_role(), '') not in ('admin', 'head', 'mentor') then raise exception 'Only mentors can send notes.'; end if;
  if not (public.lms_is_admin() or public.lms_teaches_student(p_student)) then raise exception 'This student is not in your classes.'; end if;
  if trim(coalesce(p_text, '')) = '' then raise exception 'The note is empty.'; end if;
  insert into lms.notes (student_id, by_id, task_id, text) values (p_student, auth.uid(), p_task, left(trim(p_text), 4000)) returning id into nid;
  return nid;
end $$;

create or replace function public.lms_save_resources(p jsonb) returns int
language plpgsql security definer set search_path = public as $$
declare k text; v text; n int := 0;
begin
  if coalesce(public.lms_role(), '') not in ('admin', 'head', 'mentor') then raise exception 'Only mentors can change study links.'; end if;
  for k, v in select key, value #>> '{}' from jsonb_each(coalesce(p, '{}'::jsonb)) loop
    if trim(coalesce(v, '')) = '' then delete from lms.resources where topic = k;
    elsif trim(v) ~ '^https://' then
      insert into lms.resources (topic, url, updated_by) values (k, trim(v), auth.uid())
      on conflict (topic) do update set url = excluded.url, updated_by = excluded.updated_by, updated_at = now();
      n := n + 1;
    end if;
  end loop;
  return n;
end $$;

create or replace function public.lms_save_media(p jsonb) returns uuid
language plpgsql security definer set search_path = public as $$
declare mid uuid := nullif(p ->> 'id', '')::uuid; k text := p ->> 'kind'; old lms.media;
begin
  if coalesce(public.lms_role(), '') not in ('admin', 'head', 'mentor') then raise exception 'Only mentors can add books and videos.'; end if;
  if k not in ('book', 'video', 'playlist') then raise exception 'Unknown kind.'; end if;
  if trim(coalesce(p ->> 'title', '')) = '' or trim(coalesce(p ->> 'url', '')) = '' then raise exception 'Give a title and a file or link.'; end if;
  if mid is not null then
    select * into old from lms.media where id = mid;
    if old.id is null then raise exception 'Not found.'; end if;
    if not (public.lms_is_admin() or old.created_by = auth.uid()) then raise exception 'You can only change what you added.'; end if;
    update lms.media set kind = k, title = trim(p ->> 'title'), url = trim(p ->> 'url'), meta = coalesce(p -> 'meta', '{}'::jsonb) where id = mid;
  else
    insert into lms.media (kind, title, url, meta, created_by) values (k, trim(p ->> 'title'), trim(p ->> 'url'), coalesce(p -> 'meta', '{}'::jsonb), auth.uid())
    returning id into mid;
  end if;
  return mid;
end $$;

create or replace function public.lms_delete_media(p_id uuid) returns void
language plpgsql security definer set search_path = public as $$
declare m lms.media;
begin
  select * into m from lms.media where id = p_id;
  if m.id is null then return; end if;
  if not (public.lms_is_admin() or m.created_by = auth.uid()) then raise exception 'You can only remove what you added.'; end if;
  delete from lms.media where id = p_id;
end $$;

-- ---------------------------------------------------------------------
-- Students: exams, study log, notes, topics, tracking
-- ---------------------------------------------------------------------
create or replace function public.lms_submit(p_task uuid, p_ans jsonb, p_secs int) returns jsonb
language plpgsql security definer set search_path = public as $$
declare t lms.tasks; e record; a text; good boolean; m numeric; ok jsonb := '[]'::jsonb; got numeric := 0; tot numeric := 0; x lms.attempts;
begin
  if public.lms_role() is null then raise exception 'Not signed in.'; end if;
  select * into t from lms.tasks where id = p_task;
  if t.id is null or t.type not in ('exam', 'survey') then raise exception 'Exam not found.'; end if;
  if not public.lms_targets(t, auth.uid()) then raise exception 'This is not assigned to you.'; end if;
  if t.type = 'survey' then   -- no marking: check each rating is in its range and store the answers
    for e in select v, (i - 1)::int as n from jsonb_array_elements(t.key) with ordinality q(v, i) loop
      a := coalesce(p_ans ->> e.n, '');
      if a <> '' and (a !~ '^[0-9]+$' or a::int < coalesce((e.v ->> 'min')::int, 1) or a::int > coalesce((e.v ->> 'max')::int, 10)) then
        raise exception 'Answer % is out of range.', e.n + 1;
      end if;
    end loop;
    insert into lms.attempts (task_id, user_id, ans, ok, got, tot, secs)
    values (t.id, auth.uid(), coalesce(p_ans, '[]'::jsonb), '[]'::jsonb, 0, 0, least(greatest(coalesce(p_secs, 0), 0), 86400)) returning * into x;
    return jsonb_build_object('id', x.id, 'task', x.task_id, 'user', x.user_id, 'ans', x.ans, 'ok', x.ok, 'got', 0, 'tot', 0, 'secs', x.secs, 'at', x.at);
  end if;
  for e in select v, (i - 1)::int as n from jsonb_array_elements(t.key) with ordinality q(v, i) loop
    a := coalesce(p_ans ->> e.n, '');
    good := public.lms_right(e.v ->> 'a', a);
    m := coalesce((e.v ->> 'm')::numeric, 1);
    ok := ok || to_jsonb(good); tot := tot + m; if good then got := got + m; end if;
  end loop;
  insert into lms.attempts (task_id, user_id, ans, ok, got, tot, secs)
  values (t.id, auth.uid(), coalesce(p_ans, '[]'::jsonb), ok, got, tot, least(greatest(coalesce(p_secs, 0), 0), 86400))
  returning * into x;
  return jsonb_build_object('id', x.id, 'task', x.task_id, 'user', x.user_id, 'ans', x.ans, 'ok', x.ok, 'got', x.got, 'tot', x.tot, 'secs', x.secs, 'at', x.at,
                            'key', public.lms_key_for(t, auth.uid(), false));
end $$;

create or replace function public.lms_log(p jsonb) returns uuid
language plpgsql security definer set search_path = public as $$
declare tid uuid := nullif(p ->> 'task', '')::uuid; t lms.tasks; lid uuid; ty text := p ->> 'type';
begin
  if public.lms_role() is null then raise exception 'Not signed in.'; end if;
  if tid is not null then
    select * into t from lms.tasks where id = tid;
    if t.id is null or not public.lms_targets(t, auth.uid()) then raise exception 'This assignment is not yours.'; end if;
    ty := case when t.type in ('exam', 'survey') then 'other' else t.type end;
  end if;
  if ty not in ('video', 'reading', 'practice', 'other') then ty := 'other'; end if;
  insert into lms.logs (user_id, task_id, type, title, mins, pages, status, rating, note)
  values (auth.uid(), tid, ty, left(nullif(trim(coalesce(p ->> 'title', '')), ''), 300),
          least(greatest(coalesce((p ->> 'mins')::int, 0), 0), 600), least(greatest(coalesce((p ->> 'pages')::int, 0), 0), 2000),
          case when p ->> 'status' = 'doing' then 'doing' else 'done' end, least(greatest(coalesce((p ->> 'rating')::int, 0), 0), 5),
          left(nullif(trim(coalesce(p ->> 'note', '')), ''), 2000))
  returning id into lid;
  return lid;
end $$;

create or replace function public.lms_notes_read() returns int
language sql security definer set search_path = public as $$
  with u as (update lms.notes set read_at = now() where student_id = auth.uid() and read_at is null returning 1) select count(*)::int from u
$$;

create or replace function public.lms_set_studied(p_topic text, p_on boolean) returns void
language plpgsql security definer set search_path = public as $$
begin
  if public.lms_role() is null then raise exception 'Not signed in.'; end if;
  if p_on then insert into lms.studied (user_id, topic) values (auth.uid(), left(p_topic, 200)) on conflict (user_id, topic) do update set at = now();
  else delete from lms.studied where user_id = auth.uid() and topic = p_topic; end if;
end $$;

-- called by the book reader and the video player every few seconds while in use
create or replace function public.lms_track(p_media uuid, p_item text, p_title text, p_secs int, p_open boolean, p_pos numeric default null, p_dur numeric default null)
returns void language plpgsql security definer set search_path = public as $$
begin
  if public.lms_role() is null or not exists (select 1 from lms.media where id = p_media) then return; end if;
  insert into lms.activity (user_id, media_id, item, title, secs, opens, maxpos, dur)
  values (auth.uid(), p_media, left(coalesce(p_item, '?'), 100), left(p_title, 300), least(greatest(coalesce(p_secs, 0), 0), 120),
          case when p_open then 1 else 0 end, p_pos, p_dur)
  on conflict (user_id, media_id, item, day) do update set
    secs   = lms.activity.secs + excluded.secs,
    opens  = lms.activity.opens + excluded.opens,
    maxpos = greatest(coalesce(lms.activity.maxpos, 0), coalesce(excluded.maxpos, 0)),
    dur    = coalesce(excluded.dur, lms.activity.dur),
    title  = coalesce(nullif(excluded.title, ''), lms.activity.title),
    last_at = now();
end $$;

create or replace function public.lms_click(p_url text, p_task uuid default null) returns void
language plpgsql security definer set search_path = public as $$
begin
  if public.lms_role() is null or coalesce(p_url, '') !~ '^https://' then return; end if;
  insert into lms.clicks (user_id, task_id, url) values (auth.uid(), p_task, left(p_url, 500));
end $$;

-- what a student opened, read and watched, and which outside links they opened
create or replace function public.lms_student_activity(p_user uuid) returns jsonb
language plpgsql stable security definer set search_path = public as $$
begin
  if not public.lms_sees(p_user) then raise exception 'Not allowed.'; end if;
  return jsonb_build_object(
    'media', (select coalesce(jsonb_agg(jsonb_build_object('media', z.media_id, 'item', z.item, 'title', z.title, 'secs', z.secs, 'opens', z.opens,
                'maxpos', z.maxpos, 'dur', z.dur, 'last', z.last_at, 'days', z.days) order by z.last_at desc), '[]'::jsonb)
              from (select media_id, item, max(title) title, sum(secs)::int secs, sum(opens)::int opens, max(maxpos) maxpos, max(dur) dur,
                           max(last_at) last_at, count(*)::int days
                    from lms.activity where user_id = p_user group by media_id, item) z),
    'links', (select coalesce(jsonb_agg(jsonb_build_object('url', z.url, 'n', z.n, 'last', z.last, 'task', z.task) order by z.last desc), '[]'::jsonb)
              from (select url, count(*)::int n, max(at) last, max(task_id::text) task from lms.clicks where user_id = p_user group by url) z),
    'last_seen', (select last_seen from lms.profiles where id = p_user)
  );
end $$;

-- ---------------------------------------------------------------------
-- Books: a private storage bucket; signed-in people read, mentors upload
-- ---------------------------------------------------------------------
insert into storage.buckets (id, name, public) values ('lms-books', 'lms-books', false) on conflict (id) do nothing;
drop policy if exists lms_books_read   on storage.objects;
drop policy if exists lms_books_insert on storage.objects;
drop policy if exists lms_books_delete on storage.objects;
create policy lms_books_read   on storage.objects for select to authenticated using (bucket_id = 'lms-books');
create policy lms_books_insert on storage.objects for insert to authenticated with check (bucket_id = 'lms-books' and public.lms_role() in ('admin', 'head', 'mentor'));
create policy lms_books_delete on storage.objects for delete to authenticated using (bucket_id = 'lms-books' and public.lms_role() in ('admin', 'head', 'mentor'));

-- ---------------------------------------------------------------------
-- Who may call what: signed-in users only (and the username check before sign-up)
-- ---------------------------------------------------------------------
do $$ declare r record; begin
  for r in select p.oid::regprocedure sig from pg_proc p join pg_namespace n on n.oid = p.pronamespace
           where n.nspname = 'public' and p.proname like 'lms\_%'
  loop
    execute 'revoke all on function ' || r.sig || ' from public, anon';
    execute 'grant execute on function ' || r.sig || ' to authenticated';
  end loop;
end $$;
grant execute on function public.lms_username_available(text) to anon;
