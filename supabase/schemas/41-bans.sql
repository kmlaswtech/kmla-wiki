-- 선언적 스키마 정본. 이 파일을 먼저 고치고 `pnpm db:diff <이름>`으로 migration 초안을 만든 뒤 검토한다.
--
-- 차단. 차단·기간 바꾸기·해제 RPC와 공개 차단 내역(`ban_log`).

SET check_function_bodies = false;

-- 차단 길이에서 끝나는 시각을 낸다. NULL은 기한 없음이다. 서버 시계로 세고, 개월은 Postgres가 그
-- 달의 마지막 날로 맞춘다(1월 31일 + 1개월 = 2월 28일).
CREATE OR REPLACE FUNCTION private.ban_end (
  p_length interval
)
  RETURNS timestamp with time zone
  LANGUAGE plpgsql
  STABLE
  SET search_path TO ''
  AS $function$
begin
  if p_length is null then
    return null;
  end if;
  if p_length < interval '1 hour' or now() + p_length > now() + interval '10 years' then
    raise exception 'invalid ban length' using errcode = 'WK017';
  end if;
  return now() + p_length;
end;
$function$;

REVOKE ALL ON FUNCTION "private"."ban_end"(interval) FROM PUBLIC;

-- 공개 기록의 덧붙임. 학교 시간(KST)으로 적는다.
CREATE OR REPLACE FUNCTION private.ban_end_note (
  p_ends_at timestamptz
)
  RETURNS text
  LANGUAGE sql
  STABLE
  SET search_path TO ''
  AS $function$
  select case
    when p_ends_at is null then '기한 없음'
    else to_char(p_ends_at at time zone 'Asia/Seoul', 'YYYY-MM-DD HH24:MI') || '까지'
  end;
$function$;

REVOKE ALL ON FUNCTION "private"."ban_end_note"(timestamp with time zone) FROM PUBLIC;

-- `p_length`가 NULL이면 기한 없음.
CREATE OR REPLACE FUNCTION public.ban_editor (
  p_revision_id bigint,
  p_length      interval,
  p_reason      text
)
  RETURNS bigint
  LANGUAGE plpgsql
  SECURITY DEFINER
  SET search_path TO ''
  AS $function$
declare
  v_admin_id bigint := private.require_admin();
  v_reason text := private.require_reason(p_reason);
  v_ends_at timestamptz := private.ban_end(p_length);
  v_target record;
  v_ban_log_id bigint;
begin

  select * into v_target from private.revision_target(p_revision_id);
  if v_target.member_id is null then
    raise exception 'revision not found' using errcode = 'WK006';
  end if;
  -- `promote_member`와 같은 행을 잠근다. 확인과 차단 사이에 관리자가 되지 않게 한다.
  perform 1 from private.members where id = v_target.member_id for update;
  if exists (select 1 from private.members where id = v_target.member_id and is_admin) then
    raise exception 'target is an admin' using errcode = 'WK010';
  end if;
  if private.member_is_banned(v_target.member_id) then
    raise exception 'already banned' using errcode = 'WK011';
  end if;

  insert into public.ban_log (pseudonym, page_title, revision_id, ends_at, reason)
  values (v_target.pseudonym, v_target.page_title, p_revision_id, v_ends_at, v_reason)
  returning id into v_ban_log_id;

  insert into private.bans (member_id, ends_at, reason, created_by_member_id, ban_log_id)
  values (v_target.member_id, v_ends_at, v_reason, v_admin_id, v_ban_log_id);

  perform private.log_admin_action(
    'ban', v_reason, v_target.page_title, p_revision_id, v_target.pseudonym,
    private.ban_end_note(v_ends_at)
  );
  return v_ban_log_id;
end;
$function$;

GRANT EXECUTE ON FUNCTION "public"."ban_editor"(bigint, interval, text) TO "authenticated";

GRANT EXECUTE ON FUNCTION "public"."ban_editor"(bigint, interval, text) TO "service_role";

REVOKE ALL ON FUNCTION "public"."ban_editor"(bigint, interval, text) FROM "postgres";

GRANT EXECUTE ON FUNCTION "public"."ban_editor"(bigint, interval, text) TO "postgres";

REVOKE ALL ON FUNCTION "public"."ban_editor"(bigint, interval, text) FROM PUBLIC, "anon";

-- 판 작성자가 전에 받은 차단 수(관리자 전용). 차단 창이 기간을 정하는 데 쓴다. `total`은 끝났거나
-- 해제한 차단이고, 진행 중인 차단은 `active`로 따로 알린다. 해제한 차단은 잘못 건 것일 수 있어
-- `lifted`로 따로 센다. 횟수만 돌려주고 가명·문서는 돌려주지 않는다. 같은 사람 편집 조회보다 적게
-- 드러내므로 관리 기록에 남기지 않는다.
CREATE OR REPLACE FUNCTION public.ban_history (
  p_revision_id bigint
)
  RETURNS TABLE (
    total  integer,
    lifted integer,
    active boolean
  )
  LANGUAGE plpgsql
  STABLE
  SECURITY DEFINER
  SET search_path TO ''
  AS $function$
declare
  v_member_id bigint;
begin
  perform private.require_admin();
  select target.member_id into v_member_id from private.revision_target(p_revision_id) as target;
  if v_member_id is null then
    raise exception 'revision not found' using errcode = 'WK006';
  end if;
  return query
    select
      (count(*) filter (where ban.lifted_at is not null or ban.ends_at <= now()))::integer,
      (count(*) filter (where ban.lifted_at is not null))::integer,
      private.member_is_banned(v_member_id)
    from private.bans as ban
    where ban.member_id = v_member_id;
end;
$function$;

GRANT EXECUTE ON FUNCTION "public"."ban_history"(bigint) TO "authenticated";

GRANT EXECUTE ON FUNCTION "public"."ban_history"(bigint) TO "service_role";

REVOKE ALL ON FUNCTION "public"."ban_history"(bigint) FROM "postgres";

GRANT EXECUTE ON FUNCTION "public"."ban_history"(bigint) TO "postgres";

REVOKE ALL ON FUNCTION "public"."ban_history"(bigint) FROM PUBLIC, "anon";

-- 진행 중인 차단의 기간을 지금부터 다시 정한다(연장, 단축, 기한 없음으로). 해제했다 다시 차단하지
-- 않아도 된다.
CREATE OR REPLACE FUNCTION public.change_ban_end (
  p_ban_log_id bigint,
  p_length     interval,
  p_reason     text
)
  RETURNS void
  LANGUAGE plpgsql
  SECURITY DEFINER
  SET search_path TO ''
  AS $function$
declare
  v_reason text;
  v_ends_at timestamptz;
  v_log public.ban_log;
begin
  perform private.require_admin();
  v_reason := private.require_reason(p_reason);
  v_ends_at := private.ban_end(p_length);
  v_log := private.lock_active_ban(p_ban_log_id);
  if v_log.ends_at is null and v_ends_at is null then
    raise exception 'already without end' using errcode = 'WK011';
  end if;

  update public.ban_log set ends_at = v_ends_at where id = p_ban_log_id;
  update private.bans set ends_at = v_ends_at where ban_log_id = p_ban_log_id;

  perform private.log_admin_action(
    'change_ban', v_reason, v_log.page_title, v_log.revision_id, v_log.pseudonym,
    private.ban_end_note(v_ends_at)
  );
end;
$function$;

GRANT EXECUTE ON FUNCTION "public"."change_ban_end"(bigint, interval, text) TO "authenticated";

GRANT EXECUTE ON FUNCTION "public"."change_ban_end"(bigint, interval, text) TO "service_role";

REVOKE ALL ON FUNCTION "public"."change_ban_end"(bigint, interval, text) FROM "postgres";

GRANT EXECUTE ON FUNCTION "public"."change_ban_end"(bigint, interval, text) TO "postgres";

REVOKE ALL ON FUNCTION "public"."change_ban_end"(bigint, interval, text) FROM PUBLIC, "anon";

CREATE OR REPLACE FUNCTION public.lift_ban (
  p_ban_log_id bigint,
  p_reason     text
)
  RETURNS void
  LANGUAGE plpgsql
  SECURITY DEFINER
  SET search_path TO ''
  AS $function$
declare
  v_admin_id bigint := private.require_admin();
  v_reason text := private.require_reason(p_reason);
  v_log public.ban_log := private.lock_active_ban(p_ban_log_id);
begin
  update public.ban_log set lifted_at = now() where id = p_ban_log_id;
  update private.bans
     set lifted_at = now(), lifted_by_member_id = v_admin_id
   where ban_log_id = p_ban_log_id;

  perform private.log_admin_action(
    'lift_ban', v_reason, v_log.page_title, v_log.revision_id, v_log.pseudonym
  );
end;
$function$;

GRANT EXECUTE ON FUNCTION "public"."lift_ban"(bigint, text) TO "authenticated";

GRANT EXECUTE ON FUNCTION "public"."lift_ban"(bigint, text) TO "service_role";

REVOKE ALL ON FUNCTION "public"."lift_ban"(bigint, text) FROM "postgres";

GRANT EXECUTE ON FUNCTION "public"."lift_ban"(bigint, text) TO "postgres";

REVOKE ALL ON FUNCTION "public"."lift_ban"(bigint, text) FROM PUBLIC, "anon";

-- 차단 내역. 근거가 된 문서의 가명으로만 공개한다. 효과는 모든 문서에 미친다.
CREATE TABLE "public"."ban_log" (
  "id"          bigint                   GENERATED ALWAYS AS IDENTITY NOT NULL,
  "pseudonym"   text                     NOT NULL,
  "page_title"  text                     NOT NULL,
  "revision_id" bigint,
  "starts_at"   timestamp with time zone NOT NULL DEFAULT now(),
  "ends_at"     timestamp with time zone,
  "reason"      text                     NOT NULL,
  "lifted_at"   timestamp with time zone,
  CONSTRAINT "ban_log_pkey" PRIMARY KEY (id)
);

ALTER TABLE "public"."ban_log"
  ENABLE ROW LEVEL SECURITY;

CREATE POLICY "ban_log_select" ON "public"."ban_log"
  FOR SELECT
  TO "authenticated"
  USING (( SELECT private.can_read() AS can_read));

REVOKE ALL ON SEQUENCE "public"."ban_log_id_seq" FROM "postgres";

GRANT SELECT, UPDATE, USAGE ON SEQUENCE "public"."ban_log_id_seq" TO "postgres";

REVOKE ALL ON SEQUENCE "public"."ban_log_id_seq" FROM "service_role";

GRANT SELECT, UPDATE, USAGE ON SEQUENCE "public"."ban_log_id_seq" TO "service_role";

GRANT DELETE, INSERT, MAINTAIN, REFERENCES, SELECT, TRIGGER, TRUNCATE, UPDATE ON TABLE "public"."ban_log" TO "service_role";

REVOKE ALL ON TABLE "public"."ban_log" FROM "authenticated";

GRANT SELECT ON TABLE "public"."ban_log" TO "authenticated";

REVOKE ALL ON TABLE "public"."ban_log" FROM "postgres";

GRANT DELETE, INSERT, MAINTAIN, REFERENCES, SELECT, TRIGGER, TRUNCATE, UPDATE ON TABLE "public"."ban_log" TO "postgres";

REVOKE ALL ON TABLE "public"."ban_log" FROM "anon";

REVOKE ALL ON SEQUENCE "public"."ban_log_id_seq" FROM "anon";

REVOKE ALL ON SEQUENCE "public"."ban_log_id_seq" FROM "authenticated";

-- 진행 중인 차단 기록을 잠그고 돌려준다. 없으면 WK006, 이미 끝났거나 해제됐으면 WK011.
CREATE OR REPLACE FUNCTION private.lock_active_ban (
  p_ban_log_id bigint
)
  RETURNS public.ban_log
  LANGUAGE plpgsql
  SECURITY DEFINER
  SET search_path TO ''
  AS $function$
declare
  v_log public.ban_log;
begin
  select * into v_log from public.ban_log where id = p_ban_log_id for update;
  if v_log.id is null then
    raise exception 'ban not found' using errcode = 'WK006';
  end if;
  if v_log.lifted_at is not null or (v_log.ends_at is not null and v_log.ends_at <= now()) then
    raise exception 'ban is not active' using errcode = 'WK011';
  end if;
  return v_log;
end;
$function$;

REVOKE ALL ON FUNCTION "private"."lock_active_ban"(bigint) FROM PUBLIC;

-- 이 파일의 테이블을 가리키는 외래 키. 참조하는 테이블이 앞 파일에 있거나 서로를 참조하므로 두 테이블이
-- 모두 생긴 뒤에 붙인다.

ALTER TABLE "private"."bans"
  ADD CONSTRAINT "bans_ban_log_id_fkey" FOREIGN KEY (ban_log_id) REFERENCES public.ban_log(id) ON DELETE SET NULL;
