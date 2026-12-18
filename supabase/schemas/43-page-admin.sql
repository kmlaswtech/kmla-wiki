-- 선언적 스키마 정본. 이 파일을 먼저 고치고 `pnpm db:diff <이름>`으로 migration 초안을 만든 뒤 검토한다.
--
-- 문서와 판의 관리. 삭제·복구, 보호, 판 숨김.

SET check_function_bodies = false;

-- 문서를 삭제한다(숨긴다). 삭제 판을 그 관리자의 이름으로 쓴다. 문서의 판과 토론 글의 신고는 트리거가
-- 닫는다. 잠금, 검사, 기록은 부르는 쪽이 한다.
CREATE OR REPLACE FUNCTION private.delete_page_as_admin (
  p_page_id  bigint,
  p_admin_id bigint,
  p_body     jsonb,
  p_summary  text
)
  RETURNS void
  LANGUAGE plpgsql
  SECURITY DEFINER
  SET search_path TO ''
  AS $function$
begin
  perform private.write_revision(p_page_id, p_admin_id, p_body, p_summary, 'delete', true);
  update public.pages set deleted_at = now() where id = p_page_id;
end;
$function$;

REVOKE ALL ON FUNCTION "private"."delete_page_as_admin"(bigint, bigint, jsonb, text) FROM PUBLIC;

CREATE OR REPLACE FUNCTION public.delete_page (
  p_page_id bigint,
  p_reason  text
)
  RETURNS void
  LANGUAGE plpgsql
  SECURITY DEFINER
  SET search_path TO ''
  AS $function$
declare
  v_admin_id bigint := private.require_admin();
  v_reason text := private.require_reason(p_reason);
  v_page public.pages;
  v_body jsonb;
begin
  select * into v_page from public.pages where id = p_page_id for update;
  if v_page.id is null then
    raise exception 'page not found' using errcode = 'WK006';
  end if;
  if v_page.deleted_at is not null then
    raise exception 'already deleted' using errcode = 'WK011';
  end if;

  select body into v_body from public.revisions where id = v_page.current_revision_id;
  perform private.delete_page_as_admin(p_page_id, v_admin_id, coalesce(v_body, private.empty_doc()), v_reason);
  perform private.log_admin_action('delete_page', v_reason, v_page.title);
end;
$function$;

GRANT EXECUTE ON FUNCTION "public"."delete_page"(bigint, text) TO "authenticated";

GRANT EXECUTE ON FUNCTION "public"."delete_page"(bigint, text) TO "service_role";

REVOKE ALL ON FUNCTION "public"."delete_page"(bigint, text) FROM "postgres";

GRANT EXECUTE ON FUNCTION "public"."delete_page"(bigint, text) TO "postgres";

REVOKE ALL ON FUNCTION "public"."delete_page"(bigint, text) FROM PUBLIC, "anon";

CREATE OR REPLACE FUNCTION public.restore_page (
  p_page_id bigint,
  p_reason  text
)
  RETURNS void
  LANGUAGE plpgsql
  SECURITY DEFINER
  SET search_path TO ''
  AS $function$
declare
  v_admin_id bigint := private.require_admin();
  v_reason text := private.require_reason(p_reason);
  v_page public.pages;
  v_body jsonb;
begin
  select * into v_page from public.pages where id = p_page_id for update;
  if v_page.id is null then
    raise exception 'page not found' using errcode = 'WK006';
  end if;
  if v_page.deleted_at is null then
    raise exception 'not deleted' using errcode = 'WK011';
  end if;

  update public.pages set deleted_at = null where id = p_page_id;
  select body into v_body from public.revisions where id = v_page.current_revision_id;
  perform private.write_revision(p_page_id, v_admin_id, coalesce(v_body, private.empty_doc()), v_reason, 'restore', true);
  perform private.log_admin_action('restore_page', v_reason, v_page.title);
end;
$function$;

GRANT EXECUTE ON FUNCTION "public"."restore_page"(bigint, text) TO "authenticated";

GRANT EXECUTE ON FUNCTION "public"."restore_page"(bigint, text) TO "service_role";

REVOKE ALL ON FUNCTION "public"."restore_page"(bigint, text) FROM "postgres";

GRANT EXECUTE ON FUNCTION "public"."restore_page"(bigint, text) TO "postgres";

REVOKE ALL ON FUNCTION "public"."restore_page"(bigint, text) FROM PUBLIC, "anon";

CREATE OR REPLACE FUNCTION public.set_protection (
  p_page_id bigint,
  p_level   text,
  p_reason  text
)
  RETURNS void
  LANGUAGE plpgsql
  SECURITY DEFINER
  SET search_path TO ''
  AS $function$
declare
  v_reason text;
  v_page public.pages;
begin
  perform private.require_admin();
  v_reason := private.require_reason(p_reason);
  if p_level not in ('open', 'admin') then
    raise exception 'invalid protection level' using errcode = '22023';
  end if;

  select * into v_page from public.pages where id = p_page_id for update;
  if v_page.id is null then
    raise exception 'page not found' using errcode = 'WK006';
  end if;
  if v_page.protection = p_level then
    raise exception 'already at that level' using errcode = 'WK011';
  end if;

  update public.pages set protection = p_level where id = p_page_id;
  perform private.log_admin_action(
    case when p_level = 'admin' then 'protect' else 'unprotect' end, v_reason, v_page.title
  );
end;
$function$;

GRANT EXECUTE ON FUNCTION "public"."set_protection"(bigint, text, text) TO "authenticated";

GRANT EXECUTE ON FUNCTION "public"."set_protection"(bigint, text, text) TO "service_role";

REVOKE ALL ON FUNCTION "public"."set_protection"(bigint, text, text) FROM "postgres";

GRANT EXECUTE ON FUNCTION "public"."set_protection"(bigint, text, text) TO "postgres";

REVOKE ALL ON FUNCTION "public"."set_protection"(bigint, text, text) FROM PUBLIC, "anon";

-- 판을 숨긴다. 현재 판이면 먼저 그 앞의 보이는 판으로 되돌린다(그 관리자 이름의 새 판). 보이는 앞 판이
-- 없으면(문서의 첫 판이거나 앞 판이 모두 숨겨졌다) 빈 본문으로 문서를 삭제한다. 숨긴 내용이 삭제 판이나
-- 복구로 다시 나오지 않게 한다. 숨기기는 `set_revision_hidden`이 하고 기록한다. 신고는 트리거가 닫는다.
CREATE OR REPLACE FUNCTION public.revert_and_hide_revision (
  p_revision_id bigint,
  p_reason      text
)
  RETURNS void
  LANGUAGE plpgsql
  SECURITY DEFINER
  SET search_path TO ''
  AS $function$
declare
  v_admin_id bigint := private.require_admin();
  v_reason text := private.require_reason(p_reason);
  v_page public.pages;
  v_restore public.revisions;
begin
  select page.* into v_page
  from public.revisions as revision
  join public.pages as page on page.id = revision.page_id
  where revision.id = p_revision_id
  for update of page;
  if v_page.id is null then
    raise exception 'revision not found' using errcode = 'WK006';
  end if;

  if v_page.current_revision_id = p_revision_id then
    select * into v_restore
    from public.revisions as revision
    where revision.page_id = v_page.id and revision.id < p_revision_id and revision.hidden_at is null
    order by revision.id desc
    limit 1;
    if v_restore.id is null then
      perform private.delete_page_as_admin(v_page.id, v_admin_id, private.empty_doc(), v_reason);
      perform private.log_admin_action('delete_page', v_reason, v_page.title);
    else
      perform private.write_revision(
        v_page.id, v_admin_id, private.settle_redirect_body(v_page.title, v_restore.body),
        format('r%s 판으로 되돌림', v_restore.id), 'revert', true
      );
    end if;
  end if;

  perform public.set_revision_hidden(p_revision_id, true, v_reason);
end;
$function$;

GRANT EXECUTE ON FUNCTION "public"."revert_and_hide_revision"(bigint, text) TO "authenticated";

GRANT EXECUTE ON FUNCTION "public"."revert_and_hide_revision"(bigint, text) TO "service_role";

REVOKE ALL ON FUNCTION "public"."revert_and_hide_revision"(bigint, text) FROM "postgres";

GRANT EXECUTE ON FUNCTION "public"."revert_and_hide_revision"(bigint, text) TO "postgres";

REVOKE ALL ON FUNCTION "public"."revert_and_hide_revision"(bigint, text) FROM PUBLIC, "anon";

CREATE OR REPLACE FUNCTION public.set_revision_hidden (
  p_revision_id bigint,
  p_hidden      boolean,
  p_reason      text
)
  RETURNS void
  LANGUAGE plpgsql
  SECURITY DEFINER
  SET search_path TO ''
  AS $function$
declare
  v_reason text;
  v_revision public.revisions;
  v_page public.pages;
begin
  perform private.require_admin();
  v_reason := private.require_reason(p_reason);

  select * into v_revision from public.revisions where id = p_revision_id for update;
  if v_revision.id is null then
    raise exception 'revision not found' using errcode = 'WK006';
  end if;
  select * into v_page from public.pages where id = v_revision.page_id;

  if (v_revision.hidden_at is not null) = p_hidden then
    raise exception 'already in that state' using errcode = 'WK011';
  end if;
  if p_hidden and v_page.current_revision_id = p_revision_id then
    raise exception 'cannot hide the current revision' using errcode = 'WK012';
  end if;

  update public.revisions
     set hidden_at = case when p_hidden then now() end
   where id = p_revision_id;
  perform private.log_admin_action(
    case when p_hidden then 'hide_revision' else 'unhide_revision' end,
    v_reason, v_page.title, p_revision_id, v_revision.author_pseudonym
  );
end;
$function$;

GRANT EXECUTE ON FUNCTION "public"."set_revision_hidden"(bigint, boolean, text) TO "authenticated";

GRANT EXECUTE ON FUNCTION "public"."set_revision_hidden"(bigint, boolean, text) TO "service_role";

REVOKE ALL ON FUNCTION "public"."set_revision_hidden"(bigint, boolean, text) FROM "postgres";

GRANT EXECUTE ON FUNCTION "public"."set_revision_hidden"(bigint, boolean, text) TO "postgres";

REVOKE ALL ON FUNCTION "public"."set_revision_hidden"(bigint, boolean, text) FROM PUBLIC, "anon";
