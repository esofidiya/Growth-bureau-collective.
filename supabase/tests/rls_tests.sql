-- Row Level Security tests. Run against a database with the stub + schema.
-- Each block acts as a specific user and raises an exception on failure.
\set ON_ERROR_STOP 1
set client_min_messages = notice;

create or replace function pg_temp.act_as(uid uuid) returns void language plpgsql as $$
begin
  perform set_config('request.jwt.claims', json_build_object('sub', uid)::text, true);
  execute 'set local role authenticated';
end $$;
create or replace function pg_temp.check(ok boolean, msg text) returns void language plpgsql as $$
begin
  if not ok then raise exception 'FAILED: %', msg; end if;
  raise notice 'ok: %', msg;
end $$;

-- Users: alice & bob (members), carol (client), dana (admin)
insert into auth.users (id, email, raw_user_meta_data) values
  ('00000000-0000-0000-0000-00000000000a', 'alice@example.com', '{"full_name":"Alice","marketing_consent":true}'),
  ('00000000-0000-0000-0000-00000000000b', 'bob@example.com', '{"full_name":"Bob"}'),
  ('00000000-0000-0000-0000-00000000000c', 'carol@example.com', '{"full_name":"Carol"}'),
  ('00000000-0000-0000-0000-00000000000d', 'dana@example.com', '{"full_name":"Dana"}');
update public.profiles set role = 'client' where id = '00000000-0000-0000-0000-00000000000c';
update public.profiles set role = 'admin' where id = '00000000-0000-0000-0000-00000000000d';
select pg_temp.check((select count(*) = 4 from public.profiles), 'signup trigger creates profiles');
select pg_temp.check((select marketing_consent from public.profiles where full_name = 'Alice'), 'signup stores marketing consent');

-- Seed content as superuser
insert into public.courses (id, slug, title, category, required_tier, status) values
  ('10000000-0000-0000-0000-000000000001', 'brand-basics', 'Brand Basics', 'brand-blueprint', 'plus', 'published'),
  ('10000000-0000-0000-0000-000000000002', 'draft-course', 'Draft', 'brand-blueprint', 'essential', 'draft');
insert into public.lessons (course_id, slug, title, is_preview, status) values
  ('10000000-0000-0000-0000-000000000001', 'intro', 'Intro', true, 'published'),
  ('10000000-0000-0000-0000-000000000001', 'deep-dive', 'Deep dive', false, 'published');
insert into public.client_projects (id, client_id, title) values
  ('20000000-0000-0000-0000-000000000001', '00000000-0000-0000-0000-00000000000c', 'Carol rebrand');
insert into public.deliverables (id, project_id, title) values
  ('30000000-0000-0000-0000-000000000001', '20000000-0000-0000-0000-000000000001', 'Logo concepts');
insert into public.approvals (id, deliverable_id) values
  ('40000000-0000-0000-0000-000000000001', '30000000-0000-0000-0000-000000000001');

-- ---- Profiles
begin;
select pg_temp.act_as('00000000-0000-0000-0000-00000000000a');
select pg_temp.check((select count(*) = 1 from public.profiles), 'member sees only own profile');
update public.profiles set full_name = 'Alice A' where id = '00000000-0000-0000-0000-00000000000a';
select pg_temp.check((select full_name = 'Alice A' from public.profiles), 'member can edit own name');
update public.profiles set full_name = 'Hacked' where id = '00000000-0000-0000-0000-00000000000b';
commit;
select pg_temp.check((select full_name = 'Bob' from public.profiles where id = '00000000-0000-0000-0000-00000000000b'), 'member cannot edit another profile');

begin;
select pg_temp.act_as('00000000-0000-0000-0000-00000000000a');
do $$ begin
  update public.profiles set role = 'admin' where id = auth.uid();
  raise exception 'FAILED: member could change own role';
exception when insufficient_privilege then raise notice 'ok: member cannot make themselves admin';
end $$;
rollback;

-- ---- Planner isolation
begin;
select pg_temp.act_as('00000000-0000-0000-0000-00000000000a');
insert into public.goals (id, user_id, title) values ('50000000-0000-0000-0000-000000000001', auth.uid(), 'Grow Instagram');
insert into public.tasks (user_id, goal_id, title) values (auth.uid(), '50000000-0000-0000-0000-000000000001', 'Post 3x a week');
do $$ begin
  insert into public.goals (user_id, title) values ('00000000-0000-0000-0000-00000000000b', 'Sneaky');
  raise exception 'FAILED: member created a goal for someone else';
exception when insufficient_privilege then raise notice 'ok: member cannot create goals for others';
end $$;
commit;
begin;
select pg_temp.act_as('00000000-0000-0000-0000-00000000000b');
select pg_temp.check((select count(*) = 0 from public.goals), 'other members cannot see your goals');
select pg_temp.check((select count(*) = 0 from public.tasks), 'other members cannot see your tasks');
do $$ begin
  insert into public.tasks (user_id, goal_id, title) values (auth.uid(), '50000000-0000-0000-0000-000000000001', 'Attach to Alice goal');
  raise exception 'FAILED: member attached a task to another member''s goal';
exception when insufficient_privilege then raise notice 'ok: cannot attach tasks to another member''s goal';
end $$;
delete from public.goals;  -- silently affects 0 rows
commit;
select pg_temp.check((select count(*) = 1 from public.goals), 'other members cannot delete your goals');

-- ---- Enquiries
begin;
set local role anon;
insert into public.enquiries (kind, name, email, message, subject) values ('contact', 'Visitor', 'v@example.com', 'Hello there, interested', 'Hi');
select pg_temp.check((select count(*) = 0 from public.enquiries), 'anonymous visitors cannot read enquiries');
do $$ begin
  insert into public.enquiries (kind, name, email, status) values ('contact', 'X', 'x@example.com', 'won');
  raise exception 'FAILED: visitor set admin-only status';
exception when insufficient_privilege then raise notice 'ok: visitors cannot set enquiry status';
end $$;
do $$ begin
  insert into public.enquiries (kind, name, email) values ('contact', 'X', 'not-an-email');
  raise exception 'FAILED: invalid email accepted';
exception when check_violation then raise notice 'ok: database rejects invalid emails';
end $$;
commit;
begin;
select pg_temp.act_as('00000000-0000-0000-0000-00000000000a');
select pg_temp.check((select count(*) = 0 from public.enquiries), 'members cannot read enquiries');
rollback;
begin;
select pg_temp.act_as('00000000-0000-0000-0000-00000000000d');
select pg_temp.check((select count(*) = 1 from public.enquiries), 'admin can read enquiries');
update public.enquiries set status = 'contacted', admin_notes = 'Called back';
select pg_temp.check((select status = 'contacted' from public.enquiries), 'admin can update enquiry status');
commit;

-- ---- Academy tiers
begin;
set local role anon;
select pg_temp.check((select count(*) = 1 from public.courses), 'public sees published courses only');
select pg_temp.check((select count(*) = 1 from public.lessons), 'public sees preview lessons only');
rollback;
begin;
select pg_temp.act_as('00000000-0000-0000-0000-00000000000a');
select pg_temp.check((select count(*) = 1 from public.lessons), 'member without membership sees preview only');
do $$ begin
  insert into public.memberships (user_id, tier) values (auth.uid(), 'elite');
  raise exception 'FAILED: member granted themselves a paid membership';
exception when insufficient_privilege then raise notice 'ok: members cannot grant themselves paid access';
end $$;
rollback;
insert into public.memberships (user_id, tier, status) values ('00000000-0000-0000-0000-00000000000a', 'essential', 'active');
begin;
select pg_temp.act_as('00000000-0000-0000-0000-00000000000a');
select pg_temp.check((select count(*) = 1 from public.lessons), 'essential tier cannot open a plus course');
rollback;
update public.memberships set tier = 'plus' where user_id = '00000000-0000-0000-0000-00000000000a';
begin;
select pg_temp.act_as('00000000-0000-0000-0000-00000000000a');
select pg_temp.check((select count(*) = 2 from public.lessons), 'plus tier opens the plus course');
rollback;
update public.memberships set status = 'past_due' where user_id = '00000000-0000-0000-0000-00000000000a';
begin;
select pg_temp.act_as('00000000-0000-0000-0000-00000000000a');
select pg_temp.check((select count(*) = 1 from public.lessons), 'unpaid (past due) membership loses access');
rollback;

-- ---- Client workspace isolation
begin;
select pg_temp.act_as('00000000-0000-0000-0000-00000000000c');
select pg_temp.check((select count(*) = 1 from public.client_projects), 'client sees own project');
select pg_temp.check((select count(*) = 1 from public.deliverables), 'client sees own deliverables');
update public.approvals set status = 'approved', client_comment = 'Love it', responded_at = now();
select pg_temp.check((select status = 'approved' from public.approvals), 'client can approve own deliverable');
do $$ begin
  update public.approvals set deliverable_id = deliverable_id;
  raise exception 'FAILED: client changed approval structure';
exception when insufficient_privilege then raise notice 'ok: client can only change approval response';
end $$;
insert into public.project_messages (project_id, author_id, body) values ('20000000-0000-0000-0000-000000000001', auth.uid(), 'Thanks!');
rollback;
begin;
select pg_temp.act_as('00000000-0000-0000-0000-00000000000a');
select pg_temp.check((select count(*) = 0 from public.client_projects), 'other users cannot see a client''s projects');
select pg_temp.check((select count(*) = 0 from public.deliverables), 'other users cannot see a client''s deliverables');
do $$ begin
  insert into public.project_messages (project_id, author_id, body) values ('20000000-0000-0000-0000-000000000001', auth.uid(), 'Intruder');
  raise exception 'FAILED: outsider posted in a client project';
exception when insufficient_privilege then raise notice 'ok: outsiders cannot message a client project';
end $$;
rollback;

-- ---- Community
begin;
select pg_temp.act_as('00000000-0000-0000-0000-00000000000a');
insert into public.community_posts (author_id, category, title, body) values (auth.uid(), 'introductions', 'Hello', 'I run a bakery');
do $$ begin
  insert into public.community_posts (author_id, category, title, body, is_announcement) values (auth.uid(), 'networking', 'Fake', 'x', true);
  raise exception 'FAILED: member posted an announcement';
exception when insufficient_privilege then raise notice 'ok: only admins post announcements';
end $$;
commit;
begin;
select pg_temp.act_as('00000000-0000-0000-0000-00000000000b');
select pg_temp.check((select count(*) = 1 from public.community_posts), 'members see each other''s posts');
update public.community_posts set title = 'Vandalised';
commit;
select pg_temp.check((select title = 'Hello' from public.community_posts), 'members cannot edit others'' posts');
update public.community_posts set is_hidden = true;
begin;
select pg_temp.act_as('00000000-0000-0000-0000-00000000000b');
select pg_temp.check((select count(*) = 0 from public.community_posts), 'moderated (hidden) posts disappear for others');
rollback;
update public.profiles set suspended = true where id = '00000000-0000-0000-0000-00000000000b';
begin;
select pg_temp.act_as('00000000-0000-0000-0000-00000000000b');
do $$ begin
  insert into public.community_posts (author_id, category, title, body) values (auth.uid(), 'networking', 'Back', 'hi');
  raise exception 'FAILED: suspended member posted';
exception when insufficient_privilege then raise notice 'ok: suspended members cannot post';
end $$;
rollback;

-- ---- AI conversations
begin;
select pg_temp.act_as('00000000-0000-0000-0000-00000000000a');
insert into public.ai_conversations (id, user_id) values ('60000000-0000-0000-0000-000000000001', auth.uid());
do $$ begin
  insert into public.ai_messages (conversation_id, user_id, role, content) values ('60000000-0000-0000-0000-000000000001', auth.uid(), 'assistant', 'fake');
  raise exception 'FAILED: member wrote AI messages directly';
exception when insufficient_privilege then raise notice 'ok: only the server writes AI messages';
end $$;
commit;
begin;
select pg_temp.act_as('00000000-0000-0000-0000-00000000000b');
select pg_temp.check((select count(*) = 0 from public.ai_conversations), 'AI conversations are private');
rollback;
begin;
select pg_temp.act_as('00000000-0000-0000-0000-00000000000d');
select pg_temp.check((select count(*) = 0 from public.ai_conversations), 'even admins cannot read member AI conversations');
rollback;

-- ---- Account deletion
begin;
set local role anon;
do $$ begin
  perform public.delete_my_account();
  raise exception 'FAILED: anonymous visitor called delete_my_account';
exception when insufficient_privilege then raise notice 'ok: visitors cannot call account deletion';
end $$;
rollback;
begin;
select pg_temp.act_as('00000000-0000-0000-0000-00000000000a');
select public.delete_my_account();
commit;
select pg_temp.check((select count(*) = 3 from auth.users), 'members can delete only their own account');
select pg_temp.check((select count(*) = 0 from public.goals) and (select count(*) = 0 from public.ai_conversations), 'deleting an account removes its private data');

\echo ALL RLS TESTS PASSED
