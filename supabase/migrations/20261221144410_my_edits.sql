SET local check_function_bodies = off;

CREATE OR REPLACE FUNCTION public.list_my_edits (
  p_before_revision_id bigint  DEFAULT NULL::bigint,
  p_after_revision_id  bigint  DEFAULT NULL::bigint,
  p_limit              integer DEFAULT 50
)
  RETURNS TABLE (
    id                 bigint,
    parent_revision_id bigint,
    kind               text,
    summary            text,
    author_pseudonym   text,
    text_added         integer,
    text_removed       integer,
    created_at         timestamp with time zone,
    hidden_at          timestamp with time zone,
    page_title         text,
    is_current         boolean,
    page_deleted       boolean
  )
  LANGUAGE plpgsql
  STABLE
  SECURITY DEFINER
  SET search_path TO ''
  AS $function$
declare
  v_member_id bigint := private.current_member_id();
  v_is_admin boolean := private.is_admin();
  v_newer_first boolean := p_before_revision_id is not null or p_after_revision_id is null;
begin
  if v_member_id is null then
    raise exception 'membership verification required' using errcode = '42501';
  end if;

  return query
  select
    revision.id, revision.parent_revision_id, revision.kind, revision.summary, revision.author_pseudonym,
    revision.text_added, revision.text_removed, revision.created_at, revision.hidden_at,
    page.title, revision.id = page.current_revision_id, page.deleted_at is not null
  from private.revision_authors as author
  join public.revisions as revision on revision.id = author.revision_id
  join public.pages as page on page.id = revision.page_id
  where author.member_id = v_member_id
    and (v_is_admin or (revision.hidden_at is null and page.deleted_at is null))
    -- 커서는 작성자 행에서 거른다. 범위 밖의 판은 조인하지 않는다.
    and (p_before_revision_id is null or author.revision_id < p_before_revision_id)
    and (v_newer_first or author.revision_id > p_after_revision_id)
  order by case when v_newer_first then -author.revision_id else author.revision_id end
  limit least(greatest(coalesce(p_limit, 50), 1), 500);
end;
$function$;

REVOKE ALL ON FUNCTION "public"."list_my_edits"(bigint, bigint, integer) FROM PUBLIC, "anon";

CREATE OR REPLACE FUNCTION public.my_edit_totals()
  RETURNS TABLE (
    edit_count integer,
    page_count integer
  )
  LANGUAGE plpgsql
  STABLE
  SECURITY DEFINER
  SET search_path TO ''
  AS $function$
declare
  v_member_id bigint := private.current_member_id();
  v_is_admin boolean := private.is_admin();
begin
  if v_member_id is null then
    raise exception 'membership verification required' using errcode = '42501';
  end if;

  return query
  select count(*)::integer, count(distinct revision.page_id)::integer
  from private.revision_authors as author
  join public.revisions as revision on revision.id = author.revision_id
  join public.pages as page on page.id = revision.page_id
  where author.member_id = v_member_id
    and (v_is_admin or (revision.hidden_at is null and page.deleted_at is null));
end;
$function$;

REVOKE ALL ON FUNCTION "public"."my_edit_totals"() FROM PUBLIC, "anon";

GRANT EXECUTE ON FUNCTION "public"."list_my_edits"(bigint, bigint, integer) TO "authenticated";

REVOKE ALL ON FUNCTION "public"."list_my_edits"(bigint, bigint, integer) FROM "postgres";

GRANT EXECUTE ON FUNCTION "public"."list_my_edits"(bigint, bigint, integer) TO "postgres";

GRANT EXECUTE ON FUNCTION "public"."list_my_edits"(bigint, bigint, integer) TO "service_role";

GRANT EXECUTE ON FUNCTION "public"."my_edit_totals"() TO "authenticated";

REVOKE ALL ON FUNCTION "public"."my_edit_totals"() FROM "postgres";

GRANT EXECUTE ON FUNCTION "public"."my_edit_totals"() TO "postgres";

GRANT EXECUTE ON FUNCTION "public"."my_edit_totals"() TO "service_role";
