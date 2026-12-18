SET local check_function_bodies = off;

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
