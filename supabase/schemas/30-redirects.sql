-- 선언적 스키마 정본. 이 파일을 먼저 고치고 `pnpm db:diff <이름>`으로 migration 초안을 만든 뒤 검토한다.
--
-- 넘겨주기 문서의 본문 규칙과 점검.

SET check_function_bodies = false;

CREATE OR REPLACE FUNCTION private.check_redirect_body (
  p_title text,
  p_body  jsonb
)
  RETURNS void
  LANGUAGE plpgsql
  IMMUTABLE
  SET search_path TO ''
  AS $function$
declare
  v_raw text := btrim(coalesce(p_body -> 'attrs' ->> 'redirect', ''));
  v_target text;
begin
  if v_raw = '' then
    return;
  end if;

  v_target := private.normalize_title(v_raw);
  if not private.is_valid_title(v_target) then
    raise exception 'invalid redirect target' using errcode = 'WK015', detail = 'target';
  end if;
  if private.title_key(v_target) = private.title_key(p_title) then
    raise exception 'redirect to itself' using errcode = 'WK015', detail = 'self';
  end if;
  -- 빈 문단만 있어야 한다(`doc_is_empty`와 같은 기준).
  if jsonb_path_exists(
    p_body,
    'strict $.content[*] ? (@.type != "paragraph" || exists(@.content[*]))'
  ) then
    raise exception 'redirect with content' using errcode = 'WK015', detail = 'content';
  end if;
  if coalesce(jsonb_array_length(p_body -> 'attrs' -> 'categories'), 0) > 0 then
    raise exception 'redirect with categories' using errcode = 'WK015', detail = 'categories';
  end if;
  -- 넘겨주기 문서는 본문을 그리지 않으므로 프로필도 둘 자리가 없다.
  if (p_body -> 'attrs') ? 'profile' then
    raise exception 'redirect with content' using errcode = 'WK015', detail = 'content';
  end if;
end;
$function$;

REVOKE ALL ON FUNCTION "private"."check_redirect_body"(text, jsonb) FROM PUBLIC;

CREATE OR REPLACE FUNCTION private.redirect_doc (
  p_target text
)
  RETURNS jsonb
  LANGUAGE sql
  STABLE
  SET search_path TO ''
  AS $function$
  select jsonb_build_object(
    'type', 'doc',
    'attrs', jsonb_build_object('redirect', p_target),
    'content', jsonb_build_array(jsonb_build_object('type', 'paragraph'))
  );
$function$;

REVOKE ALL ON FUNCTION "private"."redirect_doc"(text) FROM PUBLIC;

CREATE OR REPLACE FUNCTION public.redirect_issues (
  p_limit integer DEFAULT 500
)
  RETURNS TABLE (
    title  text,
    target text,
    next   text
  )
  LANGUAGE sql
  STABLE
  SET search_path TO ''
  AS $function$
  select page.title, coalesce(target.title, page.redirect_target), target.redirect_target
  from public.pages as page
  left join public.pages as target
    on target.title_key = page.redirect_key and target.deleted_at is null
  where page.redirect_key is not null
    and page.deleted_at is null
    and (target.id is null or target.redirect_key is not null)
  order by page.title_key
  limit least(greatest(coalesce(p_limit, 500), 1), 500);
$function$;

GRANT EXECUTE ON FUNCTION "public"."redirect_issues"(integer) TO "authenticated";

GRANT EXECUTE ON FUNCTION "public"."redirect_issues"(integer) TO "service_role";

REVOKE ALL ON FUNCTION "public"."redirect_issues"(integer) FROM "postgres";

GRANT EXECUTE ON FUNCTION "public"."redirect_issues"(integer) TO "postgres";

REVOKE ALL ON FUNCTION "public"."redirect_issues"(integer) FROM PUBLIC, "anon";

-- 넘겨주기를 끝까지 따라가 최종 문서를 찾는다. 한 행을 돌려준다.
--   status 'page':    `title`이 최종 문서다.
--   status 'missing': 쓴 이름, 또는 따라간 대상이 없는 문서다.
--   status 'loop':    넘겨주기가 돌고 돌거나 너무 길다(10단계).
--   status 'stop':    `p_stop_key` 문서에 닿았다(저장하려는 문서로 돌아오는 넘겨주기).
-- `via`는 처음 만난 넘겨주기 문서(쓴 이름이 넘겨주기가 아니면 null)다. 호출자의 권한(RLS)으로 읽는다.
-- 넘겨주기 입력과 링크 넣기가 쓴 이름의 최종 문서를 미리 확인하고, 저장(`settle_redirect_body`)이
-- 넘겨주기 대상을 최종 문서로 바꿀 때 쓴다.
CREATE OR REPLACE FUNCTION public.resolve_redirect (
  p_title    text,
  p_stop_key text DEFAULT NULL::text
)
  RETURNS TABLE (
    title  text,
    via    text,
    status text
  )
  LANGUAGE plpgsql
  STABLE
  SET search_path TO ''
  AS $function$
declare
  v_key text := private.title_key(p_title);
  v_seen text[] := array[]::text[];
  v_page record;
  v_via text;
begin
  -- 제목으로 쓸 수 없는 글은 없는 문서로 친다.
  if v_key is null then
    return query select null::text, null::text, 'missing'::text;
    return;
  end if;
  for i in 1..10 loop
    if v_key = any(v_seen) then
      exit;
    end if;
    if v_key = p_stop_key then
      return query select null::text, v_via, 'stop'::text;
      return;
    end if;
    v_seen := v_seen || v_key;
    select page.title, page.redirect_key into v_page
    from public.pages as page
    where page.title_key = v_key and page.deleted_at is null;
    if not found then
      return query select null::text, v_via, 'missing'::text;
      return;
    end if;
    if v_page.redirect_key is null then
      return query select v_page.title, v_via, 'page'::text;
      return;
    end if;
    v_via := coalesce(v_via, v_page.title);
    v_key := v_page.redirect_key;
  end loop;
  return query select null::text, v_via, 'loop'::text;
end;
$function$;

GRANT EXECUTE ON FUNCTION "public"."resolve_redirect"(text, text) TO "authenticated";

GRANT EXECUTE ON FUNCTION "public"."resolve_redirect"(text, text) TO "service_role";

REVOKE ALL ON FUNCTION "public"."resolve_redirect"(text, text) FROM "postgres";

GRANT EXECUTE ON FUNCTION "public"."resolve_redirect"(text, text) TO "postgres";

REVOKE ALL ON FUNCTION "public"."resolve_redirect"(text, text) FROM PUBLIC, "anon";


-- 넘겨주기 본문의 대상을 최종 문서로 바꾼다. 저장(`save_revision`)과 되돌리기(`revert_page`)가 부른다.
-- 그래서 넘겨주기를 저장하는 순간에는 그 넘겨주기가 넘겨주기 문서를 가리키지 않는다. 저장한 뒤에
-- 대상이 넘겨주기로 바뀌어 생기는 연쇄는 막지 않는다(특수 기능의 `redirect_issues`가 보인다).
-- 대상 이름의 대소문자도 실제 문서에 맞춘다. 없는 문서로 넘겨주는 것은 막지 않지만(규칙 이전과
-- 같다), 넘겨주기를 거쳐 없는 문서에 닿거나 돌고 돌거나 이 문서로 돌아오면 거부한다.
--
-- 두 문서를 동시에 서로에게 넘겨주면 각자 상대를 일반 문서로 보고 둘 다 통과한다. 그래서 넘겨주기
-- 저장은 트랜잭션 잠금 하나로 한 번에 하나씩 한다. 넘겨주기 저장은 드물어 기다림은 거의 없다.
CREATE OR REPLACE FUNCTION private.settle_redirect_body (
  p_title text,
  p_body  jsonb
)
  RETURNS jsonb
  LANGUAGE plpgsql
  SET search_path TO ''
  AS $function$
declare
  v_raw text := btrim(coalesce(p_body -> 'attrs' ->> 'redirect', ''));
  v_end record;
begin
  if v_raw = '' then
    return p_body;
  end if;
  perform pg_advisory_xact_lock(hashtext('wiki:redirect-save'));
  select * into v_end from public.resolve_redirect(v_raw, private.title_key(p_title));
  case v_end.status
    when 'page' then
      return jsonb_set(p_body, '{attrs,redirect}', to_jsonb(v_end.title));
    when 'stop' then
      raise exception 'redirect to itself' using errcode = 'WK015', detail = 'self';
    when 'loop' then
      raise exception 'redirect loop' using errcode = 'WK015', detail = 'loop';
    else
      if v_end.via is not null then
        raise exception 'redirect to a broken redirect' using errcode = 'WK015', detail = 'broken';
      end if;
      return p_body;
  end case;
end;
$function$;

REVOKE ALL ON FUNCTION "private"."settle_redirect_body"(text, jsonb) FROM PUBLIC;

-- 넘겨주기 문서를 없앤다. 회원이 한다. 문서를 삭제 상태로 두고 삭제 판을 남기므로 관리자는 누가
-- 지웠는지 보고 복구할 수 있다. 그 제목은 빈 자리가 된다(`private.is_removed_redirect`).
--
-- 본문이 있던 적이 없는 넘겨주기만 없앤다(WK015 `history`). 아니면 문서를 넘겨주기로 바꾼 뒤
-- 없애는 두 단계로 회원이 일반 문서를 삭제할 수 있다. 그런 문서는 예전 판으로 되돌린다.
-- WK015 `not-redirect`는 넘겨주기가 아닌 문서다.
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

GRANT EXECUTE ON FUNCTION "public"."remove_redirect"(text, bigint, text) TO "authenticated";

GRANT EXECUTE ON FUNCTION "public"."remove_redirect"(text, bigint, text) TO "service_role";

REVOKE ALL ON FUNCTION "public"."remove_redirect"(text, bigint, text) FROM "postgres";

GRANT EXECUTE ON FUNCTION "public"."remove_redirect"(text, bigint, text) TO "postgres";

REVOKE ALL ON FUNCTION "public"."remove_redirect"(text, bigint, text) FROM PUBLIC, "anon";
