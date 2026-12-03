-- منصة امتحانات أ. سهيلة - النسخة ٢ (Supabase / PostgreSQL)
-- الصقي الكود كله في SQL Editor ثم Run.
-- ملحوظة: بيمسح جداول النسخة الأولى (exams / submissions) ويبدأ من جديد.

drop table if exists public.submissions cascade;
drop table if exists public.attempts cascade;
drop table if exists public.questions cascade;
drop table if exists public.exams cascade;

create table public.exams (
  id uuid primary key default gen_random_uuid(),
  teacher uuid not null default auth.uid() references auth.users (id) on delete cascade,
  title text not null check (char_length(title) between 1 and 200),
  duration_minutes integer not null default 0 check (duration_minutes between 0 and 600),
  show_score boolean not null default true,
  published boolean not null default false,
  code text not null unique default substr(replace(gen_random_uuid()::text, '-', ''), 1, 10),
  created_at timestamptz not null default now()
);

create table public.questions (
  id uuid primary key default gen_random_uuid(),
  exam_id uuid not null references public.exams (id) on delete cascade,
  position integer not null default 0,
  kind text not null check (kind in ('mcq', 'fill', 'essay')),
  prompt text not null check (char_length(prompt) between 1 and 4000),
  options jsonb,
  answer_key jsonb,
  points numeric not null default 1 check (points >= 0 and points <= 1000)
);
create index on public.questions (exam_id, position);

create table public.attempts (
  id uuid primary key default gen_random_uuid(),
  exam_id uuid not null references public.exams (id) on delete cascade,
  token uuid not null unique default gen_random_uuid(),
  student_name text not null,
  started_at timestamptz not null default now(),
  submitted_at timestamptz,
  late boolean not null default false,
  answers jsonb not null default '{}'::jsonb,
  auto_score numeric not null default 0,
  auto_total numeric not null default 0,
  essay_total numeric not null default 0,
  essay_grades jsonb not null default '{}'::jsonb,
  final_score numeric,
  graded boolean not null default false
);
create index on public.attempts (exam_id, started_at desc);

alter table public.exams enable row level security;
alter table public.questions enable row level security;
alter table public.attempts enable row level security;

-- المعلمة فقط تقرا وتكتب في امتحاناتها. الطلبة (anon) مالهمش وصول مباشر للجداول خالص.
create policy exams_owner on public.exams for all to authenticated
  using (teacher = auth.uid()) with check (teacher = auth.uid());

create policy questions_owner on public.questions for all to authenticated
  using (exists (select 1 from public.exams e where e.id = exam_id and e.teacher = auth.uid()))
  with check (exists (select 1 from public.exams e where e.id = exam_id and e.teacher = auth.uid()));

create policy attempts_owner on public.attempts for all to authenticated
  using (exists (select 1 from public.exams e where e.id = exam_id and e.teacher = auth.uid()))
  with check (exists (select 1 from public.exams e where e.id = exam_id and e.teacher = auth.uid()));

revoke all on public.exams, public.questions, public.attempts from anon;
grant select, insert, update, delete on public.exams, public.questions, public.attempts to authenticated;

-- توحيد النص العربي للمقارنة (همزات، تشكيل، تاء مربوطة، أرقام...)
create or replace function public.norm_text(t text) returns text
language sql immutable set search_path = public as $$
  select btrim(regexp_replace(
    regexp_replace(
      translate(lower(coalesce(t, '')),
        'أإآٱىة' || chr(1600) || '٠١٢٣٤٥٦٧٨٩',
        'اااايه' || '0123456789'),
      '[\u064B-\u065F\u0670]', '', 'g'),
    '\s+', ' ', 'g'))
$$;

-- شكل الأسئلة للطالب: من غير مفاتيح الإجابة أبدًا
create or replace function public.student_questions(p_exam uuid) returns jsonb
language sql stable security definer set search_path = public as $$
  select coalesce(jsonb_agg(jsonb_build_object(
    'id', q.id, 'kind', q.kind, 'prompt', q.prompt,
    'options', q.options, 'points', q.points) order by q.position, q.id), '[]'::jsonb)
  from public.questions q where q.exam_id = p_exam
$$;

create or replace function public.exam_info(p_code text) returns jsonb
language plpgsql stable security definer set search_path = public as $$
declare e public.exams;
begin
  select * into e from public.exams where code = p_code and published;
  if not found then raise exception 'exam_not_found'; end if;
  return jsonb_build_object('title', e.title, 'duration_minutes', e.duration_minutes,
    'question_count', (select count(*) from public.questions where exam_id = e.id));
end $$;

create or replace function public.start_attempt(p_code text, p_name text) returns jsonb
language plpgsql security definer set search_path = public as $$
declare e public.exams; a public.attempts; nm text := btrim(coalesce(p_name, ''));
begin
  select * into e from public.exams where code = p_code and published;
  if not found then raise exception 'exam_not_found'; end if;
  if char_length(nm) < 2 or char_length(nm) > 80 then raise exception 'bad_name'; end if;
  if exists (select 1 from public.attempts x where x.exam_id = e.id
             and public.norm_text(x.student_name) = public.norm_text(nm)) then
    raise exception 'name_taken';
  end if;
  insert into public.attempts (exam_id, student_name) values (e.id, nm) returning * into a;
  return jsonb_build_object('token', a.token, 'title', e.title, 'started_at', a.started_at,
    'server_now', now(), 'duration_minutes', e.duration_minutes,
    'questions', public.student_questions(e.id));
end $$;

create or replace function public.get_attempt(p_token uuid) returns jsonb
language plpgsql security definer set search_path = public as $$
declare a public.attempts; e public.exams;
begin
  select * into a from public.attempts where token = p_token;
  if not found then raise exception 'attempt_not_found'; end if;
  select * into e from public.exams where id = a.exam_id;
  if a.submitted_at is not null then
    return jsonb_build_object('submitted', true, 'title', e.title,
      'auto_score', case when e.show_score then a.auto_score end,
      'auto_total', case when e.show_score then a.auto_total end,
      'has_essay', a.essay_total > 0);
  end if;
  return jsonb_build_object('submitted', false, 'token', a.token, 'title', e.title,
    'started_at', a.started_at, 'server_now', now(),
    'duration_minutes', e.duration_minutes,
    'questions', public.student_questions(e.id));
end $$;

create or replace function public.submit_attempt(p_token uuid, p_answers jsonb) returns jsonb
language plpgsql security definer set search_path = public as $$
declare a public.attempts; e public.exams; q public.questions;
  s numeric := 0; t numeric := 0; et numeric := 0; v text; ok boolean; acc text; is_late boolean;
begin
  select * into a from public.attempts where token = p_token for update;
  if not found then raise exception 'attempt_not_found'; end if;
  if a.submitted_at is not null then raise exception 'already_submitted'; end if;
  select * into e from public.exams where id = a.exam_id;
  p_answers := coalesce(p_answers, '{}'::jsonb);
  if jsonb_typeof(p_answers) <> 'object' then p_answers := '{}'::jsonb; end if;
  is_late := e.duration_minutes > 0 and
    now() > a.started_at + make_interval(mins => e.duration_minutes) + interval '2 minutes';
  for q in select * from public.questions where exam_id = e.id loop
    v := p_answers ->> q.id::text;
    if q.kind = 'mcq' then
      t := t + q.points;
      if v is not null and v ~ '^\d+$' and v::int = (q.answer_key ->> 'correct')::int then
        s := s + q.points;
      end if;
    elsif q.kind = 'fill' then
      t := t + q.points; ok := false;
      if v is not null then
        for acc in select jsonb_array_elements_text(coalesce(q.answer_key -> 'accepted', '[]'::jsonb)) loop
          if public.norm_text(acc) <> '' and public.norm_text(acc) = public.norm_text(v) then ok := true; end if;
        end loop;
      end if;
      if ok then s := s + q.points; end if;
    else
      et := et + q.points;
    end if;
  end loop;
  update public.attempts set submitted_at = now(), late = is_late, answers = p_answers,
    auto_score = s, auto_total = t, essay_total = et,
    final_score = case when et = 0 then s end, graded = (et = 0)
  where id = a.id;
  return jsonb_build_object('auto_score', case when e.show_score then s end,
    'auto_total', case when e.show_score then t end, 'has_essay', et > 0, 'late', is_late);
end $$;

revoke all on function public.student_questions(uuid) from public, anon, authenticated;
revoke all on function public.exam_info(text), public.start_attempt(text, text),
  public.get_attempt(uuid), public.submit_attempt(uuid, jsonb) from public;
grant execute on function public.exam_info(text), public.start_attempt(text, text),
  public.get_attempt(uuid), public.submit_attempt(uuid, jsonb) to anon, authenticated;
grant execute on function public.norm_text(text) to anon, authenticated;
