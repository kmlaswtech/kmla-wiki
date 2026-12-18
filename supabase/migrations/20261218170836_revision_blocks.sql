SET local check_function_bodies = off;

-- 판의 본문을 블록으로 나눠 저장한다. 순서: 새 표와 열(null 허용) → 함수 → 백필 → not null → 옛 열 지우기.
-- 옛 열(`body`, `body_text`)은 백필이 읽으므로 이 파일 끝에서 지운다.

CREATE TABLE "private"."blocks" (
  "id"      bigint GENERATED ALWAYS AS IDENTITY NOT NULL,
  "page_id" bigint NOT NULL,
  "hash"    bytea  NOT NULL,
  "body"    jsonb  NOT NULL,
  CONSTRAINT "blocks_page_hash_unique" UNIQUE (page_id, hash),
  CONSTRAINT "blocks_pkey" PRIMARY KEY (id)
);

ALTER TABLE "private"."blocks"
  ENABLE ROW LEVEL SECURITY;

CREATE TABLE "public"."page_texts" (
  "page_id"   bigint NOT NULL,
  "body_text" text   NOT NULL,
  CONSTRAINT "page_texts_pkey" PRIMARY KEY (page_id)
);

ALTER TABLE "public"."page_texts"
  ENABLE ROW LEVEL SECURITY;

REVOKE ALL ON TABLE "public"."page_texts" FROM "anon";

ALTER TABLE "public"."revisions"
  ADD COLUMN "head_id" bigint;

ALTER TABLE "public"."revisions"
  ADD COLUMN "block_ids" bigint[];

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

CREATE OR REPLACE FUNCTION private.doc_text (
  p_body jsonb
)
  RETURNS text
  LANGUAGE plpgsql
  IMMUTABLE
  SET search_path TO ''
  AS $function$
declare
  v_type text := p_body ->> 'type';
  v_separator text;
  v_out text;
  v_children text;
begin
  if jsonb_typeof(p_body) is distinct from 'object' then
    return '';
  end if;
  case v_type
    when 'text' then return coalesce(p_body ->> 'text', '');
    when 'hardBreak' then return E'\n';
    else null;
  end case;

  -- 이미지·영상은 내용(캡션 노드)의 글자만 보인다. 대체 텍스트는 보이지 않는다.
  v_separator := case when v_type in ('paragraph', 'heading', 'codeBlock', 'footnote', 'caption') then '' else E'\n' end;
  -- 접기는 제목도 보이는 글자다.
  v_out := case when v_type = 'fold' then nullif(p_body -> 'attrs' ->> 'title', '') end;
  -- 자식 글자는 한 번에 잇는다. 하나씩 덧붙이면 글이 길수록 앞부분을 거듭 복사한다.
  -- 문서 안에 들어간 doc 노드는 화면에 그리지 않으므로 그 안의 글자도 읽지 않는다.
  if jsonb_typeof(p_body -> 'content') = 'array' then
    select string_agg(private.doc_text(child.value), v_separator order by child.position)
    into v_children
    from jsonb_array_elements(p_body -> 'content') with ordinality as child (value, position)
    where child.value ->> 'type' is distinct from 'doc';
    v_out := case when v_out is null then v_children
                  when v_children is null then v_out
                  else v_out || v_separator || v_children end;
  end if;
  -- 각주 내용은 앞 글자와 띄어 둔다(검색에서 앞 낱말과 붙지 않게).
  if v_type = 'footnote' then
    return ' ' || coalesce(v_out, '');
  end if;
  -- 캡션 앞뒤의 빈칸은 화면에서 보이지 않는다.
  if v_type = 'caption' then
    return btrim(coalesce(v_out, ''));
  end if;
  -- 프로필도 보이는 글자다(검색, 문서 길이). 문서 보기처럼 본문 앞에 둔다.
  if v_type = 'doc' and jsonb_typeof(p_body -> 'attrs' -> 'profile') = 'array' then
    -- 블록 사이는 본문과 같이 줄바꿈이다. 문서 노드를 새로 만들지 않는다(`jsonb_build_object`는 STABLE).
    select string_agg(private.doc_text(block.value), E'\n' order by block.position)
    into v_children
    from jsonb_array_elements(p_body -> 'attrs' -> 'profile') with ordinality as block (value, position)
    where block.value ->> 'type' is distinct from 'doc';
    v_out := case when coalesce(v_children, '') = '' then v_out
                  when coalesce(v_out, '') = '' then v_children
                  else v_children || E'\n' || v_out end;
  end if;
  return coalesce(v_out, '');
end;
$function$;

CREATE OR REPLACE FUNCTION private.revision_body (
  p_revision_id bigint
)
  RETURNS jsonb
  LANGUAGE plpgsql
  STABLE
  SECURITY DEFINER
  SET search_path TO ''
  AS $function$
declare
  v_head jsonb;
  v_block_ids bigint[];
  v_content jsonb;
  v_count integer;
begin
  select head.body, revision.block_ids into v_head, v_block_ids
  from public.revisions as revision
  left join private.blocks as head on head.id = revision.head_id
  where revision.id = p_revision_id;
  if not found then
    return null;
  end if;

  select coalesce(jsonb_agg(block.body order by item.position), '[]'::jsonb), count(*)
  into v_content, v_count
  from unnest(v_block_ids) with ordinality as item (id, position)
  join private.blocks as block on block.id = item.id;

  -- 블록에는 외래 키가 없다. 빠진 블록이 있으면 잘린 본문을 돌려주지 않고 멈춘다. 잘린 본문이 되돌리기나
  -- 이동으로 새 판이 되는 것을 막는다.
  if v_head is null or v_count <> cardinality(v_block_ids) then
    raise exception 'revision % has missing blocks', p_revision_id;
  end if;
  return v_head || jsonb_build_object('content', v_content);
end;
$function$;

CREATE OR REPLACE FUNCTION private.store_blocks (
  p_page_id bigint,
  p_content jsonb
)
  RETURNS bigint[]
  LANGUAGE plpgsql
  SECURITY DEFINER
  SET search_path TO ''
  AS $function$
begin
  if jsonb_typeof(p_content) is distinct from 'array' then
    raise exception 'invalid body' using errcode = 'WK012';
  end if;

  insert into private.blocks (page_id, hash, body)
  select distinct p_page_id, sha256(convert_to(item.value::text, 'UTF8')), item.value
  from jsonb_array_elements(p_content) as item (value)
  on conflict (page_id, hash) do nothing;

  return coalesce((
    select array_agg(block.id order by item.position)
    from jsonb_array_elements(p_content) with ordinality as item (value, position)
    join private.blocks as block
      on block.page_id = p_page_id and block.hash = sha256(convert_to(item.value::text, 'UTF8'))
  ), '{}'::bigint[]);
end;
$function$;

CREATE OR REPLACE FUNCTION private.write_revision (
  p_page_id   bigint,
  p_member_id bigint,
  p_body      jsonb,
  p_summary   text,
  p_kind      text,
  p_as_admin  boolean DEFAULT false
)
  RETURNS bigint
  LANGUAGE plpgsql
  SECURITY DEFINER
  SET search_path TO ''
  AS $function$
declare
  v_parent_id bigint;
  v_parent_text text;
  v_revision_id bigint;
  v_text text := private.doc_text(p_body);
  v_change record;
begin
  select page.current_revision_id, current_text.body_text
  into v_parent_id, v_parent_text
  from public.pages as page
  left join public.page_texts as current_text on current_text.page_id = page.id
  where page.id = p_page_id;
  v_change := private.text_change(v_parent_text, v_text);

  insert into public.revisions (
    page_id, parent_revision_id, head_id, block_ids, summary, author_pseudonym, kind,
    text_size, text_added, text_removed
  )
  values (
    p_page_id,
    v_parent_id,
    (private.store_blocks(p_page_id, jsonb_build_array(p_body - 'content')))[1],
    private.store_blocks(p_page_id, p_body -> 'content'),
    coalesce(btrim(p_summary), ''),
    case when p_as_admin then private.admin_handle_of(p_member_id) else private.pseudonym_for(p_page_id, p_member_id) end,
    p_kind,
    private.text_length(v_text),
    v_change.added,
    v_change.removed
  )
  returning id into v_revision_id;

  insert into private.revision_authors (revision_id, member_id)
  values (v_revision_id, p_member_id);

  insert into public.page_texts (page_id, body_text)
  values (p_page_id, v_text)
  on conflict (page_id) do update set body_text = excluded.body_text;

  -- 본문에서 뽑는 일은 한 번만 한다. 넘겨주기 대상과 나머지 참조를 같은 결과에서 나눈다.
  delete from public.page_refs where from_page_id = p_page_id;
  with refs as materialized (
    select ref.kind, ref.target from private.extract_refs(p_body) as ref
  ),
  updated as (
    update public.pages
       set current_revision_id = v_revision_id,
           updated_at = now(),
           redirect_target = (select refs.target from refs where refs.kind = 'redirect' limit 1)
     where id = p_page_id
  )
  insert into public.page_refs (from_page_id, kind, target_key)
  select distinct p_page_id, refs.kind, lower(refs.target)
  from refs
  where refs.kind <> 'redirect';

  return v_revision_id;
end;
$function$;

CREATE OR REPLACE FUNCTION public.body (
  p_revision public.revisions
)
  RETURNS jsonb
  LANGUAGE sql
  STABLE
  SECURITY DEFINER
  SET search_path TO ''
  AS $function$
  select private.revision_body(revision.id)
  from public.revisions as revision
  join public.pages as page on page.id = revision.page_id
  where revision.id = p_revision.id
    and private.can_read()
    and (revision.hidden_at is null or private.is_admin())
    and (page.deleted_at is null or private.is_admin());
$function$;

REVOKE ALL ON FUNCTION "public"."body"(public.revisions) FROM PUBLIC, "anon";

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

  v_body := private.revision_body(v_page.current_revision_id);
  perform private.delete_page_as_admin(p_page_id, v_admin_id, coalesce(v_body, private.empty_doc()), v_reason);
  perform private.log_admin_action('delete_page', v_reason, v_page.title);
end;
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
      exit when v_page.redirect_key is null;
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
         or exists (
           select 1 from public.revisions as revision
           join private.blocks as head on head.id = revision.head_id
           where revision.page_id = v_taken.id
             and coalesce(head.body -> 'attrs' ->> 'redirect', '') = ''
         )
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

CREATE OR REPLACE FUNCTION public.resolve_body (
  p_body jsonb
)
  RETURNS jsonb
  LANGUAGE sql
  STABLE
  SET search_path TO ''
  AS $function$
  with body_refs as (
    select ref.kind, lower(ref.target) as target_key
    from private.extract_refs(p_body) as ref
  ),
  template_ids as (
    select page.id, page.title, page.title_key, page.current_revision_id
    from private.body_template_ids(p_body) as template (id)
    join public.pages as page on page.id = template.id
  ),
  all_refs as (
    select body_refs.kind, body_refs.target_key from body_refs
    union
    select ref.kind, ref.target_key
    from template_ids
    join public.page_refs as ref on ref.from_page_id = template_ids.id
  )
  select jsonb_build_object(
    'templates', coalesce((
      select jsonb_agg(jsonb_build_object('title', template_ids.title, 'body', public.body(revision)))
      from template_ids
      join public.revisions as revision on revision.id = template_ids.current_revision_id
    ), '[]'::jsonb),
    'existing', coalesce((
      select jsonb_agg(distinct page.title_key)
      from all_refs
      join public.pages as page on page.title_key = all_refs.target_key
      where all_refs.kind in ('link', 'category')
    ), '[]'::jsonb)
  );
$function$;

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
  v_body := private.revision_body(v_page.current_revision_id);
  perform private.write_revision(p_page_id, v_admin_id, coalesce(v_body, private.empty_doc()), v_reason, 'restore', true);
  perform private.log_admin_action('restore_page', v_reason, v_page.title);
end;
$function$;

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
        v_page.id, v_admin_id, private.settle_redirect_body(v_page.title, private.revision_body(v_restore.id)),
        format('r%s 판으로 되돌림', v_restore.id), 'revert', true
      );
    end if;
  end if;

  perform public.set_revision_hidden(p_revision_id, true, v_reason);
end;
$function$;

CREATE OR REPLACE FUNCTION public.revert_page (
  p_revision_id bigint,
  p_summary     text   DEFAULT ''::text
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
  v_target public.revisions;
  v_page public.pages;
  v_current_body jsonb;
  v_body jsonb;
  v_summary text;
begin
  select * into v_target from public.revisions as revision where revision.id = p_revision_id;
  -- 숨긴 판은 관리자만 되살릴 수 있다. 없는 판과 같은 오류로 답해 존재를 알리지 않는다.
  if v_target.id is null or (v_target.hidden_at is not null and not private.is_admin()) then
    raise exception 'revision not found' using errcode = 'WK006';
  end if;

  select * into v_page from public.pages as page where page.id = v_target.page_id for update;
  perform private.check_page_writable(v_page);
  -- 옛 넘겨주기 판이면 지금의 최종 문서로 바꿔 되살린다(`save_revision`과 같다). 본문 규칙
  -- (`check_redirect_body`)은 보지 않는다. 규칙 이전에 저장된 판도 되돌릴 수 있게 한다.
  v_body := private.settle_redirect_body(v_page.title, private.revision_body(v_target.id));

  v_current_body := private.revision_body(v_page.current_revision_id);
  if v_current_body = v_body then
    raise exception 'nothing to save' using errcode = 'WK007';
  end if;

  v_summary := format('r%s 판으로 되돌림', p_revision_id)
    || case when btrim(coalesce(p_summary, '')) <> '' then ': ' || btrim(p_summary) else '' end;
  perform private.check_write_limits(v_member_id, v_body, v_summary);

  page_id := v_page.id;
  title := v_page.title;
  revision_id := private.write_revision(v_page.id, v_member_id, v_body, v_summary, 'revert');
  return next;
end;
$function$;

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

CREATE OR REPLACE FUNCTION public.search_pages (
  p_query text,
  p_limit integer DEFAULT 30
)
  RETURNS TABLE (
    title            text,
    matched_redirect text,
    snippet          text,
    rank             smallint
  )
  LANGUAGE sql
  STABLE
  SET search_path TO ''
  AS $function$
  with query as (
    select lower(btrim(regexp_replace(coalesce(p_query, ''), '[[:space:]]+', ' ', 'g'))) as needle
  ),
  texts as (
    select page.id, current_text.body_text as body
    from public.pages as page
    join public.page_texts as current_text on current_text.page_id = page.id
    where page.deleted_at is null and page.redirect_key is null
  ),
  hits as (
    -- 제목
    select page.id, page.title, null::text as matched_redirect,
      case
        when page.title_key = query.needle then 0
        when page.title_key like query.needle || '%' then 1
        else 2
      end as rank
    from public.pages as page, query
    where page.deleted_at is null and page.redirect_key is null
      and strpos(page.title_key, query.needle) > 0
    union all
    -- 넘겨주기 이름
    select target.id, target.title, page.title, 3
    from public.pages as page
    join public.pages as target on target.title_key = page.redirect_key, query
    where page.deleted_at is null and target.deleted_at is null
      and strpos(page.title_key, query.needle) > 0
    union all
    -- 본문
    select page.id, page.title, null, 4
    from texts
    join public.pages as page on page.id = texts.id, query
    where strpos(lower(texts.body), query.needle) > 0
  ),
  best as (
    select distinct on (hits.id) hits.id, hits.title, hits.matched_redirect, hits.rank
    from hits
    order by hits.id, hits.rank
  )
  select
    best.title,
    best.matched_redirect,
    -- 본문에서 맞은 곳 앞뒤.
    (
      select regexp_replace(
        substr(texts.body, greatest(strpos(lower(texts.body), query.needle) - 40, 1), 160),
        '[[:space:]]+', ' ', 'g'
      )
      from texts
      where texts.id = best.id and strpos(lower(texts.body), query.needle) > 0
    ),
    best.rank::smallint
  from best, query
  where char_length(query.needle) >= 1
  order by best.rank, best.title
  limit least(greatest(coalesce(p_limit, 30), 1), 100);
$function$;

ALTER TABLE "private"."blocks"
  ADD CONSTRAINT "blocks_page_id_fkey" FOREIGN KEY (page_id) REFERENCES public.pages(id) ON DELETE CASCADE;

ALTER TABLE "public"."page_texts"
  ADD CONSTRAINT "page_texts_page_id_fkey" FOREIGN KEY (page_id) REFERENCES public.pages(id) ON DELETE CASCADE;

CREATE POLICY "page_texts_select" ON "public"."page_texts"
  FOR SELECT
  TO "authenticated"
  USING ((( SELECT private.can_read() AS can_read) AND (EXISTS ( SELECT 1
   FROM public.pages page
  WHERE (page.id = page_texts.page_id)))));

REVOKE ALL ON FUNCTION "private"."revision_body"(bigint) FROM PUBLIC;

REVOKE ALL ON FUNCTION "private"."store_blocks"(bigint, jsonb) FROM PUBLIC;

GRANT EXECUTE ON FUNCTION "public"."body"(public.revisions) TO "authenticated";

REVOKE ALL ON FUNCTION "public"."body"(public.revisions) FROM "postgres";

GRANT EXECUTE ON FUNCTION "public"."body"(public.revisions) TO "postgres";

GRANT EXECUTE ON FUNCTION "public"."body"(public.revisions) TO "service_role";

REVOKE ALL ON TABLE "public"."page_texts" FROM "authenticated";

GRANT SELECT ON TABLE "public"."page_texts" TO "authenticated";

REVOKE ALL ON TABLE "public"."page_texts" FROM "postgres";

GRANT DELETE, INSERT, MAINTAIN, REFERENCES, SELECT, TRIGGER, TRUNCATE, UPDATE ON TABLE "public"."page_texts" TO "postgres";

GRANT DELETE, INSERT, MAINTAIN, REFERENCES, SELECT, TRIGGER, TRUNCATE, UPDATE ON TABLE "public"."page_texts" TO "service_role";

-- ── 백필 ─────────────────────────────────────────────────────────────────────
-- 판마다 본문의 블록과 나머지(`content`를 뺀 것)를 문서의 블록 표에 넣고(같은 것은 한 번만) 판에는 id를 둔다.
UPDATE public.revisions
   SET head_id = (private.store_blocks(page_id, jsonb_build_array(body - 'content')))[1],
       block_ids = private.store_blocks(page_id, body -> 'content');

-- 옛 열을 지우기 전에 모든 판의 본문이 그대로인지 본다. 하나라도 다르면 migration 전체가 취소된다.
DO $check$
BEGIN
  IF EXISTS (
    SELECT 1 FROM public.revisions AS revision
    WHERE private.revision_body(revision.id) IS DISTINCT FROM revision.body
  ) THEN
    RAISE EXCEPTION 'revision_blocks backfill changed a revision body';
  END IF;
END;
$check$;

-- 현재 판의 보이는 글자만 남긴다.
INSERT INTO public.page_texts (page_id, body_text)
SELECT page.id, revision.body_text
FROM public.pages AS page
JOIN public.revisions AS revision ON revision.id = page.current_revision_id;

ALTER TABLE "public"."revisions"
  ALTER COLUMN "head_id" SET NOT NULL;

ALTER TABLE "public"."revisions"
  ALTER COLUMN "block_ids" SET NOT NULL;

ALTER TABLE "public"."revisions"
  DROP COLUMN "body_text";

ALTER TABLE "public"."revisions"
  DROP COLUMN "body";
