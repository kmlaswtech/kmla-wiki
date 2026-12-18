-- 선언적 스키마 정본. 이 파일을 먼저 고치고 `pnpm db:diff <이름>`으로 migration 초안을 만든 뒤 검토한다.
--
-- 관리자와 관리 기록. 관리자 지정·해제·해제 되돌리기, 관리자 목록과 별명, 공개 관리 기록,
-- 다른 관리 파일(`41`~`43`)이 함께 쓰는 도우미(`require_admin` 등).

SET check_function_bodies = false;

-- 공개 관리 기록에 한 줄을 남긴다. 행위자는 공개 기록에 관리자 이름으로, private에 회원으로 남는다.
-- `p_target_handle`은 관리자 지정·해제·되돌리기의 대상 관리자 이름이다.
CREATE OR REPLACE FUNCTION private.log_admin_action (
  p_action      text,
  p_reason      text,
  p_page_title  text   DEFAULT NULL::text,
  p_revision_id bigint DEFAULT NULL::bigint,
  p_pseudonym   text   DEFAULT NULL::text,
  p_note        text   DEFAULT NULL::text,
  p_discussion_id bigint DEFAULT NULL::bigint,
  p_target_handle text DEFAULT NULL::text
)
  RETURNS bigint
  LANGUAGE plpgsql
  SECURITY DEFINER
  SET search_path TO ''
  AS $function$
declare
  v_log_id bigint;
  v_actor_id bigint := private.current_member_id();
begin
  insert into public.admin_log (
    action, page_title, revision_id, pseudonym, reason, note, discussion_id, actor_handle, target_handle
  )
  values (
    p_action, p_page_title, p_revision_id, p_pseudonym, p_reason, p_note, p_discussion_id,
    private.admin_handle_of(v_actor_id), p_target_handle
  )
  returning id into v_log_id;

  insert into private.admin_actions (admin_log_id, actor_member_id)
  values (v_log_id, v_actor_id);

  return v_log_id;
end;
$function$;

REVOKE ALL ON FUNCTION "private"."log_admin_action"(text, text, text, bigint, text, text, bigint, text) FROM PUBLIC;

-- ── 관리자 지정·해제 ─────────────────────────────────────────────────────────
-- 지정은 판 작성자 기준, 해제는 관리자 이름 기준이다. 최초 1명만 SQL로 지정한다
-- (`select private.promote_member(<회원 id>)`).
-- 해제한 사람은 판을 다시 찾을 수 없으므로, 이 기간 안에는 해제 기록으로 되돌린다.
CREATE OR REPLACE FUNCTION private.revocation_restore_window()
  RETURNS interval
  LANGUAGE sql
  IMMUTABLE
  SET search_path TO ''
  AS $function$
  select interval '7 days';
$function$;

REVOKE ALL ON FUNCTION "private"."revocation_restore_window"() FROM PUBLIC;

CREATE OR REPLACE FUNCTION private.next_admin_handle()
  RETURNS text
  LANGUAGE sql
  STABLE
  SECURITY DEFINER
  SET search_path TO ''
  AS $function$
  -- 처음 관리자가 되는 사람의 이름. 관리자 A, B, … Z, 그다음은 관리자 27, 28, …. 한 번 준 이름
  -- (`admin_handles`)은 다시 주지 않는다. 번호는 쓴 이름 수보다 하나 더 넓게 찾으므로 늘 빈 것이 있다.
  select coalesce(
    (
      select '관리자 ' || chr(code)
      from generate_series(ascii('A'), ascii('Z')) as code
      where not exists (
        select 1 from private.admin_handles as used where used.handle = '관리자 ' || chr(code)
      )
      order by code
      limit 1
    ),
    (
      select '관리자 ' || number
      from generate_series(27, 27 + (select count(*) from private.admin_handles)) as number
      where not exists (
        select 1 from private.admin_handles as used where used.handle = '관리자 ' || number
      )
      order by number
      limit 1
    )
  );
$function$;

REVOKE ALL ON FUNCTION "private"."next_admin_handle"() FROM PUBLIC;

-- 회원을 관리자로 만들고 그 이름을 돌려준다. 지정과 해제 되돌리기가 함께 쓴다. 전에 관리자였던
-- 사람은 그때 이름을 다시 받고, 처음이면 새 이름을 받는다. 잠금 순서(관리자 행 전체 → 대상 행)는
-- 여기에만 둔다. 확인은 잠근 뒤에 하므로 같은 새 이름을 동시에 고르지 않고, `ban_editor`(대상 행을
-- 잠금)와 겹쳐 차단된 관리자가 생기지 않는다.
CREATE OR REPLACE FUNCTION private.promote_member (
  p_member_id bigint
)
  RETURNS text
  LANGUAGE plpgsql
  SECURITY DEFINER
  SET search_path TO ''
  AS $function$
declare
  v_handle text;
begin
  perform 1 from private.members where is_admin for update;
  perform 1 from private.members where id = p_member_id for update;
  if exists (select 1 from private.members where id = p_member_id and is_admin) then
    raise exception 'already an admin' using errcode = 'WK011';
  end if;
  if private.member_is_banned(p_member_id) then
    raise exception 'target is banned' using errcode = 'WK002';
  end if;

  select handle into v_handle from private.admin_handles where member_id = p_member_id;
  if v_handle is null then
    v_handle := private.next_admin_handle();
    insert into private.admin_handles (handle, member_id) values (v_handle, p_member_id);
  end if;
  update private.members
     set is_admin = true, admin_handle = v_handle
   where id = p_member_id;
  return v_handle;
end;
$function$;

REVOKE ALL ON FUNCTION "private"."promote_member"(bigint) FROM PUBLIC;

-- ── 내부 도우미 ──────────────────────────────────────────────────────────────
CREATE OR REPLACE FUNCTION private.require_admin()
  RETURNS bigint
  LANGUAGE plpgsql
  STABLE
  SECURITY DEFINER
  SET search_path TO ''
  AS $function$
begin
  if not private.is_admin() then
    raise exception 'admin only' using errcode = '42501';
  end if;
  return private.current_member_id();
end;
$function$;

REVOKE ALL ON FUNCTION "private"."require_admin"() FROM PUBLIC;

CREATE OR REPLACE FUNCTION private.require_reason (
  p_reason text
)
  RETURNS text
  LANGUAGE plpgsql
  IMMUTABLE
  SET search_path TO ''
  AS $function$
declare
  v_reason text := btrim(coalesce(p_reason, ''));
begin
  if char_length(v_reason) < 2 or char_length(v_reason) > 300 then
    raise exception 'a reason is required' using errcode = 'WK014';
  end if;
  return v_reason;
end;
$function$;

REVOKE ALL ON FUNCTION "private"."require_reason"(text) FROM PUBLIC;

CREATE OR REPLACE FUNCTION private.revision_target (
  p_revision_id bigint
)
  RETURNS TABLE (
    member_id  bigint,
    pseudonym  text,
    page_id    bigint,
    page_title text
  )
  LANGUAGE sql
  STABLE
  SECURITY DEFINER
  SET search_path TO ''
  AS $function$
  select author.member_id, revision.author_pseudonym, page.id, page.title
  from public.revisions as revision
  join public.pages as page on page.id = revision.page_id
  join private.revision_authors as author on author.revision_id = revision.id
  where revision.id = p_revision_id;
$function$;

REVOKE ALL ON FUNCTION "private"."revision_target"(bigint) FROM PUBLIC;

-- 일반 사용자에게는 "관리자 N명"만 보인다.
CREATE OR REPLACE FUNCTION public.admin_count()
  RETURNS integer
  LANGUAGE sql
  STABLE
  SECURITY DEFINER
  SET search_path TO ''
  AS $function$
  select case when private.can_read()
    then (select count(*)::integer from private.members where is_admin)
  end;
$function$;

GRANT EXECUTE ON FUNCTION "public"."admin_count"() TO "authenticated";

GRANT EXECUTE ON FUNCTION "public"."admin_count"() TO "service_role";

REVOKE ALL ON FUNCTION "public"."admin_count"() FROM "postgres";

GRANT EXECUTE ON FUNCTION "public"."admin_count"() TO "postgres";

REVOKE ALL ON FUNCTION "public"."admin_count"() FROM PUBLIC, "anon";

CREATE OR REPLACE FUNCTION public.grant_admin (
  p_revision_id bigint,
  p_reason      text
)
  RETURNS void
  LANGUAGE plpgsql
  SECURITY DEFINER
  SET search_path TO ''
  AS $function$
declare
  v_reason text;
  v_target record;
  v_handle text;
begin
  perform private.require_admin();
  v_reason := private.require_reason(p_reason);

  select * into v_target from private.revision_target(p_revision_id);
  if v_target.member_id is null then
    raise exception 'revision not found' using errcode = 'WK006';
  end if;
  v_handle := private.promote_member(v_target.member_id);

  -- 새 관리자 이름만 남긴다. 근거 판의 가명과 문서를 남기면 그 가명이 관리자라는 것이 드러난다.
  perform private.log_admin_action('grant_admin', v_reason, p_target_handle => v_handle);
end;
$function$;

GRANT EXECUTE ON FUNCTION "public"."grant_admin"(bigint, text) TO "authenticated";

GRANT EXECUTE ON FUNCTION "public"."grant_admin"(bigint, text) TO "service_role";

REVOKE ALL ON FUNCTION "public"."grant_admin"(bigint, text) FROM "postgres";

GRANT EXECUTE ON FUNCTION "public"."grant_admin"(bigint, text) TO "postgres";

REVOKE ALL ON FUNCTION "public"."grant_admin"(bigint, text) FROM PUBLIC, "anon";

-- 관리자 목록. 관리자 이름과 별명만 돌려준다.
CREATE OR REPLACE FUNCTION public.list_admins()
  RETURNS TABLE (
    admin_handle   text,
    admin_nickname text,
    is_me          boolean
  )
  LANGUAGE plpgsql
  STABLE
  SECURITY DEFINER
  SET search_path TO ''
  AS $function$
begin
  perform private.require_admin();
  return query
  select member.admin_handle, member.admin_nickname, member.id = private.current_member_id()
  from private.members as member
  where member.is_admin
  order by member.admin_handle;
end;
$function$;

GRANT EXECUTE ON FUNCTION "public"."list_admins"() TO "authenticated";

GRANT EXECUTE ON FUNCTION "public"."list_admins"() TO "service_role";

REVOKE ALL ON FUNCTION "public"."list_admins"() FROM "postgres";

GRANT EXECUTE ON FUNCTION "public"."list_admins"() TO "postgres";

REVOKE ALL ON FUNCTION "public"."list_admins"() FROM PUBLIC, "anon";

-- 내 관리자 별명을 정하거나(빈 값이면) 지운다. 관리자끼리 서로를 알아보게 돕는 것이라 관리자
-- 목록에만 보인다. 공개 기록에 남기면 관리자 이름과 별명이 함께 공개되므로 기록하지 않는다.
CREATE OR REPLACE FUNCTION public.set_admin_nickname (
  p_nickname text
)
  RETURNS void
  LANGUAGE plpgsql
  SECURITY DEFINER
  SET search_path TO ''
  AS $function$
declare
  v_member_id bigint := private.require_admin();
  v_nickname text := nullif(btrim(p_nickname), '');
begin
  if not private.is_valid_admin_nickname(v_nickname) then
    raise exception 'invalid admin nickname' using errcode = 'WK021';
  end if;

  -- 동시에 해제되었으면 아무것도 바꾸지 않는다(해제가 별명을 지운다).
  update private.members set admin_nickname = v_nickname
  where id = v_member_id and is_admin;
end;
$function$;

GRANT EXECUTE ON FUNCTION "public"."set_admin_nickname"(text) TO "authenticated";

GRANT EXECUTE ON FUNCTION "public"."set_admin_nickname"(text) TO "service_role";

REVOKE ALL ON FUNCTION "public"."set_admin_nickname"(text) FROM "postgres";

GRANT EXECUTE ON FUNCTION "public"."set_admin_nickname"(text) TO "postgres";

REVOKE ALL ON FUNCTION "public"."set_admin_nickname"(text) FROM PUBLIC, "anon";

CREATE OR REPLACE FUNCTION public.revoke_admin (
  p_admin_handle text,
  p_reason       text
)
  RETURNS void
  LANGUAGE plpgsql
  SECURITY DEFINER
  SET search_path TO ''
  AS $function$
declare
  v_reason text;
  v_member_id bigint;
begin
  perform private.require_admin();
  v_reason := private.require_reason(p_reason);

  -- 동시에 서로를 해제해 관리자가 0명이 되는 일을 막는다.
  perform 1 from private.members where is_admin for update;

  select id into v_member_id from private.members
  where admin_handle = p_admin_handle and is_admin;
  if v_member_id is null then
    raise exception 'admin not found' using errcode = 'WK006';
  end if;
  if (select count(*) from private.members where is_admin) <= 1 then
    raise exception 'cannot revoke the last admin' using errcode = 'WK013';
  end if;

  update private.members
     set is_admin = false, admin_handle = null, admin_nickname = null
   where id = v_member_id;
  -- 잘못 해제했을 때 되돌릴 수 있게 대상을 남긴다. 공개 기록에는 관리자 이름만 있다.
  insert into private.admin_revocations (admin_log_id, member_id, admin_handle)
  values (
    private.log_admin_action('revoke_admin', v_reason, p_target_handle => p_admin_handle),
    v_member_id, p_admin_handle
  );
end;
$function$;

GRANT EXECUTE ON FUNCTION "public"."revoke_admin"(text, text) TO "authenticated";

GRANT EXECUTE ON FUNCTION "public"."revoke_admin"(text, text) TO "service_role";

REVOKE ALL ON FUNCTION "public"."revoke_admin"(text, text) FROM "postgres";

GRANT EXECUTE ON FUNCTION "public"."revoke_admin"(text, text) TO "postgres";

REVOKE ALL ON FUNCTION "public"."revoke_admin"(text, text) FROM PUBLIC, "anon";

-- 되돌릴 수 있는 해제 목록(관리자 전용). 관리자 이름과 공개 기록 ID만 돌려준다. 차단된
-- 사람은 되돌릴 수 없으므로 보여 주지 않는다.
CREATE OR REPLACE FUNCTION public.list_restorable_revocations()
  RETURNS TABLE (
    admin_log_id     bigint,
    admin_handle     text,
    reason           text,
    restorable_until timestamp with time zone
  )
  LANGUAGE plpgsql
  STABLE
  SECURITY DEFINER
  SET search_path TO ''
  AS $function$
begin
  perform private.require_admin();
  return query
  select revocation.admin_log_id, revocation.admin_handle, revocation.reason,
         revocation.restorable_until
  from private.restorable_revocations as revocation
  where not private.member_is_banned(revocation.member_id)
  order by revocation.admin_log_id desc;
end;
$function$;

GRANT EXECUTE ON FUNCTION "public"."list_restorable_revocations"() TO "authenticated";

GRANT EXECUTE ON FUNCTION "public"."list_restorable_revocations"() TO "service_role";

REVOKE ALL ON FUNCTION "public"."list_restorable_revocations"() FROM "postgres";

GRANT EXECUTE ON FUNCTION "public"."list_restorable_revocations"() TO "postgres";

REVOKE ALL ON FUNCTION "public"."list_restorable_revocations"() FROM PUBLIC, "anon";

-- 해제를 되돌린다. 같은 사람을 같은 이름으로 다시 관리자로 만든다.
CREATE OR REPLACE FUNCTION public.restore_revoked_admin (
  p_admin_log_id bigint,
  p_reason       text
)
  RETURNS void
  LANGUAGE plpgsql
  SECURITY DEFINER
  SET search_path TO ''
  AS $function$
declare
  v_reason text;
  v_revocation record;
  v_revoked_at timestamp with time zone;
  v_handle text;
begin
  perform private.require_admin();
  v_reason := private.require_reason(p_reason);

  select member_id into v_revocation
  from private.restorable_revocations
  where admin_log_id = p_admin_log_id;
  if not found then
    select log.created_at into v_revoked_at
    from private.admin_revocations as revocation
    join public.admin_log as log on log.id = revocation.admin_log_id
    where revocation.admin_log_id = p_admin_log_id;
    if v_revoked_at is null then
      raise exception 'revocation not found' using errcode = 'WK006';
    elsif v_revoked_at <= now() - private.revocation_restore_window() then
      raise exception 'too late to restore' using errcode = 'WK020';
    end if;
    -- 이미 되돌렸거나, 다시 지정됐거나, 같은 사람의 더 최근 해제가 있다.
    raise exception 'already restored' using errcode = 'WK011';
  end if;

  -- 이름은 `admin_handles`가 그 사람 것으로 남겨 두었다. 동시에 되돌리거나 차단하면
  -- `promote_member`가 잠근 뒤 확인해 거절한다.
  v_handle := private.promote_member(v_revocation.member_id);
  update private.admin_revocations
     set restored_at = now()
   where admin_log_id = p_admin_log_id;

  -- 지정과 같이 가명은 남기지 않는다. 어느 해제를 되돌렸는지와 관리자 이름만 남긴다.
  perform private.log_admin_action(
    'restore_admin', v_reason, p_note => '기록 #' || p_admin_log_id, p_target_handle => v_handle
  );
end;
$function$;

GRANT EXECUTE ON FUNCTION "public"."restore_revoked_admin"(bigint, text) TO "authenticated";

GRANT EXECUTE ON FUNCTION "public"."restore_revoked_admin"(bigint, text) TO "service_role";

REVOKE ALL ON FUNCTION "public"."restore_revoked_admin"(bigint, text) FROM "postgres";

GRANT EXECUTE ON FUNCTION "public"."restore_revoked_admin"(bigint, text) TO "postgres";

REVOKE ALL ON FUNCTION "public"."restore_revoked_admin"(bigint, text) FROM PUBLIC, "anon";

-- ── 공개 기록 ────────────────────────────────────────────────────────────────
CREATE TABLE "public"."admin_log" (
  "id"          bigint                   GENERATED ALWAYS AS IDENTITY NOT NULL,
  "action"      text                     NOT NULL,
  -- 대상 문서의 그때 제목. 문서가 이동·삭제돼도 기록은 읽을 수 있어야 한다.
  "page_title"  text,
  "revision_id" bigint,
  -- 근거가 된 판의 가명(그 문서에서의). 관리자 지정·해제에는 남기지 않는다.
  "pseudonym"   text,
  "reason"      text                     NOT NULL,
  -- 기간, 보호 등급 같은 덧붙임.
  "note"        text,
  "created_at"  timestamp with time zone NOT NULL DEFAULT now(),
  -- 대상 토론. 토론 글 숨기기, 토론 지우기, 관리자로 일찍 닫기에 남긴다.
  "discussion_id" bigint,
  -- 조치한 관리자의 이름(`관리자 B`). 한 사람의 잘못을 모든 관리자의 잘못으로 보지 않게 공개한다.
  -- 이름을 공개하기 전의 기록과 회원이 아닌 곳(SQL)에서 한 조치는 비어 있다.
  "actor_handle"  text,
  -- 관리자 지정·해제·되돌리기의 대상 관리자 이름. 가명과는 잇지 않는다.
  "target_handle" text,
  CONSTRAINT "admin_log_action"
    CHECK
    ((action = ANY (ARRAY['ban'::text, 'lift_ban'::text, 'grant_admin'::text, 'revoke_admin'::text, 'protect'::text, 'unprotect'::text, 'delete_page'::text, 'restore_page'::text,
    'hide_revision'::text, 'unhide_revision'::text, 'view_author_edits'::text, 'change_ban'::text, 'bulk_revert'::text, 'restore_admin'::text,
    'hide_discussion_post'::text, 'unhide_discussion_post'::text, 'delete_discussion'::text, 'restore_discussion'::text, 'close_discussion_early'::text]))),
  CONSTRAINT "admin_log_pkey" PRIMARY KEY (id)
);

ALTER TABLE "public"."admin_log"
  ENABLE ROW LEVEL SECURITY;

CREATE POLICY "admin_log_select" ON "public"."admin_log"
  FOR SELECT
  TO "authenticated"
  USING (( SELECT private.can_read() AS can_read));

REVOKE ALL ON SEQUENCE "public"."admin_log_id_seq" FROM "postgres";

GRANT SELECT, UPDATE, USAGE ON SEQUENCE "public"."admin_log_id_seq" TO "postgres";

REVOKE ALL ON SEQUENCE "public"."admin_log_id_seq" FROM "service_role";

GRANT SELECT, UPDATE, USAGE ON SEQUENCE "public"."admin_log_id_seq" TO "service_role";

GRANT DELETE, INSERT, MAINTAIN, REFERENCES, SELECT, TRIGGER, TRUNCATE, UPDATE ON TABLE "public"."admin_log" TO "service_role";

REVOKE ALL ON TABLE "public"."admin_log" FROM "authenticated";

GRANT SELECT ON TABLE "public"."admin_log" TO "authenticated";

REVOKE ALL ON TABLE "public"."admin_log" FROM "postgres";

GRANT DELETE, INSERT, MAINTAIN, REFERENCES, SELECT, TRIGGER, TRUNCATE, UPDATE ON TABLE "public"."admin_log" TO "postgres";

REVOKE ALL ON TABLE "public"."admin_log" FROM "anon";

REVOKE ALL ON SEQUENCE "public"."admin_log_id_seq" FROM "anon";

REVOKE ALL ON SEQUENCE "public"."admin_log_id_seq" FROM "authenticated";

-- ── private ──────────────────────────────────────────────────────────────────
-- 누가 한 조치인지(회원). 감사용이고 화면에는 내지 않는다. 화면에는 `admin_log.actor_handle`을 낸다.
CREATE TABLE "private"."admin_actions" (
  "admin_log_id"    bigint NOT NULL,
  "actor_member_id" bigint,
  CONSTRAINT "admin_actions_pkey" PRIMARY KEY (admin_log_id),
  CONSTRAINT "admin_actions_actor_member_id_fkey" FOREIGN KEY (actor_member_id) REFERENCES private.members(id) ON DELETE SET NULL,
  CONSTRAINT "admin_actions_admin_log_id_fkey" FOREIGN KEY (admin_log_id) REFERENCES public.admin_log(id) ON DELETE CASCADE
);

ALTER TABLE "private"."admin_actions"
  ENABLE ROW LEVEL SECURITY;

-- 관리자 해제의 대상. 되돌리기(`restore_revoked_admin`)에만 쓴다.
CREATE TABLE "private"."admin_revocations" (
  "admin_log_id" bigint                   NOT NULL,
  "member_id"    bigint                   NOT NULL,
  "admin_handle" text                     NOT NULL,
  "restored_at"  timestamp with time zone,
  CONSTRAINT "admin_revocations_pkey" PRIMARY KEY (admin_log_id),
  CONSTRAINT "admin_revocations_admin_log_id_fkey" FOREIGN KEY (admin_log_id) REFERENCES public.admin_log(id) ON DELETE CASCADE,
  CONSTRAINT "admin_revocations_member_id_fkey" FOREIGN KEY (member_id) REFERENCES private.members(id) ON DELETE CASCADE
);

ALTER TABLE "private"."admin_revocations"
  ENABLE ROW LEVEL SECURITY;

-- 지금 되돌릴 수 있는 해제. 목록과 되돌리기가 모두 이것만 읽는다. 기간 안이고, 되돌리지 않았고,
-- 그 사람이 지금 관리자가 아닌 해제 중 사람마다 가장 최근 것 하나다.
CREATE VIEW "private"."restorable_revocations" AS
  SELECT DISTINCT ON (revocation.member_id)
    revocation.admin_log_id,
    revocation.member_id,
    revocation.admin_handle,
    log.reason,
    log.created_at + private.revocation_restore_window() AS restorable_until
  FROM private.admin_revocations revocation
  JOIN public.admin_log log ON log.id = revocation.admin_log_id
  JOIN private.members member ON member.id = revocation.member_id
  WHERE revocation.restored_at IS NULL
    AND log.created_at > now() - private.revocation_restore_window()
    AND NOT member.is_admin
  ORDER BY revocation.member_id, revocation.admin_log_id DESC;
