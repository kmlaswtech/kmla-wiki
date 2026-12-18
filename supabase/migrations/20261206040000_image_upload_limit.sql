SET local check_function_bodies = off;

DROP POLICY "wiki_images_insert" ON "storage"."objects";

DROP INDEX "private"."image_uploaders_member_idx";

CREATE OR REPLACE FUNCTION private.body_template_ids (
  p_body jsonb
)
  RETURNS SETOF bigint
  LANGUAGE sql
  STABLE
  SET search_path TO ''
  AS $function$
  with recursive templates as (
    select page.id, 1 as depth
    from private.extract_refs(p_body) as ref
    join public.pages as page on page.title_key = lower(ref.target)
    where ref.kind = 'template'
    union
    select page.id, templates.depth + 1
    from templates
    join public.page_refs as ref on ref.from_page_id = templates.id and ref.kind = 'template'
    join public.pages as page on page.title_key = ref.target_key
    where templates.depth < 3
  )
  select distinct templates.id from templates;
$function$;

CREATE OR REPLACE FUNCTION private.can_upload_image()
  RETURNS boolean
  LANGUAGE sql
  STABLE
  SECURITY DEFINER
  SET search_path TO ''
  AS $function$
  select private.is_admin() or (
    select count(*) from storage.objects as object
    where object.bucket_id = 'wiki-images'
      and object.owner_id = (select auth.uid())::text
      and object.created_at > now() - interval '1 day'
  ) < 50;
$function$;

CREATE OR REPLACE FUNCTION public.register_image (
  p_image_id uuid,
  p_width    integer,
  p_height   integer
)
  RETURNS void
  LANGUAGE plpgsql
  SECURITY DEFINER
  SET search_path TO ''
  AS $function$
declare
  v_member_id bigint := private.require_editor();
  v_object record;
begin
  -- 내가 올린 객체만 등록할 수 있다.
  select object.name, (object.metadata ->> 'size')::integer as bytes
  into v_object
  from storage.objects as object
  where object.bucket_id = 'wiki-images'
    and object.name like '%/' || p_image_id::text || '.webp'
    and object.owner_id = (select auth.uid())::text;

  if v_object.name is null then
    raise exception 'uploaded object not found' using errcode = 'WK006';
  end if;

  -- 하루 상한은 올리기 정책(`private.can_upload_image`)이 건다. 등록하지 않고 올리기만 해도
  -- 용량을 쓰므로 여기서 세면 늦다.
  insert into public.images (id, storage_path, width, height, bytes)
  values (p_image_id, v_object.name, p_width, p_height, coalesce(v_object.bytes, 0))
  on conflict (id) do nothing;

  insert into private.image_uploaders (image_id, member_id)
  values (p_image_id, v_member_id)
  on conflict (image_id) do nothing;
end;
$function$;

CREATE OR REPLACE FUNCTION public.resolve_body (
  p_body jsonb
)
  RETURNS jsonb
  LANGUAGE sql
  STABLE
  SET search_path TO ''
  AS $function$
  with body_refs as (
    select ref.kind, lower(ref.target) as target_key
    from private.extract_refs(p_body) as ref
  ),
  template_ids as (
    select page.id, page.title, page.title_key, page.current_revision_id
    from private.body_template_ids(p_body) as template (id)
    join public.pages as page on page.id = template.id
  ),
  all_refs as (
    select body_refs.kind, body_refs.target_key from body_refs
    union
    select ref.kind, ref.target_key
    from template_ids
    join public.page_refs as ref on ref.from_page_id = template_ids.id
  )
  select jsonb_build_object(
    'templates', coalesce((
      select jsonb_agg(jsonb_build_object('title', template_ids.title, 'body', revision.body))
      from template_ids
      join public.revisions as revision on revision.id = template_ids.current_revision_id
    ), '[]'::jsonb),
    'existing', coalesce((
      select jsonb_agg(distinct page.title_key)
      from all_refs
      join public.pages as page on page.title_key = all_refs.target_key
      where all_refs.kind in ('link', 'category')
    ), '[]'::jsonb)
  );
$function$;

CREATE OR REPLACE FUNCTION public.resolve_images (
  p_body jsonb
)
  RETURNS jsonb
  LANGUAGE sql
  STABLE
  SET search_path TO ''
  AS $function$
  select coalesce(jsonb_agg(jsonb_build_object(
    'id', image.id, 'path', image.storage_path, 'width', image.width, 'height', image.height
  )), '[]'::jsonb)
  from public.images as image
  where image.deleted_at is null
    -- uuid로 비교해 기본 키 인덱스를 쓴다. 이미지 참조는 `extract_refs`가 uuid 꼴만 낸다.
    and image.id in (
      select ref.target::uuid from private.extract_refs(p_body) as ref where ref.kind = 'image'
      -- 끼워 넣은 틀 안의 이미지도 본문과 함께 그려진다.
      union all
      select ref.target_key::uuid
      from private.body_template_ids(p_body) as template (id)
      join public.page_refs as ref on ref.from_page_id = template.id and ref.kind = 'image'
    );
$function$;

CREATE INDEX image_uploaders_member_idx ON private.image_uploaders USING btree (member_id);

CREATE POLICY "wiki_images_insert" ON "storage"."objects"
  FOR INSERT
  TO "authenticated"
  WITH
    CHECK
    (((bucket_id = 'wiki-images'::text) AND ( SELECT private.can_edit() AS can_edit) AND (name ~
    '^[0-9]{4}/[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}\.webp$'::text) AND ( SELECT private.can_upload_image() AS can_upload_image)));

REVOKE ALL ON FUNCTION "private"."body_template_ids"(jsonb) FROM PUBLIC;

GRANT EXECUTE ON FUNCTION "private"."body_template_ids"(jsonb) TO "authenticated";

REVOKE ALL ON FUNCTION "private"."can_upload_image"() FROM PUBLIC;

GRANT EXECUTE ON FUNCTION "private"."can_upload_image"() TO "authenticated";
