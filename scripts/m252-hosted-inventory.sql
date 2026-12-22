with app as (
  select c.oid, n.nspname, c.relname, c.relkind, c.relrowsecurity, c.relforcerowsecurity
  from pg_class c join pg_namespace n on c.relnamespace=n.oid
  where n.nspname in ('public','private') and c.relkind in ('r','p','v','m','S')
    and not exists (select 1 from pg_depend d where d.classid='pg_class'::regclass and d.objid=c.oid and d.deptype='e')
), routines as (
  select p.oid, n.nspname, p.proname, p.prosecdef
  from pg_proc p join pg_namespace n on n.oid=p.pronamespace
  where n.nspname in ('public','private') and p.prokind in ('f','p')
    and not exists (select 1 from pg_depend d where d.classid='pg_proc'::regclass and d.objid=p.oid and d.deptype='e')
), actors as (
  select rolname from pg_roles where rolname in ('anon','authenticated','service_role','supabase_auth_admin')
), inventory(kind, item) as (
  select 'relations', jsonb_build_array(nspname,relname,relkind,relrowsecurity,relforcerowsecurity,
    case when relkind in ('v','m') then pg_get_viewdef(oid,false) end) from app
  union all
  select 'columns',jsonb_build_array(c.nspname,c.relname,a.attname,format_type(a.atttypid,a.atttypmod),
    a.attnotnull,a.attidentity,a.attgenerated,pg_get_expr(d.adbin,d.adrelid))
  from app c join pg_attribute a on a.attrelid=c.oid
    left join pg_attrdef d on d.adrelid=c.oid and d.adnum=a.attnum
  where a.attnum>0 and not a.attisdropped
  union all
  select 'constraints',jsonb_build_array(c.nspname,c.relname,k.conname,k.convalidated,pg_get_constraintdef(k.oid))
  from app c join pg_constraint k on k.conrelid=c.oid
  union all
  select 'indexes',jsonb_build_array(c.nspname,c.relname,x.indisvalid,x.indisready,pg_get_indexdef(x.indexrelid))
  from app c join pg_index x on x.indrelid=c.oid
  union all
  select 'routines',jsonb_build_array(nspname,proname,prosecdef,pg_get_functiondef(oid)) from routines
  union all
  select 'execute',jsonb_build_array(r.nspname,r.proname,pg_get_function_identity_arguments(r.oid),a.rolname,
    has_function_privilege(a.rolname,r.oid,'EXECUTE')) from routines r cross join actors a
  union all
  select 'table_privileges', jsonb_build_array(c.nspname,c.relname,a.rolname,priv,
    has_table_privilege(a.rolname,c.oid,priv)) from app c cross join actors a
    cross join unnest(array['SELECT','UPDATE','INSERT','DELETE','REFERENCES','TRIGGER','TRUNCATE']) priv
  where c.relkind in ('r','p','v','m')
  union all
  select 'triggers',jsonb_build_array(t.tgname,t.tgenabled,pg_get_triggerdef(t.oid))
  from pg_trigger t where not t.tgisinternal and
    (t.tgrelid in (select oid from app) or t.tgfoid in (select oid from routines))
  union all
  select 'policies:'||schemaname,jsonb_build_array(tablename,policyname,cmd,roles,permissive,qual,with_check)
  from pg_policies where schemaname in ('public','private','realtime','storage')
  union all
  select 'publication',jsonb_build_array(schemaname,tablename,attnames,rowfilter)
  from pg_publication_tables where pubname='supabase_realtime' and schemaname='public'
  union all
  select 'buckets',jsonb_build_array(id,public,file_size_limit,allowed_mime_types) from storage.buckets
)
select kind, count(*) as n,
  encode(sha256(convert_to(string_agg(encode(sha256(convert_to(item::text,'UTF8')),'hex'),
    ',' order by item::text collate "C"),'UTF8')),'hex') as fingerprint
from inventory group by kind order by kind collate "C";
