-- =====================================================================
--  QuoteSystem: ถอนด่านทั้งหมด กลับไปใช้สิทธิ์เดิม
--  ใส่ต้นทุนคืนในใบเบิก / JA / Service Report แล้วลบของที่ไฟล์ 1-2 เพิ่มไว้
--  เว็บรุ่นใหม่ใช้ต่อได้ ให้ทุกคนรีเฟรชหน้าหลังรัน
-- =====================================================================
begin;
drop trigger if exists a_qs_split_costs on public.records;
drop trigger if exists b_qs_stamp_owner on public.records;
drop trigger if exists qs_doc_costs_del on public.records;
drop trigger if exists qs_items_mirror  on public.records;

do $$
declare t record; saved jsonb := '[]'::jsonb;
begin
  if to_regclass('public.doc_costs') is null then return; end if;
  for t in select tgname, tgenabled from pg_catalog.pg_trigger where tgrelid = 'public.records'::regclass and not tgisinternal and tgenabled <> 'D' loop
    saved := saved || jsonb_build_array(jsonb_build_object('n', t.tgname, 'e', t.tgenabled));
    execute format('alter table public.records disable trigger %I', t.tgname);
  end loop;
  update public.records r set data = jsonb_set(r.data, array[f.fld], f.ls)
  from (select r2.col, r2.id, x.fld,
               jsonb_agg(case when jsonb_typeof(a.e) = 'object' and d.costs -> (a.o - 1)::int ? 'c'
                              then a.e || jsonb_build_object('cost', d.costs -> (a.o - 1)::int -> 'c') else a.e end order by a.o) as ls
        from public.records r2
        join public.doc_costs d on d.col = r2.col and d.id = r2.id
        cross join lateral (select case when r2.col = 'svc' then 'parts' else 'lines' end as fld) x
        cross join lateral jsonb_array_elements(r2.data -> x.fld) with ordinality as a(e, o)
        group by 1, 2, 3) f
  where r.col = f.col and r.id = f.id;
  for t in select x ->> 'n' as n, x ->> 'e' as e from jsonb_array_elements(saved) x loop
    execute format('alter table public.records enable %s trigger %I',
                   case t.e when 'A' then 'always' when 'R' then 'replica' else '' end, t.n);
  end loop;
end $$;

drop policy if exists qs_guard_select on public.records;
drop policy if exists qs_guard_insert on public.records;
drop policy if exists qs_guard_update on public.records;
drop policy if exists qs_guard_delete on public.records;
drop policy if exists qs_owner_select on public.records;
drop policy if exists qs_owner_update on public.records;
drop policy if exists qs_owner_delete on public.records;
drop table if exists public.items_nocost;
drop table if exists public.doc_costs;
drop function if exists public.qs_items_save(jsonb), public.qs_settings_public(), public.qs_items_mirror(), public.qs_item_public(jsonb),
  public.qs_split_costs(), public.qs_doc_costs_del(), public.qs_line_key(jsonb), public.qs_num(jsonb), public.qs_stamp_owner(), public.qs_see_all(),
  public.qs_can_items_nocost(), public.qs_can_stock(), public.qs_can_item_write(), public.qs_can_costdoc(), public.qs_can_cost(), public.qs_lvl(text);
do $$ begin
  if to_regprocedure('public.claim_admin(text,text,text)') is not null then
    grant execute on function public.claim_admin(text,text,text) to authenticated;
  end if;
end $$;
commit;
select 'ถอนแล้ว' as ผล;
