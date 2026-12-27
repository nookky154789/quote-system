-- =====================================================================
--  QuoteSystem ขั้น 1: เตรียมด่านต้นทุน  (ยังไม่ปิดอะไร เว็บเดิมใช้ต่อได้ตามปกติ)
--
--  ก่อนรัน: สำรองข้อมูลจากหน้า ตั้งค่า > สำรองข้อมูลทั้งหมด
--  ไฟล์นี้เพิ่มของใหม่ที่ชื่อขึ้นต้น qs_ , items_nocost , doc_costs เท่านั้น
--  ไม่แก้ policy หรือ function เดิม  รันซ้ำได้  ถอนได้ด้วย "9 ถอนทั้งหมด.sql"
--
--  ลำดับ: เว็บรุ่นใหม่ขึ้นแล้ว + ไฟล์ 1 > ทุกคนรีเฟรชหน้า > ไฟล์ 2
-- =====================================================================
begin;

-- ---------- สิทธิ์ ----------
-- ระดับของเมนู แบบเดียวกับ lvl() ในหน้าเว็บ (0 ไม่เห็น, 1 ดู, 2 แก้)
create or replace function public.qs_lvl(mod text) returns int
language plpgsql stable security definer set search_path = '' as $$
declare r text; p jsonb; dis boolean;
begin
  select role, coalesce(perms,'{}'::jsonb), disabled into r, p, dis from public.profiles where id = auth.uid();
  if not found or dis then return 0; end if;
  if r = 'admin'  then return 2; end if;
  if r = 'editor' then return case when mod = 'settings' then 1 else 2 end; end if;
  if r = 'viewer' then return case when mod = 'settings' then 0 else 1 end; end if;
  return case p ->> mod when 'edit' then 2 when 'view' then 1 else 0 end;
end $$;

-- เห็นต้นทุนไหม: admin เห็นเสมอ / ตั้งรายคนด้วย perms.cost = 'view' หรือ 'none'
-- ถ้ายังไม่ได้ตั้ง: เห็นเฉพาะคนที่แก้ วัสดุ ประมาณราคา งานเดิม BOM ใบเสนอราคา หรือใบสั่งซื้อ ได้
create or replace function public.qs_can_cost() returns boolean
language plpgsql stable security definer set search_path = '' as $$
declare r text; p jsonb; dis boolean;
begin
  select role, coalesce(perms,'{}'::jsonb), disabled into r, p, dis from public.profiles where id = auth.uid();
  if not found or dis then return false; end if;
  if r = 'admin' then return true; end if;
  if p ->> 'cost' = 'view' then return true;  end if;
  if p ->> 'cost' = 'none' then return false; end if;
  if r = 'editor' then return true;  end if;
  if r = 'viewer' then return false; end if;
  return exists (select 1 from unnest(array['items','estimates','jobs','boms','quotes','po']) m where p ->> m = 'edit');
end $$;

-- เอกสารที่มีต้นทุนอยู่ในตัว: role viewer ที่ไม่มีสิทธิ์ต้นทุน เปิดไม่ได้
create or replace function public.qs_can_costdoc() returns boolean
language sql stable security definer set search_path = '' as $$
  select public.qs_can_cost() or coalesce((select role <> 'viewer' from public.profiles where id = auth.uid()), false) $$;

create or replace function public.qs_can_item_write() returns boolean
language sql stable security definer set search_path = '' as $$
  select public.qs_can_cost() and (public.qs_lvl('items') >= 2 or public.qs_lvl('po') >= 2) $$;

create or replace function public.qs_can_stock() returns boolean
language sql stable security definer set search_path = '' as $$
  select greatest(public.qs_lvl('items'), public.qs_lvl('withdrawals'), public.qs_lvl('po'), public.qs_lvl('count')) >= 2 $$;

create or replace function public.qs_can_items_nocost() returns boolean
language sql stable security definer set search_path = '' as $$
  select greatest(public.qs_lvl('items'), public.qs_lvl('withdrawals'), public.qs_lvl('po'), public.qs_lvl('count')) >= 1 $$;

-- ---------- วัสดุแบบไม่มีต้นทุน (สำเนาที่ฐานข้อมูลดูแลเอง) ----------
-- ใช้รายชื่อช่องที่อนุญาต ช่องใหม่ในอนาคตจึงไม่หลุดออกไปเอง
create or replace function public.qs_item_public(d jsonb) returns jsonb
language sql immutable set search_path = '' as $$
  select coalesce(jsonb_object_agg(k, v), '{}'::jsonb) from jsonb_each(d) as e(k, v)
  where k in ('id','code','name','unit','category','stock','stockWh','stockAsOf','min','buyQty',
              'ropMode','ropMan','ropLt','ropSl','ropPack','ropUse','eoqMan','imgs','photos','modAt','modBy') $$;

create table if not exists public.items_nocost (
  id text primary key, data jsonb not null, updated_at timestamptz not null default now());
alter table public.items_nocost enable row level security;
revoke all on public.items_nocost from public, anon, authenticated;
grant select on public.items_nocost to authenticated;
drop policy if exists qs_items_nocost_select on public.items_nocost;
create policy qs_items_nocost_select on public.items_nocost for select to authenticated
  using ((select public.qs_can_items_nocost()));

create or replace function public.qs_items_mirror() returns trigger
language plpgsql security definer set search_path = '' as $$
begin
  if tg_op in ('UPDATE','DELETE') and old.col = 'items'
     and (tg_op = 'DELETE' or new.col <> 'items' or new.id <> old.id) then
    delete from public.items_nocost where id = old.id;
  end if;
  if tg_op in ('INSERT','UPDATE') and new.col = 'items' then
    insert into public.items_nocost as t (id, data) values (new.id, public.qs_item_public(new.data))
    on conflict (id) do update set data = excluded.data, updated_at = now() where t.data is distinct from excluded.data;
  end if;
  return null;
end $$;
drop trigger if exists qs_items_mirror on public.records;
create trigger qs_items_mirror after insert or update or delete on public.records
  for each row execute function public.qs_items_mirror();

insert into public.items_nocost as t (id, data)
  select id, public.qs_item_public(data) from public.records where col = 'items'
  on conflict (id) do update set data = excluded.data, updated_at = now() where t.data is distinct from excluded.data;
delete from public.items_nocost n where not exists (select 1 from public.records r where r.col = 'items' and r.id = n.id);

-- ---------- บันทึกสต็อกโดยไม่แตะต้นทุน ----------
create or replace function public.qs_items_save(p_rows jsonb) returns int
language plpgsql security definer set search_path = '' as $$
declare r jsonb; rid text; inc jsonb; cur jsonb; keys text[]; lg jsonb; n int := 0; full_edit boolean;
begin
  if not public.qs_can_stock() then raise exception 'ไม่มีสิทธิ์แก้สต็อก' using errcode = '42501'; end if;
  full_edit := public.qs_lvl('items') >= 2;
  keys := array['stockWh','stockAsOf','modAt','modBy'];
  if full_edit then
    keys := keys || array['unit','category','min','buyQty','ropMode','ropMan','ropLt','ropSl','ropPack','ropUse','eoqMan','imgs','photos'];
  end if;
  for r in select * from jsonb_array_elements(p_rows) loop
    rid := r ->> 'id'; inc := r -> 'data';
    if coalesce(rid,'') = '' or jsonb_typeof(inc) is distinct from 'object' then raise exception 'ข้อมูลไม่ถูกต้อง'; end if;
    select data into cur from public.records where col = 'items' and id = rid for update;
    if not found then
      if not full_edit then raise exception 'ไม่มีสิทธิ์เพิ่มวัสดุ' using errcode = '42501'; end if;
      insert into public.records (col, id, data) values ('items', rid, public.qs_item_public(inc) || jsonb_build_object('id', rid));
      n := n + 1; continue;
    end if;
    -- ประวัติ: เพิ่มเฉพาะบรรทัดใหม่ ไม่ทับของเดิม (ของเดิมมีต้นทุนปนอยู่ หน้าเว็บจึงไม่ได้รับมา)
    select coalesce(jsonb_agg(x.e order by x.o), '[]'::jsonb) into lg from (
      select e, o from jsonb_array_elements(case when jsonb_typeof(inc -> 'log') = 'array' then inc -> 'log' else '[]'::jsonb end)
        with ordinality as a(e, o)
      where not exists (select 1 from jsonb_array_elements(case when jsonb_typeof(cur -> 'log') = 'array' then cur -> 'log' else '[]'::jsonb end) c
                        where c ->> 'ts' = a.e ->> 'ts')) x;
    if jsonb_array_length(lg) > 0 then
      select jsonb_agg(z.e order by z.o) into lg from (
        select e, o from jsonb_array_elements(lg || (case when jsonb_typeof(cur -> 'log') = 'array' then cur -> 'log' else '[]'::jsonb end))
          with ordinality as b(e, o) limit 100) z;
      cur := cur || jsonb_build_object('log', lg);
    end if;
    cur := (cur - keys) || coalesce((select jsonb_object_agg(k, v) from jsonb_each(inc) as e(k, v) where k = any(keys)), '{}'::jsonb);
    if inc ? 'stock' then cur := cur || jsonb_build_object('stock', inc -> 'stock'); end if;
    if full_edit and coalesce(inc ->> 'name','') <> '' then
      cur := cur || jsonb_build_object('name', inc -> 'name', 'code', coalesce(inc -> 'code', to_jsonb(''::text)));
    end if;
    update public.records set data = cur where col = 'items' and id = rid;
    n := n + 1;
  end loop;
  return n;
end $$;

-- ---------- ตั้งค่าแบบไม่มี % กำไร ----------
create or replace function public.qs_settings_public() returns jsonb
language sql stable security definer set search_path = '' as $$
  select data - 'marginDefault' - 'priceMode' from public.records
  where col = 'settings' and id = 'main'
    and exists (select 1 from public.profiles where id = auth.uid() and not disabled) $$;

-- ---------- ที่เก็บต้นทุนของใบเบิก / JA / Service Report ----------
create table if not exists public.doc_costs (
  col text not null, id text not null, costs jsonb not null, updated_at timestamptz not null default now(), primary key (col, id));
alter table public.doc_costs enable row level security;
revoke all on public.doc_costs from public, anon, authenticated;
grant select on public.doc_costs to authenticated;
drop policy if exists qs_doc_costs_select on public.doc_costs;
create policy qs_doc_costs_select on public.doc_costs for select to authenticated using ((select public.qs_can_cost()));

-- ---------- ใครเรียก function ได้ ----------
revoke execute on function public.qs_lvl(text), public.qs_can_cost(), public.qs_can_costdoc(), public.qs_can_item_write(),
  public.qs_can_stock(), public.qs_can_items_nocost(), public.qs_item_public(jsonb), public.qs_items_mirror(),
  public.qs_items_save(jsonb), public.qs_settings_public() from public, anon;
grant execute on function public.qs_lvl(text), public.qs_can_cost(), public.qs_can_costdoc(), public.qs_can_item_write(),
  public.qs_can_stock(), public.qs_can_items_nocost(), public.qs_items_save(jsonb), public.qs_settings_public() to authenticated;

do $$ begin
  alter publication supabase_realtime add table public.items_nocost;
exception when duplicate_object then null; when undefined_object then null; end $$;

commit;

-- ผลที่ควรเห็น: สองช่องแรกเท่ากัน และช่องที่สามเป็น 0
select (select count(*) from public.records where col = 'items') as วัสดุจริง,
       (select count(*) from public.items_nocost)                as วัสดุแบบไม่มีต้นทุน,
       (select count(*) from public.items_nocost where data ?| array['cost','suppliers','hist','ropCost','costDate','log']) as แถวที่ยังมีต้นทุน;
