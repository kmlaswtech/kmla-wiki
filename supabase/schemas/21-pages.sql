-- 선언적 스키마 정본. 이 파일을 먼저 고치고 `pnpm db:diff <이름>`으로 migration 초안을 만든 뒤 검토한다.
--
-- 문서, 판, 가명, 문서 간 참조(page_refs) 테이블과 제목 도우미, 쓰기 내부 함수.
-- 회원이 부르는 RPC는 `22-page-rpc.sql`에 있다.

SET check_function_bodies = false;

CREATE OR REPLACE FUNCTION private.check_write_limits (
  p_member_id bigint,
  p_body      jsonb,
  p_summary   text
)
  RETURNS void
  LANGUAGE plpgsql
  STABLE
  SECURITY DEFINER
  SET search_path TO ''
  AS $function$
declare
  v_last_10_minutes bigint;
  v_last_hour       bigint;
begin
  if octet_length(p_body::text) > 1000000 then
    raise exception 'body too long' using errcode = 'WK005', detail = 'body';
  end if;
  if char_length(coalesce(p_summary, '')) > 200 then
    raise exception 'summary too long' using errcode = 'WK005', detail = 'summary';
  end if;
  if private.is_admin() then
    return;
  end if;

  -- 저장 빈도 상한. 지금부터 거꾸로 잰다(정각 기준이 아니다). 짧은 창은 몰아치는 쓰기를, 긴 창은
  -- 오래 이어지는 스크립트를 막는다. 편집·되돌리기·이동이 모두 한 번씩이다.
  select
    count(*) filter (where written.created_at > now() - interval '10 minutes'),
    count(*)
  into v_last_10_minutes, v_last_hour
  from private.revision_authors as written
  where written.member_id = p_member_id
    and written.created_at > now() - interval '1 hour';
  if v_last_10_minutes >= 20 or v_last_hour >= 90 then
    raise exception 'too many edits' using errcode = 'WK005', detail = 'rate';
  end if;
end;
$function$;

REVOKE ALL ON FUNCTION "private"."check_write_limits"(bigint, jsonb, text) FROM PUBLIC;

CREATE OR REPLACE FUNCTION private.is_valid_title (
  p_title text
)
  RETURNS boolean
  LANGUAGE sql
  IMMUTABLE
  SET search_path TO ''
  AS $function$
  select p_title is not null
    and char_length(p_title) between 1 and 100
    and p_title !~ '[][{}|#<>\\[:cntrl:]]'
    and p_title !~ '^[/:]'
    and p_title !~ '/$'
    and p_title !~ '//'
    -- 주소 경로에서 `.`과 `..`은 상위 경로로 해석된다.
    and p_title !~ '(^|/)\.{1,2}(/|$)'
    -- 이름공간만 있고 이름이 없는 제목.
    and p_title !~ '^(틀|분류|위키):$';
$function$;

GRANT EXECUTE ON FUNCTION "private"."is_valid_title"(text) TO "authenticated";

REVOKE ALL ON FUNCTION "private"."is_valid_title"(text) FROM PUBLIC;

CREATE OR REPLACE FUNCTION private.normalize_title (
  p_title text
)
  RETURNS text
  LANGUAGE sql
  IMMUTABLE
  SET search_path TO ''
  AS $function$
  select nullif(
    regexp_replace(
      regexp_replace(
        btrim(regexp_replace(normalize(coalesce(p_title, ''), NFC), '[[:space:]_]+', ' ', 'g')),
        ' */ *', '/', 'g'
      ),
      '^(틀|분류|위키) *: *', '\1:'
    ),
    ''
  );
$function$;

GRANT EXECUTE ON FUNCTION "private"."normalize_title"(text) TO "authenticated";

REVOKE ALL ON FUNCTION "private"."normalize_title"(text) FROM PUBLIC;

CREATE OR REPLACE FUNCTION private.pseudonym_for (
  p_page_id   bigint,
  p_member_id bigint
)
  RETURNS text
  LANGUAGE plpgsql
  SECURITY DEFINER
  SET search_path TO ''
  AS $function$
declare
  v_pseudonym text;
begin
  select assigned.pseudonym into v_pseudonym
  from private.page_pseudonyms as assigned
  where assigned.page_id = p_page_id and assigned.member_id = p_member_id;

  if v_pseudonym is not null then
    return v_pseudonym;
  end if;

  -- 16진수 6자리(약 1,600만 가지). 같은 문서 안에서 겹치면 다시 뽑는다.
  for attempt in 1..20 loop
    v_pseudonym := '익명#' || upper(substr(replace(gen_random_uuid()::text, '-', ''), 1, 6));
    begin
      insert into private.page_pseudonyms (page_id, member_id, pseudonym)
      values (p_page_id, p_member_id, v_pseudonym);
      return v_pseudonym;
    exception when unique_violation then
      -- 같은 사람이 동시에 두 번 저장했다면 먼저 들어간 가명을 쓴다.
      select assigned.pseudonym into v_pseudonym
      from private.page_pseudonyms as assigned
      where assigned.page_id = p_page_id and assigned.member_id = p_member_id;
      if v_pseudonym is not null then
        return v_pseudonym;
      end if;
    end;
  end loop;

  raise exception 'could not assign a pseudonym';
end;
$function$;

REVOKE ALL ON FUNCTION "private"."pseudonym_for"(bigint, bigint) FROM PUBLIC;

-- ── 쓰기 내부 함수 ───────────────────────────────────────────────────────────
-- 호출자 검증: 회원 확인과 차단. 통과하면 member id를 돌려준다.
CREATE OR REPLACE FUNCTION private.require_editor()
  RETURNS bigint
  LANGUAGE plpgsql
  STABLE
  SECURITY DEFINER
  SET search_path TO ''
  AS $function$
declare
  v_member_id bigint := private.current_member_id();
begin
  if v_member_id is null then
    raise exception 'membership verification required' using errcode = '42501';
  end if;
  if private.member_is_banned(v_member_id) then
    raise exception 'banned' using errcode = 'WK002';
  end if;
  return v_member_id;
end;
$function$;

REVOKE ALL ON FUNCTION "private"."require_editor"() FROM PUBLIC;

CREATE OR REPLACE FUNCTION private.title_key (
  p_title text
)
  RETURNS text
  LANGUAGE sql
  IMMUTABLE
  SET search_path TO ''
  AS $function$
  select lower(private.normalize_title(p_title));
$function$;

GRANT EXECUTE ON FUNCTION "private"."title_key"(text) TO "authenticated";

REVOKE ALL ON FUNCTION "private"."title_key"(text) FROM PUBLIC;

-- 판의 본문을 블록에서 다시 만든다. 판이 없으면 null이다. 권한을 보지 않으므로 definer 함수 안에서만
-- 부른다. 브라우저 역할에는 주지 않는다(브라우저는 `public.body`로 읽는다).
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

REVOKE ALL ON FUNCTION "private"."revision_body"(bigint) FROM PUBLIC;

-- 블록들(JSON 배열)을 문서의 블록 표에 넣고, 배열 순서대로 블록 id를 돌려준다. 이미 있는 블록은 다시
-- 넣지 않는다. 문서 행을 잠근 쓰기 함수 안에서 부른다.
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

REVOKE ALL ON FUNCTION "private"."store_blocks"(bigint, jsonb) FROM PUBLIC;

-- 판 하나를 쓴다. `p_as_admin`이면 작성자 이름이 문서 가명 대신 그 관리자의 이름(`관리자 B`)이다.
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

REVOKE ALL ON FUNCTION "private"."write_revision"(bigint, bigint, jsonb, text, text, boolean) FROM PUBLIC;

-- ── 문서 ─────────────────────────────────────────────────────────────────────
CREATE TABLE "public"."pages" (
  "id"                  bigint                   GENERATED ALWAYS AS IDENTITY NOT NULL,
  -- 항상 `private.normalize_title()`을 거친 값이다.
  "title"               text                     NOT NULL,
  "title_key"           text                     GENERATED ALWAYS AS (lower(title)) STORED,
  "namespace"           text                     GENERATED ALWAYS AS (
CASE
    WHEN (title ~~ '틀:%'::text) THEN 'template'::text
    WHEN (title ~~ '분류:%'::text) THEN 'category'::text
    WHEN (title ~~ '위키:%'::text) THEN 'wiki'::text
    ELSE 'main'::text
END) STORED,
  -- 슬래시 앞부분. `귀가/정기 귀가`의 상위는 `귀가`다. 상위 문서가 실제로 없어도 된다.
  "parent_key"          text                     GENERATED ALWAYS AS (
CASE
    WHEN (title ~~ '%/%'::text) THEN lower(regexp_replace(title, '/[^/]*$'::text, ''::text))
    ELSE NULL::text
END) STORED,
  -- 넘겨주기 문서면 대상 제목. 본문(문서 속성 `redirect`)에서 서버가 뽑는다.
  "redirect_target"     text,
  "redirect_key"        text                     GENERATED ALWAYS AS (lower(redirect_target)) STORED,
  "current_revision_id" bigint,
  "protection"          text                     NOT NULL DEFAULT 'open'::text,
  "created_at"          timestamp with time zone NOT NULL DEFAULT now(),
  "updated_at"          timestamp with time zone NOT NULL DEFAULT now(),
  "deleted_at"          timestamp with time zone,
  CONSTRAINT "pages_pkey" PRIMARY KEY (id),
  CONSTRAINT "pages_protection" CHECK ((protection = ANY (ARRAY['open'::text, 'admin'::text]))),
  CONSTRAINT "pages_title_key_unique" UNIQUE (title_key)
);

ALTER TABLE "public"."pages"
  ENABLE ROW LEVEL SECURITY;

-- 곁의 최근 변경(`listRecentlyChangedPages`)은 문서를 현재 판 id 내림차순으로 앞 10개만 읽는다.
-- 모든 위키 화면이 30~60초마다 부르므로, 문서 표 전체를 정렬하지 않고 색인 앞부분만 읽게 한다.
CREATE INDEX pages_current_revision_idx ON public.pages USING btree (current_revision_id DESC)
  WHERE (current_revision_id IS NOT NULL);

CREATE INDEX pages_parent_idx ON public.pages USING btree (parent_key)
  WHERE (parent_key IS NOT NULL);

CREATE INDEX pages_redirect_idx ON public.pages USING btree (redirect_key)
  WHERE (redirect_key IS NOT NULL);

-- 삭제된 문서는 관리자에게만 보인다.
CREATE POLICY "pages_select" ON "public"."pages"
  FOR SELECT
  TO "authenticated"
  USING ((( SELECT private.can_read() AS can_read) AND ((deleted_at IS NULL) OR ( SELECT private.is_admin() AS is_admin))));

REVOKE ALL ON SEQUENCE "public"."pages_id_seq" FROM "postgres";

GRANT SELECT, UPDATE, USAGE ON SEQUENCE "public"."pages_id_seq" TO "postgres";

REVOKE ALL ON SEQUENCE "public"."pages_id_seq" FROM "service_role";

GRANT SELECT, UPDATE, USAGE ON SEQUENCE "public"."pages_id_seq" TO "service_role";

GRANT DELETE, INSERT, MAINTAIN, REFERENCES, SELECT, TRIGGER, TRUNCATE, UPDATE ON TABLE "public"."pages" TO "service_role";

REVOKE ALL ON TABLE "public"."pages" FROM "authenticated";

GRANT SELECT ON TABLE "public"."pages" TO "authenticated";

REVOKE ALL ON TABLE "public"."pages" FROM "postgres";

GRANT DELETE, INSERT, MAINTAIN, REFERENCES, SELECT, TRIGGER, TRUNCATE, UPDATE ON TABLE "public"."pages" TO "postgres";

REVOKE ALL ON TABLE "public"."pages" FROM "anon";

REVOKE ALL ON SEQUENCE "public"."pages_id_seq" FROM "anon";

REVOKE ALL ON SEQUENCE "public"."pages_id_seq" FROM "authenticated";

-- ── 가명과 실제 작성자 (private) ─────────────────────────────────────────────
-- 문서마다 따로 배정한다. 여러 문서의 편집을 모아 한 사람을 추적할 수 없게 하는 장치이고,
-- 문서 사이를 잇는 정보는 이 표에만 있다.
CREATE TABLE "private"."page_pseudonyms" (
  "page_id"   bigint NOT NULL,
  "member_id" bigint NOT NULL,
  "pseudonym" text   NOT NULL,
  CONSTRAINT "page_pseudonyms_member_id_fkey" FOREIGN KEY (member_id) REFERENCES private.members(id) ON DELETE CASCADE,
  CONSTRAINT "page_pseudonyms_pkey" PRIMARY KEY (page_id, member_id),
  CONSTRAINT "page_pseudonyms_unique_per_page" UNIQUE (page_id, pseudonym),
  CONSTRAINT "page_pseudonyms_page_id_fkey" FOREIGN KEY (page_id) REFERENCES public.pages(id) ON DELETE CASCADE
);

ALTER TABLE "private"."page_pseudonyms"
  ENABLE ROW LEVEL SECURITY;

-- ── 판 ───────────────────────────────────────────────────────────────────────
-- 본문은 편집기(Tiptap/ProseMirror)가 내놓는 문서 JSON이다(`app/features/markup/model/doc.ts`).
--   { "type": "doc", "attrs": { "categories": [...], "redirect": "..." }, "content": [블록...] }
-- 링크·틀·이미지는 노드·마크로 따로 있어 파싱 없이 그 자리를 읽는다(`private.extract_refs`).
--
-- 판은 본문 전체를 가지지 않는다. `content`의 최상위 블록과 나머지(`head_id`)는 `private.blocks`에 문서마다
-- 한 번만 두고, 판은 블록 id를 순서대로 가진다(`block_ids`). 그래서 편집 한 번은 바뀐 블록만 더한다. 판
-- 사이의 차이를 잇는 방식이 아니므로 어느 판이든 조인 한 번으로 본문 전체가 나온다
-- (`private.revision_body`). 외래 키는 두지 않는다. 블록은 문서를 지울 때만 판과 함께 지워진다.
CREATE TABLE "public"."revisions" (
  "id"                 bigint                   GENERATED ALWAYS AS IDENTITY NOT NULL,
  "page_id"            bigint                   NOT NULL,
  "parent_revision_id" bigint,
  -- 본문에서 `content`를 뺀 나머지(`type`, `attrs`)를 담은 블록. 분류·프로필은 드물게 바뀌므로 이것도 나눠 쓴다.
  "head_id"            bigint                   NOT NULL,
  -- `content`의 블록들. 같은 블록이 여러 번 나오면 같은 id가 여러 번 있다.
  "block_ids"          bigint[]                 NOT NULL,
  "summary"            text                     NOT NULL DEFAULT ''::text,
  -- **이 문서에서의** 가명. 쓰는 순간 확정하고, 읽는 쪽은 실제 작성자를 참조하지 않는다.
  "author_pseudonym"   text                     NOT NULL,
  "kind"               text                     NOT NULL,
  -- 보이는 글자의 글자 수와, 앞 판에서 더하고 뺀 글자 수(`private.text_length`, `private.text_change`).
  -- 꾸밈·구조·분류만 바꾼 편집은 더하고 뺀 것이 모두 0이다.
  "text_size"          integer                  NOT NULL,
  "text_added"         integer                  NOT NULL,
  "text_removed"       integer                  NOT NULL,
  "created_at"         timestamp with time zone NOT NULL DEFAULT now(),
  -- 관리자가 숨긴 판. 일반 사용자에게는 행 자체가 보이지 않는다.
  "hidden_at"          timestamp with time zone,
  CONSTRAINT "revisions_kind" CHECK ((kind = ANY (ARRAY['edit'::text, 'revert'::text, 'move'::text, 'delete'::text, 'restore'::text]))),
  CONSTRAINT "revisions_pkey" PRIMARY KEY (id),
  CONSTRAINT "revisions_parent_revision_id_fkey" FOREIGN KEY (parent_revision_id) REFERENCES public.revisions(id) ON DELETE SET NULL
);

ALTER TABLE "public"."revisions"
  ENABLE ROW LEVEL SECURITY;

CREATE INDEX revisions_page_idx ON public.revisions USING btree (page_id, id DESC);

-- 숨긴 판과 삭제된 문서의 판은 관리자에게만 보인다. 문서 쪽 조건은 pages 정책이 그대로 적용된다.
CREATE POLICY "revisions_select" ON "public"."revisions"
  FOR SELECT
  TO "authenticated"
  USING ((( SELECT private.can_read() AS can_read) AND ((hidden_at IS NULL) OR ( SELECT private.is_admin() AS is_admin)) AND (EXISTS ( SELECT 1
   FROM public.pages page
  WHERE (page.id = revisions.page_id)))));

REVOKE ALL ON SEQUENCE "public"."revisions_id_seq" FROM "postgres";

GRANT SELECT, UPDATE, USAGE ON SEQUENCE "public"."revisions_id_seq" TO "postgres";

REVOKE ALL ON SEQUENCE "public"."revisions_id_seq" FROM "service_role";

GRANT SELECT, UPDATE, USAGE ON SEQUENCE "public"."revisions_id_seq" TO "service_role";

GRANT DELETE, INSERT, MAINTAIN, REFERENCES, SELECT, TRIGGER, TRUNCATE, UPDATE ON TABLE "public"."revisions" TO "service_role";

REVOKE ALL ON TABLE "public"."revisions" FROM "authenticated";

GRANT SELECT ON TABLE "public"."revisions" TO "authenticated";

REVOKE ALL ON TABLE "public"."revisions" FROM "postgres";

GRANT DELETE, INSERT, MAINTAIN, REFERENCES, SELECT, TRIGGER, TRUNCATE, UPDATE ON TABLE "public"."revisions" TO "postgres";

REVOKE ALL ON TABLE "public"."revisions" FROM "anon";

REVOKE ALL ON SEQUENCE "public"."revisions_id_seq" FROM "anon";

REVOKE ALL ON SEQUENCE "public"."revisions_id_seq" FROM "authenticated";

-- ── 블록 ─────────────────────────────────────────────────────────────────────
-- 판들이 나눠 쓰는 본문 조각(최상위 블록, 그리고 `content`를 뺀 나머지). 문서 안에서 내용(`hash`)이 같은 블록은 한 행이다. 고치거나 지우지 않는다
-- (문서를 지울 때만 함께 지워진다). 숨긴 판의 블록도 여기 있으므로 브라우저 역할에는 열지 않는다.
CREATE TABLE "private"."blocks" (
  "id"      bigint GENERATED ALWAYS AS IDENTITY NOT NULL,
  "page_id" bigint NOT NULL,
  -- `sha256(body::text)`. jsonb의 글자 꼴은 키 순서와 빈칸이 정해져 있어 같은 블록은 같은 값이다.
  "hash"    bytea  NOT NULL,
  "body"    jsonb  NOT NULL,
  CONSTRAINT "blocks_pkey" PRIMARY KEY (id),
  CONSTRAINT "blocks_page_hash_unique" UNIQUE (page_id, hash),
  CONSTRAINT "blocks_page_id_fkey" FOREIGN KEY (page_id) REFERENCES public.pages(id) ON DELETE CASCADE
);

ALTER TABLE "private"."blocks"
  ENABLE ROW LEVEL SECURITY;

-- ── 현재 판의 보이는 글자 ────────────────────────────────────────────────────
-- 검색과 다음 판의 글자 변화량 계산(`write_revision`)이 쓴다. 둘 다 현재 판의 글자만 보므로 문서마다 한
-- 행만 둔다. `write_revision`이 판을 쓸 때 바꾼다.
CREATE TABLE "public"."page_texts" (
  "page_id"   bigint NOT NULL,
  "body_text" text   NOT NULL,
  CONSTRAINT "page_texts_pkey" PRIMARY KEY (page_id),
  CONSTRAINT "page_texts_page_id_fkey" FOREIGN KEY (page_id) REFERENCES public.pages(id) ON DELETE CASCADE
);

ALTER TABLE "public"."page_texts"
  ENABLE ROW LEVEL SECURITY;

CREATE POLICY "page_texts_select" ON "public"."page_texts"
  FOR SELECT
  TO "authenticated"
  USING ((( SELECT private.can_read() AS can_read) AND (EXISTS ( SELECT 1
   FROM public.pages page
  WHERE (page.id = page_texts.page_id)))));

GRANT DELETE, INSERT, MAINTAIN, REFERENCES, SELECT, TRIGGER, TRUNCATE, UPDATE ON TABLE "public"."page_texts" TO "service_role";

REVOKE ALL ON TABLE "public"."page_texts" FROM "authenticated";

GRANT SELECT ON TABLE "public"."page_texts" TO "authenticated";

REVOKE ALL ON TABLE "public"."page_texts" FROM "postgres";

GRANT DELETE, INSERT, MAINTAIN, REFERENCES, SELECT, TRIGGER, TRUNCATE, UPDATE ON TABLE "public"."page_texts" TO "postgres";

REVOKE ALL ON TABLE "public"."page_texts" FROM "anon";

CREATE TABLE "private"."revision_authors" (
  "revision_id" bigint                   NOT NULL,
  "member_id"   bigint                   NOT NULL,
  "created_at"  timestamp with time zone NOT NULL DEFAULT now(),
  CONSTRAINT "revision_authors_member_id_fkey" FOREIGN KEY (member_id) REFERENCES private.members(id) ON DELETE CASCADE,
  CONSTRAINT "revision_authors_pkey" PRIMARY KEY (revision_id),
  CONSTRAINT "revision_authors_revision_id_fkey" FOREIGN KEY (revision_id) REFERENCES public.revisions(id) ON DELETE CASCADE
);

ALTER TABLE "private"."revision_authors"
  ENABLE ROW LEVEL SECURITY;

CREATE INDEX revision_authors_member_idx ON private.revision_authors USING btree (member_id, created_at DESC);

-- ── 문서가 가리키는 것 ───────────────────────────────────────────────────────
-- 링크·틀·분류·이미지를 한 표에 둔다. 넷 다 "이 문서가 저 이름을 이런 뜻으로 가리킨다"이고,
-- 본문에서 서버가 뽑아 채운다(`private.extract_refs`). 역링크, 빨간 링크, 분류 목록, 틀 사용
-- 문서 목록, 미사용 이미지 찾기가 모두 이 표의 조회다.
CREATE TABLE "public"."page_refs" (
  "from_page_id" bigint NOT NULL,
  "kind"         text   NOT NULL,
  -- link·template·category는 제목 키, image는 이미지 id.
  "target_key"   text   NOT NULL,
  CONSTRAINT "page_refs_kind" CHECK ((kind = ANY (ARRAY['link'::text, 'template'::text, 'category'::text, 'image'::text]))),
  CONSTRAINT "page_refs_pkey" PRIMARY KEY (from_page_id, kind, target_key),
  CONSTRAINT "page_refs_from_page_id_fkey" FOREIGN KEY (from_page_id) REFERENCES public.pages(id) ON DELETE CASCADE
);

ALTER TABLE "public"."page_refs"
  ENABLE ROW LEVEL SECURITY;

CREATE INDEX page_refs_target_idx ON public.page_refs USING btree (kind, target_key);

CREATE POLICY "page_refs_select" ON "public"."page_refs"
  FOR SELECT
  TO "authenticated"
  USING ((( SELECT private.can_read() AS can_read) AND (EXISTS ( SELECT 1
   FROM public.pages page
  WHERE (page.id = page_refs.from_page_id)))));

GRANT DELETE, INSERT, MAINTAIN, REFERENCES, SELECT, TRIGGER, TRUNCATE, UPDATE ON TABLE "public"."page_refs" TO "service_role";

REVOKE ALL ON TABLE "public"."page_refs" FROM "authenticated";

GRANT SELECT ON TABLE "public"."page_refs" TO "authenticated";

REVOKE ALL ON TABLE "public"."page_refs" FROM "postgres";

GRANT DELETE, INSERT, MAINTAIN, REFERENCES, SELECT, TRIGGER, TRUNCATE, UPDATE ON TABLE "public"."page_refs" TO "postgres";

REVOKE ALL ON TABLE "public"."page_refs" FROM "anon";

CREATE OR REPLACE FUNCTION private.check_page_writable (
  p_page public.pages
)
  RETURNS void
  LANGUAGE plpgsql
  STABLE
  SECURITY DEFINER
  SET search_path TO ''
  AS $function$
begin
  if p_page.deleted_at is not null and not private.is_admin() then
    raise exception 'page is deleted' using errcode = 'WK008';
  end if;
  if p_page.protection = 'admin' and not private.is_admin() then
    raise exception 'page is protected' using errcode = 'WK003';
  end if;
end;
$function$;

REVOKE ALL ON FUNCTION "private"."check_page_writable"(public.pages) FROM PUBLIC;

-- 문서의 모든 판이 본문·분류가 없는 넘겨주기인가. 이런 문서는 없애도 잃는 글이 없다. 넘겨주기 본문
-- 규칙(`check_redirect_body`) 이전에는 넘겨주기에 본문이 붙을 수 있었으므로 블록도 본다.
CREATE OR REPLACE FUNCTION private.is_bare_redirect (
  p_page_id bigint
)
  RETURNS boolean
  LANGUAGE sql
  STABLE
  SECURITY DEFINER
  SET search_path TO ''
  AS $function$
  select not exists (
    select 1 from public.revisions as revision
    join private.blocks as head on head.id = revision.head_id
    where revision.page_id = p_page_id
      and (coalesce(head.body -> 'attrs' ->> 'redirect', '') = ''
           or coalesce(jsonb_array_length(head.body -> 'attrs' -> 'categories'), 0) > 0
           or (head.body -> 'attrs') ? 'profile'
           or exists (
             select 1 from private.blocks as block
             where block.id = any(revision.block_ids)
               and (block.body ->> 'type' <> 'paragraph' or block.body ? 'content')
           ))
  );
$function$;

REVOKE ALL ON FUNCTION "private"."is_bare_redirect"(bigint) FROM PUBLIC;

-- 지운 넘겨주기인가(`remove_redirect`, 관리자의 `delete_page`). 그 제목은 빈 자리로 친다. 누구나 새
-- 문서를 쓸 수 있다(`save_revision`). 본문이 있던 적이 없는 넘겨주기만 해당한다. 그래서 삭제된 글이
-- 다시 보이는 일이 없다. 관리자가 제목을 막으려면 삭제하기 전에 보호한다.
--
-- 이동(`move_page`)은 빈 자리로 치지 않는다. 이동은 자리에 있던 문서 행을 지우므로, 회원이 삭제
-- 기록을 없앨 수 있게 된다. 옮겨 오려면 먼저 그 이름을 다른 이름으로 다시 더한다.
CREATE OR REPLACE FUNCTION private.is_removed_redirect (
  p_page public.pages
)
  RETURNS boolean
  LANGUAGE sql
  STABLE
  SECURITY DEFINER
  SET search_path TO ''
  AS $function$
  select p_page.deleted_at is not null
    and p_page.redirect_key is not null
    and p_page.protection = 'open'
    and private.is_bare_redirect(p_page.id);
$function$;

REVOKE ALL ON FUNCTION "private"."is_removed_redirect"(public.pages) FROM PUBLIC;

-- 판의 본문. PostgREST가 `revisions`의 계산 열로 보여 준다(`select=id,body`). 넘겨받은 행을 믿지 않고
-- id로 다시 읽으며, `revisions_select`·`pages_select` 정책과 같은 조건을 본다. definer라서 RLS가 걸리지
-- 않기 때문이다. 두 정책을 바꾸면 여기도 바꾼다.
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

GRANT EXECUTE ON FUNCTION "public"."body"(public.revisions) TO "authenticated";

GRANT EXECUTE ON FUNCTION "public"."body"(public.revisions) TO "service_role";

REVOKE ALL ON FUNCTION "public"."body"(public.revisions) FROM "postgres";

GRANT EXECUTE ON FUNCTION "public"."body"(public.revisions) TO "postgres";

REVOKE ALL ON FUNCTION "public"."body"(public.revisions) FROM PUBLIC, "anon";

-- 이 파일의 테이블을 가리키는 외래 키. 참조하는 테이블이 앞 파일에 있거나 서로를 참조하므로 두 테이블이
-- 모두 생긴 뒤에 붙인다.

ALTER TABLE "public"."pages"
  ADD CONSTRAINT "pages_current_revision_fkey" FOREIGN KEY (current_revision_id) REFERENCES public.revisions(id) ON DELETE SET NULL;

ALTER TABLE "public"."revisions"
  ADD CONSTRAINT "revisions_page_id_fkey" FOREIGN KEY (page_id) REFERENCES public.pages(id) ON DELETE CASCADE;
