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
--                        addressed to that email
--
-- <tag> is the first 8 characters of the member id, or of the md5 of the
-- lower-cased email, so a second run finds the same tag and changes nothing.
--
-- What stays: transactions, transactions_archive, member_payments, document
-- numbers and every amount. They hold the member id, never a name or an email,
-- and a regenerated document now reads the anonymised name.
--
-- It refuses, and changes nothing, when:
--   - both modes or neither are given
--   - member mode: the id is not a person (a company house account is not a person)
--   - email mode: the address belongs to a member (use member mode, which also
--     clears the member row)
--   - the email is still a company's billing contact, a report recipient or the
--     CC address in app_settings. Those are the client's own settings: the client
--     names a replacement, it is changed in the admin area, then this is rerun.
--
-- Outside the database, and not this script's job: Resend's logs and the
-- provider backups expire on their own schedules (AVV Additional clause 4).

\set ON_ERROR_STOP on

\if :{?member_id}
  \if :{?email}
    \echo 'erase: give member_id OR email, not both'
    \quit
  \endif
  \set erase_email ''
  \set erase_member :member_id
\elif :{?email}
  \set erase_email :email
  \set erase_member ''
\else
  \echo 'usage: psql <owner url> (-v member_id=<uuid> | -v email=<address>) [-v confirm=yes] -f scripts/db/erase-person.sql'
  \quit
\endif

\if :{?confirm}
\else
  \set confirm false
\endif

begin;

select set_config('kl.erase_member_id', :'erase_member', true),
       set_config('kl.erase_email', :'erase_email', true);

do $$
declare
  v_member_id text := current_setting('kl.erase_member_id');
  v_target    text := lower(btrim(current_setting('kl.erase_email')));
  v_id        uuid;
  v_member    public.members%rowtype;
  v_tag       text;
  v_name      text;
  v_email     text;
  v_hits      text;
  v_other     uuid;
  n_members   int := 0;
  n_billing   int;
  n_delivery  int;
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
    v_tag    := left(v_id::text, 8);
    v_target := lower(btrim(v_member.work_email));
  else
    if v_target = '' or position('@' in v_target) = 0 then
      raise exception 'erase: "%" is not an email address', v_target;
    end if;
    select id into v_other from public.members where lower(btrim(work_email)) = v_target limit 1;
    if found then
      raise exception 'erase: % belongs to member %; run with -v member_id=% instead',
        v_target, v_other, v_other;
    end if;
    v_tag := left(md5(v_target), 8);
  end if;

  v_name  := 'Gelöschte Person ' || v_tag;
  v_email := 'geloescht-' || v_tag || '@erased.invalid';

  if v_target = v_email then
    raise notice 'erase: % is already erased; nothing to do', coalesce(v_id::text, v_target);
    return;
  end if;

  -- The client's own settings must stop naming this address first, or the next
  -- monthly run sends to it again.
  select string_agg(where_found, '; ') into v_hits from (
    select 'billing contact of company ' || c.name as where_found
      from public.companies c
     where lower(btrim(c.billing_contact_email)) = v_target
    union all
    select 'report recipient in app_settings'
      from public.app_settings s
     where exists (select 1 from unnest(s.report_recipients) r
                    where lower(btrim(r)) = v_target)
    union all
    select 'CC address in app_settings'
      from public.app_settings s
     where lower(btrim(s.ceo_email)) = v_target
  ) h;
  if v_hits is not null then
    raise exception 'erase: % is still used as: %. Change it in the admin area first, then rerun.',
      v_target, v_hits;
  end if;

  update public.billing_documents
     set recipient_name = v_name, recipient_email = v_email
   where (v_id is not null and member_id = v_id)
      or (v_id is not null and member_id is null and lower(btrim(recipient_email)) = v_target)
      or (v_id is null and lower(btrim(recipient_email)) = v_target);
  get diagnostics n_billing = row_count;

  update public.document_deliveries
     set recipient_name = v_name, recipient_email = v_email
   where (v_id is not null and member_id = v_id)
      or (v_id is not null and member_id is null and lower(btrim(recipient_email)) = v_target)
      or (v_id is null and lower(btrim(recipient_email)) = v_target);
  get diagnostics n_delivery = row_count;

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

  -- A run that finds nothing says so; it is not an error, because the address may
  -- simply never have received a document.
  raise notice 'erase: % -> "%": members %, billing_documents %, document_deliveries %',
    coalesce(v_id::text, 'recipient ' || v_tag), v_name, n_members, n_billing, n_delivery;
end $$;

\if :confirm
  commit;
  \echo 'erase: committed'
\else
  rollback;
  \echo 'erase: dry run, rolled back. Rerun with -v confirm=yes to commit.'
\endif
