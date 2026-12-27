-- =====================================================================
--  QuoteSystem ขั้น 2: เปิดใช้ด่านต้นทุน
--
--  รันหลังจาก (1) รันไฟล์ 1 แล้ว  (2) อัปเว็บรุ่นใหม่แล้ว และทุกคนรีเฟรชหน้าแล้ว
--  ถ้ารันก่อนอัปเว็บ คนที่ไม่มีสิทธิ์ต้นทุนจะไม่เห็นรายการวัสดุ
--
--  ใช้ policy แบบ RESTRICTIVE: เป็นด่านเพิ่มทับของเดิม ไม่เปิดสิทธิ์ใหม่ให้ใคร
--  ย้ายต้นทุนในใบเบิก / JA / Service Report เดิมไปไว้ใน doc_costs (ไม่ได้ทิ้ง)
--  ถ้ามีข้อผิดพลาดกลางทาง ทั้งไฟล์จะไม่มีผล  ถอนได้ด้วย "9 ถอนทั้งหมด.sql"
-- =====================================================================
begin;

do $$ begin
  if to_regprocedure('public.qs_can_cost()') is null or to_regclass('public.doc_costs') is null then
    raise exception 'ยังไม่ได้รันไฟล์ 1';
  end if;
end $$;

-- ---------- ด่านอ่าน ----------
drop policy if exists qs_guard_select on public.records;
create policy qs_guard_select on public.records as restrictive for select to authenticated using (
  case
    when col = 'items' then (select public.qs_can_cost())
    when col in ('estimates','jobs','boms','po') then (select public.qs_can_costdoc())
    when col = 'settings' and id = 'main' then (select public.qs_can_cost()) or (select public.qs_lvl('settings')) >= 1
    else true end);

-- ---------- ด่านเขียน ----------
drop policy if exists qs_guard_insert on public.records;
create policy qs_guard_insert on public.records as restrictive for insert to authenticated with check (
  case when col = 'items' then (select public.qs_can_item_write()) else true end);
drop policy if exists qs_guard_update on public.records;
create policy qs_guard_update on public.records as restrictive for update to authenticated
  using (case when col = 'items' then (select public.qs_can_item_write())
              when col = 'moves' then (select public.qs_lvl('items')) >= 2 else true end)
  with check (case when col = 'items' then (select public.qs_can_item_write())
              when col = 'moves' then (select public.qs_lvl('items')) >= 2 else true end);
drop policy if exists qs_guard_delete on public.records;
create policy qs_guard_delete on public.records as restrictive for delete to authenticated using (
  case when col = 'items' then (select public.qs_can_item_write()) and (select public.qs_lvl('items')) >= 2
       when col = 'moves' then (select public.qs_lvl('items')) >= 2 else true end);

-- ---------- ต้นทุนในใบเบิก / JA / Service Report ----------
-- ทุกครั้งที่บันทึก: ถอดต้นทุนออกจากเอกสาร แล้วเก็บใน doc_costs เรียงตามบรรทัด
-- ค่าที่ใช้: ของเดิมในใบ > ค่าที่คนมีสิทธิ์ต้นทุนส่งมา > ต้นทุนวัสดุปัจจุบัน
create or replace function public.qs_num(v jsonb) returns numeric
language plpgsql immutable set search_path = '' as $$
begin
  if v is null or jsonb_typeof(v) not in ('number','string') then return null; end if;
  return nullif(replace(v #>> '{}', ',', ''), '')::numeric;
exception when others then return null; end $$;

create or replace function public.qs_line_key(l jsonb) returns text
language sql immutable set search_path = '' as $$
  select coalesce(nullif(l ->> 'itemId',''), 'x:' || coalesce(l ->> 'code','') || '|' || coalesce(l ->> 'name','')) $$;

create or replace function public.qs_split_costs() returns trigger
language plpgsql security definer set search_path = '' as $$
declare fld text; ls jsonb; oldc jsonb; outc jsonb := '[]'::jsonb; outl jsonb := '[]'::jsonb; l jsonb; c numeric; trust boolean;
begin
  if new.col not in ('withdrawals','ja','svc') then return new; end if;
  fld := case when new.col = 'svc' then 'parts' else 'lines' end;
  ls := new.data -> fld;
  if ls is null or jsonb_typeof(ls) <> 'array' then
    delete from public.doc_costs where col = new.col and id = new.id; return new;
  end if;
  trust := auth.uid() is null or public.qs_can_cost();   -- งานฝั่งเซิร์ฟเวอร์ หรือคนที่เห็นต้นทุนได้
  select costs into oldc from public.doc_costs where col = new.col and id = new.id;
  for l in select e from jsonb_array_elements(ls) with ordinality as a(e, o) order by o loop
    if jsonb_typeof(l) <> 'object' then outl := outl || jsonb_build_array(l); outc := outc || 'null'::jsonb; continue; end if;
    select public.qs_num(x -> 'c') into c from jsonb_array_elements(coalesce(oldc,'[]'::jsonb)) x
      where jsonb_typeof(x) = 'object' and x ->> 'k' = public.qs_line_key(l) and public.qs_num(x -> 'c') > 0 limit 1;
    if c is null and trust then c := nullif(public.qs_num(l -> 'cost'), 0); end if;
    if c is null and coalesce(l ->> 'itemId','') <> '' then
      select nullif(public.qs_num(data -> 'cost'), 0) into c from public.records where col = 'items' and id = l ->> 'itemId';
    end if;
    outc := outc || jsonb_build_array(jsonb_build_object('k', public.qs_line_key(l), 'c', coalesce(c, 0)));
    outl := outl || jsonb_build_array(l - 'cost');
  end loop;
  insert into public.doc_costs as d (col, id, costs) values (new.col, new.id, outc)
    on conflict (col, id) do update set costs = excluded.costs, updated_at = now() where d.costs is distinct from excluded.costs;
  new.data := jsonb_set(new.data, array[fld], outl);
  return new;
end $$;
revoke execute on function public.qs_split_costs(), public.qs_num(jsonb), public.qs_line_key(jsonb) from public, anon, authenticated;

create or replace function public.qs_doc_costs_del() returns trigger
language plpgsql security definer set search_path = '' as $$
begin delete from public.doc_costs where col = old.col and id = old.id; return null; end $$;
revoke execute on function public.qs_doc_costs_del() from public, anon, authenticated;

-- ---------- ย้ายต้นทุนของเอกสารเดิม ----------
-- ปิด trigger เดิมชั่วคราว เพื่อไม่ให้ "ผู้แก้ล่าสุด" และ audit เปลี่ยน แล้วเปิดคืนตามสถานะเดิมทุกตัว
do $$
declare t record; saved jsonb := '[]'::jsonb;
begin
  for t in select tgname, tgenabled from pg_catalog.pg_trigger where tgrelid = 'public.records'::regclass and not tgisinternal and tgenabled <> 'D' loop
    saved := saved || jsonb_build_array(jsonb_build_object('n', t.tgname, 'e', t.tgenabled));
    execute format('alter table public.records disable trigger %I', t.tgname);
  end loop;
  drop trigger if exists a_qs_split_costs on public.records;
  create trigger a_qs_split_costs before insert or update on public.records
    for each row execute function public.qs_split_costs();
  update public.records set data = data where col in ('withdrawals','ja','svc');
  for t in select x ->> 'n' as n, x ->> 'e' as e from jsonb_array_elements(saved) x where x ->> 'n' <> 'a_qs_split_costs' loop
    execute format('alter table public.records enable %s trigger %I',
                   case t.e when 'A' then 'always' when 'R' then 'replica' else '' end, t.n);
  end loop;
end $$;
drop trigger if exists qs_doc_costs_del on public.records;
create trigger qs_doc_costs_del after delete on public.records
  for each row when (old.col in ('withdrawals','ja','svc')) execute function public.qs_doc_costs_del();

-- มี admin แล้ว จึงปิดปุ่ม "คนแรกได้เป็น admin"
do $$ begin
  if to_regprocedure('public.claim_admin(text,text,text)') is not null
     and exists (select 1 from public.profiles where role = 'admin') then
    revoke execute on function public.claim_admin(text,text,text) from public, anon, authenticated;
  end if;
end $$;

commit;

-- ผลที่ควรเห็น: ด่าน = 4 และสองช่องหลังเป็น 0
select (select count(*) from pg_catalog.pg_policy where polrelid = 'public.records'::regclass and polname like 'qs_guard_%') as ด่าน,
       (select count(*) from public.records where col in ('withdrawals','ja')
          and jsonb_path_exists(data, '$.lines[*].cost')) as ใบที่ยังมีต้นทุน,
       (select count(*) from public.records where col = 'svc' and jsonb_path_exists(data, '$.parts[*].cost')) as service_ที่ยังมีต้นทุน;
