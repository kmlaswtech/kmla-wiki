-- 선언적 스키마 정본. 이 파일을 먼저 고치고 `pnpm db:diff <이름>`으로 migration 초안을 만든 뒤 검토한다.
--
-- 문서 본문(doc) 도우미. 본문 검사, 본문 만들기, 보이는 글자, 글자 양과 변화량, 참조 뽑기.
-- 테이블을 읽지 않는 함수만 둔다.

SET check_function_bodies = false;

CREATE OR REPLACE FUNCTION private.check_body (
  p_body jsonb
)
  RETURNS void
  LANGUAGE plpgsql
  IMMUTABLE
  SET search_path TO ''
  AS $function$
declare
  v_profile jsonb;
begin
  -- 노드 한 겹이 JSON 두 겹(`content` 배열과 노드)이다. 편집기에서 만드는 문서는 이보다 훨씬 얕다.
  if jsonb_path_exists(p_body, 'strict $.**{200}') then
    raise exception 'invalid body' using errcode = 'WK012';
  end if;

  if jsonb_typeof(p_body) is distinct from 'object'
     or p_body ->> 'type' is distinct from 'doc'
     or jsonb_typeof(p_body -> 'content') is distinct from 'array'
     or (p_body ? 'attrs' and jsonb_typeof(p_body -> 'attrs') <> 'object')
     or (coalesce(p_body -> 'attrs', '{}'::jsonb) ? 'categories'
         and jsonb_typeof(p_body -> 'attrs' -> 'categories') <> 'array')
     or (coalesce(p_body -> 'attrs', '{}'::jsonb) ? 'redirect'
         and jsonb_typeof(p_body -> 'attrs' -> 'redirect') <> 'string') then
    raise exception 'invalid body' using errcode = 'WK012';
  end if;

  if jsonb_path_exists(
    p_body,
    'strict $.** ? (@.type == "link").attrs.href ? (!(@ like_regex "^(https?:|mailto:)" flag "i"))'
  ) then
    raise exception 'unsafe link' using errcode = 'WK012', detail = 'link';
  end if;

  -- 제목 단계는 편집기가 쓰는 2~4만. 화면은 범위 밖 값을 맞춰 그리지만 저장부터 막는다.
  if jsonb_path_exists(
    p_body,
    'strict $.** ? (@.type == "heading").attrs.level ? (!(@ == 2 || @ == 3 || @ == 4))'
  ) then
    raise exception 'invalid body' using errcode = 'WK012';
  end if;

  -- 이미지·영상 캡션은 캡션 노드(`content`)에 둔다. 배포 전에 연 탭의 편집기는 `attrs.caption`(글자)을
  -- 보낸다. 받으면 캡션이 오류 없이 사라지므로 저장을 막는다. 새로 고치면 새 편집기로 저장할 수 있다.
  if jsonb_path_exists(
    p_body,
    'strict $.** ? (@.type == "image" || @.type == "youtube").attrs.caption'
  ) then
    raise exception 'outdated body' using errcode = 'WK012', detail = 'caption';
  end if;

  -- 프로필(`features/markup/model/profile.ts`). 본문과 같은 블록 노드 목록이다. 링크 주소와 제목 단계는
  -- 위의 `$.**` 검사가 프로필 안까지 본다.
  v_profile := p_body -> 'attrs' -> 'profile';
  if v_profile is not null and (
    jsonb_typeof(v_profile) <> 'array'
    or exists (
      select
      from jsonb_array_elements(v_profile) as block (value)
      where jsonb_typeof(block.value) is distinct from 'object'
         or jsonb_typeof(block.value -> 'type') is distinct from 'string'
    )
  ) then
    raise exception 'invalid body' using errcode = 'WK012', detail = 'profile';
  end if;
end;
$function$;

GRANT EXECUTE ON FUNCTION "private"."check_body"(jsonb) TO "authenticated";

REVOKE ALL ON FUNCTION "private"."check_body"(jsonb) FROM PUBLIC;

CREATE OR REPLACE FUNCTION private.doc_heading (
  p_level integer,
  p_text  text
)
  RETURNS jsonb
  LANGUAGE sql
  IMMUTABLE
  SET search_path TO ''
  AS $function$
  select jsonb_build_object(
    'type', 'heading', 'attrs', jsonb_build_object('level', p_level),
    'content', jsonb_build_array(private.doc_text_node(p_text))
  );
$function$;

REVOKE ALL ON FUNCTION "private"."doc_heading"(integer, text) FROM PUBLIC;

CREATE OR REPLACE FUNCTION private.doc_is_empty (
  p_body jsonb
)
  RETURNS boolean
  LANGUAGE sql
  IMMUTABLE
  SET search_path TO ''
  AS $function$
  select not jsonb_path_exists(
      p_body,
      'strict $.content[*] ? (@.type != "paragraph" || exists(@.content[*]))'
    )
    and coalesce(p_body -> 'attrs' ->> 'redirect', '') = ''
    and coalesce(jsonb_array_length(p_body -> 'attrs' -> 'categories'), 0) = 0
    and not jsonb_path_exists(
      p_body,
      -- lax: 속성이나 프로필이 없으면 빈 결과다(strict는 없는 키에서 오류를 낸다).
      'lax $.attrs.profile[*] ? (@.type != "paragraph" || exists(@.content[*]))'
    );
$function$;

GRANT EXECUTE ON FUNCTION "private"."doc_is_empty"(jsonb) TO "authenticated";

REVOKE ALL ON FUNCTION "private"."doc_is_empty"(jsonb) FROM PUBLIC;

CREATE OR REPLACE FUNCTION private.doc_link (
  p_target text,
  p_label  text DEFAULT NULL::text
)
  RETURNS jsonb
  LANGUAGE sql
  IMMUTABLE
  SET search_path TO ''
  AS $function$
  select jsonb_build_object(
    'type', 'text', 'text', coalesce(p_label, p_target),
    'marks', jsonb_build_array(jsonb_build_object(
      'type', 'wikiLink', 'attrs', jsonb_build_object('target', p_target, 'section', '')
    ))
  );
$function$;

REVOKE ALL ON FUNCTION "private"."doc_link"(text, text) FROM PUBLIC;

CREATE OR REPLACE FUNCTION private.doc_list (
  VARIADIC p_items jsonb[]
)
  RETURNS jsonb
  LANGUAGE sql
  IMMUTABLE
  SET search_path TO ''
  AS $function$
  select jsonb_build_object('type', 'bulletList', 'content', (
    select jsonb_agg(jsonb_build_object('type', 'listItem', 'content', jsonb_build_array(item)))
    from unnest(p_items) as item
  ));
$function$;

REVOKE ALL ON FUNCTION "private"."doc_list"(jsonb[]) FROM PUBLIC;

CREATE OR REPLACE FUNCTION private.doc_of (
  VARIADIC p_blocks jsonb[]
)
  RETURNS jsonb
  LANGUAGE sql
  IMMUTABLE
  SET search_path TO ''
  AS $function$
  select jsonb_build_object('type', 'doc', 'content', to_jsonb(p_blocks));
$function$;

REVOKE ALL ON FUNCTION "private"."doc_of"(jsonb[]) FROM PUBLIC;

CREATE OR REPLACE FUNCTION private.doc_para (
  VARIADIC p_inline jsonb[]
)
  RETURNS jsonb
  LANGUAGE sql
  IMMUTABLE
  SET search_path TO ''
  AS $function$
  select jsonb_build_object('type', 'paragraph', 'content', to_jsonb(p_inline));
$function$;

REVOKE ALL ON FUNCTION "private"."doc_para"(jsonb[]) FROM PUBLIC;

CREATE OR REPLACE FUNCTION private.doc_text_node (
  p_text   text,
  VARIADIC p_marks text[] DEFAULT '{}'::text[]
)
  RETURNS jsonb
  LANGUAGE sql
  IMMUTABLE
  SET search_path TO ''
  AS $function$
  select case when cardinality(p_marks) = 0
    then jsonb_build_object('type', 'text', 'text', p_text)
    else jsonb_build_object(
      'type', 'text', 'text', p_text,
      'marks', (select jsonb_agg(jsonb_build_object('type', mark)) from unnest(p_marks) as mark)
    )
  end;
$function$;

REVOKE ALL ON FUNCTION "private"."doc_text_node"(text, text[]) FROM PUBLIC;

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
  -- 이 줄이 생기기 전의 판에는 프로필이 없으므로 저장된 `body_text`는 그대로 맞다.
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

GRANT EXECUTE ON FUNCTION "private"."doc_text"(jsonb) TO "authenticated";

REVOKE ALL ON FUNCTION "private"."doc_text"(jsonb) FROM PUBLIC;

-- ── 글자 양과 변화량 ────────────────────────────────────────────────────────
-- 판의 글자 양과 앞 판과의 변화량은 보이는 글자(`private.doc_text`)를 글자 단위(바이트가 아님)로 센다.
-- 블록 사이의 줄바꿈은 세지 않는다. 그래서 빈 문단·빈 표·캡션 없는 이미지는 0자다.
CREATE OR REPLACE FUNCTION private.text_length (
  p_text text
)
  RETURNS integer
  LANGUAGE sql
  IMMUTABLE
  SET search_path TO ''
  AS $function$
  select char_length(replace(coalesce(p_text, ''), E'\n', ''));
$function$;

REVOKE ALL ON FUNCTION "private"."text_length"(text) FROM PUBLIC;

-- 두 글의 같은 머리 길이. 이분 탐색이라 긴 줄도 글자마다 돌지 않는다.
CREATE OR REPLACE FUNCTION private.common_prefix_length (
  p_a text,
  p_b text
)
  RETURNS integer
  LANGUAGE plpgsql
  IMMUTABLE
  SET search_path TO ''
  AS $function$
declare
  v_low integer := 0;
  v_high integer := least(char_length(p_a), char_length(p_b));
  v_mid integer;
begin
  while v_low < v_high loop
    v_mid := (v_low + v_high + 1) / 2;
    if left(p_a, v_mid) collate "C" = left(p_b, v_mid) collate "C" then
      v_low := v_mid;
    else
      v_high := v_mid - 1;
    end if;
  end loop;
  return v_low;
end;
$function$;

REVOKE ALL ON FUNCTION "private"."common_prefix_length"(text, text) FROM PUBLIC;

-- 두 글의 같은 머리와 꼬리 길이(합). 꼬리는 머리를 뺀 나머지를 뒤집어 머리로 잰다. 그래서 겹치지 않는다.
-- plpgsql로 둔다. `set search_path`가 있는 SQL 함수는 인라인되지 않아 부를 때마다 더 비싸다.
CREATE OR REPLACE FUNCTION private.common_affix_length (
  p_a text,
  p_b text
)
  RETURNS integer
  LANGUAGE plpgsql
  IMMUTABLE
  SET search_path TO ''
  AS $function$
declare
  v_prefix integer := private.common_prefix_length(p_a, p_b);
begin
  return v_prefix + private.common_prefix_length(
    reverse(substr(p_a, v_prefix + 1)), reverse(substr(p_b, v_prefix + 1))
  );
end;
$function$;

REVOKE ALL ON FUNCTION "private"."common_affix_length"(text, text) FROM PUBLIC;

-- 조각(줄이나 낱말) 목록 사이에서 더한 글자 수와 뺀 글자 수. `private.text_change`가 줄로, 짝지은 줄 안에서는
-- 낱말로(`p_by_word`) 부른다. 낱말 조각은 뒤의 띄어쓰기를 품으므로 조각 길이의 합이 줄 길이와 같다.
--   1. 두 쪽에 똑같이 있는 조각은 바뀌지 않은 것으로 본다. 옮기기만 한 문단이나 낱말도 그렇다.
--   2. 남은 조각은 앞 조각마다, 같은 머리·꼬리가 가장 긴 새 조각과 짝짓는다. 견줄 것이 아주 많으면(통째로 바꾼
--      글, 긴 문단 여럿) 모든 쌍을 견주지 않고 순서대로 짝짓고, 3을 건너뛴다. 큰 글을 저장하는 시간을 짧게 둔다.
--   3. 짝지은 줄은 낱말로 나눠 1부터 다시 센다. 짝지은 낱말은 같은 머리·꼬리 사이만 바뀐 것이다.
--   4. 짝이 없는 조각은 통째로 더하거나 뺀 것이다.
-- 판 비교 화면의 낱말 표시와 대체로 맞는다. 정확한 글자 diff는 아니다(한 낱말 안의 떨어진 두 곳을 고치면 그
-- 사이도 센다).
CREATE OR REPLACE FUNCTION private.pieces_change (
  p_old     text[],
  p_new     text[],
  p_by_word boolean,
  OUT added   integer,
  OUT removed integer
)
  LANGUAGE plpgsql
  IMMUTABLE
  SET search_path TO ''
  AS $function$
declare
  v_old text[];
  v_new text[];
  v_used boolean[];
  v_best integer;
  v_best_affix integer;
  v_affix integer;
  v_ordered boolean;
  v_pairs bigint;
  v_inner record;
begin
  added := 0;
  removed := 0;
  -- 꾸밈만 바꾼 편집처럼 글자가 같으면 견줄 것이 없다.
  if p_old = p_new then
    return;
  end if;

  -- 같은 조각은 개수까지 맞춘다(`nth`: 같은 조각 가운데 몇 번째). full join은 해시·병합 조인으로만 돈다.
  -- `not exists`는 계획에 따라 중첩 반복(조각 수의 제곱)이 된다. 두 쪽 번호 매기기를 함수로 빼면 인라인되지
  -- 않아 느려지므로 질의 안에 둔다.
  select
    coalesce(array_agg(o.piece order by o.pos) filter (where n.piece is null), '{}'),
    coalesce(array_agg(n.piece order by n.pos) filter (where o.piece is null), '{}')
  into v_old, v_new
  from (
    select part.piece, part.pos, row_number() over (partition by part.piece order by part.pos) as nth
    from unnest(p_old) with ordinality as part (piece, pos) where part.piece <> ''
  ) as o
  full join (
    select part.piece, part.pos, row_number() over (partition by part.piece order by part.pos) as nth
    from unnest(p_new) with ordinality as part (piece, pos) where part.piece <> ''
  ) as n on n.piece = o.piece and n.nth = o.nth;

  v_used := array_fill(false, array[cardinality(v_new)]);
  -- 한 쌍을 견주는 값은 조각 길이에 비례한다. 쌍 수와 견줄 글자 양(쌍 수 × 평균 길이)에 한도를 둔다.
  -- 짧은 조각은 많이, 긴 줄은 적게 모두 견준다.
  v_pairs := cardinality(v_old)::bigint * cardinality(v_new);
  v_ordered := v_pairs > 10000 or v_pairs * (
    select coalesce(avg(char_length(piece)), 0) from unnest(v_old || v_new) as piece
  ) > 5000000;
  for i in 1 .. cardinality(v_old) loop
    v_best := null;
    v_best_affix := 0;
    if v_ordered then
      if i <= cardinality(v_new) then
        v_best := i;
        v_best_affix := private.common_affix_length(v_old[i], v_new[i]);
      end if;
    else
      for j in 1 .. cardinality(v_new) loop
        continue when v_used[j];
        v_affix := private.common_affix_length(v_old[i], v_new[j]);
        if v_affix > v_best_affix then
          v_best := j;
          v_best_affix := v_affix;
        end if;
      end loop;
    end if;

    if v_best is null then
      removed := removed + char_length(v_old[i]);
      continue;
    end if;
    v_used[v_best] := true;
    if p_by_word and not v_ordered then
      -- 띄어쓰기 뒤에서 나눈다(띄어쓰기는 앞 낱말에 붙는다).
      v_inner := private.pieces_change(
        regexp_split_to_array(v_old[i], '(?<= )'), regexp_split_to_array(v_new[v_best], '(?<= )'), false
      );
      added := added + v_inner.added;
      removed := removed + v_inner.removed;
    else
      removed := removed + char_length(v_old[i]) - v_best_affix;
      added := added + char_length(v_new[v_best]) - v_best_affix;
    end if;
  end loop;
  for j in 1 .. cardinality(v_new) loop
    if not v_used[j] then
      added := added + char_length(v_new[j]);
    end if;
  end loop;
end;
$function$;

REVOKE ALL ON FUNCTION "private"."pieces_change"(text[], text[], boolean) FROM PUBLIC;

-- 앞 판 글자(`p_old`)에서 새 판 글자(`p_new`)로 더한 글자 수와 뺀 글자 수. 줄(블록·표 칸·줄바꿈)로 나눠
-- `private.pieces_change`로 센다. `added - removed`는 두 판의 `text_length` 차이와 언제나 같다.
CREATE OR REPLACE FUNCTION private.text_change (
  p_old text,
  p_new text,
  OUT added   integer,
  OUT removed integer
)
  LANGUAGE sql
  IMMUTABLE
  SET search_path TO ''
  AS $function$
  select change.added, change.removed
  from private.pieces_change(
    string_to_array(coalesce(p_old, ''), E'\n'), string_to_array(coalesce(p_new, ''), E'\n'), true
  ) as change;
$function$;

REVOKE ALL ON FUNCTION "private"."text_change"(text, text) FROM PUBLIC;

-- ── 본문 다루기 ──────────────────────────────────────────────────────────────
-- 빈 문서. 본문이 없는 판(삭제된 문서 등)을 읽을 때 쓴다.
CREATE OR REPLACE FUNCTION private.empty_doc()
  RETURNS jsonb
  LANGUAGE sql
  IMMUTABLE
  SET search_path TO ''
  AS $function$
  select '{"type":"doc","content":[{"type":"paragraph"}]}'::jsonb;
$function$;

GRANT EXECUTE ON FUNCTION "private"."empty_doc"() TO "authenticated";

REVOKE ALL ON FUNCTION "private"."empty_doc"() FROM PUBLIC;

CREATE OR REPLACE FUNCTION private.extract_refs (
  p_body jsonb
)
  RETURNS TABLE (
    kind   text,
    target text
  )
  LANGUAGE plpgsql
  IMMUTABLE
  SET search_path TO ''
  AS $function$
declare
  v_body jsonb := coalesce(p_body, '{}'::jsonb);
  v_raw text;
  v_title text;
begin
  if jsonb_typeof(v_body -> 'attrs' -> 'redirect') = 'string' then
    v_title := private.normalize_title(v_body -> 'attrs' ->> 'redirect');
    -- 넘겨주기는 대상으로 가는 링크이기도 하다(역링크에 넘겨주기 문서가 보인다).
    if private.is_valid_title(v_title) then
      kind := 'redirect';
      target := v_title;
      return next;
      kind := 'link';
      return next;
    end if;
  end if;

  if jsonb_typeof(v_body -> 'attrs' -> 'categories') = 'array' then
    for v_raw in
      select item #>> '{}'
      from jsonb_array_elements(v_body -> 'attrs' -> 'categories') as item
      where jsonb_typeof(item) = 'string'
    loop
      v_title := private.normalize_title(v_raw);
      if v_title is not null and v_title !~ '^분류:' then
        v_title := private.normalize_title('분류:' || v_title);
      end if;
      if private.is_valid_title(v_title) then
        kind := 'category';
        target := v_title;
        return next;
      end if;
    end loop;
  end if;

  for v_raw in
    select found.value #>> '{}'
    from jsonb_path_query(v_body, 'strict $.** ? (@.type == "wikiLink").attrs.target')
      as found (value)
    where jsonb_typeof(found.value) = 'string'
  loop
    v_title := private.normalize_title(v_raw);
    if private.is_valid_title(v_title) then
      kind := 'link';
      target := v_title;
      return next;
    end if;
  end loop;

  for v_raw in
    select found.value #>> '{}'
    from jsonb_path_query(v_body, 'strict $.** ? (@.type == "template").attrs.name')
      as found (value)
    where jsonb_typeof(found.value) = 'string'
  loop
    v_title := private.normalize_title(v_raw);
    if v_title is not null and v_title !~ '^틀:' then
      v_title := private.normalize_title('틀:' || v_title);
    end if;
    if private.is_valid_title(v_title) then
      kind := 'template';
      target := v_title;
      return next;
    end if;
  end loop;

  for v_raw in
    select found.value #>> '{}'
    from jsonb_path_query(v_body, 'strict $.** ? (@.type == "image").attrs.id')
      as found (value)
    where jsonb_typeof(found.value) = 'string'
  loop
    if v_raw ~ '^[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}$' then
      kind := 'image';
      target := v_raw;
      return next;
    end if;
  end loop;
end;
$function$;

GRANT EXECUTE ON FUNCTION "private"."extract_refs"(jsonb) TO "authenticated";

REVOKE ALL ON FUNCTION "private"."extract_refs"(jsonb) FROM PUBLIC;
