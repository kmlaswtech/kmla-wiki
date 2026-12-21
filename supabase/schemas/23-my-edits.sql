-- 선언적 스키마 정본. 이 파일을 먼저 고치고 `pnpm db:diff <이름>`으로 migration 초안을 만든 뒤 검토한다.
--
-- 내 편집: 내가 쓴 판을 모든 문서에서 모아 본다. 호출자 자신의 것만 돌려주고, 회원을 가리키는 인자는
-- 받지 않는다. 그래서 문서 사이를 잇는 정보(`private.revision_authors`)가 본인 밖으로 나가지 않는다.
-- 보이는 범위는 `revisions_select`·`pages_select` 정책과 같다(숨긴 판과 삭제된 문서의 판은 관리자만).
-- definer라서 RLS가 걸리지 않으므로 조건을 직접 쓴다. 두 정책을 바꾸면 여기도 바꾼다.

SET check_function_bodies = false;

-- 내가 쓴 판 한 쪽. 앞쪽 열은 판 목록이 읽는 `revisions`의 열과 이름이 같다. 가명(`author_pseudonym`)은 그 문서에서의 내 가명이고, 관리자로 쓴 판은 관리자
-- 이름이다. `p_before_revision_id`면 그보다 오래된 쪽을 최신순으로, `p_after_revision_id`면 그보다 새로운
-- 쪽을 오래된 순으로 준다(바로 앞 쪽을 읽으려면 가까운 것부터 잘라야 한다). 둘 다 있으면 before를 쓴다.
CREATE OR REPLACE FUNCTION public.list_my_edits (
  p_before_revision_id bigint  DEFAULT NULL::bigint,
  p_after_revision_id  bigint  DEFAULT NULL::bigint,
  p_limit              integer DEFAULT 50
)
  RETURNS TABLE (
    id                 bigint,
    parent_revision_id bigint,
    kind               text,
    summary            text,
    author_pseudonym   text,
    text_added         integer,
    text_removed       integer,
    created_at         timestamp with time zone,
    hidden_at          timestamp with time zone,
    page_title         text,
    is_current         boolean,
    page_deleted       boolean
  )
  LANGUAGE plpgsql
  STABLE
  SECURITY DEFINER
  SET search_path TO ''
  AS $function$
declare
  v_member_id bigint := private.current_member_id();
  v_is_admin boolean := private.is_admin();
  v_newer_first boolean := p_before_revision_id is not null or p_after_revision_id is null;
begin
  if v_member_id is null then
    raise exception 'membership verification required' using errcode = '42501';
  end if;

  return query
  select
    revision.id, revision.parent_revision_id, revision.kind, revision.summary, revision.author_pseudonym,
    revision.text_added, revision.text_removed, revision.created_at, revision.hidden_at,
    page.title, revision.id = page.current_revision_id, page.deleted_at is not null
  from private.revision_authors as author
  join public.revisions as revision on revision.id = author.revision_id
  join public.pages as page on page.id = revision.page_id
  where author.member_id = v_member_id
    and (v_is_admin or (revision.hidden_at is null and page.deleted_at is null))
    -- 커서는 작성자 행에서 거른다. 범위 밖의 판은 조인하지 않는다.
    and (p_before_revision_id is null or author.revision_id < p_before_revision_id)
    and (v_newer_first or author.revision_id > p_after_revision_id)
  order by case when v_newer_first then -author.revision_id else author.revision_id end
  limit least(greatest(coalesce(p_limit, 50), 1), 500);
end;
$function$;

GRANT EXECUTE ON FUNCTION "public"."list_my_edits"(bigint, bigint, integer) TO "authenticated";

GRANT EXECUTE ON FUNCTION "public"."list_my_edits"(bigint, bigint, integer) TO "service_role";

REVOKE ALL ON FUNCTION "public"."list_my_edits"(bigint, bigint, integer) FROM "postgres";

GRANT EXECUTE ON FUNCTION "public"."list_my_edits"(bigint, bigint, integer) TO "postgres";

REVOKE ALL ON FUNCTION "public"."list_my_edits"(bigint, bigint, integer) FROM PUBLIC, "anon";

-- 내 편집의 합계: 판 수와 문서 수. `list_my_edits`와 같은 범위를 센다.
CREATE OR REPLACE FUNCTION public.my_edit_totals()
  RETURNS TABLE (
    edit_count integer,
    page_count integer
  )
  LANGUAGE plpgsql
  STABLE
  SECURITY DEFINER
  SET search_path TO ''
  AS $function$
declare
  v_member_id bigint := private.current_member_id();
  v_is_admin boolean := private.is_admin();
begin
  if v_member_id is null then
    raise exception 'membership verification required' using errcode = '42501';
  end if;

  return query
  select count(*)::integer, count(distinct revision.page_id)::integer
  from private.revision_authors as author
  join public.revisions as revision on revision.id = author.revision_id
  join public.pages as page on page.id = revision.page_id
  where author.member_id = v_member_id
    and (v_is_admin or (revision.hidden_at is null and page.deleted_at is null));
end;
$function$;

GRANT EXECUTE ON FUNCTION "public"."my_edit_totals"() TO "authenticated";

GRANT EXECUTE ON FUNCTION "public"."my_edit_totals"() TO "service_role";

REVOKE ALL ON FUNCTION "public"."my_edit_totals"() FROM "postgres";

GRANT EXECUTE ON FUNCTION "public"."my_edit_totals"() TO "postgres";

REVOKE ALL ON FUNCTION "public"."my_edit_totals"() FROM PUBLIC, "anon";
