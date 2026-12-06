-- 선언적 스키마 정본. 이 파일을 먼저 고치고 `pnpm db:diff <이름>`으로 migration 초안을 만든 뒤 검토한다.
--
-- 토론 쓰기. 열기·글·닫기·다시 열기·거두기와 관리자의 글 숨김·토론 삭제·제목 바꾸기.
-- 테이블과 내부 도우미는 `80-discussions.sql`에 있다.

SET check_function_bodies = false;

-- ── 쓰기 ─────────────────────────────────────────────────────────────────────

-- 토론을 연다. 있는 문서면 보호 문서도 된다. 판에 붙이려면 그 문서의 숨기지 않은 판이어야 한다.
-- 새 토론 id를 돌려준다.
CREATE OR REPLACE FUNCTION public.open_discussion (
  p_page_id     bigint,
  p_title       text,
  p_body        text,
  p_revision_id bigint  DEFAULT NULL::bigint,
  p_as_admin    boolean DEFAULT false
)
  RETURNS bigint
  LANGUAGE plpgsql
  SECURITY DEFINER
  SET search_path TO ''
  AS $function$
declare
  v_member_id bigint := private.require_editor();
  v_title text := btrim(coalesce(p_title, ''));
  v_body text;
  v_page public.pages;
  v_discussion private.discussions;
begin
  if coalesce(p_as_admin, false) and not private.is_admin() then
    raise exception 'admin only' using errcode = '42501';
  end if;
  if char_length(v_title) < 1 then
    raise exception 'title required' using errcode = 'WK014', detail = 'title';
  end if;
  if char_length(v_title) > 80 then
    raise exception 'title too long' using errcode = 'WK005', detail = 'title';
  end if;
  v_body := private.check_discussion_body(p_body, 1);

  select * into v_page from public.pages where id = p_page_id;
  if v_page.id is null then
    raise exception 'page not found' using errcode = 'WK006';
  end if;
  if v_page.deleted_at is not null then
    raise exception 'page deleted' using errcode = 'WK008';
  end if;
  if p_revision_id is not null and not exists (
    select 1 from public.revisions
    where id = p_revision_id and page_id = p_page_id and hidden_at is null
  ) then
    raise exception 'revision not found' using errcode = 'WK006';
  end if;

  perform private.check_discussion_rate(v_member_id, true);

  insert into private.discussions (page_id, title, revision_id, created_by_member_id, opened_by_member_id)
  values (p_page_id, v_title, p_revision_id, v_member_id, v_member_id)
  returning * into v_discussion;
  perform private.insert_discussion_post(v_discussion, v_member_id, 'open', v_body, p_as_admin);
  return v_discussion.id;
end;
$function$;

GRANT EXECUTE ON FUNCTION "public"."open_discussion"(bigint, text, text, bigint, boolean) TO "authenticated";

GRANT EXECUTE ON FUNCTION "public"."open_discussion"(bigint, text, text, bigint, boolean) TO "service_role";

REVOKE ALL ON FUNCTION "public"."open_discussion"(bigint, text, text, bigint, boolean) FROM "postgres";

GRANT EXECUTE ON FUNCTION "public"."open_discussion"(bigint, text, text, bigint, boolean) TO "postgres";

REVOKE ALL ON FUNCTION "public"."open_discussion"(bigint, text, text, bigint, boolean) FROM PUBLIC, "anon";

-- 열린 토론에 글을 쓴다. 닫힌 토론에는 다시 열기로만 쓴다(WK022). 새 글 id를 돌려준다.
CREATE OR REPLACE FUNCTION public.add_discussion_post (
  p_discussion_id bigint,
  p_body          text,
  p_as_admin      boolean DEFAULT false
)
  RETURNS bigint
  LANGUAGE plpgsql
  SECURITY DEFINER
  SET search_path TO ''
  AS $function$
declare
  v_member_id bigint := private.require_editor();
  v_body text := private.check_discussion_body(p_body, 1);
  v_discussion private.discussions := private.lock_discussion(p_discussion_id);
begin
  if v_discussion.closed_at is not null then
    raise exception 'discussion closed' using errcode = 'WK022';
  end if;
  perform private.check_discussion_rate(v_member_id, false);
  return private.insert_discussion_post(v_discussion, v_member_id, 'post', v_body, p_as_admin);
end;
$function$;

GRANT EXECUTE ON FUNCTION "public"."add_discussion_post"(bigint, text, boolean) TO "authenticated";

GRANT EXECUTE ON FUNCTION "public"."add_discussion_post"(bigint, text, boolean) TO "service_role";

REVOKE ALL ON FUNCTION "public"."add_discussion_post"(bigint, text, boolean) FROM "postgres";

GRANT EXECUTE ON FUNCTION "public"."add_discussion_post"(bigint, text, boolean) TO "postgres";

REVOKE ALL ON FUNCTION "public"."add_discussion_post"(bigint, text, boolean) FROM PUBLIC, "anon";

-- 토론을 닫는다. 10자 이상의 글(결론)을 함께 쓴다. 이 차례가 열린 지 24시간이 지나야 닫을 수 있다
-- (WK023). 이 차례를 연 사람은 언제나 닫을 수 있다. 관리자는 '관리자로' 닫으면 일찍 닫을 수 있고, 그
-- 일은 관리 기록에 남는다. 결론 글 id를 돌려준다.
CREATE OR REPLACE FUNCTION public.close_discussion (
  p_discussion_id bigint,
  p_body          text,
  p_as_admin      boolean DEFAULT false
)
  RETURNS bigint
  LANGUAGE plpgsql
  SECURITY DEFINER
  SET search_path TO ''
  AS $function$
declare
  v_member_id bigint := private.require_editor();
  v_body text := private.check_discussion_body(p_body, 10);
  v_discussion private.discussions := private.lock_discussion(p_discussion_id);
  v_early boolean;
  v_post_id bigint;
begin
  if v_discussion.closed_at is not null then
    raise exception 'already closed' using errcode = 'WK011';
  end if;
  v_early := now() < v_discussion.opened_at + private.discussion_close_delay()
    and v_discussion.opened_by_member_id is distinct from v_member_id;
  if v_early and not coalesce(p_as_admin, false) then
    raise exception 'too early to close' using errcode = 'WK023';
  end if;

  perform private.check_discussion_rate(v_member_id, false);
  v_post_id := private.insert_discussion_post(v_discussion, v_member_id, 'close', v_body, p_as_admin);
  update private.discussions set closed_at = now() where id = v_discussion.id;

  if v_early then
    -- 사유에는 결론 글을 옮겨 적지 않고 가리키기만 한다. 관리 기록은 모든 회원이 보고 지울 수 없으므로,
    -- 나중에 그 글을 숨겨도 기록에 남지 않게 한다. 토론 제목도 같은 까닭으로 적지 않는다.
    perform private.log_admin_action(
      'close_discussion_early', '결론 글 #' || v_post_id,
      (select title from public.pages where id = v_discussion.page_id), p_discussion_id => v_discussion.id
    );
  end if;
  return v_post_id;
end;
$function$;

GRANT EXECUTE ON FUNCTION "public"."close_discussion"(bigint, text, boolean) TO "authenticated";

GRANT EXECUTE ON FUNCTION "public"."close_discussion"(bigint, text, boolean) TO "service_role";

REVOKE ALL ON FUNCTION "public"."close_discussion"(bigint, text, boolean) FROM "postgres";

GRANT EXECUTE ON FUNCTION "public"."close_discussion"(bigint, text, boolean) TO "postgres";

REVOKE ALL ON FUNCTION "public"."close_discussion"(bigint, text, boolean) FROM PUBLIC, "anon";

-- 닫힌 토론을 다시 연다. 10자 이상의 글을 함께 쓴다. 다시 연 사람이 이 차례를 연 사람이 된다.
-- 글 id를 돌려준다.
CREATE OR REPLACE FUNCTION public.reopen_discussion (
  p_discussion_id bigint,
  p_body          text,
  p_as_admin      boolean DEFAULT false
)
  RETURNS bigint
  LANGUAGE plpgsql
  SECURITY DEFINER
  SET search_path TO ''
  AS $function$
declare
  v_member_id bigint := private.require_editor();
  v_body text := private.check_discussion_body(p_body, 10);
  v_discussion private.discussions := private.lock_discussion(p_discussion_id);
  v_post_id bigint;
begin
  if v_discussion.closed_at is null then
    raise exception 'already open' using errcode = 'WK011';
  end if;

  perform private.check_discussion_rate(v_member_id, false);
  v_post_id := private.insert_discussion_post(v_discussion, v_member_id, 'reopen', v_body, p_as_admin);
  update private.discussions
     set closed_at = null, opened_at = now(), opened_by_member_id = v_member_id
   where id = v_discussion.id;
  return v_post_id;
end;
$function$;

GRANT EXECUTE ON FUNCTION "public"."reopen_discussion"(bigint, text, boolean) TO "authenticated";

GRANT EXECUTE ON FUNCTION "public"."reopen_discussion"(bigint, text, boolean) TO "service_role";

REVOKE ALL ON FUNCTION "public"."reopen_discussion"(bigint, text, boolean) FROM "postgres";

GRANT EXECUTE ON FUNCTION "public"."reopen_discussion"(bigint, text, boolean) TO "postgres";

REVOKE ALL ON FUNCTION "public"."reopen_discussion"(bigint, text, boolean) FROM PUBLIC, "anon";

-- 토론에 `p_after_post_id` 뒤의 답글이 남아 있는가. 거두지 않은 글만 센다. 첫 글과 제목 바꾸기 글은
-- 답글이 아니다. 제목 바꾸기 글은 누구도 거둘 수 없어서 세면 영영 거둘 수 없다. 화면의
-- `countsAsReply`와 같은 판단이다.
CREATE OR REPLACE FUNCTION private.discussion_has_replies (
  p_discussion_id bigint,
  p_after_post_id bigint
)
  RETURNS boolean
  LANGUAGE sql
  STABLE
  SET search_path TO ''
  AS $function$
  select exists (
    select 1 from private.discussion_posts as reply
    where reply.discussion_id = p_discussion_id and reply.id > p_after_post_id
      and reply.kind not in ('open', 'rename') and reply.withdrawn_at is null
  );
$function$;

REVOKE ALL ON FUNCTION "private"."discussion_has_replies"(bigint, bigint) FROM PUBLIC;

-- 내 글을 거둔다. 내 글 뒤에 거두지 않은 글(제목 바꾸기 글 말고)이 없을 때만 된다(WK024). 첫 글은
-- 토론 거두기로, 닫기·다시 열기 글과 숨긴 글은 거둘 수 없다(WK024). 거둔 글은 "거둔 글"로만 보인다.
CREATE OR REPLACE FUNCTION public.withdraw_discussion_post (
  p_post_id bigint
)
  RETURNS void
  LANGUAGE plpgsql
  SECURITY DEFINER
  SET search_path TO ''
  AS $function$
declare
  v_member_id bigint := private.require_editor();
  v_post private.discussion_posts;
begin
  select * into v_post from private.discussion_posts where id = p_post_id;
  if v_post.id is null then
    raise exception 'post not found' using errcode = 'WK006';
  end if;
  -- 같은 토론의 글 쓰기와 한 줄로 세운다. 거두는 사이에 답글이 붙지 않게 한다.
  perform private.lock_discussion(v_post.discussion_id);

  if v_post.member_id is distinct from v_member_id then
    raise exception 'not your post' using errcode = '42501';
  end if;
  if v_post.withdrawn_at is not null then
    raise exception 'already withdrawn' using errcode = 'WK011';
  end if;
  if v_post.kind <> 'post' then
    raise exception 'this post cannot be withdrawn' using errcode = 'WK024', detail = 'kind';
  end if;
  -- 숨긴 글을 거두면 "거둔 글"로 보여 관리자가 숨김을 되돌릴 수 없다.
  if v_post.hidden_at is not null then
    raise exception 'hidden post' using errcode = 'WK024', detail = 'hidden';
  end if;
  if private.discussion_has_replies(v_post.discussion_id, v_post.id) then
    raise exception 'there are replies' using errcode = 'WK024', detail = 'replies';
  end if;

  update private.discussion_posts set withdrawn_at = now() where id = p_post_id;
end;
$function$;

GRANT EXECUTE ON FUNCTION "public"."withdraw_discussion_post"(bigint) TO "authenticated";

GRANT EXECUTE ON FUNCTION "public"."withdraw_discussion_post"(bigint) TO "service_role";

REVOKE ALL ON FUNCTION "public"."withdraw_discussion_post"(bigint) FROM "postgres";

GRANT EXECUTE ON FUNCTION "public"."withdraw_discussion_post"(bigint) TO "postgres";

REVOKE ALL ON FUNCTION "public"."withdraw_discussion_post"(bigint) FROM PUBLIC, "anon";

-- 내가 연 토론을 거둔다. 첫 글과 제목 바꾸기 글 말고 거두지 않은 글이 없을 때만 된다(WK024). 거둔 토론은 아무에게도
-- 보이지 않는다. 화면이 토론 목록으로 돌아가도록 문서 제목을 돌려준다.
CREATE OR REPLACE FUNCTION public.withdraw_discussion (
  p_discussion_id bigint
)
  RETURNS text
  LANGUAGE plpgsql
  SECURITY DEFINER
  SET search_path TO ''
  AS $function$
declare
  v_member_id bigint := private.require_editor();
  v_discussion private.discussions := private.lock_discussion(p_discussion_id);
begin
  if v_discussion.created_by_member_id is distinct from v_member_id then
    raise exception 'not your discussion' using errcode = '42501';
  end if;
  if private.discussion_has_replies(v_discussion.id, 0) then
    raise exception 'there are replies' using errcode = 'WK024', detail = 'replies';
  end if;

  update private.discussions set withdrawn_at = now() where id = v_discussion.id;
  return (select title from public.pages where id = v_discussion.page_id);
end;
$function$;

GRANT EXECUTE ON FUNCTION "public"."withdraw_discussion"(bigint) TO "authenticated";

GRANT EXECUTE ON FUNCTION "public"."withdraw_discussion"(bigint) TO "service_role";

REVOKE ALL ON FUNCTION "public"."withdraw_discussion"(bigint) FROM "postgres";

GRANT EXECUTE ON FUNCTION "public"."withdraw_discussion"(bigint) TO "postgres";

REVOKE ALL ON FUNCTION "public"."withdraw_discussion"(bigint) FROM PUBLIC, "anon";

-- ── 관리자 ───────────────────────────────────────────────────────────────────

-- 글 하나를 숨기거나 되살린다(관리자 전용). 사유와 함께 관리 기록에 그 관리자의 이름으로 남는다.
-- 관리 기록에는 문서 제목과 토론 번호(`discussion_id`)만 남긴다. 토론 제목과 글은 숨기거나 지울 대상일 수
-- 있어서 적지 않는다. 숨기면 트리거가 그 글의 신고를 닫는다.
CREATE OR REPLACE FUNCTION public.set_discussion_post_hidden (
  p_post_id bigint,
  p_hidden  boolean,
  p_reason  text
)
  RETURNS void
  LANGUAGE plpgsql
  SECURITY DEFINER
  SET search_path TO ''
  AS $function$
declare
  v_reason text;
  v_post private.discussion_posts;
  v_discussion private.discussions;
begin
  perform private.require_admin();
  v_reason := private.require_reason(p_reason);

  select * into v_post from private.discussion_posts where id = p_post_id for update;
  if v_post.id is null then
    raise exception 'post not found' using errcode = 'WK006';
  end if;
  if (v_post.hidden_at is not null) = coalesce(p_hidden, false) then
    raise exception 'already in that state' using errcode = 'WK011';
  end if;
  select * into v_discussion from private.discussions where id = v_post.discussion_id;

  update private.discussion_posts
     set hidden_at = case when p_hidden then now() end
   where id = p_post_id;
  perform private.log_admin_action(
    case when p_hidden then 'hide_discussion_post' else 'unhide_discussion_post' end,
    v_reason, (select title from public.pages where id = v_discussion.page_id),
    p_pseudonym => v_post.author_name, p_discussion_id => v_discussion.id
  );
end;
$function$;

GRANT EXECUTE ON FUNCTION "public"."set_discussion_post_hidden"(bigint, boolean, text) TO "authenticated";

GRANT EXECUTE ON FUNCTION "public"."set_discussion_post_hidden"(bigint, boolean, text) TO "service_role";

REVOKE ALL ON FUNCTION "public"."set_discussion_post_hidden"(bigint, boolean, text) FROM "postgres";

GRANT EXECUTE ON FUNCTION "public"."set_discussion_post_hidden"(bigint, boolean, text) TO "postgres";

REVOKE ALL ON FUNCTION "public"."set_discussion_post_hidden"(bigint, boolean, text) FROM PUBLIC, "anon";

-- 토론을 지우거나 되살린다(관리자 전용). 지운 토론은 관리자에게만 보인다. 거둔 토론은 대상이 아니다.
-- 지우면 트리거가 그 토론의 글의 신고를 닫는다.
CREATE OR REPLACE FUNCTION public.set_discussion_deleted (
  p_discussion_id bigint,
  p_deleted       boolean,
  p_reason        text
)
  RETURNS void
  LANGUAGE plpgsql
  SECURITY DEFINER
  SET search_path TO ''
  AS $function$
declare
  v_reason text;
  v_discussion private.discussions;
begin
  perform private.require_admin();
  v_reason := private.require_reason(p_reason);

  select * into v_discussion from private.discussions where id = p_discussion_id for update;
  if v_discussion.id is null or v_discussion.withdrawn_at is not null then
    raise exception 'discussion not found' using errcode = 'WK006';
  end if;
  if (v_discussion.deleted_at is not null) = coalesce(p_deleted, false) then
    raise exception 'already in that state' using errcode = 'WK011';
  end if;

  update private.discussions
     set deleted_at = case when p_deleted then now() end
   where id = p_discussion_id;
  perform private.log_admin_action(
    case when p_deleted then 'delete_discussion' else 'restore_discussion' end,
    v_reason, (select title from public.pages where id = v_discussion.page_id),
    p_discussion_id => v_discussion.id
  );
end;
$function$;

GRANT EXECUTE ON FUNCTION "public"."set_discussion_deleted"(bigint, boolean, text) TO "authenticated";

GRANT EXECUTE ON FUNCTION "public"."set_discussion_deleted"(bigint, boolean, text) TO "service_role";

REVOKE ALL ON FUNCTION "public"."set_discussion_deleted"(bigint, boolean, text) FROM "postgres";

GRANT EXECUTE ON FUNCTION "public"."set_discussion_deleted"(bigint, boolean, text) TO "postgres";

REVOKE ALL ON FUNCTION "public"."set_discussion_deleted"(bigint, boolean, text) FROM PUBLIC, "anon";

-- 관리자가 토론 제목을 바꾼다. 닫힌 토론도 된다. 관리 기록 대신 토론에 그 관리자 이름의 `rename` 글을
-- 남긴다. 글에는 앞 제목과 새 제목이 들어 있다.
CREATE OR REPLACE FUNCTION public.rename_discussion (
  p_discussion_id bigint,
  p_title         text
)
  RETURNS void
  LANGUAGE plpgsql
  SECURITY DEFINER
  SET search_path TO ''
  AS $function$
declare
  v_member_id bigint;
  v_title text := btrim(coalesce(p_title, ''));
  v_discussion private.discussions;
begin
  perform private.require_admin();
  v_member_id := private.current_member_id();
  if char_length(v_title) < 1 then
    raise exception 'title required' using errcode = 'WK014', detail = 'title';
  end if;
  if char_length(v_title) > 80 then
    raise exception 'title too long' using errcode = 'WK005', detail = 'title';
  end if;

  v_discussion := private.lock_discussion(p_discussion_id);
  if v_discussion.title = v_title then
    raise exception 'already in that state' using errcode = 'WK011';
  end if;

  update private.discussions set title = v_title where id = p_discussion_id;
  perform private.insert_discussion_post(
    v_discussion, v_member_id, 'rename',
    format('제목을 ‘%s’에서 ‘%s’(으)로 바꿨습니다.', v_discussion.title, v_title), true
  );
end;
$function$;

GRANT EXECUTE ON FUNCTION "public"."rename_discussion"(bigint, text) TO "authenticated";

GRANT EXECUTE ON FUNCTION "public"."rename_discussion"(bigint, text) TO "service_role";

REVOKE ALL ON FUNCTION "public"."rename_discussion"(bigint, text) FROM "postgres";

GRANT EXECUTE ON FUNCTION "public"."rename_discussion"(bigint, text) TO "postgres";

REVOKE ALL ON FUNCTION "public"."rename_discussion"(bigint, text) FROM PUBLIC, "anon";
