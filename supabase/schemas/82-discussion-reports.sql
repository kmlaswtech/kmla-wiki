-- 선언적 스키마 정본. 이 파일을 먼저 고치고 `pnpm db:diff <이름>`으로 migration 초안을 만든 뒤 검토한다.
--
-- 토론 글 신고. 신고 테이블은 `70-reports.sql`에, 토론 글 테이블은 `80-discussions.sql`에 있다.

SET check_function_bodies = false;

-- ── 신고 ─────────────────────────────────────────────────────────────────────

-- 토론 글 신고의 대상. 테이블은 `70-reports.sql`에 있다.
ALTER TABLE "private"."reports"
  ADD CONSTRAINT "reports_post_id_fkey" FOREIGN KEY (post_id) REFERENCES private.discussion_posts(id) ON DELETE CASCADE;

-- 토론 글이 회원에게 보이지 않게 되면 그 글의 신고를 닫는다. 판의 트리거(`70-reports.sql`)와 같다.
-- 글을 숨기거나 거두면 그 글의 신고를, 토론을 지우거나 거두면 그 토론의 글의 신고를 닫는다. 트리거
-- 인자는 `close_reports`의 `p_by_admin`이다. 숨기기·지우기는 관리자가 하고(true), 거두기는 작성자가
-- 하므로(false) 처리자를 적지 않는다.
CREATE OR REPLACE FUNCTION private.close_hidden_post_reports()
  RETURNS trigger
  LANGUAGE plpgsql
  SECURITY DEFINER
  SET search_path TO ''
  AS $function$
begin
  perform private.close_reports('{}', array[new.id], p_by_admin => tg_argv[0]::boolean);
  return null;
end;
$function$;

REVOKE ALL ON FUNCTION "private"."close_hidden_post_reports"() FROM PUBLIC;

CREATE TRIGGER close_reports_on_hide AFTER UPDATE OF hidden_at ON private.discussion_posts FOR EACH ROW WHEN (((old.hidden_at IS NULL) AND (new.hidden_at IS NOT NULL))) EXECUTE FUNCTION private.close_hidden_post_reports('true');

CREATE TRIGGER close_reports_on_withdraw AFTER UPDATE OF withdrawn_at ON private.discussion_posts FOR EACH ROW WHEN (((old.withdrawn_at IS NULL) AND (new.withdrawn_at IS NOT NULL))) EXECUTE FUNCTION private.close_hidden_post_reports('false');

CREATE OR REPLACE FUNCTION private.close_hidden_discussion_reports()
  RETURNS trigger
  LANGUAGE plpgsql
  SECURITY DEFINER
  SET search_path TO ''
  AS $function$
begin
  perform private.close_reports(
    '{}',
    array(select post.id from private.discussion_posts as post where post.discussion_id = new.id),
    p_by_admin => tg_argv[0]::boolean
  );
  return null;
end;
$function$;

REVOKE ALL ON FUNCTION "private"."close_hidden_discussion_reports"() FROM PUBLIC;

CREATE TRIGGER close_reports_on_delete AFTER UPDATE OF deleted_at ON private.discussions FOR EACH ROW WHEN (((old.deleted_at IS NULL) AND (new.deleted_at IS NOT NULL))) EXECUTE FUNCTION private.close_hidden_discussion_reports('true');

CREATE TRIGGER close_reports_on_withdraw AFTER UPDATE OF withdrawn_at ON private.discussions FOR EACH ROW WHEN (((old.withdrawn_at IS NULL) AND (new.withdrawn_at IS NOT NULL))) EXECUTE FUNCTION private.close_hidden_discussion_reports('false');

-- 문서를 삭제하면 그 문서의 토론 글의 신고를 닫는다. 삭제된 문서의 토론은 회원에게 보이지 않는다.
CREATE OR REPLACE FUNCTION private.close_deleted_page_post_reports()
  RETURNS trigger
  LANGUAGE plpgsql
  SECURITY DEFINER
  SET search_path TO ''
  AS $function$
begin
  perform private.close_reports('{}', array(
    select post.id
    from private.discussion_posts as post
    join private.discussions as discussion on discussion.id = post.discussion_id
    where discussion.page_id = new.id
  ));
  return null;
end;
$function$;

REVOKE ALL ON FUNCTION "private"."close_deleted_page_post_reports"() FROM PUBLIC;

CREATE TRIGGER close_post_reports_on_delete AFTER UPDATE OF deleted_at ON public.pages FOR EACH ROW WHEN (((old.deleted_at IS NULL) AND (new.deleted_at IS NOT NULL))) EXECUTE FUNCTION private.close_deleted_page_post_reports();

-- 토론 글 하나를 신고한다. 토론을 신고하려면 첫 글을 신고한다. 규칙은 판 신고(`report_revision`)와
-- 같다. 내 글, 회원에게 보이지 않는 토론(관리자만 보는 지운 토론 포함)의 글, 숨기거나 거둔 글,
-- 닫기·다시 열기·제목 바꾸기 글은 없는 글과 같은 오류다. 보이지 않는 글의 신고는 트리거가 닫으므로
-- 받지 않는다. 닫기·다시 열기 글은 토론의 상태를, 제목 바꾸기 글은 관리 기록을 겸한다.
CREATE OR REPLACE FUNCTION public.report_discussion_post (
  p_post_id  bigint,
  p_category text,
  p_note     text DEFAULT ''::text
)
  RETURNS void
  LANGUAGE plpgsql
  SECURITY DEFINER
  SET search_path TO ''
  AS $function$
declare
  v_member_id bigint := private.require_editor();
  v_note text := private.check_report_note(p_category, p_note);
  v_page_id bigint;
  v_discussion_id bigint;
begin
  select discussion.page_id, discussion.id into v_page_id, v_discussion_id
  from private.discussion_posts as post
  join private.discussions as discussion on discussion.id = post.discussion_id
  where post.id = p_post_id;
  -- 문서, 토론, 글을 이 순서로 잠근다. 관리자가 같은 때 숨기거나 지우거나 문서를 삭제하면 그 일이
  -- 끝난 뒤 다시 보고 거절한다. 그러지 않으면 트리거가 신고를 닫은 뒤에 이 신고가 들어가 열린 채
  -- 남는다. 다른 토론 쓰기(`lock_discussion`)처럼 토론을 글보다 먼저 잠가, 같은 글을 거두는 일과 서로
  -- 기다리지 않게 한다.
  perform 1 from public.pages where id = v_page_id for share;
  perform 1 from private.discussions where id = v_discussion_id for share;
  perform 1
    from private.discussion_posts as post
    join private.discussions as discussion on discussion.id = post.discussion_id
   where post.id = p_post_id
     and post.kind in ('open', 'post')
     and post.hidden_at is null
     and post.withdrawn_at is null
     and post.member_id <> v_member_id
     and private.discussion_is_public(discussion)
     for share of post;
  if not found then
    raise exception 'post not found' using errcode = 'WK006';
  end if;
  perform private.insert_report(v_member_id, null, p_post_id, p_category, v_note);
end;
$function$;

GRANT EXECUTE ON FUNCTION "public"."report_discussion_post"(bigint, text, text) TO "authenticated";

GRANT EXECUTE ON FUNCTION "public"."report_discussion_post"(bigint, text, text) TO "service_role";

REVOKE ALL ON FUNCTION "public"."report_discussion_post"(bigint, text, text) FROM "postgres";

GRANT EXECUTE ON FUNCTION "public"."report_discussion_post"(bigint, text, text) TO "postgres";

REVOKE ALL ON FUNCTION "public"."report_discussion_post"(bigint, text, text) FROM PUBLIC, "anon";

-- 처리되지 않은 토론 글 신고를 글별로 묶는다(관리자 전용). 신고자는 돌려주지 않는다. 오래된 신고부터.
-- 열린 신고의 글은 회원에게 보인다(트리거). 숨기거나 거둔 글, 지우거나 거둔 토론의 글은 없다.
CREATE OR REPLACE FUNCTION public.list_open_post_reports()
  RETURNS TABLE (
    post_id              bigint,
    discussion_id        bigint,
    discussion_title     text,
    page_title           text,
    author_name          text,
    kind                 text,
    body                 text,
    post_created_at      timestamp with time zone,
    first_reported_at    timestamp with time zone,
    reports              jsonb,
    dismissed_count      integer
  )
  LANGUAGE plpgsql
  STABLE
  SECURITY DEFINER
  SET search_path TO ''
  AS $function$
begin
  perform private.require_admin();
  return query
  select
    post.id, discussion.id, discussion.title, page.title, post.author_name, post.kind,
    post.body, post.created_at, grouped.first_reported_at, grouped.reports,
    (
      select count(*)::integer from private.reports as earlier
      where earlier.post_id = grouped.post_id and earlier.resolution = 'dismissed'
    )
  from (
    select
      report.post_id,
      min(report.created_at) as first_reported_at,
      jsonb_agg(
        jsonb_build_object('category', report.category, 'note', report.note, 'created_at', report.created_at)
        order by report.created_at
      ) as reports
    from private.reports as report
    where report.resolved_at is null and report.post_id is not null
    group by report.post_id
  ) as grouped
  join private.discussion_posts as post on post.id = grouped.post_id
  join private.discussions as discussion on discussion.id = post.discussion_id
  join public.pages as page on page.id = discussion.page_id
  -- 자르지 않는다. 머리띠의 수(`count_open_reports`)에 든 글을 모두 보여야 닫을 수 있다.
  order by grouped.first_reported_at;
end;
$function$;

GRANT EXECUTE ON FUNCTION "public"."list_open_post_reports"() TO "authenticated";

GRANT EXECUTE ON FUNCTION "public"."list_open_post_reports"() TO "service_role";

REVOKE ALL ON FUNCTION "public"."list_open_post_reports"() FROM "postgres";

GRANT EXECUTE ON FUNCTION "public"."list_open_post_reports"() TO "postgres";

REVOKE ALL ON FUNCTION "public"."list_open_post_reports"() FROM PUBLIC, "anon";

-- 토론 글 하나에 걸린 처리되지 않은 신고를 모두 닫는다(관리자 전용). `resolve_reports`와 같다.
CREATE OR REPLACE FUNCTION public.resolve_post_reports (
  p_post_id    bigint,
  p_resolution text
)
  RETURNS integer
  LANGUAGE plpgsql
  SECURITY DEFINER
  SET search_path TO ''
  AS $function$
declare
  v_count integer;
begin
  perform private.require_admin();
  v_count := private.close_reports('{}', array[p_post_id], p_resolution);
  if v_count = 0 then
    raise exception 'no open reports' using errcode = 'WK011';
  end if;
  return v_count;
end;
$function$;

GRANT EXECUTE ON FUNCTION "public"."resolve_post_reports"(bigint, text) TO "authenticated";

GRANT EXECUTE ON FUNCTION "public"."resolve_post_reports"(bigint, text) TO "service_role";

REVOKE ALL ON FUNCTION "public"."resolve_post_reports"(bigint, text) FROM "postgres";

GRANT EXECUTE ON FUNCTION "public"."resolve_post_reports"(bigint, text) TO "postgres";

REVOKE ALL ON FUNCTION "public"."resolve_post_reports"(bigint, text) FROM PUBLIC, "anon";
