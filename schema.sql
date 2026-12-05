-- =====================================================================
--  برق من بوارق — قاعدة البيانات (Supabase / PostgreSQL)
--  الصق الملف كله في Supabase > SQL Editor > New query ثم اضغط Run.
--  آمن تشغيله أكثر من مرة.
--  الأمان: الجداول مقفولة تمامًا، والتطبيق يتعامل فقط عبر دوال
--  تتحقق من جلسة المستخدم وصلاحيته (مدير أو مندوب).
-- =====================================================================

create extension if not exists pgcrypto with schema extensions;
create schema if not exists barq_private;
revoke all on schema barq_private from public;

-- ---------- الجداول ----------
create table if not exists public.users(
  id uuid primary key default gen_random_uuid(),
  role text not null check (role in ('admin','driver')),
  name text not null,
  phone text not null unique,
  pass text not null,
  must_change boolean not null default true,
  onboarded boolean not null default false,
  pay_type text not null default 'per' check (pay_type in ('per','salary')),
  pay numeric not null default 0,
  active boolean not null default true,
  failed int not null default 0,
  locked_until timestamptz,
  created_at timestamptz not null default now()
);

create table if not exists public.sessions(
  token uuid primary key default gen_random_uuid(),
  user_id uuid not null references public.users(id) on delete cascade,
  created_at timestamptz not null default now(),
  expires_at timestamptz not null default now() + interval '30 days'
);
create index if not exists sessions_user_idx on public.sessions(user_id);

create table if not exists public.runs(
  id uuid primary key default gen_random_uuid(),
  driver_id uuid not null references public.users(id) on delete cascade,
  day date not null,
  phase text not null default 'scan',
  data jsonb not null default '{}'::jsonb,
  total int not null default 0,
  ok int not null default 0,
  fail int not null default 0,
  cod numeric not null default 0,
  cod_cash numeric not null default 0,
  cod_card numeric not null default 0,
  km numeric not null default 0,
  cur jsonb,
  log jsonb not null default '[]'::jsonb,
  closed boolean not null default false,
  started_at timestamptz not null default now(),
  last_at timestamptz not null default now(),
  unique(driver_id, day)
);
create index if not exists runs_day_idx on public.runs(day);

create table if not exists public.locations(
  driver_id uuid primary key references public.users(id) on delete cascade,
  lat double precision, lng double precision, acc double precision,
  at timestamptz not null default now()
);

create table if not exists public.customers(
  phone text primary key,
  lat double precision, lng double precision,
  note text not null default '',
  updated_at timestamptz not null default now()
);

create table if not exists public.ledger(
  id uuid primary key default gen_random_uuid(),
  type text not null check (type in ('handover','expense','advance','bonus','deduction','writeoff')),
  driver_id uuid references public.users(id) on delete cascade,
  amount numeric not null check (amount > 0),
  day date not null,
  note text not null default '',
  created_by uuid references public.users(id) on delete set null,
  created_at timestamptz not null default now()
);
create index if not exists ledger_day_idx on public.ledger(day);
create index if not exists ledger_driver_idx on public.ledger(driver_id);

create table if not exists public.closings(
  id uuid primary key default gen_random_uuid(),
  driver_id uuid not null references public.users(id) on delete cascade,
  day date not null,
  expected numeric not null, received numeric not null, diff numeric not null,
  writeoff boolean not null default false,
  note text not null default '',
  created_by uuid references public.users(id) on delete set null,
  created_at timestamptz not null default now()
);

create table if not exists public.messages(
  id bigserial primary key,
  driver_id uuid not null references public.users(id) on delete cascade,
  body text not null,
  created_at timestamptz not null default now(),
  read_at timestamptz
);

create table if not exists public.settings(
  id int primary key default 1 check (id = 1),
  company text not null default 'بوارق',
  rev numeric not null default 13
);
insert into public.settings(id) values (1) on conflict do nothing;

create table if not exists public.heartbeat(
  id int primary key default 1 check (id = 1),
  at timestamptz, count bigint not null default 0
);
insert into public.heartbeat(id) values (1) on conflict do nothing;

-- قفل كل الجداول: لا قراءة ولا كتابة مباشرة من التطبيق
do $$ declare t text; begin
  foreach t in array array['users','sessions','runs','locations','customers','ledger','closings','messages','settings','heartbeat'] loop
    execute format('alter table public.%I enable row level security', t);
    execute format('revoke all on public.%I from anon, authenticated', t);
  end loop;
end $$;

-- ---------- أدوات داخلية ----------
create or replace function barq_private.today() returns date
language sql stable as $$ select (now() at time zone 'Asia/Riyadh')::date $$;

create or replace function barq_private.auth(p_token uuid, p_role text default null)
returns public.users language plpgsql stable security definer set search_path = public, extensions as $$
declare u public.users;
begin
  select users.* into u from public.sessions s join public.users on users.id = s.user_id
   where s.token = p_token and s.expires_at > now() and users.active;
  if not found then raise exception 'AUTH'; end if;
  if p_role is not null and u.role <> p_role then raise exception 'FORBIDDEN'; end if;
  return u;
end $$;

create or replace function barq_private.ujson(u public.users) returns json
language sql stable as $$
  select json_build_object('id',u.id,'role',u.role,'name',u.name,'phone',u.phone,'must_change',u.must_change,
    'onboarded',u.onboarded,'pay_type',u.pay_type,'pay',u.pay,'active',u.active,'created_at',u.created_at) $$;

create or replace function barq_private.custody(p_driver uuid) returns numeric
language sql stable as $$
  select coalesce((select sum(cod_cash) from public.runs where driver_id = p_driver),0)
       - coalesce((select sum(amount) from public.ledger where driver_id = p_driver and type in ('handover','writeoff')),0) $$;

create or replace function barq_private.statement(p_driver uuid) returns json
language sql stable as $$
  with e as (
    select day, last_at as at, 'collect'::text as kind, cod_cash as amount, ''::text as note
      from public.runs where driver_id = p_driver and cod_cash <> 0
    union all
    select day, created_at, type, -amount, note
      from public.ledger where driver_id = p_driver and type in ('handover','writeoff')
  )
  select coalesce(json_agg(x order by x.day, x.at), '[]'::json) from (
    select e.*, sum(amount) over (order by day, at rows unbounded preceding) as bal from e
  ) x $$;

create or replace function barq_private.norm_phone(p text) returns text
language sql immutable as $$
  select regexp_replace(regexp_replace(translate(coalesce(p,''),'٠١٢٣٤٥٦٧٨٩','0123456789'),'\D','','g'),'^966','0') $$;

-- ---------- الدخول والحساب ----------
create or replace function public.setup_status() returns json
language sql stable security definer set search_path = public as $$
  select json_build_object('has_admin', exists(select 1 from public.users where role='admin'),
    'company', (select company from public.settings where id=1)) $$;

create or replace function public.login(p_phone text, p_pass text) returns json
language plpgsql security definer set search_path = public, extensions as $$
declare u public.users; t uuid; ph text := barq_private.norm_phone(p_phone);
begin
  select * into u from public.users where phone = ph;
  if not found then perform pg_sleep(0.4); return json_build_object('error','BADLOGIN'); end if;
  if u.locked_until is not null and u.locked_until > now() then return json_build_object('error','LOCKED'); end if;
  if u.pass <> extensions.crypt(p_pass, u.pass) then
    update public.users set failed = failed + 1,
      locked_until = case when failed + 1 >= 5 then now() + interval '10 minutes' else null end where id = u.id;
    return json_build_object('error','BADLOGIN');
  end if;
  if not u.active then return json_build_object('error','INACTIVE'); end if;
  update public.users set failed = 0, locked_until = null where id = u.id;
  delete from public.sessions where expires_at < now();
  insert into public.sessions(user_id) values (u.id) returning token into t;
  return json_build_object('token', t, 'user', barq_private.ujson(u));
end $$;

create or replace function public.setup_admin(p_name text, p_phone text, p_pass text) returns json
language plpgsql security definer set search_path = public, extensions as $$
declare ph text := barq_private.norm_phone(p_phone);
begin
  if exists(select 1 from public.users where role='admin') then raise exception 'EXISTS'; end if;
  if ph !~ '^05\d{8}$' then raise exception 'PHONE'; end if;
  if length(coalesce(p_pass,'')) < 6 then raise exception 'WEAK'; end if;
  insert into public.users(role,name,phone,pass,must_change,onboarded)
    values ('admin', trim(p_name), ph, extensions.crypt(p_pass, extensions.gen_salt('bf')), false, true);
  return public.login(ph, p_pass);
end $$;

create or replace function public.logout(p_token uuid) returns json
language sql security definer set search_path = public as $$
  delete from public.sessions where token = p_token; select json_build_object('ok', true) $$;

create or replace function public.me(p_token uuid) returns json
language plpgsql security definer set search_path = public, extensions as $$
declare u public.users := barq_private.auth(p_token);
begin
  return json_build_object('user', barq_private.ujson(u),
    'settings', (select row_to_json(s) from public.settings s where id=1), 'today', barq_private.today());
end $$;

create or replace function public.change_password(p_token uuid, p_old text, p_new text) returns json
language plpgsql security definer set search_path = public, extensions as $$
declare u public.users := barq_private.auth(p_token);
begin
  if u.pass <> extensions.crypt(coalesce(p_old,''), u.pass) then return json_build_object('error','BADOLD'); end if;
  if length(coalesce(p_new,'')) < (case when u.role='admin' then 6 else 4 end) then return json_build_object('error','WEAK'); end if;
  if p_new = p_old then return json_build_object('error','SAME'); end if;
  update public.users set pass = extensions.crypt(p_new, extensions.gen_salt('bf')), must_change = false where id = u.id;
  delete from public.sessions where user_id = u.id and token <> p_token;
  return json_build_object('ok', true);
end $$;

create or replace function public.set_onboarded(p_token uuid) returns json
language plpgsql security definer set search_path = public as $$
declare u public.users := barq_private.auth(p_token);
begin update public.users set onboarded = true where id = u.id; return json_build_object('ok', true); end $$;

-- تُستدعى يوميًا من GitHub Actions حتى لا يتوقف المشروع المجاني
create or replace function public.keepalive() returns json
language plpgsql security definer set search_path = public as $$
declare h public.heartbeat;
begin
  update public.heartbeat set at = now(), count = count + 1 where id = 1 returning * into h;
  delete from public.sessions where expires_at < now();
  return json_build_object('ok', true, 'at', h.at, 'count', h.count);
end $$;

-- ---------- المندوب ----------
create or replace function public.driver_today(p_token uuid) returns json
language plpgsql security definer set search_path = public as $$
declare u public.users := barq_private.auth(p_token, 'driver'); d date := barq_private.today();
begin
  return json_build_object('today', d,
    'run', (select row_to_json(r) from public.runs r where driver_id = u.id and day = d),
    'custody', barq_private.custody(u.id),
    'week', (select json_build_object('ok', coalesce(sum(ok),0), 'total', coalesce(sum(total),0), 'days', count(*))
             from public.runs where driver_id = u.id and day > d - 7 and day < d),
    'settings', (select row_to_json(s) from public.settings s where id=1));
end $$;

create or replace function public.driver_save(p_token uuid, p_run jsonb) returns json
language plpgsql security definer set search_path = public as $$
declare u public.users := barq_private.auth(p_token, 'driver'); d date := barq_private.today(); r public.runs;
begin
  select * into r from public.runs where driver_id = u.id and day = d;
  if found and r.closed then raise exception 'CLOSED'; end if;
  insert into public.runs(driver_id, day, phase, data, total, ok, fail, cod, cod_cash, cod_card, km, cur, log, last_at)
  values (u.id, d, coalesce(p_run->>'phase','scan'), coalesce(p_run->'data','{}'::jsonb),
    coalesce((p_run->>'total')::int,0), coalesce((p_run->>'ok')::int,0), coalesce((p_run->>'fail')::int,0),
    coalesce((p_run->>'cod')::numeric,0), coalesce((p_run->>'cod_cash')::numeric,0), coalesce((p_run->>'cod_card')::numeric,0),
    coalesce((p_run->>'km')::numeric,0), p_run->'cur', coalesce(p_run->'log','[]'::jsonb), now())
  on conflict (driver_id, day) do update set phase = excluded.phase, data = excluded.data, total = excluded.total,
    ok = excluded.ok, fail = excluded.fail, cod = excluded.cod, cod_cash = excluded.cod_cash, cod_card = excluded.cod_card,
    km = excluded.km, cur = excluded.cur, log = excluded.log, last_at = now()
  returning * into r;
  return json_build_object('ok', true, 'last_at', r.last_at, 'id', r.id);
end $$;

create or replace function public.driver_loc(p_token uuid, p_lat double precision, p_lng double precision, p_acc double precision) returns json
language plpgsql security definer set search_path = public as $$
declare u public.users := barq_private.auth(p_token, 'driver');
begin
  insert into public.locations(driver_id, lat, lng, acc, at) values (u.id, p_lat, p_lng, p_acc, now())
  on conflict (driver_id) do update set lat = excluded.lat, lng = excluded.lng, acc = excluded.acc, at = now();
  return json_build_object('ok', true);
end $$;

create or replace function public.driver_customer(p_token uuid, p_phone text, p_lat double precision, p_lng double precision, p_note text) returns json
language plpgsql security definer set search_path = public as $$
declare u public.users := barq_private.auth(p_token, 'driver'); ph text := barq_private.norm_phone(p_phone);
begin
  if ph = '' then return json_build_object('ok', false); end if;
  insert into public.customers(phone, lat, lng, note) values (ph, p_lat, p_lng, coalesce(p_note,''))
  on conflict (phone) do update set lat = coalesce(excluded.lat, customers.lat), lng = coalesce(excluded.lng, customers.lng),
    note = case when excluded.note <> '' then excluded.note else customers.note end, updated_at = now();
  return json_build_object('ok', true);
end $$;

create or replace function public.driver_lookup(p_token uuid, p_phones text[]) returns json
language plpgsql security definer set search_path = public as $$
declare u public.users := barq_private.auth(p_token, 'driver');
begin
  return coalesce((select json_object_agg(phone, json_build_object('lat',lat,'lng',lng,'note',note))
    from public.customers where phone = any(p_phones)), '{}'::json);
end $$;

create or replace function public.driver_history(p_token uuid) returns json
language plpgsql security definer set search_path = public as $$
declare u public.users := barq_private.auth(p_token, 'driver');
begin
  return json_build_object('custody', barq_private.custody(u.id), 'statement', barq_private.statement(u.id),
    'runs', coalesce((select json_agg(json_build_object('day',day,'total',total,'ok',ok,'fail',fail,'cod_cash',cod_cash,'cod_card',cod_card,'km',km,'closed',closed) order by day desc)
       from (select * from public.runs where driver_id = u.id order by day desc limit 30) r), '[]'::json),
    'closings', coalesce((select json_agg(c order by created_at desc) from (select day,expected,received,diff,writeoff,note,created_at from public.closings where driver_id = u.id order by created_at desc limit 30) c), '[]'::json));
end $$;

create or replace function public.driver_messages(p_token uuid) returns json
language plpgsql security definer set search_path = public as $$
declare u public.users := barq_private.auth(p_token, 'driver'); res json;
begin
  select coalesce(json_agg(json_build_object('id',id,'body',body,'at',created_at) order by id), '[]'::json) into res
    from public.messages where driver_id = u.id and read_at is null;
  update public.messages set read_at = now() where driver_id = u.id and read_at is null;
  return res;
end $$;

-- ---------- الإدارة ----------
create or replace function public.admin_overview(p_token uuid, p_from date) returns json
language plpgsql security definer set search_path = public as $$
declare u public.users := barq_private.auth(p_token, 'admin');
begin
  return json_build_object(
    'me', barq_private.ujson(u), 'today', barq_private.today(), 'now', now(),
    'settings', (select row_to_json(s) from public.settings s where id=1),
    'heartbeat', (select row_to_json(h) from public.heartbeat h where id=1),
    'users', coalesce((select json_agg(barq_private.ujson(x) order by x.created_at) from public.users x), '[]'::json),
    'runs', coalesce((select json_agg(json_build_object('id',id,'driver_id',driver_id,'day',day,'phase',phase,'total',total,'ok',ok,'fail',fail,
        'cod',cod,'cod_cash',cod_cash,'cod_card',cod_card,'km',km,'cur',cur,'log',case when day = barq_private.today() then log else '[]'::jsonb end,
        'closed',closed,'started_at',started_at,'last_at',last_at)) from public.runs where day >= p_from), '[]'::json),
    'locations', coalesce((select json_agg(l) from public.locations l), '[]'::json),
    'ledger', coalesce((select json_agg(l order by l.created_at desc) from public.ledger l where day >= p_from), '[]'::json),
    'custody', coalesce((select json_object_agg(x.id, barq_private.custody(x.id)) from public.users x where role='driver'), '{}'::json),
    'closings', coalesce((select json_agg(c order by c.created_at desc) from public.closings c where day >= p_from), '[]'::json));
end $$;

create or replace function public.admin_run(p_token uuid, p_id uuid) returns json
language plpgsql security definer set search_path = public as $$
declare u public.users := barq_private.auth(p_token, 'admin');
begin return (select row_to_json(r) from public.runs r where id = p_id); end $$;

create or replace function public.admin_statement(p_token uuid, p_driver uuid) returns json
language plpgsql security definer set search_path = public as $$
declare u public.users := barq_private.auth(p_token, 'admin');
begin
  return json_build_object('custody', barq_private.custody(p_driver), 'statement', barq_private.statement(p_driver),
    'closings', coalesce((select json_agg(c order by created_at desc) from public.closings c where driver_id = p_driver), '[]'::json));
end $$;

create or replace function public.admin_save_user(p_token uuid, p_id uuid, p_role text, p_name text, p_phone text, p_pass text,
  p_pay_type text, p_pay numeric, p_active boolean) returns json
language plpgsql security definer set search_path = public, extensions as $$
declare u public.users := barq_private.auth(p_token, 'admin'); ph text := barq_private.norm_phone(p_phone); nid uuid;
begin
  if ph !~ '^05\d{8}$' then return json_build_object('error','PHONE'); end if;
  if coalesce(trim(p_name),'') = '' then return json_build_object('error','NAME'); end if;
  if p_pass is not null and p_pass <> '' and length(p_pass) < 4 then return json_build_object('error','WEAK'); end if;
  if exists(select 1 from public.users where phone = ph and id is distinct from p_id) then return json_build_object('error','PHONE_EXISTS'); end if;
  if p_id is null then
    if coalesce(p_pass,'') = '' then return json_build_object('error','WEAK'); end if;
    insert into public.users(role,name,phone,pass,pay_type,pay,active,must_change,onboarded)
      values (coalesce(p_role,'driver'), trim(p_name), ph, extensions.crypt(p_pass, extensions.gen_salt('bf')),
              coalesce(p_pay_type,'per'), coalesce(p_pay,0), true, true, coalesce(p_role,'driver') = 'admin')
      returning id into nid;
  else
    if p_id = u.id and (coalesce(p_active,true) = false or coalesce(p_role,'admin') <> 'admin') then return json_build_object('error','SELF'); end if;
    update public.users set role = coalesce(p_role, role), name = trim(p_name), phone = ph, pay_type = coalesce(p_pay_type, pay_type),
      pay = coalesce(p_pay, pay), active = coalesce(p_active, active) where id = p_id returning id into nid;
    if nid is null then return json_build_object('error','NOTFOUND'); end if;
    if p_pass is not null and p_pass <> '' then
      update public.users set pass = extensions.crypt(p_pass, extensions.gen_salt('bf')), must_change = true, failed = 0, locked_until = null where id = p_id;
      delete from public.sessions where user_id = p_id;
    end if;
    if coalesce(p_active,true) = false then delete from public.sessions where user_id = p_id; end if;
  end if;
  return json_build_object('ok', true, 'id', nid);
end $$;

create or replace function public.admin_ledger_add(p_token uuid, p_type text, p_driver uuid, p_amount numeric, p_day date, p_note text) returns json
language plpgsql security definer set search_path = public as $$
declare u public.users := barq_private.auth(p_token, 'admin'); nid uuid;
begin
  if coalesce(p_amount,0) <= 0 then return json_build_object('error','AMOUNT'); end if;
  if p_type <> 'expense' and p_driver is null then return json_build_object('error','DRIVER'); end if;
  insert into public.ledger(type, driver_id, amount, day, note, created_by)
    values (p_type, p_driver, p_amount, coalesce(p_day, barq_private.today()), coalesce(p_note,''), u.id) returning id into nid;
  return json_build_object('ok', true, 'id', nid);
end $$;

create or replace function public.admin_ledger_del(p_token uuid, p_id uuid) returns json
language plpgsql security definer set search_path = public as $$
declare u public.users := barq_private.auth(p_token, 'admin');
begin delete from public.ledger where id = p_id; return json_build_object('ok', true); end $$;

-- تقفيل عهدة المندوب: استلام الكاش وتسجيل العجز وقفل أيامه
create or replace function public.admin_close(p_token uuid, p_driver uuid, p_received numeric, p_writeoff boolean, p_note text) returns json
language plpgsql security definer set search_path = public as $$
declare u public.users := barq_private.auth(p_token, 'admin'); d date := barq_private.today();
  exp numeric := barq_private.custody(p_driver); rec numeric := greatest(coalesce(p_received,0),0); df numeric;
begin
  if not exists(select 1 from public.users where id = p_driver and role = 'driver') then return json_build_object('error','NOTFOUND'); end if;
  df := exp - rec;
  if rec > 0 then
    insert into public.ledger(type, driver_id, amount, day, note, created_by) values ('handover', p_driver, rec, d, coalesce(nullif(p_note,''),'تقفيل عهدة'), u.id);
  end if;
  if p_writeoff and df > 0 then
    insert into public.ledger(type, driver_id, amount, day, note, created_by) values
      ('writeoff', p_driver, df, d, 'تسوية عجز التقفيل', u.id),
      ('deduction', p_driver, df, d, 'خصم عجز التقفيل', u.id);
  end if;
  update public.runs set closed = true where driver_id = p_driver and day <= d;
  insert into public.closings(driver_id, day, expected, received, diff, writeoff, note, created_by)
    values (p_driver, d, exp, rec, df, coalesce(p_writeoff,false) and df > 0, coalesce(p_note,''), u.id);
  return json_build_object('ok', true, 'expected', exp, 'received', rec, 'diff', df, 'custody', barq_private.custody(p_driver));
end $$;

create or replace function public.admin_settings(p_token uuid, p_company text, p_rev numeric) returns json
language plpgsql security definer set search_path = public as $$
declare u public.users := barq_private.auth(p_token, 'admin');
begin
  update public.settings set company = coalesce(nullif(trim(p_company),''), company), rev = coalesce(p_rev, rev) where id = 1;
  return json_build_object('ok', true);
end $$;

create or replace function public.admin_message(p_token uuid, p_driver uuid, p_body text) returns json
language plpgsql security definer set search_path = public as $$
declare u public.users := barq_private.auth(p_token, 'admin'); n int;
begin
  if coalesce(trim(p_body),'') = '' then return json_build_object('error','EMPTY'); end if;
  insert into public.messages(driver_id, body)
    select id, trim(p_body) from public.users where role = 'driver' and active and (p_driver is null or id = p_driver);
  get diagnostics n = row_count;
  return json_build_object('ok', true, 'sent', n);
end $$;

-- حذف كل البيانات التشغيلية (والمناديب لو اخترت ذلك). حسابات المديرين تبقى.
create or replace function public.admin_wipe(p_token uuid, p_confirm text, p_drivers boolean) returns json
language plpgsql security definer set search_path = public as $$
declare u public.users := barq_private.auth(p_token, 'admin');
begin
  if p_confirm <> 'احذف' then return json_build_object('error','CONFIRM'); end if;
  delete from public.closings where true; delete from public.ledger where true; delete from public.messages where true;
  delete from public.runs where true; delete from public.locations where true; delete from public.customers where true; delete from public.label_usage where true;
  if p_drivers then delete from public.users where role = 'driver'; end if;
  return json_build_object('ok', true);
end $$;


-- ---------- قراءة الملصق بالذكاء الاصطناعي (Gemini) ----------
create table if not exists public.label_usage(
  user_id uuid not null references public.users(id) on delete cascade,
  day date not null, count int not null default 0,
  primary key(user_id, day)
);
alter table public.label_usage enable row level security;
revoke all on public.label_usage from anon, authenticated;

-- تتحقق من الجلسة وتحسب عدد القراءات (حد أقصى 400 صورة لكل مستخدم في اليوم)
create or replace function public.label_quota(p_token uuid) returns json
language plpgsql security definer set search_path = public as $$
declare u public.users := barq_private.auth(p_token); c int;
begin
  insert into public.label_usage(user_id, day, count) values (u.id, barq_private.today(), 1)
  on conflict (user_id, day) do update set count = label_usage.count + 1 returning count into c;
  if c > 400 then return json_build_object('error','QUOTA'); end if;
  return json_build_object('ok', true, 'count', c);
end $$;

-- ---------- الصلاحيات: التطبيق يشغّل الدوال فقط ----------
revoke all on all functions in schema barq_private from public, anon, authenticated;
do $$ declare f record; begin
  for f in select p.oid::regprocedure as sig from pg_proc p join pg_namespace n on n.oid = p.pronamespace
           where n.nspname = 'public' and p.proname in ('setup_status','login','setup_admin','logout','me','change_password',
           'set_onboarded','keepalive','driver_today','driver_save','driver_loc','driver_customer','driver_lookup','driver_history',
           'driver_messages','admin_overview','admin_run','admin_statement','admin_save_user','admin_ledger_add','admin_ledger_del',
           'admin_close','admin_settings','admin_message','admin_wipe','label_quota') loop
    execute format('revoke all on function %s from public', f.sig);
    execute format('grant execute on function %s to anon, authenticated', f.sig);
  end loop;
end $$;

notify pgrst, 'reload schema';
