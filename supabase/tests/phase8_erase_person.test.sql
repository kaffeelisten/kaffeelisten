-- scripts/db/erase-person.sql: a dry run changes nothing; a confirmed run leaves
-- no name or email of the person anywhere in the database and keeps every amount.
--
-- The script runs its own transaction, so this test cannot be wrapped in one. It
-- seeds rows with fixed ids, runs the script twice, and removes the rows at the end.

insert into companies (id, name, active, billing_mode, billing_contact_email)
values ('00000000-0000-0000-0000-0000000e0001', 'Erase GmbH', true, 'company_paid', 'office@erase.example.com');

insert into members (id, company_id, name, work_email, kind, active)
values ('00000000-0000-0000-0000-0000000e0002', '00000000-0000-0000-0000-0000000e0001',
        'Erika Muster', 'erika@erase.example.com', 'person', true);

insert into billing_documents (id, report_month, document_number, recipient_type, recipient_name,
                               recipient_email, company_id, member_id, total_cents, status)
values ('00000000-0000-0000-0000-0000000e0003', '2026-10', 'K-E00001', 'member', 'Erika Muster',
        'erika@erase.example.com', '00000000-0000-0000-0000-0000000e0001',
        '00000000-0000-0000-0000-0000000e0002', 1250, 'sent');

insert into document_deliveries (id, report_month, kind, company_id, member_id, recipient_name,
                                 recipient_email, document_number, billing_document_id,
                                 gross_cents, has_pdf, has_xlsx)
values ('00000000-0000-0000-0000-0000000e0004', '2026-10', 'member_invoice',
        '00000000-0000-0000-0000-0000000e0001', '00000000-0000-0000-0000-0000000e0002',
        'Erika Muster', 'erika@erase.example.com', 'K-E00001',
        '00000000-0000-0000-0000-0000000e0003', 1250, true, false),
       -- A company document once addressed to her as the billing contact.
       ('00000000-0000-0000-0000-0000000e0005', '2026-09', 'company_statement',
        '00000000-0000-0000-0000-0000000e0001', null,
        'Erika Muster', 'erika@erase.example.com', null, null, 4000, true, true);

-- 1. Dry run: rolled back, nothing changed.
\set member_id 00000000-0000-0000-0000-0000000e0002
\set confirm false
\ir ../../scripts/db/erase-person.sql

do $$
begin
  if not exists (select 1 from members where id = '00000000-0000-0000-0000-0000000e0002'
                   and name = 'Erika Muster' and active) then
    raise exception 'erase: the dry run changed the member';
  end if;
  raise notice 'ok  erase dry run changes nothing';
end $$;

-- 2. Confirmed run.
\set confirm yes
\ir ../../scripts/db/erase-person.sql

do $$
declare n int;
begin
  select count(*) into n from (
    select name || ' ' || coalesce(work_email, '') as t from members
    union all select recipient_name || ' ' || recipient_email from billing_documents
    union all select recipient_name || ' ' || recipient_email from document_deliveries
  ) x where t ilike '%erika%';
  if n <> 0 then raise exception 'erase: % record(s) still name her', n; end if;

  if not exists (select 1 from members where id = '00000000-0000-0000-0000-0000000e0002'
                   and name = 'Gelöschte Person 00000000' and not active
                   and work_email = 'geloescht-00000000@erased.invalid') then
    raise exception 'erase: the member row is not anonymised as specified';
  end if;

  if (select total_cents from billing_documents where id = '00000000-0000-0000-0000-0000000e0003') <> 1250
     or (select sum(gross_cents) from document_deliveries
          where company_id = '00000000-0000-0000-0000-0000000e0001') <> 5250 then
    raise exception 'erase: an amount changed';
  end if;
  raise notice 'ok  erase leaves no name or email and keeps every amount';
end $$;

-- 3. A second confirmed run is harmless.
\ir ../../scripts/db/erase-person.sql

-- 4. Email mode: a former billing contact who was never a member, known only as the
--    recipient of company documents. Case and spaces in the stored addresses differ
--    from the one given. Left alone: another recipient's rows, and a member's own
--    document that was sent to the same address.
insert into billing_documents (id, report_month, document_number, recipient_type, recipient_name,
                               recipient_email, company_id, member_id, total_cents, status)
values ('00000000-0000-0000-0000-0000000e0006', '2026-08', 'K-E00002', 'company', 'Otto Former',
        ' Otto.Former@Erase.example.com', '00000000-0000-0000-0000-0000000e0001', null, 3000, 'sent');

insert into document_deliveries (id, report_month, kind, company_id, member_id, recipient_name,
                                 recipient_email, document_number, billing_document_id,
                                 gross_cents, has_pdf, has_xlsx)
values ('00000000-0000-0000-0000-0000000e0007', '2026-08', 'company_statement',
        '00000000-0000-0000-0000-0000000e0001', null, 'Otto Former',
        'OTTO.former@erase.example.com ', null, null, 3000, true, true),
       ('00000000-0000-0000-0000-0000000e0008', '2026-08', 'company_statement',
        '00000000-0000-0000-0000-0000000e0001', null, 'Petra Keep',
        'office@erase.example.com', null, null, 700, true, true),
       ('00000000-0000-0000-0000-0000000e0009', '2026-07', 'member_info',
        '00000000-0000-0000-0000-0000000e0001', '00000000-0000-0000-0000-0000000e0002',
        'Gelöschte Person 00000000', 'otto.former@erase.example.com', null, null, 0, false, false);

insert into report_runs (report_month, status, last_error)
values ('2099-01', 'failed', 'Resend 422: invalid recipient Otto.Former@Erase.example.com');

\unset member_id
\set email 'otto.former@erase.example.com'
\set confirm false
\ir ../../scripts/db/erase-person.sql

do $$
begin
  if (select count(*) from document_deliveries where recipient_name = 'Otto Former') <> 1
     or (select count(*) from billing_documents where recipient_name = 'Otto Former') <> 1
     or (select last_error from report_runs where report_month = '2099-01') not ilike '%otto%' then
    raise exception 'erase: the email-mode dry run changed a record';
  end if;
  raise notice 'ok  erase by email: dry run changes nothing';
end $$;

\set confirm yes
\ir ../../scripts/db/erase-person.sql

do $$
declare
  n    int;
  addr text;
begin
  select count(*) into n from (
    select recipient_name || ' ' || recipient_email as t from billing_documents
     where member_id is null
    union all select recipient_name || ' ' || recipient_email from document_deliveries
     where member_id is null
    union all select last_error from report_runs where report_month = '2099-01'
  ) x where t ilike '%otto%';
  if n <> 0 then raise exception 'erase: % record(s) still name the former contact', n; end if;

  -- One random tag for the run, the same on every row it changed, and not a hash
  -- of the address.
  select recipient_email into addr from billing_documents where id = '00000000-0000-0000-0000-0000000e0006';
  if addr not like 'geloescht-%@erased.invalid'
     or addr = 'geloescht-' || left(md5('otto.former@erase.example.com'), 8) || '@erased.invalid'
     or (select recipient_email from document_deliveries where id = '00000000-0000-0000-0000-0000000e0007') <> addr
     or (select last_error from report_runs where report_month = '2099-01') not like '%' || addr then
    raise exception 'erase: the former contact is not anonymised as specified (%)', addr;
  end if;

  if not exists (select 1 from document_deliveries where id = '00000000-0000-0000-0000-0000000e0008'
                   and recipient_name = 'Petra Keep' and recipient_email = 'office@erase.example.com')
     or not exists (select 1 from document_deliveries where id = '00000000-0000-0000-0000-0000000e0009'
                   and recipient_email = 'otto.former@erase.example.com') then
    raise exception 'erase: a record outside email mode''s reach changed';
  end if;

  if (select total_cents from billing_documents where id = '00000000-0000-0000-0000-0000000e0006') <> 3000
     or (select sum(gross_cents) from document_deliveries
          where company_id = '00000000-0000-0000-0000-0000000e0001') <> 8950 then
    raise exception 'erase: an amount changed in email mode';
  end if;
  raise notice 'ok  erase by email anonymises a non-member recipient and nothing else';
end $$;

-- A second run finds nothing left to change.
create temp table erase_before as
  select id, recipient_name, recipient_email from document_deliveries
  union all select id, recipient_name, recipient_email from billing_documents;
\ir ../../scripts/db/erase-person.sql
do $$
begin
  if exists (
       (select id, recipient_name, recipient_email from document_deliveries
        union all select id, recipient_name, recipient_email from billing_documents)
       except select * from erase_before) then
    raise exception 'erase: a second email-mode run changed something';
  end if;
  raise notice 'ok  erase by email: a second run changes nothing';
end $$;

-- 5. A shared mailbox: two names under one address. With -v force=yes, after each
--    name was checked by hand, both are erased.
insert into document_deliveries (id, report_month, kind, company_id, member_id, recipient_name,
                                 recipient_email, document_number, billing_document_id,
                                 gross_cents, has_pdf, has_xlsx)
values ('00000000-0000-0000-0000-0000000e000a', '2026-06', 'company_statement',
        '00000000-0000-0000-0000-0000000e0001', null, 'Anna Shared', 'team@erase.example.com',
        null, null, 100, true, true),
       ('00000000-0000-0000-0000-0000000e000b', '2026-05', 'company_statement',
        '00000000-0000-0000-0000-0000000e0001', null, 'Bernd Shared', 'team@erase.example.com',
        null, null, 100, true, true);

\set email 'team@erase.example.com'
\set force yes
\ir ../../scripts/db/erase-person.sql
\unset force
\unset email

do $$
begin
  if exists (select 1 from document_deliveries where recipient_name ilike '%shared%'
                or recipient_email = 'team@erase.example.com') then
    raise exception 'erase: the forced shared-mailbox run left a name';
  end if;
  raise notice 'ok  erase by email with force covers a shared mailbox';
end $$;

delete from report_runs where report_month = '2099-01';

-- Clean up, so later tests see the database as the migrations left it.
delete from document_deliveries where company_id = '00000000-0000-0000-0000-0000000e0001';
delete from billing_documents   where company_id = '00000000-0000-0000-0000-0000000e0001';
delete from members             where company_id = '00000000-0000-0000-0000-0000000e0001';
delete from companies           where id         = '00000000-0000-0000-0000-0000000e0001';
