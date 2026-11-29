-- =============================================================================
-- Growth Bureau Collective: initial database schema
--
-- Run once in the Supabase SQL Editor (or with `supabase db push`).
-- Every table has Row Level Security (RLS) switched on:
--   * members only see and change their own data
--   * clients only see their own projects
--   * admins (profiles.role = 'admin') can manage everything
--   * billing tables (memberships, subscriptions, payments) are written only
--     by the server with the secret key, never by browsers
-- =============================================================================

-- ---------------------------------------------------------------------------
-- Types
-- ---------------------------------------------------------------------------
create type public.user_role as enum ('member', 'client', 'admin');
create type public.membership_tier as enum ('essential', 'plus', 'elite');
create type public.billing_interval as enum ('month', 'year');
create type public.subscription_status as enum ('incomplete', 'trialing', 'active', 'past_due', 'canceled', 'unpaid');
create type public.enquiry_kind as enum ('contact', 'booking', 'concierge');
create type public.enquiry_status as enum ('new', 'contacted', 'qualified', 'won', 'lost', 'archived');
create type public.booking_status as enum ('requested', 'confirmed', 'rescheduled', 'cancelled', 'completed');
create type public.content_status as enum ('draft', 'published', 'archived');
create type public.lesson_kind as enum ('video', 'text');
create type public.goal_status as enum ('active', 'completed', 'paused');
create type public.task_status as enum ('todo', 'in_progress', 'done');
create type public.task_priority as enum ('low', 'medium', 'high');
create type public.project_status as enum ('not_started', 'in_progress', 'awaiting_approval', 'completed');
create type public.approval_status as enum ('pending', 'approved', 'changes_requested');
create type public.report_status as enum ('open', 'reviewed', 'dismissed');
create type public.ai_assistant as enum ('growth', 'concierge');
create type public.ai_role as enum ('user', 'assistant');

-- ---------------------------------------------------------------------------
-- Shared helpers
-- ---------------------------------------------------------------------------
create or replace function public.set_updated_at()
returns trigger language plpgsql as $$
begin
  new.updated_at = now();
  return new;
end $$;

-- ---------------------------------------------------------------------------
-- Profiles (one per login)
-- ---------------------------------------------------------------------------
create table public.profiles (
  id uuid primary key references auth.users (id) on delete cascade,
  full_name text not null default '' check (char_length(full_name) <= 120),
  avatar_url text,
  role public.user_role not null default 'member',
  suspended boolean not null default false,
  marketing_consent boolean not null default false,
  created_at timestamptz not null default now(),
  updated_at timestamptz not null default now()
);
create trigger profiles_updated_at before update on public.profiles
  for each row execute function public.set_updated_at();

-- Role checks. SECURITY DEFINER so they can read profiles without
-- triggering the profiles RLS policies (avoids recursion).
create or replace function public.is_admin()
returns boolean language sql stable security definer set search_path = public as $$
  select exists (
    select 1 from public.profiles
    where id = auth.uid() and role = 'admin' and not suspended
  );
$$;

create or replace function public.is_active_user()
returns boolean language sql stable security definer set search_path = public as $$
  select exists (select 1 from public.profiles where id = auth.uid() and not suspended);
$$;

-- Create a profile automatically when someone signs up.
create or replace function public.handle_new_user()
returns trigger language plpgsql security definer set search_path = public as $$
begin
  insert into public.profiles (id, full_name, marketing_consent)
  values (
    new.id,
    left(coalesce(new.raw_user_meta_data ->> 'full_name', ''), 120),
    coalesce((new.raw_user_meta_data ->> 'marketing_consent')::boolean, false)
  );
  return new;
end $$;

create trigger on_auth_user_created
  after insert on auth.users
  for each row execute function public.handle_new_user();

alter table public.profiles enable row level security;
create policy "Read own profile or admin" on public.profiles
  for select using (id = auth.uid() or public.is_admin());
create policy "Update own profile or admin" on public.profiles
  for update using (id = auth.uid() or public.is_admin())
  with check (id = auth.uid() or public.is_admin());

-- Members may only change these columns on their own profile; role and
-- suspended can only be changed by admins (through the server).
revoke update on public.profiles from authenticated, anon;
grant update (full_name, avatar_url, marketing_consent) on public.profiles to authenticated;

-- ---------------------------------------------------------------------------
-- Memberships, subscriptions and payments (written by Stripe webhooks only)
-- ---------------------------------------------------------------------------
create table public.memberships (
  user_id uuid primary key references public.profiles (id) on delete cascade,
  tier public.membership_tier not null,
  status public.subscription_status not null default 'active',
  current_period_end timestamptz,
  updated_at timestamptz not null default now()
);

create table public.subscriptions (
  id uuid primary key default gen_random_uuid(),
  user_id uuid not null references public.profiles (id) on delete cascade,
  stripe_customer_id text not null,
  stripe_subscription_id text not null unique,
  tier public.membership_tier not null,
  billing_interval public.billing_interval not null,
  status public.subscription_status not null,
  current_period_end timestamptz,
  cancel_at_period_end boolean not null default false,
  created_at timestamptz not null default now(),
  updated_at timestamptz not null default now()
);
create index on public.subscriptions (user_id);
create trigger subscriptions_updated_at before update on public.subscriptions
  for each row execute function public.set_updated_at();

create table public.payments (
  id uuid primary key default gen_random_uuid(),
  user_id uuid references public.profiles (id) on delete set null,
  stripe_invoice_id text unique,
  amount_pence integer not null check (amount_pence >= 0),
  currency text not null default 'gbp',
  status text not null,
  created_at timestamptz not null default now()
);
create index on public.payments (user_id);

alter table public.memberships enable row level security;
alter table public.subscriptions enable row level security;
alter table public.payments enable row level security;
create policy "Read own membership" on public.memberships for select using (user_id = auth.uid() or public.is_admin());
create policy "Read own subscriptions" on public.subscriptions for select using (user_id = auth.uid() or public.is_admin());
create policy "Read own payments" on public.payments for select using (user_id = auth.uid() or public.is_admin());
-- No insert/update/delete policies: only the server (secret key) writes these.

-- Tier rank of the current user: 0 none, 1 essential, 2 plus, 3 elite.
-- Admins count as elite. Only paid, active memberships count.
create or replace function public.current_tier_rank()
returns int language sql stable security definer set search_path = public as $$
  select case
    when public.is_admin() then 3
    else coalesce((
      select case m.tier when 'essential' then 1 when 'plus' then 2 when 'elite' then 3 end
      from public.memberships m
      where m.user_id = auth.uid()
        and m.status in ('active', 'trialing')
        and (m.current_period_end is null or m.current_period_end > now())
    ), 0)
  end;
$$;

create or replace function public.tier_rank(t public.membership_tier)
returns int language sql immutable as $$
  select case t when 'essential' then 1 when 'plus' then 2 when 'elite' then 3 else 0 end;
$$;

-- ---------------------------------------------------------------------------
-- Businesses (My Business)
-- ---------------------------------------------------------------------------
create table public.businesses (
  id uuid primary key default gen_random_uuid(),
  owner_id uuid not null references public.profiles (id) on delete cascade,
  name text not null check (char_length(name) between 1 and 160),
  industry text,
  description text,
  website text,
  social_links jsonb not null default '{}'::jsonb,
  target_audience text,
  stage text,
  brand_goals text,
  objectives text,
  created_at timestamptz not null default now(),
  updated_at timestamptz not null default now()
);
create index on public.businesses (owner_id);
create trigger businesses_updated_at before update on public.businesses
  for each row execute function public.set_updated_at();
alter table public.businesses enable row level security;
create policy "Own businesses" on public.businesses for all
  using (owner_id = auth.uid() or public.is_admin())
  with check (owner_id = auth.uid() or public.is_admin());

-- ---------------------------------------------------------------------------
-- Enquiries and bookings (public forms + website concierge)
-- ---------------------------------------------------------------------------
create table public.enquiries (
  id uuid primary key default gen_random_uuid(),
  kind public.enquiry_kind not null,
  name text not null check (char_length(name) between 1 and 120),
  email text not null check (email ~* '^[^@\s]+@[^@\s]+\.[^@\s]+$'),
  business text check (char_length(business) <= 160),
  website text check (char_length(website) <= 300),
  industry text check (char_length(industry) <= 120),
  subject text check (char_length(subject) <= 160),
  message text check (char_length(message) <= 4000),
  services text[] not null default '{}',
  package text,
  goals text check (char_length(goals) <= 4000),
  budget text check (char_length(budget) <= 120),
  preferred_date date,
  additional text check (char_length(additional) <= 4000),
  marketing_consent boolean not null default false,
  user_id uuid references public.profiles (id) on delete set null,
  status public.enquiry_status not null default 'new',
  booking_status public.booking_status,
  scheduled_at timestamptz,
  assigned_to uuid references public.profiles (id) on delete set null,
  admin_notes text,
  created_at timestamptz not null default now(),
  updated_at timestamptz not null default now()
);
create index on public.enquiries (status, created_at desc);
create trigger enquiries_updated_at before update on public.enquiries
  for each row execute function public.set_updated_at();
alter table public.enquiries enable row level security;

-- Anyone may submit an enquiry, but only as a fresh 'new' record with no
-- admin fields set. Nobody except admins can read enquiries back.
create policy "Anyone can submit an enquiry" on public.enquiries for insert to anon, authenticated
  with check (
    status = 'new'
    and assigned_to is null
    and admin_notes is null
    and scheduled_at is null
    and (booking_status is null or booking_status = 'requested')
    and (user_id is null or user_id = auth.uid())
  );
create policy "Admins manage enquiries" on public.enquiries for all
  using (public.is_admin()) with check (public.is_admin());

-- ---------------------------------------------------------------------------
-- Learning Academy
-- ---------------------------------------------------------------------------
create table public.courses (
  id uuid primary key default gen_random_uuid(),
  slug text not null unique check (slug ~ '^[a-z0-9-]+$'),
  title text not null,
  summary text,
  category text not null,
  cover_path text,
  required_tier public.membership_tier not null default 'essential',
  status public.content_status not null default 'draft',
  sort integer not null default 0,
  created_at timestamptz not null default now(),
  updated_at timestamptz not null default now()
);
create trigger courses_updated_at before update on public.courses
  for each row execute function public.set_updated_at();

create table public.lessons (
  id uuid primary key default gen_random_uuid(),
  course_id uuid not null references public.courses (id) on delete cascade,
  slug text not null check (slug ~ '^[a-z0-9-]+$'),
  title text not null,
  kind public.lesson_kind not null default 'text',
  video_url text,
  body text,
  worksheet_path text,
  duration_minutes integer check (duration_minutes >= 0),
  is_preview boolean not null default false,
  status public.content_status not null default 'draft',
  sort integer not null default 0,
  created_at timestamptz not null default now(),
  updated_at timestamptz not null default now(),
  unique (course_id, slug)
);
create index on public.lessons (course_id, sort);
create trigger lessons_updated_at before update on public.lessons
  for each row execute function public.set_updated_at();

create table public.lesson_progress (
  user_id uuid not null references public.profiles (id) on delete cascade,
  lesson_id uuid not null references public.lessons (id) on delete cascade,
  last_position_seconds integer not null default 0,
  completed_at timestamptz,
  updated_at timestamptz not null default now(),
  primary key (user_id, lesson_id)
);
create trigger lesson_progress_updated_at before update on public.lesson_progress
  for each row execute function public.set_updated_at();

create table public.lesson_bookmarks (
  user_id uuid not null references public.profiles (id) on delete cascade,
  lesson_id uuid not null references public.lessons (id) on delete cascade,
  created_at timestamptz not null default now(),
  primary key (user_id, lesson_id)
);

create table public.certificates (
  id uuid primary key default gen_random_uuid(),
  user_id uuid not null references public.profiles (id) on delete cascade,
  course_id uuid not null references public.courses (id) on delete cascade,
  issued_at timestamptz not null default now(),
  unique (user_id, course_id)
);

alter table public.courses enable row level security;
alter table public.lessons enable row level security;
alter table public.lesson_progress enable row level security;
alter table public.lesson_bookmarks enable row level security;
alter table public.certificates enable row level security;

-- The catalogue of published courses is public; lesson content is gated
-- by membership tier (preview lessons are open to everyone).
create policy "Published courses are public" on public.courses for select
  using (status = 'published' or public.is_admin());
create policy "Admins manage courses" on public.courses for all
  using (public.is_admin()) with check (public.is_admin());

create policy "Lessons by tier" on public.lessons for select using (
  public.is_admin()
  or exists (
    select 1 from public.courses c
    where c.id = course_id
      and c.status = 'published'
      and lessons.status = 'published'
      and (lessons.is_preview or public.current_tier_rank() >= public.tier_rank(c.required_tier))
  )
);
create policy "Admins manage lessons" on public.lessons for all
  using (public.is_admin()) with check (public.is_admin());

create policy "Own progress" on public.lesson_progress for all
  using (user_id = auth.uid() or public.is_admin())
  with check (user_id = auth.uid());
create policy "Own bookmarks" on public.lesson_bookmarks for all
  using (user_id = auth.uid()) with check (user_id = auth.uid());
create policy "Read own certificates" on public.certificates for select
  using (user_id = auth.uid() or public.is_admin());
-- Certificates are issued by the server when a course is completed.

-- ---------------------------------------------------------------------------
-- Resource library
-- ---------------------------------------------------------------------------
create table public.resources (
  id uuid primary key default gen_random_uuid(),
  slug text not null unique check (slug ~ '^[a-z0-9-]+$'),
  title text not null,
  description text,
  category text not null,
  file_path text,
  file_type text,
  required_tier public.membership_tier not null default 'essential',
  status public.content_status not null default 'draft',
  created_at timestamptz not null default now(),
  updated_at timestamptz not null default now()
);
create trigger resources_updated_at before update on public.resources
  for each row execute function public.set_updated_at();

create table public.resource_favourites (
  user_id uuid not null references public.profiles (id) on delete cascade,
  resource_id uuid not null references public.resources (id) on delete cascade,
  created_at timestamptz not null default now(),
  primary key (user_id, resource_id)
);

create table public.resource_views (
  user_id uuid not null references public.profiles (id) on delete cascade,
  resource_id uuid not null references public.resources (id) on delete cascade,
  viewed_at timestamptz not null default now(),
  primary key (user_id, resource_id)
);

alter table public.resources enable row level security;
alter table public.resource_favourites enable row level security;
alter table public.resource_views enable row level security;
-- Listing is public (titles and descriptions); downloads are gated by tier
-- in the server, which checks current_tier_rank() before issuing a signed URL.
create policy "Published resources are listed" on public.resources for select
  using (status = 'published' or public.is_admin());
create policy "Admins manage resources" on public.resources for all
  using (public.is_admin()) with check (public.is_admin());
create policy "Own favourites" on public.resource_favourites for all
  using (user_id = auth.uid()) with check (user_id = auth.uid());
create policy "Own recently viewed" on public.resource_views for all
  using (user_id = auth.uid()) with check (user_id = auth.uid());

-- ---------------------------------------------------------------------------
-- Growth planner: goals, milestones, tasks, weekly reviews
-- ---------------------------------------------------------------------------
create table public.goals (
  id uuid primary key default gen_random_uuid(),
  user_id uuid not null references public.profiles (id) on delete cascade,
  title text not null check (char_length(title) between 1 and 200),
  description text,
  category text,
  target_date date,
  status public.goal_status not null default 'active',
  completed_at timestamptz,
  created_at timestamptz not null default now(),
  updated_at timestamptz not null default now()
);
create index on public.goals (user_id, status);
create trigger goals_updated_at before update on public.goals
  for each row execute function public.set_updated_at();

create table public.milestones (
  id uuid primary key default gen_random_uuid(),
  goal_id uuid not null references public.goals (id) on delete cascade,
  user_id uuid not null references public.profiles (id) on delete cascade,
  title text not null check (char_length(title) between 1 and 200),
  due_date date,
  completed_at timestamptz,
  sort integer not null default 0,
  created_at timestamptz not null default now()
);
create index on public.milestones (goal_id);

create table public.tasks (
  id uuid primary key default gen_random_uuid(),
  user_id uuid not null references public.profiles (id) on delete cascade,
  goal_id uuid references public.goals (id) on delete cascade,
  milestone_id uuid references public.milestones (id) on delete set null,
  title text not null check (char_length(title) between 1 and 200),
  notes text,
  due_date date,
  week_of date,
  priority public.task_priority not null default 'medium',
  status public.task_status not null default 'todo',
  completed_at timestamptz,
  created_at timestamptz not null default now(),
  updated_at timestamptz not null default now()
);
create index on public.tasks (user_id, status, due_date);
create trigger tasks_updated_at before update on public.tasks
  for each row execute function public.set_updated_at();

create table public.weekly_reviews (
  id uuid primary key default gen_random_uuid(),
  user_id uuid not null references public.profiles (id) on delete cascade,
  week_start date not null,
  achievements text,
  challenges text,
  learnings text,
  improvements text,
  priorities text,
  created_at timestamptz not null default now(),
  updated_at timestamptz not null default now(),
  unique (user_id, week_start)
);
create trigger weekly_reviews_updated_at before update on public.weekly_reviews
  for each row execute function public.set_updated_at();

alter table public.goals enable row level security;
alter table public.milestones enable row level security;
alter table public.tasks enable row level security;
alter table public.weekly_reviews enable row level security;
create policy "Own goals" on public.goals for all using (user_id = auth.uid()) with check (user_id = auth.uid());
create policy "Own milestones" on public.milestones for all
  using (user_id = auth.uid())
  with check (user_id = auth.uid() and exists (select 1 from public.goals g where g.id = goal_id and g.user_id = auth.uid()));
create policy "Own tasks" on public.tasks for all
  using (user_id = auth.uid())
  with check (
    user_id = auth.uid()
    and (goal_id is null or exists (select 1 from public.goals g where g.id = goal_id and g.user_id = auth.uid()))
  );
create policy "Own weekly reviews" on public.weekly_reviews for all
  using (user_id = auth.uid()) with check (user_id = auth.uid());

-- ---------------------------------------------------------------------------
-- Community
-- ---------------------------------------------------------------------------
create table public.community_categories (
  slug text primary key,
  name text not null,
  description text,
  sort integer not null default 0
);
insert into public.community_categories (slug, name, sort) values
  ('introductions', 'Introduce Your Business', 1),
  ('social-media', 'Social Media', 2),
  ('brand-development', 'Brand Development', 3),
  ('business-growth', 'Business Growth', 4),
  ('ai-technology', 'AI and Technology', 5),
  ('networking', 'Networking', 6);

create table public.community_posts (
  id uuid primary key default gen_random_uuid(),
  author_id uuid not null references public.profiles (id) on delete cascade,
  category text not null references public.community_categories (slug),
  title text not null check (char_length(title) between 1 and 200),
  body text not null check (char_length(body) between 1 and 10000),
  is_question boolean not null default false,
  is_announcement boolean not null default false,
  is_hidden boolean not null default false,
  created_at timestamptz not null default now(),
  updated_at timestamptz not null default now()
);
create index on public.community_posts (category, created_at desc);
create trigger community_posts_updated_at before update on public.community_posts
  for each row execute function public.set_updated_at();

create table public.community_comments (
  id uuid primary key default gen_random_uuid(),
  post_id uuid not null references public.community_posts (id) on delete cascade,
  author_id uuid not null references public.profiles (id) on delete cascade,
  parent_id uuid references public.community_comments (id) on delete cascade,
  body text not null check (char_length(body) between 1 and 5000),
  is_hidden boolean not null default false,
  created_at timestamptz not null default now()
);
create index on public.community_comments (post_id, created_at);

create table public.community_reports (
  id uuid primary key default gen_random_uuid(),
  reporter_id uuid not null references public.profiles (id) on delete cascade,
  post_id uuid references public.community_posts (id) on delete cascade,
  comment_id uuid references public.community_comments (id) on delete cascade,
  reason text not null check (char_length(reason) between 1 and 1000),
  status public.report_status not null default 'open',
  created_at timestamptz not null default now(),
  check (post_id is not null or comment_id is not null)
);

alter table public.community_categories enable row level security;
alter table public.community_posts enable row level security;
alter table public.community_comments enable row level security;
alter table public.community_reports enable row level security;

create policy "Members see categories" on public.community_categories for select to authenticated using (true);
create policy "Admins manage categories" on public.community_categories for all using (public.is_admin()) with check (public.is_admin());

create policy "Members read visible posts" on public.community_posts for select to authenticated
  using ((not is_hidden and public.is_active_user()) or author_id = auth.uid() or public.is_admin());
create policy "Members write own posts" on public.community_posts for insert to authenticated
  with check (author_id = auth.uid() and public.is_active_user() and not is_hidden and (not is_announcement or public.is_admin()));
create policy "Members edit own posts" on public.community_posts for update to authenticated
  using (author_id = auth.uid() or public.is_admin())
  with check ((author_id = auth.uid() and not is_hidden and (not is_announcement or public.is_admin())) or public.is_admin());
create policy "Members delete own posts" on public.community_posts for delete to authenticated
  using (author_id = auth.uid() or public.is_admin());

create policy "Members read visible comments" on public.community_comments for select to authenticated
  using ((not is_hidden and public.is_active_user()) or author_id = auth.uid() or public.is_admin());
create policy "Members write own comments" on public.community_comments for insert to authenticated
  with check (author_id = auth.uid() and public.is_active_user() and not is_hidden);
create policy "Members edit own comments" on public.community_comments for update to authenticated
  using (author_id = auth.uid() or public.is_admin())
  with check ((author_id = auth.uid() and not is_hidden) or public.is_admin());
create policy "Members delete own comments" on public.community_comments for delete to authenticated
  using (author_id = auth.uid() or public.is_admin());

create policy "Members file reports" on public.community_reports for insert to authenticated
  with check (reporter_id = auth.uid() and status = 'open');
create policy "Admins review reports" on public.community_reports for all
  using (public.is_admin()) with check (public.is_admin());

-- ---------------------------------------------------------------------------
-- Client workspace
-- ---------------------------------------------------------------------------
create table public.client_projects (
  id uuid primary key default gen_random_uuid(),
  client_id uuid not null references public.profiles (id) on delete cascade,
  title text not null,
  description text,
  status public.project_status not null default 'not_started',
  start_date date,
  due_date date,
  progress integer not null default 0 check (progress between 0 and 100),
  created_at timestamptz not null default now(),
  updated_at timestamptz not null default now()
);
create index on public.client_projects (client_id);
create trigger client_projects_updated_at before update on public.client_projects
  for each row execute function public.set_updated_at();

create table public.project_tasks (
  id uuid primary key default gen_random_uuid(),
  project_id uuid not null references public.client_projects (id) on delete cascade,
  title text not null,
  due_date date,
  completed_at timestamptz,
  sort integer not null default 0,
  created_at timestamptz not null default now()
);

create table public.deliverables (
  id uuid primary key default gen_random_uuid(),
  project_id uuid not null references public.client_projects (id) on delete cascade,
  title text not null,
  description text,
  kind text not null default 'file', -- file, content_draft, brand_document, report
  file_path text,
  due_date date,
  created_at timestamptz not null default now()
);
create index on public.deliverables (project_id);

create table public.approvals (
  id uuid primary key default gen_random_uuid(),
  deliverable_id uuid not null references public.deliverables (id) on delete cascade,
  status public.approval_status not null default 'pending',
  client_comment text check (char_length(client_comment) <= 4000),
  requested_at timestamptz not null default now(),
  responded_at timestamptz
);
create index on public.approvals (deliverable_id);

create table public.project_messages (
  id uuid primary key default gen_random_uuid(),
  project_id uuid not null references public.client_projects (id) on delete cascade,
  author_id uuid not null references public.profiles (id) on delete cascade,
  body text not null check (char_length(body) between 1 and 5000),
  created_at timestamptz not null default now()
);
create index on public.project_messages (project_id, created_at);

create table public.meetings (
  id uuid primary key default gen_random_uuid(),
  project_id uuid not null references public.client_projects (id) on delete cascade,
  title text not null,
  starts_at timestamptz not null,
  location_url text,
  created_at timestamptz not null default now()
);

-- Is the current user the client who owns this project?
create or replace function public.owns_project(p uuid)
returns boolean language sql stable security definer set search_path = public as $$
  select exists (select 1 from public.client_projects where id = p and client_id = auth.uid());
$$;

alter table public.client_projects enable row level security;
alter table public.project_tasks enable row level security;
alter table public.deliverables enable row level security;
alter table public.approvals enable row level security;
alter table public.project_messages enable row level security;
alter table public.meetings enable row level security;

create policy "Clients read own projects" on public.client_projects for select using (client_id = auth.uid() or public.is_admin());
create policy "Admins manage projects" on public.client_projects for all using (public.is_admin()) with check (public.is_admin());

create policy "Clients read own project tasks" on public.project_tasks for select using (public.owns_project(project_id) or public.is_admin());
create policy "Admins manage project tasks" on public.project_tasks for all using (public.is_admin()) with check (public.is_admin());

create policy "Clients read own deliverables" on public.deliverables for select using (public.owns_project(project_id) or public.is_admin());
create policy "Admins manage deliverables" on public.deliverables for all using (public.is_admin()) with check (public.is_admin());

create policy "Clients read own approvals" on public.approvals for select using (
  public.is_admin() or exists (select 1 from public.deliverables d where d.id = deliverable_id and public.owns_project(d.project_id))
);
create policy "Clients respond to own approvals" on public.approvals for update using (
  exists (select 1 from public.deliverables d where d.id = deliverable_id and public.owns_project(d.project_id))
) with check (
  status in ('approved', 'changes_requested')
  and exists (select 1 from public.deliverables d where d.id = deliverable_id and public.owns_project(d.project_id))
);
create policy "Admins manage approvals" on public.approvals for all using (public.is_admin()) with check (public.is_admin());
-- Clients may only change the response columns.
revoke update on public.approvals from authenticated, anon;
grant update (status, client_comment, responded_at) on public.approvals to authenticated;

create policy "Clients read own messages" on public.project_messages for select using (public.owns_project(project_id) or public.is_admin());
create policy "Clients post to own projects" on public.project_messages for insert
  with check (author_id = auth.uid() and (public.owns_project(project_id) or public.is_admin()));
create policy "Admins manage messages" on public.project_messages for all using (public.is_admin()) with check (public.is_admin());

create policy "Clients read own meetings" on public.meetings for select using (public.owns_project(project_id) or public.is_admin());
create policy "Admins manage meetings" on public.meetings for all using (public.is_admin()) with check (public.is_admin());

-- ---------------------------------------------------------------------------
-- Notifications
-- ---------------------------------------------------------------------------
create table public.notifications (
  id uuid primary key default gen_random_uuid(),
  user_id uuid not null references public.profiles (id) on delete cascade,
  kind text not null,
  title text not null,
  body text,
  link text,
  read_at timestamptz,
  created_at timestamptz not null default now()
);
create index on public.notifications (user_id, created_at desc);
alter table public.notifications enable row level security;
create policy "Read own notifications" on public.notifications for select using (user_id = auth.uid() or public.is_admin());
create policy "Mark own notifications read" on public.notifications for update using (user_id = auth.uid()) with check (user_id = auth.uid());
create policy "Delete own notifications" on public.notifications for delete using (user_id = auth.uid());
revoke update on public.notifications from authenticated, anon;
grant update (read_at) on public.notifications to authenticated;
-- Notifications are created by the server.

-- ---------------------------------------------------------------------------
-- AI assistant conversations (private to each user)
-- ---------------------------------------------------------------------------
create table public.ai_conversations (
  id uuid primary key default gen_random_uuid(),
  user_id uuid not null references public.profiles (id) on delete cascade,
  assistant public.ai_assistant not null default 'growth',
  title text not null default 'New conversation',
  created_at timestamptz not null default now(),
  updated_at timestamptz not null default now()
);
create index on public.ai_conversations (user_id, updated_at desc);
create trigger ai_conversations_updated_at before update on public.ai_conversations
  for each row execute function public.set_updated_at();

create table public.ai_messages (
  id uuid primary key default gen_random_uuid(),
  conversation_id uuid not null references public.ai_conversations (id) on delete cascade,
  user_id uuid not null references public.profiles (id) on delete cascade,
  role public.ai_role not null,
  content text not null,
  saved boolean not null default false,
  input_tokens integer,
  output_tokens integer,
  created_at timestamptz not null default now()
);
create index on public.ai_messages (conversation_id, created_at);
create index on public.ai_messages (user_id, created_at);

alter table public.ai_conversations enable row level security;
alter table public.ai_messages enable row level security;
-- Users can read, rename and delete their own conversations. Messages are
-- written by the server (which calls the AI and enforces usage limits);
-- users can only toggle "saved" on their own messages.
create policy "Own conversations" on public.ai_conversations for all
  using (user_id = auth.uid()) with check (user_id = auth.uid());
create policy "Read own messages" on public.ai_messages for select using (user_id = auth.uid());
create policy "Save own messages" on public.ai_messages for update using (user_id = auth.uid()) with check (user_id = auth.uid());
revoke insert, update on public.ai_messages from authenticated, anon;
grant update (saved) on public.ai_messages to authenticated;
