-- 선언적 스키마 정본. 이 파일을 먼저 고치고 `pnpm db:diff <이름>`으로 migration 초안을 만든 뒤 검토한다.
--
-- 토론. 문서마다 회원이 이야기하는 곳이다. 편집자는 문서마다 다른 가명이라 위키 밖에서 다툼을 풀 수
-- 없으므로, 문서 안에서 이야기하고 결론을 남긴다. 글은 평문이고 고칠 수 없다. 작성자 이름은 그 문서의
-- 가명이거나, 관리자가 "관리자로" 고르면 그 관리자의 이름(`관리자 B`)이다.
--
-- 표는 모두 private이고 읽기와 쓰기는 RPC로만 한다. 실제 작성자(member_id)를 돌려주지 않기 위해서다.
--
-- 이 파일에는 테이블, 내부 도우미, 읽기 RPC가 있다. 쓰기와 관리자 RPC는
-- `81-discussion-write.sql`에, 글 신고는 `82-discussion-reports.sql`에 있다.

SET check_function_bodies = false;

-- 토론 하나. 열림과 닫힘은 `closed_at`으로 정한다. `opened_at`·`opened_by_member_id`는 지금 열린 차례를
-- 연 글(처음 열기 또는 다시 열기)의 시각과 사람이다. 닫기의 24시간 규칙이 쓴다.
CREATE TABLE "private"."discussions" (
  "id"                   bigint                   GENERATED ALWAYS AS IDENTITY NOT NULL,
  "page_id"              bigint                   NOT NULL,
  "title"                text                     NOT NULL,
  -- 토론을 붙인 판. 판이 지워지면 붙임만 없어진다.
  "revision_id"          bigint,
  "created_by_member_id" bigint,
  "created_at"           timestamp with time zone NOT NULL DEFAULT now(),
  "opened_at"            timestamp with time zone NOT NULL DEFAULT now(),
  "opened_by_member_id"  bigint,
  "closed_at"            timestamp with time zone,
  -- 최근 활동순 정렬. 글을 쓸 때마다 바꾼다.
  "last_post_at"         timestamp with time zone NOT NULL DEFAULT now(),
  -- 연 사람이 거둔 토론. 누구에게도 보이지 않는다.
  "withdrawn_at"         timestamp with time zone,
  -- 관리자가 지운 토론. 관리자에게만 보인다.
  "deleted_at"           timestamp with time zone,
  CONSTRAINT "discussions_pkey" PRIMARY KEY (id),
  CONSTRAINT "discussions_title" CHECK (((title = btrim(title)) AND ((char_length(title) >= 1) AND (char_length(title) <= 80)))),
  CONSTRAINT "discussions_page_id_fkey" FOREIGN KEY (page_id) REFERENCES public.pages(id) ON DELETE CASCADE,
  CONSTRAINT "discussions_revision_id_fkey" FOREIGN KEY (revision_id) REFERENCES public.revisions(id) ON DELETE SET NULL,
  CONSTRAINT "discussions_created_by_member_id_fkey" FOREIGN KEY (created_by_member_id) REFERENCES private.members(id) ON DELETE SET NULL,
  CONSTRAINT "discussions_opened_by_member_id_fkey" FOREIGN KEY (opened_by_member_id) REFERENCES private.members(id) ON DELETE SET NULL
);

ALTER TABLE "private"."discussions"
  ENABLE ROW LEVEL SECURITY;

CREATE INDEX discussions_page_idx ON private.discussions USING btree (page_id, last_post_at DESC);

-- 판별 토론 수(`revision_discussion_counts`)와 판 삭제의 set null이 쓴다.
CREATE INDEX discussions_revision_idx ON private.discussions USING btree (revision_id)
  WHERE (revision_id IS NOT NULL);

-- 최근 토론(`list_recent_discussions`). 위키 전체의 토론을 최근 활동순으로 읽는다.
CREATE INDEX discussions_recent_idx ON private.discussions USING btree (last_post_at DESC);

-- 한 사람이 1시간에 연 토론 수.
CREATE INDEX discussions_created_by_idx ON private.discussions USING btree (created_by_member_id, created_at DESC);

-- 토론 글. `open`은 토론의 첫 글, `close`·`reopen`은 닫기·다시 열기와 함께 쓴 글(결론, 다시 여는 까닭),
-- `rename`은 관리자가 제목을 바꿀 때 서버가 남기는 글이다.
CREATE TABLE "private"."discussion_posts" (
  "id"            bigint                   GENERATED ALWAYS AS IDENTITY NOT NULL,
  "discussion_id" bigint                   NOT NULL,
  "kind"          text                     NOT NULL,
  "member_id"     bigint,
  -- 쓰는 순간 정한 이름. 그 문서의 가명이거나 관리자 이름(`관리자 B`)이다.
  "author_name"   text                     NOT NULL,
  "as_admin"      boolean                  NOT NULL DEFAULT false,
  "body"          text                     NOT NULL,
  "created_at"    timestamp with time zone NOT NULL DEFAULT now(),
  -- 작성자가 거둔 글.
  "withdrawn_at"  timestamp with time zone,
  -- 관리자가 숨긴 글.
  "hidden_at"     timestamp with time zone,
  CONSTRAINT "discussion_posts_pkey" PRIMARY KEY (id),
  CONSTRAINT "discussion_posts_kind" CHECK ((kind = ANY (ARRAY['open'::text, 'post'::text, 'close'::text, 'reopen'::text, 'rename'::text]))),
  CONSTRAINT "discussion_posts_body" CHECK (((char_length(body) >= 1) AND (char_length(body) <= 4000))),
  CONSTRAINT "discussion_posts_discussion_id_fkey" FOREIGN KEY (discussion_id) REFERENCES private.discussions(id) ON DELETE CASCADE,
  CONSTRAINT "discussion_posts_member_id_fkey" FOREIGN KEY (member_id) REFERENCES private.members(id) ON DELETE SET NULL
);

ALTER TABLE "private"."discussion_posts"
  ENABLE ROW LEVEL SECURITY;

CREATE INDEX discussion_posts_discussion_idx ON private.discussion_posts USING btree (discussion_id, id);

-- 한 사람이 10분에 쓴 글 수.
CREATE INDEX discussion_posts_member_idx ON private.discussion_posts USING btree (member_id, created_at DESC);

-- ── 내부 도우미 ──────────────────────────────────────────────────────────────

-- 닫은 뒤, 다시 연 뒤 이 시간 안에는 닫을 수 없다. 그 차례를 연 사람과 '관리자로' 닫는 관리자는 예외다.
CREATE OR REPLACE FUNCTION private.discussion_close_delay()
  RETURNS interval
  LANGUAGE sql
  IMMUTABLE
  SET search_path TO ''
  AS $function$
  select interval '24 hours';
$function$;

REVOKE ALL ON FUNCTION "private"."discussion_close_delay"() FROM PUBLIC;

-- 글 본문을 다듬고 검사한다. 줄바꿈을 `\n`으로 맞추고 앞뒤 공백을 지운다. `p_min`은 최소 글자 수다
-- (보통 1, 닫기·다시 열기는 10).
CREATE OR REPLACE FUNCTION private.check_discussion_body (
  p_body text,
  p_min  integer
)
  RETURNS text
  LANGUAGE plpgsql
  IMMUTABLE
  SET search_path TO ''
  AS $function$
declare
  v_body text := btrim(replace(coalesce(p_body, ''), E'\r\n', E'\n'), E' \t\n\r');
begin
  if char_length(v_body) > 4000 then
    raise exception 'post too long' using errcode = 'WK005', detail = 'post';
  end if;
  if char_length(v_body) < greatest(p_min, 1) then
    raise exception 'post too short' using errcode = 'WK014', detail = case when p_min > 1 then 'conclusion' else 'post' end;
  end if;
  return v_body;
end;
$function$;

REVOKE ALL ON FUNCTION "private"."check_discussion_body"(text, integer) FROM PUBLIC;

-- 글쓴이 이름. "관리자로"는 관리자만 고를 수 있고, 그 관리자의 이름이 된다.
CREATE OR REPLACE FUNCTION private.discussion_author_name (
  p_page_id   bigint,
  p_member_id bigint,
  p_as_admin  boolean
)
  RETURNS text
  LANGUAGE plpgsql
  SECURITY DEFINER
  SET search_path TO ''
  AS $function$
begin
  if coalesce(p_as_admin, false) then
    if not private.is_admin() then
      raise exception 'admin only' using errcode = '42501';
    end if;
    return private.admin_handle_of(p_member_id);
  end if;
  return private.pseudonym_for(p_page_id, p_member_id);
end;
$function$;

REVOKE ALL ON FUNCTION "private"."discussion_author_name"(bigint, bigint, boolean) FROM PUBLIC;

-- 도배 제한. 같은 사람의 쓰기를 한 줄로 세운 뒤 센다. 관리자는 세지 않는다.
-- `p_opening`이면 1시간에 연 토론 수(5개)를, 아니면 10분에 쓴 글 수(20개)를 본다.
CREATE OR REPLACE FUNCTION private.check_discussion_rate (
  p_member_id bigint,
  p_opening   boolean
)
  RETURNS void
  LANGUAGE plpgsql
  SECURITY DEFINER
  SET search_path TO ''
  AS $function$
begin
  perform 1 from private.members where id = p_member_id for update;
  if private.is_admin() then
    return;
  end if;
  if p_opening then
    if (
      select count(*) from private.discussions as discussion
      where discussion.created_by_member_id = p_member_id
        and discussion.created_at > now() - interval '1 hour'
    ) >= 5 then
      raise exception 'too many discussions' using errcode = 'WK005', detail = 'rate';
    end if;
  elsif (
    select count(*) from private.discussion_posts as post
    where post.member_id = p_member_id
      and post.created_at > now() - interval '10 minutes'
  ) >= 20 then
    raise exception 'too many posts' using errcode = 'WK005', detail = 'rate';
  end if;
end;
$function$;

REVOKE ALL ON FUNCTION "private"."check_discussion_rate"(bigint, boolean) FROM PUBLIC;

-- 쓰기 전에 토론을 잠그고 돌려준다. 거둔 토론, 지운 토론, 없는 토론은 WK006, 삭제된 문서의 토론은
-- WK008이다.
CREATE OR REPLACE FUNCTION private.lock_discussion (
  p_discussion_id bigint
)
  RETURNS private.discussions
  LANGUAGE plpgsql
  SECURITY DEFINER
  SET search_path TO ''
  AS $function$
declare
  v_discussion private.discussions;
begin
  select * into v_discussion from private.discussions where id = p_discussion_id for update;
  if v_discussion.id is null or v_discussion.withdrawn_at is not null or v_discussion.deleted_at is not null then
    raise exception 'discussion not found' using errcode = 'WK006';
  end if;
  if exists (select 1 from public.pages where id = v_discussion.page_id and deleted_at is not null) then
    raise exception 'page deleted' using errcode = 'WK008';
  end if;
  return v_discussion;
end;
$function$;

REVOKE ALL ON FUNCTION "private"."lock_discussion"(bigint) FROM PUBLIC;

-- 글 하나를 쓰고 토론의 최근 활동 시각을 바꾼다. 검사와 잠금은 부르는 쪽이 한다.
CREATE OR REPLACE FUNCTION private.insert_discussion_post (
  p_discussion private.discussions,
  p_member_id  bigint,
  p_kind       text,
  p_body       text,
  p_as_admin   boolean
)
  RETURNS bigint
  LANGUAGE plpgsql
  SECURITY DEFINER
  SET search_path TO ''
  AS $function$
declare
  v_post_id bigint;
begin
  insert into private.discussion_posts (discussion_id, kind, member_id, author_name, as_admin, body)
  values (
    p_discussion.id, p_kind, p_member_id,
    private.discussion_author_name(p_discussion.page_id, p_member_id, p_as_admin),
    coalesce(p_as_admin, false), p_body
  )
  returning id into v_post_id;

  update private.discussions set last_post_at = now() where id = p_discussion.id;
  return v_post_id;
end;
$function$;

REVOKE ALL ON FUNCTION "private"."insert_discussion_post"(private.discussions, bigint, text, text, boolean) FROM PUBLIC;

-- 모든 회원에게 보이는 토론인가. 거두지 않았고, 지우지 않았고, 문서가 삭제되지 않았다. 최근 토론 목록은
-- 관리자에게도 이것만 보인다.
CREATE OR REPLACE FUNCTION private.discussion_is_public (
  p_discussion private.discussions
)
  RETURNS boolean
  LANGUAGE sql
  STABLE
  SECURITY DEFINER
  SET search_path TO ''
  AS $function$
  select p_discussion.withdrawn_at is null
    and p_discussion.deleted_at is null
    and exists (select 1 from public.pages where id = p_discussion.page_id and deleted_at is null);
$function$;

REVOKE ALL ON FUNCTION "private"."discussion_is_public"(private.discussions) FROM PUBLIC;

-- 지금 사용자가 이 토론을 볼 수 있는가. 거둔 토론은 아무도, 지운 토론과 삭제된 문서의 토론은
-- 관리자만 본다.
CREATE OR REPLACE FUNCTION private.can_see_discussion (
  p_discussion private.discussions
)
  RETURNS boolean
  LANGUAGE sql
  STABLE
  SECURITY DEFINER
  SET search_path TO ''
  AS $function$
  select private.discussion_is_public(p_discussion)
    or (p_discussion.withdrawn_at is null and private.is_admin());
$function$;

REVOKE ALL ON FUNCTION "private"."can_see_discussion"(private.discussions) FROM PUBLIC;

-- 토론 화면이 보이는 것이 바뀌었는지 가리는 표. 제목, 열림·닫힘, 지움, 글의 추가·거둠·숨김이 바뀌면
-- 달라진다. 토론 화면은 5초마다 이것만 묻고, 달라졌을 때만 토론 전체를 다시 읽는다.
CREATE OR REPLACE FUNCTION private.discussion_version (
  p_discussion private.discussions
)
  RETURNS text
  LANGUAGE sql
  STABLE
  SECURITY DEFINER
  SET search_path TO ''
  AS $function$
  select md5(concat_ws('|',
    p_discussion.title, p_discussion.closed_at, p_discussion.deleted_at, p_discussion.opened_at,
    (select string_agg(concat_ws(',', post.id, post.withdrawn_at, post.hidden_at), ';' order by post.id)
      from private.discussion_posts as post where post.discussion_id = p_discussion.id)
  ));
$function$;

REVOKE ALL ON FUNCTION "private"."discussion_version"(private.discussions) FROM PUBLIC;

-- ── 읽기 ─────────────────────────────────────────────────────────────────────

-- 문서의 토론 목록. 최근 활동순이다. 열린·닫힌 거르기는 화면이 한다. 지운 토론은 관리자에게만
-- 나온다(`deleted`). `post_count`는 거두지 않은 글 수(첫 글 포함)다.
CREATE OR REPLACE FUNCTION public.list_page_discussions (
  p_page_id bigint
)
  RETURNS TABLE (
    id           bigint,
    title        text,
    revision_id  bigint,
    is_open      boolean,
    opener_name  text,
    post_count   integer,
    created_at   timestamp with time zone,
    last_post_at timestamp with time zone,
    deleted      boolean
  )
  LANGUAGE plpgsql
  STABLE
  SECURITY DEFINER
  SET search_path TO ''
  AS $function$
begin
  if not private.can_read() then
    raise exception 'membership verification required' using errcode = '42501';
  end if;
  return query
  select
    discussion.id, discussion.title, discussion.revision_id, discussion.closed_at is null,
    (select post.author_name from private.discussion_posts as post
      where post.discussion_id = discussion.id and post.kind = 'open'),
    (select count(*)::integer from private.discussion_posts as post
      where post.discussion_id = discussion.id and post.withdrawn_at is null),
    discussion.created_at, discussion.last_post_at, discussion.deleted_at is not null
  from private.discussions as discussion
  where discussion.page_id = p_page_id and private.can_see_discussion(discussion)
  order by discussion.last_post_at desc, discussion.id desc;
end;
$function$;

GRANT EXECUTE ON FUNCTION "public"."list_page_discussions"(bigint) TO "authenticated";

GRANT EXECUTE ON FUNCTION "public"."list_page_discussions"(bigint) TO "service_role";

REVOKE ALL ON FUNCTION "public"."list_page_discussions"(bigint) FROM "postgres";

GRANT EXECUTE ON FUNCTION "public"."list_page_discussions"(bigint) TO "postgres";

REVOKE ALL ON FUNCTION "public"."list_page_discussions"(bigint) FROM PUBLIC, "anon";

-- 위키 전체의 최근 토론 100개, 최근 활동순. 최근 토론 화면이 쓴다. 지운 토론은 관리자에게도 나오지 않는다.
-- 열 뜻은 `list_page_discussions`와 같다.
CREATE OR REPLACE FUNCTION public.list_recent_discussions()
  RETURNS TABLE (
    id           bigint,
    title        text,
    page_title   text,
    is_open      boolean,
    opener_name  text,
    post_count   integer,
    last_post_at timestamp with time zone
  )
  LANGUAGE plpgsql
  STABLE
  SECURITY DEFINER
  SET search_path TO ''
  AS $function$
begin
  if not private.can_read() then
    raise exception 'membership verification required' using errcode = '42501';
  end if;
  return query
  select
    discussion.id, discussion.title, page.title, discussion.closed_at is null,
    (select post.author_name from private.discussion_posts as post
      where post.discussion_id = discussion.id and post.kind = 'open'),
    (select count(*)::integer from private.discussion_posts as post
      where post.discussion_id = discussion.id and post.withdrawn_at is null),
    discussion.last_post_at
  from private.discussions as discussion
  join public.pages as page on page.id = discussion.page_id
  where private.discussion_is_public(discussion)
  order by discussion.last_post_at desc, discussion.id desc
  limit 100;
end;
$function$;

GRANT EXECUTE ON FUNCTION "public"."list_recent_discussions"() TO "authenticated";

GRANT EXECUTE ON FUNCTION "public"."list_recent_discussions"() TO "service_role";

REVOKE ALL ON FUNCTION "public"."list_recent_discussions"() FROM "postgres";

GRANT EXECUTE ON FUNCTION "public"."list_recent_discussions"() TO "postgres";

REVOKE ALL ON FUNCTION "public"."list_recent_discussions"() FROM PUBLIC, "anon";

-- 문서의 열린 토론 수. 문서의 토론 단추가 쓴다. 지운 토론은 관리자에게도 세지 않는다.
CREATE OR REPLACE FUNCTION public.count_open_discussions (
  p_page_id bigint
)
  RETURNS integer
  LANGUAGE plpgsql
  STABLE
  SECURITY DEFINER
  SET search_path TO ''
  AS $function$
begin
  if not private.can_read() then
    raise exception 'membership verification required' using errcode = '42501';
  end if;
  return (
    select count(*)::integer from private.discussions as discussion
    where discussion.page_id = p_page_id
      and discussion.closed_at is null
      and discussion.deleted_at is null
      and discussion.withdrawn_at is null
      -- `can_see_discussion`과 같은 판단이다. 행마다 함수를 부르지 않도록 풀어 썼다. 이 조건은 행을
      -- 가리키지 않아 한 번만 계산된다. 문서 보기마다 부르므로 가볍게 둔다.
      and (private.is_admin() or exists (select 1 from public.pages where id = p_page_id and deleted_at is null))
  );
end;
$function$;

GRANT EXECUTE ON FUNCTION "public"."count_open_discussions"(bigint) TO "authenticated";

GRANT EXECUTE ON FUNCTION "public"."count_open_discussions"(bigint) TO "service_role";

REVOKE ALL ON FUNCTION "public"."count_open_discussions"(bigint) FROM "postgres";

GRANT EXECUTE ON FUNCTION "public"."count_open_discussions"(bigint) TO "postgres";

REVOKE ALL ON FUNCTION "public"."count_open_discussions"(bigint) FROM PUBLIC, "anon";

-- 판마다 붙은 토론 수. 기록 화면이 쓴다. 지운 토론은 세지 않는다.
CREATE OR REPLACE FUNCTION public.revision_discussion_counts (
  p_page_id bigint
)
  RETURNS TABLE (
    revision_id      bigint,
    discussion_count integer
  )
  LANGUAGE plpgsql
  STABLE
  SECURITY DEFINER
  SET search_path TO ''
  AS $function$
begin
  if not private.can_read() then
    raise exception 'membership verification required' using errcode = '42501';
  end if;
  return query
  select discussion.revision_id, count(*)::integer
  from private.discussions as discussion
  where discussion.page_id = p_page_id
    and discussion.revision_id is not null
    and discussion.deleted_at is null
    and private.can_see_discussion(discussion)
  group by discussion.revision_id;
end;
$function$;

GRANT EXECUTE ON FUNCTION "public"."revision_discussion_counts"(bigint) TO "authenticated";

GRANT EXECUTE ON FUNCTION "public"."revision_discussion_counts"(bigint) TO "service_role";

REVOKE ALL ON FUNCTION "public"."revision_discussion_counts"(bigint) FROM "postgres";

GRANT EXECUTE ON FUNCTION "public"."revision_discussion_counts"(bigint) TO "postgres";

REVOKE ALL ON FUNCTION "public"."revision_discussion_counts"(bigint) FROM PUBLIC, "anon";

-- 토론의 변경 표(`private.discussion_version`). 볼 수 없는 토론이면 NULL이다. 토론 화면이 5초마다 부르므로
-- 가볍게 둔다.
CREATE OR REPLACE FUNCTION public.get_discussion_version (
  p_discussion_id bigint
)
  RETURNS text
  LANGUAGE plpgsql
  STABLE
  SECURITY DEFINER
  SET search_path TO ''
  AS $function$
declare
  v_discussion private.discussions;
begin
  if not private.can_read() then
    raise exception 'membership verification required' using errcode = '42501';
  end if;
  select * into v_discussion from private.discussions where id = p_discussion_id;
  if v_discussion.id is null or not private.can_see_discussion(v_discussion) then
    return null;
  end if;
  return private.discussion_version(v_discussion);
end;
$function$;

GRANT EXECUTE ON FUNCTION "public"."get_discussion_version"(bigint) TO "authenticated";

GRANT EXECUTE ON FUNCTION "public"."get_discussion_version"(bigint) TO "service_role";

REVOKE ALL ON FUNCTION "public"."get_discussion_version"(bigint) FROM "postgres";

GRANT EXECUTE ON FUNCTION "public"."get_discussion_version"(bigint) TO "postgres";

REVOKE ALL ON FUNCTION "public"."get_discussion_version"(bigint) FROM PUBLIC, "anon";

-- 토론 하나와 글 전체. 볼 수 없는 토론은 없는 토론과 같다(WK006). `version`은 `get_discussion_version`과
-- 같은 값이다.
--
-- 글의 `state`는 `visible`·`withdrawn`(작성자가 거둠)·`hidden`(관리자가 숨김)이다. 보이지 않는 글의
-- 본문은 관리자에게만 준다. `mine`은 내가 쓴 글이다(거두기 단추). 토론의 `close_after`는 일반 회원이
-- 닫을 수 있게 되는 시각이고, `opened_by_me`면 그 전에도 닫을 수 있다.
CREATE OR REPLACE FUNCTION public.get_discussion (
  p_discussion_id bigint
)
  RETURNS jsonb
  LANGUAGE plpgsql
  STABLE
  SECURITY DEFINER
  SET search_path TO ''
  AS $function$
declare
  v_member_id bigint := private.current_member_id();
  v_is_admin boolean := private.is_admin();
  v_discussion private.discussions;
  v_page public.pages;
begin
  if v_member_id is null then
    raise exception 'membership verification required' using errcode = '42501';
  end if;
  select * into v_discussion from private.discussions where id = p_discussion_id;
  if v_discussion.id is null or not private.can_see_discussion(v_discussion) then
    raise exception 'discussion not found' using errcode = 'WK006';
  end if;
  select * into v_page from public.pages where id = v_discussion.page_id;

  return jsonb_build_object(
    'id', v_discussion.id,
    'page_id', v_page.id,
    'page_title', v_page.title,
    'title', v_discussion.title,
    'revision_id', v_discussion.revision_id,
    'is_open', v_discussion.closed_at is null,
    'created_at', v_discussion.created_at,
    'closed_at', v_discussion.closed_at,
    'close_after', v_discussion.opened_at + private.discussion_close_delay(),
    'opened_by_me', v_discussion.opened_by_member_id = v_member_id,
    'created_by_me', v_discussion.created_by_member_id = v_member_id,
    'deleted', v_discussion.deleted_at is not null,
    'version', private.discussion_version(v_discussion),
    'posts', coalesce((
      select jsonb_agg(
        jsonb_build_object(
          'id', post.id,
          'kind', post.kind,
          'author_name', post.author_name,
          'as_admin', post.as_admin,
          'state', case
            when post.withdrawn_at is not null then 'withdrawn'
            when post.hidden_at is not null then 'hidden'
            else 'visible'
          end,
          'body', case
            when (post.withdrawn_at is null and post.hidden_at is null) or v_is_admin then post.body
          end,
          'created_at', post.created_at,
          'mine', post.member_id = v_member_id
        )
        order by post.id
      )
      from private.discussion_posts as post
      where post.discussion_id = v_discussion.id
    ), '[]'::jsonb)
  );
end;
$function$;

GRANT EXECUTE ON FUNCTION "public"."get_discussion"(bigint) TO "authenticated";

GRANT EXECUTE ON FUNCTION "public"."get_discussion"(bigint) TO "service_role";

REVOKE ALL ON FUNCTION "public"."get_discussion"(bigint) FROM "postgres";

GRANT EXECUTE ON FUNCTION "public"."get_discussion"(bigint) TO "postgres";

REVOKE ALL ON FUNCTION "public"."get_discussion"(bigint) FROM PUBLIC, "anon";
