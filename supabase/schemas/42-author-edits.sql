-- 선언적 스키마 정본. 이 파일을 먼저 고치고 `pnpm db:diff <이름>`으로 migration 초안을 만든 뒤 검토한다.
--
-- 같은 사람의 다른 편집. 조회 허가(`author_lookups`)와 그 허가로 하는 조회·일괄 되돌리기.

SET check_function_bodies = false;

-- 같은 사람의 다른 편집을 보는 허가를 연다. 사유를 받고 공개 기록에 남긴다. 허가는 10분 동안
-- 이 관리자에게만 유효하고, 화면에는 사람 대신 이 허가의 ID만 간다. 같은 사람에 대해 2분 넘게 남은
-- 허가가 있으면 그것을 돌려주고 다시 기록하지 않는다. 곧 끝날 허가는 다시 쓰지 않고 새로 연다.
CREATE OR REPLACE FUNCTION public.open_author_lookup (
  p_revision_id bigint,
  p_reason      text
)
  RETURNS uuid
  LANGUAGE plpgsql
  SECURITY DEFINER
  SET search_path TO ''
  AS $function$
declare
  v_admin_id bigint := private.require_admin();
  v_reason text := private.require_reason(p_reason);
  v_target record;
  v_lookup_id uuid;
begin
  select * into v_target from private.revision_target(p_revision_id);
  if v_target.member_id is null then
    raise exception 'revision not found' using errcode = 'WK006';
  end if;

  v_lookup_id := private.reusable_lookup(v_admin_id, v_target.member_id);
  if v_lookup_id is not null then
    return v_lookup_id;
  end if;

  insert into private.author_lookups (admin_member_id, target_member_id, source_revision_id, admin_log_id)
  values (
    v_admin_id, v_target.member_id, p_revision_id,
    private.log_admin_action(
      'view_author_edits', v_reason, v_target.page_title, p_revision_id, v_target.pseudonym
    )
  )
  returning id into v_lookup_id;
  return v_lookup_id;
end;
$function$;

GRANT EXECUTE ON FUNCTION "public"."open_author_lookup"(bigint, text) TO "authenticated";

GRANT EXECUTE ON FUNCTION "public"."open_author_lookup"(bigint, text) TO "service_role";

REVOKE ALL ON FUNCTION "public"."open_author_lookup"(bigint, text) FROM "postgres";

GRANT EXECUTE ON FUNCTION "public"."open_author_lookup"(bigint, text) TO "postgres";

REVOKE ALL ON FUNCTION "public"."open_author_lookup"(bigint, text) FROM PUBLIC, "anon";

-- 이 판을 쓴 사람에 대해 내가 연, 다시 쓸 수 있는 허가. 없으면 NULL. 사유를 적고 연 허가로 돌아가는
-- 길이라 기록을 남기지 않는다. 다른 사람의 허가나 새 허가는 만들지 않는다.
CREATE OR REPLACE FUNCTION public.find_author_lookup (
  p_revision_id bigint
)
  RETURNS uuid
  LANGUAGE plpgsql
  STABLE
  SECURITY DEFINER
  SET search_path TO ''
  AS $function$
declare
  v_admin_id bigint := private.require_admin();
  v_target record;
begin
  select * into v_target from private.revision_target(p_revision_id);
  if v_target.member_id is null then
    return null;
  end if;
  return private.reusable_lookup(v_admin_id, v_target.member_id);
end;
$function$;

GRANT EXECUTE ON FUNCTION "public"."find_author_lookup"(bigint) TO "authenticated";

GRANT EXECUTE ON FUNCTION "public"."find_author_lookup"(bigint) TO "service_role";

REVOKE ALL ON FUNCTION "public"."find_author_lookup"(bigint) FROM "postgres";

GRANT EXECUTE ON FUNCTION "public"."find_author_lookup"(bigint) TO "postgres";

REVOKE ALL ON FUNCTION "public"."find_author_lookup"(bigint) FROM PUBLIC, "anon";

-- 내가 연, 아직 유효한 조회 허가. 근거 판의 문서와 가명은 허가를 열 때의 공개 기록에서 가져온다.
CREATE OR REPLACE FUNCTION public.list_my_author_lookups()
  RETURNS TABLE (
    lookup_id          uuid,
    source_revision_id bigint,
    page_title         text,
    pseudonym          text,
    expires_at         timestamp with time zone
  )
  LANGUAGE plpgsql
  STABLE
  SECURITY DEFINER
  SET search_path TO ''
  AS $function$
declare
  v_admin_id bigint := private.require_admin();
begin
  return query
  select lookup.id, lookup.source_revision_id, log.page_title, log.pseudonym, lookup.expires_at
  from private.author_lookups as lookup
  left join public.admin_log as log on log.id = lookup.admin_log_id
  where lookup.admin_member_id = v_admin_id
    and lookup.expires_at > now()
  order by lookup.expires_at desc;
end;
$function$;

GRANT EXECUTE ON FUNCTION "public"."list_my_author_lookups"() TO "authenticated";

GRANT EXECUTE ON FUNCTION "public"."list_my_author_lookups"() TO "service_role";

REVOKE ALL ON FUNCTION "public"."list_my_author_lookups"() FROM "postgres";

GRANT EXECUTE ON FUNCTION "public"."list_my_author_lookups"() TO "postgres";

REVOKE ALL ON FUNCTION "public"."list_my_author_lookups"() FROM PUBLIC, "anon";

-- 허가의 근거 판과 끝나는 시각. 근거 판의 문서, 가명, 상태도 돌려준다. 근거 판이 목록의 앞쪽에 없어도
-- 화면이 "이 사람에 대한 조치"를 보일 수 있게 한다.
CREATE OR REPLACE FUNCTION public.get_author_lookup (
  p_lookup_id text
)
  RETURNS TABLE (
    source_revision_id bigint,
    expires_at         timestamp with time zone,
    page_title         text,
    pseudonym          text,
    hidden_at          timestamp with time zone,
    is_current         boolean
  )
  LANGUAGE plpgsql
  STABLE
  SECURITY DEFINER
  SET search_path TO ''
  AS $function$
declare
  v_lookup private.author_lookups;
begin
  perform private.require_admin();
  v_lookup := private.author_lookup(p_lookup_id);
  return query
  select
    v_lookup.source_revision_id, v_lookup.expires_at, page.title, revision.author_pseudonym,
    revision.hidden_at, revision.id = page.current_revision_id
  from public.revisions as revision
  join public.pages as page on page.id = revision.page_id
  where revision.id = v_lookup.source_revision_id;
  -- 판은 지우지 않으므로 보통은 생기지 않는다. 생기면 다른 허가 문제처럼 다시 조회하게 한다.
  if not found then
    raise exception 'lookup source missing' using errcode = 'WK016';
  end if;
end;
$function$;

GRANT EXECUTE ON FUNCTION "public"."get_author_lookup"(text) TO "authenticated";

GRANT EXECUTE ON FUNCTION "public"."get_author_lookup"(text) TO "service_role";

REVOKE ALL ON FUNCTION "public"."get_author_lookup"(text) FROM "postgres";

GRANT EXECUTE ON FUNCTION "public"."get_author_lookup"(text) TO "postgres";

REVOKE ALL ON FUNCTION "public"."get_author_lookup"(text) FROM PUBLIC, "anon";

-- 유효한 허가로만 읽는다. 사유와 기록은 허가를 열 때 이미 남았다. 조치 뒤에는 화면이 이미 불러온 만큼
-- (`p_limit`, 500까지) 한 번에 다시 읽는다.
CREATE OR REPLACE FUNCTION public.list_author_edits (
  p_lookup_id          text,
  p_before_revision_id bigint  DEFAULT NULL::bigint,
  p_limit              integer DEFAULT 50
)
  RETURNS TABLE (
    revision_id        bigint,
    page_id            bigint,
    page_title         text,
    pseudonym          text,
    kind               text,
    summary            text,
    text_added         integer,
    text_removed       integer,
    created_at         timestamp with time zone,
    parent_revision_id bigint,
    is_current         boolean,
    hidden_at          timestamp with time zone,
    page_deleted       boolean
  )
  LANGUAGE plpgsql
  STABLE
  SECURITY DEFINER
  SET search_path TO ''
  AS $function$
declare
  v_target_id bigint;
begin
  perform private.require_admin();
  v_target_id := (private.author_lookup(p_lookup_id)).target_member_id;

  return query
  select
    revision.id, page.id, page.title, revision.author_pseudonym, revision.kind, revision.summary,
    revision.text_added, revision.text_removed, revision.created_at, revision.parent_revision_id,
    revision.id = page.current_revision_id, revision.hidden_at, page.deleted_at is not null
  from private.revision_authors as author
  join public.revisions as revision on revision.id = author.revision_id
  join public.pages as page on page.id = revision.page_id
  where author.member_id = v_target_id
    and (p_before_revision_id is null or revision.id < p_before_revision_id)
  order by revision.id desc
  limit least(greatest(coalesce(p_limit, 50), 1), 500);
end;
$function$;

GRANT EXECUTE ON FUNCTION "public"."list_author_edits"(text, bigint, integer) TO "authenticated";

GRANT EXECUTE ON FUNCTION "public"."list_author_edits"(text, bigint, integer) TO "service_role";

REVOKE ALL ON FUNCTION "public"."list_author_edits"(text, bigint, integer) FROM "postgres";

GRANT EXECUTE ON FUNCTION "public"."list_author_edits"(text, bigint, integer) TO "postgres";

REVOKE ALL ON FUNCTION "public"."list_author_edits"(text, bigint, integer) FROM PUBLIC, "anon";

-- 일괄 되돌리기의 문서별 계획. 대상이 `p_from_revision_id`부터 쓴 판을 걷어 낸다. 문서마다 그 판들을
-- 뺀 마지막 판(대상이 쓰지 않았거나 시작점보다 앞선 판)으로 돌아간다. 그런 판이 없으면 대상이 범위
-- 안에서 만든 문서라 삭제한다. `p_page_ids`가 있으면 그 문서만 본다.
--
-- status:
--   revert    현재 판이 대상의 판이다. 되돌린다.
--   delete    돌아갈 판이 없다. 삭제한다.
--   same      되돌려도 본문이 같다(이동만 했거나 스스로 되돌렸다). 할 일이 없다.
--   clean     다른 사람이 이미 대상의 첫 편집 앞 본문으로 되돌렸다. 할 일이 없다.
--   hidden    돌아갈 판이 숨긴 판이다. 숨긴 내용을 새 판으로 다시 공개하지 않도록 건너뛴다.
--   conflict  대상의 편집 뒤에 다른 사람이 편집했다. 건너뛴다.
--   deleted   이미 삭제된 문서다. 건너뛴다.
-- kept_count: 되돌려도 남는 대상의 편집 수. 대상의 편집 사이에 다른 사람의 판이 끼어 있으면, 돌아갈
-- 판(다른 사람의 판)에 대상의 앞선 편집이 들어 있다.
-- move_leftover: 대상의 이동이 옛 이름에 남긴 넘겨주기다(이동 판과 같은 트랜잭션에서 생겼다). 지우면
-- 옮겨진 문서를 옛 이름으로 다시 옮기는 길이 막히지 않지만, 화면은 처음에 고르지 않는다.
CREATE OR REPLACE FUNCTION private.bulk_revert_plan (
  p_target_id        bigint,
  p_from_revision_id bigint,
  p_page_ids         bigint[] DEFAULT NULL::bigint[]
)
  RETURNS TABLE (
    page_id             bigint,
    page_title          text,
    current_revision_id bigint,
    restore_revision_id bigint,
    edit_count          integer,
    kept_count          integer,
    has_move            boolean,
    move_leftover       boolean,
    status              text
  )
  LANGUAGE sql
  STABLE
  SECURITY DEFINER
  SET search_path TO ''
  AS $function$
  with bad as materialized (
    select revision.id, revision.page_id, revision.kind
    from private.revision_authors as author
    join public.revisions as revision on revision.id = author.revision_id
    where author.member_id = p_target_id
      and revision.id >= coalesce(p_from_revision_id, 0)
      and (p_page_ids is null or revision.page_id = any (p_page_ids))
  ),
  touched as (
    select bad.page_id, min(bad.id) as first_bad_id from bad group by bad.page_id
  ),
  planned as (
    select
      page.id, page.title, page.current_revision_id, page.deleted_at,
      exists (select 1 from bad where bad.id = page.current_revision_id) as current_is_bad,
      -- 대상의 판이 아닌 마지막 판. 판 색인(`revisions_page_idx`)을 최신부터 읽어 처음 만나는 판이다.
      (
        select revision.id from public.revisions as revision
        where revision.page_id = page.id
          and not exists (select 1 from bad where bad.id = revision.id)
        order by revision.id desc
        limit 1
      ) as restore_id,
      -- 대상의 첫 편집 바로 앞 판. 현재 본문이 이것과 같으면 누군가 이미 되돌렸다.
      (
        select revision.id from public.revisions as revision
        where revision.page_id = page.id and revision.id < touched.first_bad_id
        order by revision.id desc
        limit 1
      ) as before_id
    from touched
    join public.pages as page on page.id = touched.page_id
  ),
  -- 되돌리면 걷어 낼 판(`removed`)과 남는 판. 충돌이나 삭제된 문서면 이 문서에서 대상이 쓴 판 전부를
  -- 걷어 낼 판으로 센다(보이기만 한다).
  counted as (
    select
      planned.id as page_id,
      count(*) filter (where flag.removed)::integer as edit_count,
      count(*) filter (where not flag.removed)::integer as kept_count,
      coalesce(bool_or(bad.kind = 'move') filter (where flag.removed), false) as has_move
    from planned
    join bad on bad.page_id = planned.id
    cross join lateral (
      select planned.deleted_at is not null
          or not planned.current_is_bad
          or bad.id > coalesce(planned.restore_id, 0) as removed
    ) as flag
    group by planned.id
  )
  select
    planned.id,
    planned.title,
    planned.current_revision_id,
    planned.restore_id,
    counted.edit_count,
    counted.kept_count,
    counted.has_move,
    -- 이동이 남긴 넘겨주기: 문서의 첫 판이 대상의 이동 판과 같은 트랜잭션(같은 시각)에 쓰였다.
    -- 대상의 판만 시각 색인(`revision_authors_member_idx`)으로 찾는다.
    case when planned.restore_id is null then exists (
      select 1
      from public.revisions as first_revision
      join private.revision_authors as mover
        on mover.member_id = p_target_id and mover.created_at = first_revision.created_at
      join public.revisions as moved on moved.id = mover.revision_id and moved.kind = 'move'
      where first_revision.id = (
          select min(revision.id) from public.revisions as revision where revision.page_id = planned.id
        )
    ) else false end,
    case
      when planned.deleted_at is not null then 'deleted'
      when not planned.current_is_bad then
        -- 같은 문서의 두 판은 블록 id가 같으면 본문이 같다(블록은 문서마다 내용이 같으면 한 행이다).
        case when before_rev.head_id = current_rev.head_id and before_rev.block_ids = current_rev.block_ids
          then 'clean' else 'conflict' end
      when planned.restore_id is null then 'delete'
      when restore_rev.hidden_at is not null then 'hidden'
      when private.settle_redirect_body(planned.title, private.revision_body(restore_rev.id)) = private.revision_body(current_rev.id) then 'same'
      else 'revert'
    end
  from planned
  join counted on counted.page_id = planned.id
  left join public.revisions as current_rev on current_rev.id = planned.current_revision_id
  left join public.revisions as restore_rev on restore_rev.id = planned.restore_id
  left join public.revisions as before_rev on before_rev.id = planned.before_id
  order by planned.current_revision_id desc;
$function$;

REVOKE ALL ON FUNCTION "private"."bulk_revert_plan"(bigint, bigint, bigint[]) FROM PUBLIC;

-- 일괄 되돌리기 미리보기. 기록을 남기지 않는다. `p_from_revision_id`가 NULL이면 대상의 모든 편집이다.
CREATE OR REPLACE FUNCTION public.preview_bulk_revert (
  p_lookup_id          text,
  p_from_revision_id   bigint DEFAULT NULL::bigint
)
  RETURNS TABLE (
    page_id             bigint,
    page_title          text,
    current_revision_id bigint,
    restore_revision_id bigint,
    edit_count          integer,
    kept_count          integer,
    has_move            boolean,
    move_leftover       boolean,
    status              text
  )
  LANGUAGE plpgsql
  STABLE
  SECURITY DEFINER
  SET search_path TO ''
  AS $function$
declare
  v_target_id bigint;
begin
  perform private.require_admin();
  v_target_id := (private.author_lookup(p_lookup_id)).target_member_id;
  return query
  select * from private.bulk_revert_plan(v_target_id, p_from_revision_id)
  limit 500;
end;
$function$;

GRANT EXECUTE ON FUNCTION "public"."preview_bulk_revert"(text, bigint) TO "authenticated";

GRANT EXECUTE ON FUNCTION "public"."preview_bulk_revert"(text, bigint) TO "service_role";

REVOKE ALL ON FUNCTION "public"."preview_bulk_revert"(text, bigint) FROM "postgres";

GRANT EXECUTE ON FUNCTION "public"."preview_bulk_revert"(text, bigint) TO "postgres";

REVOKE ALL ON FUNCTION "public"."preview_bulk_revert"(text, bigint) FROM PUBLIC, "anon";

-- 일괄 되돌리기 실행. `p_items`는 `[{"page_id": 1, "current_revision_id": 2}, …]`이고, 현재 판은
-- 미리보기 때 본 값이다. 계획은 문서를 잠근 뒤 서버가 다시 세운다. 그 사이 현재 판이 바뀌었거나 할
-- 일이 없는 문서는 건너뛴다(`skipped`). 판은 그 관리자의 이름으로 쓰고, 공개 기록에는 한 줄만 남긴다.
CREATE OR REPLACE FUNCTION public.bulk_revert (
  p_lookup_id        text,
  p_from_revision_id bigint,
  p_items            jsonb,
  p_reason           text
)
  RETURNS TABLE (
    page_id    bigint,
    page_title text,
    outcome    text
  )
  LANGUAGE plpgsql
  SECURITY DEFINER
  SET search_path TO ''
  AS $function$
declare
  v_admin_id bigint := private.require_admin();
  v_reason text := private.require_reason(p_reason);
  v_lookup private.author_lookups;
  v_expected jsonb;
  v_page_ids bigint[];
  v_plan record;
  v_body jsonb;
  v_source record;
  v_reverted integer := 0;
  v_deleted integer := 0;
begin
  v_lookup := private.author_lookup(p_lookup_id);
  if jsonb_typeof(p_items) is distinct from 'array' then
    raise exception 'items must be an array' using errcode = '22023';
  end if;

  -- 문서 id → 미리보기 때의 현재 판.
  select
    coalesce(jsonb_object_agg(item ->> 'page_id', item -> 'current_revision_id'), '{}'::jsonb),
    coalesce(array_agg(distinct (item ->> 'page_id')::bigint), '{}')
  into v_expected, v_page_ids
  from jsonb_array_elements(p_items) as item;
  if cardinality(v_page_ids) = 0 then
    raise exception 'nothing to save' using errcode = 'WK007';
  end if;
  if cardinality(v_page_ids) > 200 then
    raise exception 'too many pages' using errcode = 'WK018';
  end if;

  -- 문서를 id 순서로 잠근다. 다른 저장이나 다른 일괄 되돌리기와 서로를 기다리지 않게 한다.
  perform 1 from public.pages as page where page.id = any (v_page_ids) order by page.id for update;

  for v_plan in
    select * from private.bulk_revert_plan(v_lookup.target_member_id, p_from_revision_id, v_page_ids) as plan
    order by plan.page_id
  loop
    page_id := v_plan.page_id;
    page_title := v_plan.page_title;
    if (v_expected ->> v_plan.page_id::text)::bigint is distinct from v_plan.current_revision_id
       or v_plan.status not in ('revert', 'delete') then
      outcome := 'skipped';
    elsif v_plan.status = 'revert' then
      v_body := private.settle_redirect_body(
        v_plan.page_title, private.revision_body(v_plan.restore_revision_id)
      );
      perform private.write_revision(
        v_plan.page_id, v_admin_id, v_body,
        format('r%s 판으로 되돌림: 일괄 되돌리기', v_plan.restore_revision_id), 'revert', true
      );
      v_reverted := v_reverted + 1;
      outcome := 'reverted';
      -- 걷어 낸 판(돌아갈 판 뒤의 대상의 판)에 걸린 신고를 닫는다.
      perform private.close_reports(array(
        select author.revision_id
        from private.revision_authors as author
        join public.revisions as revision on revision.id = author.revision_id
        where author.member_id = v_lookup.target_member_id
          and revision.page_id = v_plan.page_id
          and revision.id >= coalesce(p_from_revision_id, 0)
          and revision.id > v_plan.restore_revision_id
      ));
    else
      -- `delete_page`와 같다. 현재 본문 그대로 삭제 판을 쓰고 숨긴다. 관리자가 복구할 수 있다.
      v_body := private.revision_body(v_plan.current_revision_id);
      perform private.delete_page_as_admin(v_plan.page_id, v_admin_id, v_body, '일괄 되돌리기로 삭제');
      v_deleted := v_deleted + 1;
      outcome := 'deleted';
    end if;
    return next;
  end loop;

  if v_reverted + v_deleted > 0 then
    select * into v_source from private.revision_target(v_lookup.source_revision_id);
    perform private.log_admin_action(
      'bulk_revert', v_reason, v_source.page_title, v_lookup.source_revision_id, v_source.pseudonym,
      format('문서 %s개 되돌림, %s개 삭제', v_reverted, v_deleted)
    );
  end if;
end;
$function$;

GRANT EXECUTE ON FUNCTION "public"."bulk_revert"(text, bigint, jsonb, text) TO "authenticated";

GRANT EXECUTE ON FUNCTION "public"."bulk_revert"(text, bigint, jsonb, text) TO "service_role";

REVOKE ALL ON FUNCTION "public"."bulk_revert"(text, bigint, jsonb, text) FROM "postgres";

GRANT EXECUTE ON FUNCTION "public"."bulk_revert"(text, bigint, jsonb, text) TO "postgres";

REVOKE ALL ON FUNCTION "public"."bulk_revert"(text, bigint, jsonb, text) FROM PUBLIC, "anon";

-- 같은 사람의 다른 편집을 보는 허가. 대상(member)은 여기에만 있고 화면에는 `id`만 간다. 끝난
-- 행도 지우지 않는다. 누가 언제 누구를 봤는지의 감사 기록이라, 회원 행이 지워져도 행은 남긴다.
CREATE TABLE "private"."author_lookups" (
  "id"                 uuid                     NOT NULL DEFAULT gen_random_uuid(),
  "admin_member_id"    bigint,
  "target_member_id"   bigint,
  "source_revision_id" bigint                   NOT NULL,
  "admin_log_id"       bigint,
  "created_at"         timestamp with time zone NOT NULL DEFAULT now(),
  "expires_at"         timestamp with time zone NOT NULL DEFAULT (now() + '00:10:00'::interval),
  CONSTRAINT "author_lookups_pkey" PRIMARY KEY (id),
  CONSTRAINT "author_lookups_admin_member_id_fkey" FOREIGN KEY (admin_member_id) REFERENCES private.members(id) ON DELETE SET NULL,
  CONSTRAINT "author_lookups_target_member_id_fkey" FOREIGN KEY (target_member_id) REFERENCES private.members(id) ON DELETE SET NULL,
  CONSTRAINT "author_lookups_admin_log_id_fkey" FOREIGN KEY (admin_log_id) REFERENCES public.admin_log(id) ON DELETE SET NULL
);

ALTER TABLE "private"."author_lookups"
  ENABLE ROW LEVEL SECURITY;

CREATE INDEX author_lookups_admin_target_idx ON private.author_lookups USING btree (admin_member_id, target_member_id, expires_at);

-- 같은 관리자, 같은 사람에 대해 2분 넘게 남은 허가. 곧 끝날 허가는 다시 쓰지 않는다.
CREATE OR REPLACE FUNCTION private.reusable_lookup (
  p_admin_id  bigint,
  p_target_id bigint
)
  RETURNS uuid
  LANGUAGE sql
  STABLE
  SECURITY DEFINER
  SET search_path TO ''
  AS $function$
  select lookup.id
  from private.author_lookups as lookup
  where lookup.admin_member_id = p_admin_id
    and lookup.target_member_id = p_target_id
    and lookup.expires_at > now() + interval '2 minutes'
  order by lookup.expires_at desc
  limit 1;
$function$;

REVOKE ALL ON FUNCTION "private"."reusable_lookup"(bigint, bigint) FROM PUBLIC;

-- 관리자 본인이 연, 아직 유효한 조회 허가. 없거나, 끝났거나, ID 꼴이 아니면(손으로 고친 주소) WK016.
CREATE OR REPLACE FUNCTION private.author_lookup (
  p_lookup_id text
)
  RETURNS private.author_lookups
  LANGUAGE plpgsql
  STABLE
  SECURITY DEFINER
  SET search_path TO ''
  AS $function$
declare
  v_lookup private.author_lookups;
begin
  begin
    select * into v_lookup
    from private.author_lookups as lookup
    where lookup.id = p_lookup_id::uuid
      and lookup.admin_member_id = private.current_member_id()
      and lookup.expires_at > now();
  exception when invalid_text_representation then
    v_lookup := null;
  end;
  if v_lookup.id is null then
    raise exception 'lookup expired' using errcode = 'WK016';
  end if;
  return v_lookup;
end;
$function$;

REVOKE ALL ON FUNCTION "private"."author_lookup"(text) FROM PUBLIC;
