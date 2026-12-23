SET local check_function_bodies = off;

CREATE OR REPLACE FUNCTION private.is_bare_redirect (
  p_page_id bigint
)
  RETURNS boolean
  LANGUAGE sql
  STABLE
  SECURITY DEFINER
  SET search_path TO ''
  AS $function$
  select not exists (
    select 1 from public.revisions as revision
    join private.blocks as head on head.id = revision.head_id
    where revision.page_id = p_page_id
      and (coalesce(head.body -> 'attrs' ->> 'redirect', '') = ''
           or coalesce(jsonb_array_length(head.body -> 'attrs' -> 'categories'), 0) > 0
           or (head.body -> 'attrs') ? 'profile'
           or exists (
             select 1 from private.blocks as block
             where block.id = any(revision.block_ids)
               and (block.body ->> 'type' <> 'paragraph' or block.body ? 'content')
           ))
  );
$function$;

CREATE OR REPLACE FUNCTION private.is_removed_redirect (
  p_page public.pages
)
  RETURNS boolean
  LANGUAGE sql
  STABLE
  SECURITY DEFINER
  SET search_path TO ''
  AS $function$
  select p_page.deleted_at is not null
    and p_page.redirect_key is not null
    and p_page.protection = 'open'
    and private.is_bare_redirect(p_page.id);
$function$;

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

CREATE OR REPLACE FUNCTION public.remove_redirect (
  p_title            text,
  p_base_revision_id bigint,
  p_summary          text   DEFAULT ''::text
)
  RETURNS void
  LANGUAGE plpgsql
  SECURITY DEFINER
  SET search_path TO ''
  AS $function$
declare
  v_member_id bigint := private.require_editor();
  v_page public.pages;
  v_body jsonb;
begin
  select * into v_page from public.pages as page
  where page.title_key = private.title_key(p_title)
  for update;
  if v_page.id is null or v_page.deleted_at is not null then
    raise exception 'page not found' using errcode = 'WK006';
  end if;
  perform private.check_page_writable(v_page);
  if v_page.current_revision_id is distinct from p_base_revision_id then
    raise exception 'edit conflict' using errcode = 'WK001';
  end if;
  if v_page.redirect_key is null then
    raise exception 'not a redirect' using errcode = 'WK015', detail = 'not-redirect';
  end if;
  if not private.is_bare_redirect(v_page.id) then
    raise exception 'redirect with earlier content' using errcode = 'WK015', detail = 'history';
  end if;

  v_body := private.revision_body(v_page.current_revision_id);
  perform private.check_write_limits(v_member_id, v_body, p_summary);
  perform private.write_revision(v_page.id, v_member_id, v_body, p_summary, 'delete');
  update public.pages set deleted_at = now() where id = v_page.id;
end;
$function$;

REVOKE ALL ON FUNCTION "public"."remove_redirect"(text, bigint, text) FROM PUBLIC, "anon";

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

REVOKE ALL ON FUNCTION "private"."is_bare_redirect"(bigint) FROM PUBLIC;

REVOKE ALL ON FUNCTION "private"."is_removed_redirect"(public.pages) FROM PUBLIC;

GRANT EXECUTE ON FUNCTION "public"."remove_redirect"(text, bigint, text) TO "authenticated";

REVOKE ALL ON FUNCTION "public"."remove_redirect"(text, bigint, text) FROM "postgres";

GRANT EXECUTE ON FUNCTION "public"."remove_redirect"(text, bigint, text) TO "postgres";

GRANT EXECUTE ON FUNCTION "public"."remove_redirect"(text, bigint, text) TO "service_role";
