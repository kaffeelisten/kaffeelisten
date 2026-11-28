-- Erase one person from a Kaffeelisten database: name and email are replaced in
-- every record that holds them; every amount stays, attached to an anonymous id.
--
-- Run it as the DATABASE OWNER (postgres), never through the API. The API role
-- cannot do this on purpose: UPDATE on document_deliveries is revoked from
-- service_role (migration 037), and the ledgers are append-only for the app.
--
-- Two modes, one of them per run:
--
--   -v member_id=<uuid>   a person on the member list (a campus member)
--   -v email=<address>    someone who is NOT a member: a company's former billing
--                         contact or a former report recipient, known to the
--                         database only as a recipient of documents
--
--   psql "$OWNER_DB_URL" -v member_id=<uuid> -f scripts/db/erase-person.sql
--   psql "$OWNER_DB_URL" -v email=<address> -f scripts/db/erase-person.sql
--       show what would change, then roll back (the default: a dry run)
--
--   add -v confirm=yes to do it and commit
--
-- What changes, in one transaction:
--   members              (member mode) name -> 'Gelöschte Person <tag>'
--                        work_email -> 'geloescht-<tag>@erased.invalid'
--                        email verification cleared, active = false
--   billing_documents    recipient_name / recipient_email snapshots: in member mode,
--   document_deliveries  the person's documents and company documents addressed
--                        to the person's email; in email mode, every document
--                        addressed to that email that belongs to no member
--   report_runs,         the address, wherever a provider's error text quotes it
--   billing_runs           (last_error)
--
-- <tag> is the first 8 characters of the member id (already a random uuid that
-- carries the amounts), or in email mode a random value, never derived from the
-- address. A second run finds nothing left to change.
--
-- The dry run lists every row it would change, and every row it will NOT change
-- that may still name the person: in member mode, documents under the person's
-- name sent to another (earlier) address; in email mode, members' documents sent
-- to that address. Those are judged by hand: rerun in email mode with the earlier
-- address, or in member mode for the member.
--
-- What stays: transactions, transactions_archive, member_payments, document
-- numbers and every amount. They hold the member id, never a name or an email,
-- and a regenerated document now reads the anonymised name.
--
-- It refuses, and changes nothing, when:
--   - both modes or neither are given
--   - member mode: the id is not a person (a company house account is not a person)
--   - email mode: the address belongs to a member (use member mode, which also
--     clears the member row), or it was used for more than one name (a shared
--     mailbox) and -v force=yes was not given after checking each name
--   - the person is still a company's billing contact (by email or by name)
--   - the email is still a report recipient or the CC address in app_settings. Those are the client's own settings: the client
--     names a replacement, it is changed in the admin area, then this is rerun.
--
-- Outside the database, and not this script's job: Resend's logs and the
-- provider backups expire on their own schedules (AVV Additional clause 4).

\set ON_ERROR_STOP on

\if :{?member_id}
  \if :{?email}
    \echo 'erase: give member_id OR email, not both'
    select 'usage error'::int;
  \endif
  \set erase_email ''
  \set erase_member :member_id
\elif :{?email}
  \set erase_email :email
  \set erase_member ''
\else
  \echo 'usage: psql <owner url> (-v member_id=<uuid> | -v email=<address>) [-v force=yes] [-v confirm=yes] -f scripts/db/erase-person.sql'
  select 'usage error'::int;
\endif

\if :{?confirm}
\else
  \set confirm false
\endif

begin;

\if :{?force}
  \set erase_force :force
\else
  \set erase_force no
\endif

select set_config('kl.erase_member_id', :'erase_member', true),
       set_config('kl.erase_email', :'erase_email', true),
       set_config('kl.erase_force', :'erase_force', true) \gset kl_

do $$
declare
  v_member_id text := current_setting('kl.erase_member_id');
  v_target    text := lower(btrim(current_setting('kl.erase_email')));
  v_force     boolean := lower(current_setting('kl.erase_force')) in ('yes', 'true', 'on');
  v_id        uuid;
  v_member    public.members%rowtype;
  v_tag       text;
  v_name      text;
  v_email     text;
  v_hits      text;
  v_other     uuid;
  v_names     text[];
  r           record;
  n           int;
  n_members   int := 0;
  n_billing   int;
  n_delivery  int;
  n_runs      int := 0;
  v_pattern   text;
begin
  if v_member_id <> '' then
    v_id := v_member_id::uuid;
    select * into v_member from public.members where id = v_id for update;
    if not found then
      raise exception 'erase: no member with id %', v_id;
    end if;
    if v_member.kind <> 'person' then
      raise exception 'erase: % is a % account, not a person', v_id, v_member.kind;
    end if;
    -- The member id is already a random uuid that carries the amounts; its prefix
    -- reveals nothing about the person.
    v_tag    := left(v_id::text, 8);
    v_target := lower(btrim(v_member.work_email));
    v_names  := array[btrim(v_member.name)];
  else
    if v_target = '' or position('@' in v_target) = 0 then
      raise exception 'erase: "%" is not an email address', v_target;
    end if;
    select id into v_other from public.members where lower(btrim(work_email)) = v_target limit 1;
    if found then
      raise exception 'erase: % belongs to member %; run with -v member_id=% instead',
        v_target, v_other, v_other;
    end if;
    -- Random, never derived from the address: a hash of it could be recomputed by
    -- anyone holding the address, which is pseudonymisation, not erasure.
    v_tag := left(replace(gen_random_uuid()::text, '-', ''), 8);
  end if;

  v_name  := 'Gelöschte Person ' || v_tag;
  v_email := 'geloescht-' || v_tag || '@erased.invalid';

  -- Only reachable when the anonymised address itself is given back.
  if v_target like 'geloescht-%@erased.invalid' then
    raise notice 'erase: % is already erased; nothing to do', coalesce(v_id::text, v_target);
    return;
  end if;

  -- Email mode works only on rows that belong to no member. The names on them:
  if v_id is null then
    select array_agg(distinct btrim(recipient_name)) into v_names from (
      select recipient_name from public.billing_documents
       where member_id is null and lower(btrim(recipient_email)) = v_target
      union all
      select recipient_name from public.document_deliveries
       where member_id is null and lower(btrim(recipient_email)) = v_target
    ) x;
    -- No document yet: the settings check and the run-error scrub below still apply.
    if v_names is null then
      raise notice 'erase: no document was addressed to %', v_target;
      v_names := '{}';
    end if;
    -- A shared mailbox: several people's names under one address. Erasing them all
    -- needs someone to have checked each name first.
    if cardinality(v_names) > 1 and not v_force then
      raise exception 'erase: % was used for % different names (%). Check each one, then rerun with -v force=yes.',
        v_target, cardinality(v_names), array_to_string(v_names, ', ');
    end if;
  end if;

  -- The client's own settings must stop naming this person first, or the next
  -- monthly run sends to them again.
  select string_agg(where_found, '; ') into v_hits from (
    select 'billing contact of company ' || c.name as where_found
      from public.companies c
     where lower(btrim(c.billing_contact_email)) = v_target
        or lower(btrim(c.billing_contact_name)) in (select lower(x) from unnest(v_names) x)
    union all
    select 'report recipient in app_settings'
      from public.app_settings s
     where exists (select 1 from unnest(s.report_recipients) rr
                    where lower(btrim(rr)) = v_target)
    union all
    select 'CC address in app_settings'
      from public.app_settings s
     where lower(btrim(s.ceo_email)) = v_target
  ) h;
  if v_hits is not null then
    raise exception 'erase: % is still used as: %. Change it in the admin area first, then rerun.',
      coalesce(v_target, array_to_string(v_names, ', ')), v_hits;
  end if;

  -- What will change, row by row, so a dry run can be checked before it is confirmed.
  for r in
    select 'billing_documents' as tbl, d.id, d.member_id, d.recipient_name, d.recipient_email
      from public.billing_documents d
     where (v_id is not null and (d.member_id = v_id
              or (d.member_id is null and lower(btrim(d.recipient_email)) = v_target)))
        or (v_id is null and d.member_id is null and lower(btrim(d.recipient_email)) = v_target)
    union all
    select 'document_deliveries', d.id, d.member_id, d.recipient_name, d.recipient_email
      from public.document_deliveries d
     where (v_id is not null and (d.member_id = v_id
              or (d.member_id is null and lower(btrim(d.recipient_email)) = v_target)))
        or (v_id is null and d.member_id is null and lower(btrim(d.recipient_email)) = v_target)
  loop
    raise notice 'erase: will change % % (member %): % <%>',
      r.tbl, r.id, coalesce(r.member_id::text, '-'), r.recipient_name, r.recipient_email;
  end loop;

  -- What will NOT change and may still name the person: in member mode, rows under
  -- the person's name sent to another address (an earlier one); in email mode,
  -- members' rows sent to this address. Listed for the operator to judge.
  for r in
    select 'billing_documents' as tbl, d.id, d.member_id, d.recipient_name, d.recipient_email
      from public.billing_documents d
     where (v_id is not null and d.member_id is null
            and lower(btrim(d.recipient_name)) = lower(btrim(v_member.name))
            and lower(btrim(d.recipient_email)) is distinct from v_target)
        or (v_id is null and d.member_id is not null and lower(btrim(d.recipient_email)) = v_target)
    union all
    select 'document_deliveries', d.id, d.member_id, d.recipient_name, d.recipient_email
      from public.document_deliveries d
     where (v_id is not null and d.member_id is null
            and lower(btrim(d.recipient_name)) = lower(btrim(v_member.name))
            and lower(btrim(d.recipient_email)) is distinct from v_target)
        or (v_id is null and d.member_id is not null and lower(btrim(d.recipient_email)) = v_target)
  loop
    raise notice 'erase: NOT changed, check by hand: % % (member %): % <%>',
      r.tbl, r.id, coalesce(r.member_id::text, '-'), r.recipient_name, r.recipient_email;
  end loop;

  update public.billing_documents d
     set recipient_name = v_name, recipient_email = v_email
   where (v_id is not null and (d.member_id = v_id
            or (d.member_id is null and lower(btrim(d.recipient_email)) = v_target)))
      or (v_id is null and d.member_id is null and lower(btrim(d.recipient_email)) = v_target);
  get diagnostics n_billing = row_count;

  update public.document_deliveries d
     set recipient_name = v_name, recipient_email = v_email
   where (v_id is not null and (d.member_id = v_id
            or (d.member_id is null and lower(btrim(d.recipient_email)) = v_target)))
      or (v_id is null and d.member_id is null and lower(btrim(d.recipient_email)) = v_target);
  get diagnostics n_delivery = row_count;

  -- A failed send can leave the provider's error text, which may quote the address.
  if coalesce(v_target, '') <> '' then
    -- '***=' makes the rest of the pattern a literal string, with no regex meaning.
    v_pattern := '***=' || v_target;
    update public.report_runs
       set last_error = regexp_replace(last_error, v_pattern, v_email, 'gi')
     where last_error ~* v_pattern;
    get diagnostics n = row_count;
    n_runs := n_runs + n;
    update public.billing_runs
       set last_error = regexp_replace(last_error, v_pattern, v_email, 'gi')
     where last_error ~* v_pattern;
    get diagnostics n = row_count;
    n_runs := n_runs + n;
  end if;

  if v_id is not null then
    update public.members
       set name                    = v_name,
           work_email              = v_email,
           email_verified_at       = null,
           email_verify_token_hash = null,
           email_verify_expires_at = null,
           active                  = false
     where id = v_id;
    get diagnostics n_members = row_count;
  end if;

  raise notice 'erase: % -> "%": members %, billing_documents %, document_deliveries %, run errors %',
    coalesce(v_id::text, 'recipient'), v_name, n_members, n_billing, n_delivery, n_runs;
end $$;

\if :confirm
  commit;
  \echo 'erase: committed'
\else
  rollback;
  \echo 'erase: dry run, rolled back. Rerun with -v confirm=yes to commit.'
\endif
