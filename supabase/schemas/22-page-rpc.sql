-- 선언적 스키마 정본. 이 파일을 먼저 고치고 `pnpm db:diff <이름>`으로 migration 초안을 만든 뒤 검토한다.
--
-- 문서 RPC. 읽기·저장·이동·되돌리기·검색. 테이블은 `21-pages.sql`에 있다.

SET check_function_bodies = false;

CREATE OR REPLACE FUNCTION public.get_page_view (
  p_title           text,
  p_follow_redirect boolean DEFAULT true,
  p_revision_id     bigint  DEFAULT NULL::bigint
)
  RETURNS jsonb
  LANGUAGE plpgsql
  STABLE
  SET search_path TO ''
  AS $function$
declare
  v_title text := private.normalize_title(p_title);
  v_page public.pages;
  v_target public.pages;
  v_seen bigint[];
  v_redirected_from text;
  v_revision public.revisions;
  v_body jsonb;
  v_redirect_title text;
  v_redirect jsonb;
  v_members jsonb := '[]'::jsonb;
  v_presets jsonb := '[]'::jsonb;
begin
  -- 회원 확인이 지난 사용자는 RLS 때문에 모든 문서가 "없는 문서"로 보인다. 그렇게 답하면 화면이
  -- 문서를 만들라고 안내하게 되므로, 권한 오류로 알려 로그인 화면으로 보내게 한다.
  if not private.can_read() then
    raise exception 'membership verification required' using errcode = '42501';
  end if;

  select * into v_page from public.pages as page where page.title_key = lower(v_title);

  if v_page.id is not null and p_follow_redirect and p_revision_id is null then
    v_seen := array[v_page.id];
    for hop in 1..3 loop
      -- 삭제된 넘겨주기는 따라가지 않는다(관리자에게만 보인다).
      exit when v_page.redirect_key is null or v_page.deleted_at is not null;
      -- 삭제된 문서는 없는 문서로 친다(관리자에게는 RLS가 삭제된 문서도 보여 준다).
      select * into v_target from public.pages as page
      where page.title_key = v_page.redirect_key and page.deleted_at is null;
      exit when v_target.id is null or v_target.id = any(v_seen);
      v_seen := v_seen || v_target.id;
      v_redirected_from := coalesce(v_redirected_from, v_page.title);
      v_page := v_target;
    end loop;
  end if;

  if v_page.id is null then
    return jsonb_build_object(
      'found', false,
      'title', v_title,
      'valid_title', private.is_valid_title(v_title),
      'can_edit', private.can_edit(),
      'is_admin', private.is_admin(),
      -- 없는 문서도 누가 가리키는지 보여 준다(빨간 링크를 채울 사람에게 맥락이 된다).
      'backlinks', public.page_backlinks(lower(v_title))
    );
  end if;

  select * into v_revision from public.revisions as revision
  where revision.id = coalesce(p_revision_id, v_page.current_revision_id)
    and revision.page_id = v_page.id;
  v_body := public.body(v_revision);

  -- 보여 줄 판의 넘겨주기. 예전 판을 볼 때는 그 판의 대상이다. 본문 전체를 훑는 `extract_refs`
  -- 대신 속성 하나만 읽는다(판정 기준은 같다).
  v_redirect_title := private.normalize_title(v_body -> 'attrs' ->> 'redirect');
  if private.is_valid_title(v_redirect_title) then
    select * into v_target from public.pages as page
    where page.title_key = lower(v_redirect_title) and page.deleted_at is null;
    v_redirect := jsonb_build_object(
      'target', coalesce(v_target.title, v_redirect_title),
      'state', case
        when v_target.id is null then 'missing'
        when v_target.redirect_key is not null then 'redirect'
        else 'ok'
      end,
      'next', v_target.redirect_target
    );
  end if;

  -- 분류 문서는 속한 문서를, 틀 문서는 쓰는 문서를 보여 준다. 분류에 든 문서 템플릿은 속한 문서가
  -- 아니라 `presets`에 따로 둔다(넘겨주기 템플릿은 뺀다). 틀을 쓰는 템플릿은 틀을 쓰는 문서에 그대로
  -- 든다. 접두어는 `features/presets`의 `PRESET_PREFIX`와 맞춘다.
  if v_page.namespace in ('category', 'template') then
    select
      coalesce(jsonb_agg(member.title order by member.title)
        filter (where not member_kind.is_preset), '[]'::jsonb),
      coalesce(jsonb_agg(member.title order by member.title)
        filter (where member_kind.is_preset and member.redirect_key is null), '[]'::jsonb)
    into v_members, v_presets
    from public.page_refs as ref
    join public.pages as member on member.id = ref.from_page_id
    cross join lateral (
      select v_page.namespace = 'category' and member.title_key like '위키:템플릿/%' as is_preset
    ) as member_kind
    where ref.kind = v_page.namespace
      and ref.target_key = v_page.title_key
      and member.deleted_at is null;
  end if;

  return jsonb_build_object(
    'found', true,
    'title', v_page.title,
    'redirected_from', v_redirected_from,
    'redirect', v_redirect,
    'can_edit', private.can_edit(),
    'is_admin', private.is_admin(),
    'page', jsonb_build_object(
      'id', v_page.id,
      'title', v_page.title,
      'namespace', v_page.namespace,
      'protection', v_page.protection,
      'redirect_target', v_page.redirect_target,
      'current_revision_id', v_page.current_revision_id,
      'updated_at', v_page.updated_at,
      'deleted_at', v_page.deleted_at
    ),
    'revision', case when v_revision.id is null then null else jsonb_build_object(
      'id', v_revision.id,
      'body', v_body,
      'created_at', v_revision.created_at,
      'is_current', v_revision.id = v_page.current_revision_id
    ) end,
    'resolved', public.resolve_body(coalesce(v_body, private.empty_doc())),
    'images', public.resolve_images(coalesce(v_body, private.empty_doc())),
    'backlinks', public.page_backlinks(v_page.title_key),
    -- 문서의 토론 단추에 붙이는 수(`80-discussions`).
    'open_discussions', public.count_open_discussions(v_page.id),
    -- 문서의 별표(`90-notifications`).
    'watched', public.is_page_watched(v_page.id),
    'watchers', public.count_page_watchers(v_page.id),
    'children', coalesce((
      select jsonb_agg(child.title order by child.title)
      from public.pages as child
      where child.parent_key = v_page.title_key and child.deleted_at is null
    ), '[]'::jsonb),
    'members', v_members,
    'presets', v_presets
  );
end;
$function$;

GRANT EXECUTE ON FUNCTION "public"."get_page_view"(text, boolean, bigint) TO "authenticated";

GRANT EXECUTE ON FUNCTION "public"."get_page_view"(text, boolean, bigint) TO "service_role";

REVOKE ALL ON FUNCTION "public"."get_page_view"(text, boolean, bigint) FROM "postgres";

GRANT EXECUTE ON FUNCTION "public"."get_page_view"(text, boolean, bigint) TO "postgres";

REVOKE ALL ON FUNCTION "public"."get_page_view"(text, boolean, bigint) FROM PUBLIC, "anon";

CREATE OR REPLACE FUNCTION public.move_page (
  p_title          text,
  p_new_title      text,
  p_leave_redirect boolean DEFAULT true
)
  RETURNS TABLE (
    page_id     bigint,
    revision_id bigint,
    title       text
  )
  LANGUAGE plpgsql
  SECURITY DEFINER
  SET search_path TO ''
  AS $function$
declare
  v_member_id bigint := private.require_editor();
  v_new_title text := private.normalize_title(p_new_title);
  v_page public.pages;
  v_taken public.pages;
  v_old_title text;
  v_old_key text;
  v_new_key text := private.title_key(v_new_title);
  -- 3·4에서 넘겨줄 곳. 일반 문서면 새 이름, 넘겨주기 문서면 그 대상.
  v_destination text;
  v_body jsonb;
  v_alias record;
  v_redirect_page_id bigint;
begin
  if not private.is_valid_title(v_new_title) then
    raise exception 'invalid title' using errcode = 'WK004';
  end if;

  select * into v_page from public.pages as page
  where page.title_key = private.title_key(p_title)
  for update;
  if v_page.id is null then
    raise exception 'page not found' using errcode = 'WK006';
  end if;
  perform private.check_page_writable(v_page);
  v_old_title := v_page.title;
  v_old_key := v_page.title_key;

  if v_new_title = v_old_title then
    raise exception 'nothing to save' using errcode = 'WK007';
  end if;
  if v_page.redirect_key = v_new_key then
    raise exception 'redirect to itself' using errcode = 'WK015', detail = 'self';
  end if;
  v_destination := coalesce(v_page.redirect_target, v_new_title);

  -- 1. 새 이름 자리. 대소문자나 공백만 바꾸는 이동은 같은 문서라 건너뛴다.
  if v_new_key <> v_old_key then
    select * into v_taken from public.pages as page
    where page.title_key = v_new_key
    for update;
    if v_taken.id is not null then
      if v_taken.redirect_key is distinct from v_old_key
         or not private.is_bare_redirect(v_taken.id)
         or ((v_taken.protection = 'admin' or v_taken.deleted_at is not null)
             and not private.is_admin()) then
        raise exception 'title already exists' using errcode = 'WK009';
      end if;
      -- 판·가명·참조가 함께 지워진다(on delete cascade).
      delete from public.pages where id = v_taken.id;
    end if;
  end if;

  v_body := coalesce(private.revision_body(v_page.current_revision_id), private.empty_doc());
  perform private.check_write_limits(v_member_id, v_body, '');

  -- 2. 이름 바꾸기. page id가 그대로라 판 기록과 가명이 유지된다. 하위 문서는 함께 옮기지 않는다.
  update public.pages set title = v_new_title where id = v_page.id;

  page_id := v_page.id;
  title := v_new_title;
  revision_id := private.write_revision(
    v_page.id, v_member_id, v_body,
    format('%s → %s 이동', v_old_title, v_new_title), 'move'
  );

  -- 3. 옛 이름으로 오던 넘겨주기를 넘겨줄 곳으로. 대소문자만 바꿨다면 지금도 이 문서로 온다.
  --    삭제된 넘겨주기는 두고, 복구하면 끊긴 넘겨주기 목록에서 찾아 고친다. 넘겨줄 곳 자신은
  --    (X → 이 넘겨주기 → X 고리) 자기 자신을 가리키게 되므로 건드리지 않는다.
  if v_new_key <> v_old_key then
    for v_alias in
      select alias.id, private.revision_body(alias.current_revision_id) as body
      from public.pages as alias
      where alias.redirect_key = v_old_key
        and alias.deleted_at is null
        and alias.id <> v_page.id
        and alias.title_key <> private.title_key(v_destination)
      order by alias.id
      for update of alias
    loop
      perform private.write_revision(
        v_alias.id, v_member_id,
        jsonb_set(v_alias.body, '{attrs,redirect}', to_jsonb(v_destination)),
        format('%s 이동에 따라 대상을 %s(으)로 바꿈', v_old_title, v_destination), 'edit'
      );
    end loop;
  end if;

  -- 4. 옛 이름에 넘겨주기 남기기.
  if p_leave_redirect and v_new_key <> v_old_key then
    insert into public.pages (title) values (v_old_title) returning id into v_redirect_page_id;
    perform private.write_revision(
      v_redirect_page_id, v_member_id,
      private.redirect_doc(v_destination),
      format('%s 이동으로 생긴 넘겨주기', v_new_title), 'edit'
    );
  end if;

  return next;
end;
$function$;

GRANT EXECUTE ON FUNCTION "public"."move_page"(text, text, boolean) TO "authenticated";

GRANT EXECUTE ON FUNCTION "public"."move_page"(text, text, boolean) TO "service_role";

REVOKE ALL ON FUNCTION "public"."move_page"(text, text, boolean) FROM "postgres";

GRANT EXECUTE ON FUNCTION "public"."move_page"(text, text, boolean) TO "postgres";

REVOKE ALL ON FUNCTION "public"."move_page"(text, text, boolean) FROM PUBLIC, "anon";

CREATE OR REPLACE FUNCTION public.my_pseudonym (
  p_page_id bigint
)
  RETURNS text
  LANGUAGE sql
  STABLE
  SECURITY DEFINER
  SET search_path TO ''
  AS $function$
  select assigned.pseudonym
  from private.page_pseudonyms as assigned
  where assigned.page_id = p_page_id
    and assigned.member_id = private.current_member_id();
$function$;

GRANT EXECUTE ON FUNCTION "public"."my_pseudonym"(bigint) TO "authenticated";

GRANT EXECUTE ON FUNCTION "public"."my_pseudonym"(bigint) TO "service_role";

REVOKE ALL ON FUNCTION "public"."my_pseudonym"(bigint) FROM "postgres";

GRANT EXECUTE ON FUNCTION "public"."my_pseudonym"(bigint) TO "postgres";

REVOKE ALL ON FUNCTION "public"."my_pseudonym"(bigint) FROM PUBLIC, "anon";

CREATE OR REPLACE FUNCTION public.page_backlinks (
  p_title_key text
)
  RETURNS jsonb
  LANGUAGE sql
  STABLE
  SET search_path TO ''
  AS $function$
  select coalesce(jsonb_agg(
    jsonb_build_object('title', linking.title, 'is_redirect', linking.is_redirect)
    order by linking.is_redirect desc, linking.title
  ), '[]'::jsonb)
  from (
    select page.title, page.redirect_key is not distinct from p_title_key as is_redirect
    from public.pages as page
    where page.deleted_at is null
      and page.title_key <> p_title_key
      and (
        page.redirect_key = p_title_key
        or exists (
          select 1 from public.page_refs as ref
          where ref.from_page_id = page.id and ref.kind = 'link' and ref.target_key = p_title_key
        )
      )
    order by page.title
    limit 200
  ) as linking;
$function$;

GRANT EXECUTE ON FUNCTION "public"."page_backlinks"(text) TO "authenticated";

GRANT EXECUTE ON FUNCTION "public"."page_backlinks"(text) TO "service_role";

REVOKE ALL ON FUNCTION "public"."page_backlinks"(text) FROM "postgres";

GRANT EXECUTE ON FUNCTION "public"."page_backlinks"(text) TO "postgres";

REVOKE ALL ON FUNCTION "public"."page_backlinks"(text) FROM PUBLIC, "anon";

-- 아무 문서로. 넘겨주기·틀·분류·운영 문서는 뺀다.
CREATE OR REPLACE FUNCTION public.random_page()
  RETURNS text
  LANGUAGE sql
  SET search_path TO ''
  AS $function$
  select page.title
  from public.pages as page
  where page.namespace = 'main' and page.redirect_key is null and page.deleted_at is null
  order by random()
  limit 1;
$function$;

GRANT EXECUTE ON FUNCTION "public"."random_page"() TO "authenticated";

GRANT EXECUTE ON FUNCTION "public"."random_page"() TO "service_role";

REVOKE ALL ON FUNCTION "public"."random_page"() FROM "postgres";

GRANT EXECUTE ON FUNCTION "public"."random_page"() TO "postgres";

REVOKE ALL ON FUNCTION "public"."random_page"() FROM PUBLIC, "anon";

-- 본문이 끼워 넣는 틀 문서(틀 안의 틀은 3단계까지). 틀 본문(`resolve_body`)과 틀 안의
-- 이미지(`resolve_images`)가 같은 틀 목록을 쓰게 한 곳에 둔다.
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

GRANT EXECUTE ON FUNCTION "private"."body_template_ids"(jsonb) TO "authenticated";

REVOKE ALL ON FUNCTION "private"."body_template_ids"(jsonb) FROM PUBLIC;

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
      select jsonb_agg(jsonb_build_object('title', template_ids.title, 'body', public.body(revision)))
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

GRANT EXECUTE ON FUNCTION "public"."resolve_body"(jsonb) TO "authenticated";

GRANT EXECUTE ON FUNCTION "public"."resolve_body"(jsonb) TO "service_role";

REVOKE ALL ON FUNCTION "public"."resolve_body"(jsonb) FROM "postgres";

GRANT EXECUTE ON FUNCTION "public"."resolve_body"(jsonb) TO "postgres";

REVOKE ALL ON FUNCTION "public"."resolve_body"(jsonb) FROM PUBLIC, "anon";

CREATE OR REPLACE FUNCTION public.revert_page (
  p_revision_id bigint,
  p_summary     text   DEFAULT ''::text
)
  RETURNS TABLE (
    page_id     bigint,
    revision_id bigint,
    title       text
  )
  LANGUAGE plpgsql
  SECURITY DEFINER
  SET search_path TO ''
  AS $function$
declare
  v_member_id bigint := private.require_editor();
  v_target public.revisions;
  v_page public.pages;
  v_current_body jsonb;
  v_body jsonb;
  v_summary text;
begin
  select * into v_target from public.revisions as revision where revision.id = p_revision_id;
  -- 숨긴 판은 관리자만 되살릴 수 있다. 없는 판과 같은 오류로 답해 존재를 알리지 않는다.
  if v_target.id is null or (v_target.hidden_at is not null and not private.is_admin()) then
    raise exception 'revision not found' using errcode = 'WK006';
  end if;

  select * into v_page from public.pages as page where page.id = v_target.page_id for update;
  perform private.check_page_writable(v_page);
  -- 옛 넘겨주기 판이면 지금의 최종 문서로 바꿔 되살린다(`save_revision`과 같다). 본문 규칙
  -- (`check_redirect_body`)은 보지 않는다. 규칙 이전에 저장된 판도 되돌릴 수 있게 한다.
  v_body := private.settle_redirect_body(v_page.title, private.revision_body(v_target.id));

  v_current_body := private.revision_body(v_page.current_revision_id);
  if v_current_body = v_body then
    raise exception 'nothing to save' using errcode = 'WK007';
  end if;

  v_summary := format('r%s 판으로 되돌림', p_revision_id)
    || case when btrim(coalesce(p_summary, '')) <> '' then ': ' || btrim(p_summary) else '' end;
  perform private.check_write_limits(v_member_id, v_body, v_summary);

  page_id := v_page.id;
  title := v_page.title;
  revision_id := private.write_revision(v_page.id, v_member_id, v_body, v_summary, 'revert');
  return next;
end;
$function$;

GRANT EXECUTE ON FUNCTION "public"."revert_page"(bigint, text) TO "authenticated";

GRANT EXECUTE ON FUNCTION "public"."revert_page"(bigint, text) TO "service_role";

REVOKE ALL ON FUNCTION "public"."revert_page"(bigint, text) FROM "postgres";

GRANT EXECUTE ON FUNCTION "public"."revert_page"(bigint, text) TO "postgres";

REVOKE ALL ON FUNCTION "public"."revert_page"(bigint, text) FROM PUBLIC, "anon";

CREATE OR REPLACE FUNCTION public.save_revision (
  p_title            text,
  p_base_revision_id bigint,
  p_body             jsonb,
  p_summary          text   DEFAULT ''::text
)
  RETURNS TABLE (
    page_id     bigint,
    revision_id bigint,
    title       text
  )
  LANGUAGE plpgsql
  SECURITY DEFINER
  SET search_path TO ''
  AS $function$
declare
  v_member_id bigint := private.require_editor();
  v_title text := private.normalize_title(p_title);
  v_page public.pages;
  v_body jsonb := p_body;
  v_current_body jsonb;
begin
  if not private.is_valid_title(v_title) then
    raise exception 'invalid title' using errcode = 'WK004';
  end if;
  perform private.check_body(v_body);
  perform private.check_redirect_body(v_title, v_body);
  -- 넘겨주기 대상이 넘겨주기 문서이면 최종 문서로 바꿔 저장한다. 저장하는 이 넘겨주기가 넘겨주기
  -- 문서를 가리키지 않게 한다.
  v_body := private.settle_redirect_body(v_title, v_body);
  perform private.check_write_limits(v_member_id, v_body, p_summary);

  select * into v_page from public.pages as page
  where page.title_key = lower(v_title)
  for update;

  if v_page.id is null then
    if p_base_revision_id is not null then
      raise exception 'page not found' using errcode = 'WK006';
    end if;
    if private.doc_is_empty(v_body) then
      raise exception 'nothing to save' using errcode = 'WK007';
    end if;
    begin
      insert into public.pages (title) values (v_title) returning * into v_page;
    exception when unique_violation then
      -- 같은 제목을 다른 사람이 방금 만들었다.
      raise exception 'edit conflict' using errcode = 'WK001';
    end;
  elsif v_page.deleted_at is not null
        and private.is_removed_redirect(v_page)
        and (p_base_revision_id is null or p_base_revision_id = v_page.current_revision_id) then
    -- 지운 넘겨주기의 자리에 새로 쓴다. 문서 행을 다시 써서 판 기록이 이어진다. 회원에게는 없는
    -- 문서라 기준 판이 없고, 삭제된 문서를 보는 관리자는 삭제 판을 기준으로 보낸다.
    if private.doc_is_empty(v_body) then
      raise exception 'nothing to save' using errcode = 'WK007';
    end if;
    update public.pages set deleted_at = null, title = v_title where id = v_page.id
    returning * into v_page;
  else
    perform private.check_page_writable(v_page);
    if v_page.current_revision_id is distinct from p_base_revision_id then
      raise exception 'edit conflict' using errcode = 'WK001';
    end if;
    v_current_body := private.revision_body(v_page.current_revision_id);
    if v_current_body = v_body then
      raise exception 'nothing to save' using errcode = 'WK007';
    end if;
  end if;

  page_id := v_page.id;
  title := v_page.title;
  revision_id := private.write_revision(v_page.id, v_member_id, v_body, p_summary, 'edit');
  return next;
end;
$function$;

GRANT EXECUTE ON FUNCTION "public"."save_revision"(text, bigint, jsonb, text) TO "authenticated";

GRANT EXECUTE ON FUNCTION "public"."save_revision"(text, bigint, jsonb, text) TO "service_role";

REVOKE ALL ON FUNCTION "public"."save_revision"(text, bigint, jsonb, text) FROM "postgres";

GRANT EXECUTE ON FUNCTION "public"."save_revision"(text, bigint, jsonb, text) TO "postgres";

REVOKE ALL ON FUNCTION "public"."save_revision"(text, bigint, jsonb, text) FROM PUBLIC, "anon";

CREATE OR REPLACE FUNCTION public.search_pages (
  p_query text,
  p_limit integer DEFAULT 30
)
  RETURNS TABLE (
    title            text,
    matched_redirect text,
    snippet          text,
    rank             smallint
  )
  LANGUAGE sql
  STABLE
  SET search_path TO ''
  AS $function$
  with query as (
    select lower(btrim(regexp_replace(coalesce(p_query, ''), '[[:space:]]+', ' ', 'g'))) as needle
  ),
  texts as (
    select page.id, current_text.body_text as body
    from public.pages as page
    join public.page_texts as current_text on current_text.page_id = page.id
    where page.deleted_at is null and page.redirect_key is null
  ),
  hits as (
    -- 제목
    select page.id, page.title, null::text as matched_redirect,
      case
        when page.title_key = query.needle then 0
        when page.title_key like query.needle || '%' then 1
        else 2
      end as rank
    from public.pages as page, query
    where page.deleted_at is null and page.redirect_key is null
      and strpos(page.title_key, query.needle) > 0
    union all
    -- 넘겨주기 이름
    select target.id, target.title, page.title, 3
    from public.pages as page
    join public.pages as target on target.title_key = page.redirect_key, query
    where page.deleted_at is null and target.deleted_at is null
      and strpos(page.title_key, query.needle) > 0
    union all
    -- 본문
    select page.id, page.title, null, 4
    from texts
    join public.pages as page on page.id = texts.id, query
    where strpos(lower(texts.body), query.needle) > 0
  ),
  best as (
    select distinct on (hits.id) hits.id, hits.title, hits.matched_redirect, hits.rank
    from hits
    order by hits.id, hits.rank
  )
  select
    best.title,
    best.matched_redirect,
    -- 본문에서 맞은 곳 앞뒤.
    (
      select regexp_replace(
        substr(texts.body, greatest(strpos(lower(texts.body), query.needle) - 40, 1), 160),
        '[[:space:]]+', ' ', 'g'
      )
      from texts
      where texts.id = best.id and strpos(lower(texts.body), query.needle) > 0
    ),
    best.rank::smallint
  from best, query
  where char_length(query.needle) >= 1
  order by best.rank, best.title
  limit least(greatest(coalesce(p_limit, 30), 1), 100);
$function$;

GRANT EXECUTE ON FUNCTION "public"."search_pages"(text, integer) TO "authenticated";

GRANT EXECUTE ON FUNCTION "public"."search_pages"(text, integer) TO "service_role";

REVOKE ALL ON FUNCTION "public"."search_pages"(text, integer) FROM "postgres";

GRANT EXECUTE ON FUNCTION "public"."search_pages"(text, integer) TO "postgres";

REVOKE ALL ON FUNCTION "public"."search_pages"(text, integer) FROM PUBLIC, "anon";
