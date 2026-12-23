-- 넘겨주기 문서: 저장 규칙, 따라가기, 넘겨주기 카드에 쓰는 대상 상태.
begin;
\ir helpers.inc
select * from no_plan();

-- 저장 규칙을 거치지 않고 넘겨주기 문서를 만든다. 이중 넘겨주기와 고리는 저장(`save_revision`)으로는
-- 생기지 않지만, 대상이 나중에 넘겨주기가 되면 생길 수 있다. 그런 상태를 만들 때만 쓴다. postgres로 부른다.
create function pg_temp.force_redirect(p_title text, p_target text) returns void
language plpgsql as $$
declare
  v_id bigint;
begin
  insert into public.pages (title) values (p_title) returning id into v_id;
  perform private.write_revision(
    v_id,
    (select member.id from private.members as member
     join auth.users as account on account.id = member.auth_user_id
     where account.email = 'alice@wiki.test'),
    public.wiki('#넘겨주기 [[' || p_target || ']]'), '', 'edit'
  );
end;
$$;

select login(:alice);
select page_id as target_id from public.save_revision('기숙사', null, wiki('기숙사 본문')) \gset

-- ── 저장 규칙 ────────────────────────────────────────────────────────────────
select throws_ok(
  $$select * from public.save_revision('긱사', null,
    wiki('#넘겨주기 [[기숙사]]') || jsonb_build_object('content', wiki('본문') -> 'content'))$$,
  'WK015', null, 'a redirect cannot have content'
);
select throws_ok(
  $$select * from public.save_revision('긱사', null,
    jsonb_build_object('type', 'doc', 'content', '[{"type":"paragraph"}]'::jsonb,
      'attrs', jsonb_build_object('redirect', '기숙사', 'categories', '["생활"]'::jsonb)))$$,
  'WK015', null, 'a redirect cannot have categories'
);
select throws_ok(
  $$select * from public.save_revision('긱사', null, wiki('#넘겨주기 [[ 긱사 ]]'))$$,
  'WK015', null, 'a page cannot redirect to itself'
);
select throws_ok(
  $$select * from public.save_revision('긱사', null,
    jsonb_build_object('type', 'doc', 'content', '[{"type":"paragraph"}]'::jsonb,
      'attrs', jsonb_build_object('redirect', '기숙[사]')))$$,
  'WK015', null, 'a redirect target must be a usable title'
);
select lives_ok(
  $$select * from public.save_revision('긱사', null, wiki('#넘겨주기 [[기숙사]]'))$$,
  'an empty redirect saves'
);

-- 규칙 이전에 저장된 본문은 이동·되돌리기로 그대로 옮길 수 있다.
select page_id as legacy_id from public.save_revision('옛 넘겨주기', null, wiki('옛 본문')) \gset
select logout();
update public.revisions
   set head_id = (private.store_blocks(page_id, jsonb_build_array(wiki('#넘겨주기 [[기숙사]]') - 'content')))[1],
       block_ids = private.store_blocks(page_id, wiki('옛 본문') -> 'content')
 where page_id = :legacy_id;
select login(:alice);
select lives_ok(
  $$select * from public.move_page('옛 넘겨주기', '옛 넘겨주기 2')$$,
  'a legacy redirect with content can still be moved'
);

-- ── 따라가기 ─────────────────────────────────────────────────────────────────
select is(public.get_page_view('긱사') ->> 'title', '기숙사', 'one hop is followed');
select is(public.get_page_view('긱사') -> 'redirect', 'null'::jsonb,
  'the target is a normal page, so there is no redirect card');

select logout();
select pg_temp.force_redirect('기숙', '긱사');
select login(:alice);
select is(public.get_page_view('기숙') ->> 'title', '기숙사', 'a chain of redirects is followed');
select is(public.get_page_view('기숙') ->> 'redirected_from', '기숙',
  'and remembers the first title');

select * from public.save_revision('고리 1', null, wiki('#넘겨주기 [[고리 2]]'));
select logout();
select pg_temp.force_redirect('고리 2', '고리 1');
select login(:alice);
select is(public.get_page_view('고리 1') ->> 'title', '고리 2', 'a loop stops instead of spinning');
select is(public.get_page_view('고리 1') #>> '{redirect,state}', 'redirect',
  'and the stop is shown as a redirect to a redirect');

select * from public.save_revision('끊김', null, wiki('#넘겨주기 [[없는 문서]]'));
select is(public.get_page_view('끊김') ->> 'title', '끊김', 'a broken redirect shows itself');
select is(public.get_page_view('끊김') #>> '{redirect,state}', 'missing',
  'and says its target is missing');
select is(public.get_page_view('끊김') #>> '{redirect,target}', '없는 문서',
  'and names the missing target');

-- ── 저장이 넘겨주기를 푼다 ───────────────────────────────────────────────────
select * from public.save_revision('기숙사 별칭', null, wiki('#넘겨주기 [[긱사]]'));
select is((select redirect_target from public.pages where title = '기숙사 별칭'), '기숙사',
  'saving a redirect to a redirect stores the final page');
select * from public.save_revision('기숙사 다른 이름', null, wiki('#넘겨주기 [[기숙]]'));
select is((select redirect_target from public.pages where title = '기숙사 다른 이름'), '기숙사',
  'a longer chain is followed to the end');
select throws_ok(
  $$select * from public.save_revision('고리 3', null, wiki('#넘겨주기 [[고리 1]]'))$$,
  'WK015', 'redirect loop', 'a redirect into a loop is refused'
);
select throws_ok(
  $$select * from public.save_revision('끊김 2', null, wiki('#넘겨주기 [[끊김]]'))$$,
  'WK015', 'redirect to a broken redirect', 'a redirect to a broken redirect is refused'
);
select throws_ok(
  $$select * from public.save_revision('기숙사',
    (select current_revision_id from public.pages where title = '기숙사'),
    wiki('#넘겨주기 [[긱사]]'))$$,
  'WK015', 'redirect to itself', 'a redirect that comes back to the page is refused'
);
select lives_ok(
  $$select * from public.save_revision('없는 곳', null, wiki('#넘겨주기 [[아직 없는 문서]]'))$$,
  'a redirect to a page that does not exist yet still saves'
);

-- 되돌리기도 옛 넘겨주기 판을 지금의 최종 문서로 되살린다.
select revision_id as stale_target_rev
from public.save_revision('되돌림 대상', null, wiki('되돌림 대상 본문')) \gset
select revision_id as stale_redirect_rev
from public.save_revision('되돌림', null, wiki('#넘겨주기 [[되돌림 대상]]')) \gset
select * from public.save_revision('되돌림', :stale_redirect_rev, wiki('되돌림 본문'));
select * from public.save_revision('되돌림 대상', :stale_target_rev, wiki('#넘겨주기 [[기숙사]]'));
select * from public.revert_page(:stale_redirect_rev);
select is((select redirect_target from public.pages where title = '되돌림'), '기숙사',
  'reverting to an old redirect stores the current final page');

select is(public.get_page_view('긱사', false) #>> '{redirect,state}', 'ok',
  'opening the redirect itself reports a healthy target');
select is(public.get_page_view('기숙', false) #>> '{redirect,next}', '기숙사',
  'a redirect to a redirect says where that one goes');

-- 삭제된 대상은 없는 문서로 친다. 관리자도 따라가지 않는다.
select page_id as gone_id from public.save_revision('사라질 문서', null, wiki('본문')) \gset
select * from public.save_revision('사라짐', null, wiki('#넘겨주기 [[사라질 문서]]'));
select logout();
select login(:admin);
select public.delete_page(:gone_id, '정리');
select is(public.get_page_view('사라짐') ->> 'title', '사라짐',
  'a redirect to a deleted page is not followed');
select is(public.get_page_view('사라짐') #>> '{redirect,state}', 'missing',
  'and its target is reported as missing');
select logout();

-- ── 이동이 넘겨주기를 정리한다 ───────────────────────────────────────────────
select pg_temp.forget_recent_writes();
select login(:alice);
select page_id as outing_id from public.save_revision('외출', null, wiki('외출 본문')) \gset
select page_id as alias_id from public.save_revision('외출 신청', null, wiki('#넘겨주기 [[외출]]')) \gset
select page_id as other_alias_id from public.save_revision('외박', null, wiki('#넘겨주기 [[외출]]')) \gset

-- 다른 이름을 정식 이름으로 올린다.
select lives_ok(
  $$select * from public.move_page('외출', '외출 신청')$$,
  'a page can move onto a redirect that points to it'
);
select is((select title from public.pages where id = :outing_id), '외출 신청',
  'the page takes the new title');
select is_empty(format('select 1 from public.pages where id = %s', :alias_id),
  'the redirect that held the title is removed');
select is((select redirect_target from public.pages where title = '외출'), '외출 신청',
  'the old title becomes a redirect to the new one');
-- 화면의 `redirectDoc`(app/features/editor/model/doc-io.ts)과 같은 모양이어야 한다.
select is(
  (select revision.body from public.pages as page
   join public.revisions as revision on revision.id = page.current_revision_id
   where page.title = '외출'),
  '{"type": "doc", "attrs": {"redirect": "외출 신청"}, "content": [{"type": "paragraph"}]}'::jsonb,
  'and its body has the same shape the redirect form saves'
);
select is((select redirect_target from public.pages where id = :other_alias_id), '외출 신청',
  'other redirects to the old title follow the move');
select is(
  (select revision.summary from public.pages as page
   join public.revisions as revision on revision.id = page.current_revision_id
   where page.id = :other_alias_id),
  '외출 이동에 따라 대상을 외출 신청(으)로 바꿈',
  'and say why they changed'
);
select is(public.get_page_view('외박') ->> 'title', '외출 신청',
  'so they still land on the page in one hop');

-- 넘겨주기를 남기지 않아도 넘겨주기는 따라온다.
select * from public.save_revision('점호', null, wiki('점호 본문'));
select * from public.save_revision('점호 시간', null, wiki('#넘겨주기 [[점호]]'));
select * from public.move_page('점호', '저녁 점호', false);
select is_empty($$select 1 from public.pages where title = '점호'$$,
  'without a redirect the old title is gone');
select is((select redirect_target from public.pages where title = '점호 시간'), '저녁 점호',
  'but redirects to it are still updated');

-- 넘겨주기 문서를 옮기면 남기는 넘겨주기와 따라오는 넘겨주기가 그 대상을 가리킨다.
select * from public.save_revision('야자', null, wiki('야자 본문'));
select * from public.save_revision('야간 자습', null, wiki('#넘겨주기 [[야자]]'));
select logout();
select pg_temp.force_redirect('야자습', '야간 자습');
select login(:alice);
select * from public.move_page('야간 자습', '야간자습');
select is((select redirect_target from public.pages where title = '야간 자습'), '야자',
  'moving a redirect leaves a redirect to its target, not a double redirect');
select is((select redirect_target from public.pages where title = '야자습'), '야자',
  'and redirects to it skip straight to the target');
select throws_ok($$select * from public.move_page('야간자습', '야자')$$, 'WK015', 'redirect to itself',
  'a redirect cannot be moved onto its own target');

-- 내용이 있던 적이 있는 넘겨주기는 지우지 않는다.
select * from public.save_revision('귀가', null, wiki('귀가 본문'));
select revision_id as homecoming_rev
from public.save_revision('귀가 신청', null, wiki('따로 쓰던 문서')) \gset
select * from public.save_revision('귀가 신청', :homecoming_rev, wiki('#넘겨주기 [[귀가]]'));
select throws_ok($$select * from public.move_page('귀가', '귀가 신청')$$, 'WK009', null,
  'a redirect with earlier content keeps its title');

-- 다른 문서로 넘겨주는 문서도 그대로다.
select throws_ok($$select * from public.move_page('귀가', '외박')$$, 'WK009', null,
  'a redirect to another page keeps its title');

-- 보호된 넘겨주기는 관리자만 치운다.
select page_id as guarded_id from public.save_revision('귀가 시간', null, wiki('#넘겨주기 [[귀가]]')) \gset
select logout();
update public.pages set protection = 'admin' where id = :guarded_id;
select login(:alice);
select throws_ok($$select * from public.move_page('귀가', '귀가 시간')$$, 'WK009', null,
  'a member cannot remove a protected redirect by moving onto it');
select logout();
select login(:admin);
select lives_ok($$select * from public.move_page('귀가', '귀가 시간')$$,
  'an admin can');
select logout();

-- ── 넘겨주기 삭제 ────────────────────────────────────────────────────────────
select pg_temp.forget_recent_writes();
select login(:alice);
select * from public.save_revision('급식', null, wiki('급식 본문'));
select page_id as meal_alias_id, revision_id as meal_alias_rev
from public.save_revision('밥', null, wiki('#넘겨주기 [[급식]]')) \gset

select throws_ok(format($$select public.remove_redirect('밥', %s)$$, :meal_alias_rev - 1),
  'WK001', null, 'removing a redirect needs the current revision');
select throws_ok(
  format($$select public.remove_redirect('급식', %s)$$,
    (select current_revision_id from public.pages where title = '급식')),
  'WK015', 'not a redirect', 'a normal page cannot be removed this way');
-- 문서를 넘겨주기로 바꾼 뒤 없애는 두 단계로 일반 문서를 삭제할 수 없다.
select throws_ok(
  format($$select public.remove_redirect('귀가 신청', %s)$$,
    (select current_revision_id from public.pages where title = '귀가 신청')),
  'WK015', 'redirect with earlier content', 'a redirect with earlier content cannot be removed');

select lives_ok(format($$select public.remove_redirect('밥', %s, '안 쓰는 이름')$$, :meal_alias_rev),
  'a member can remove a redirect');
select is(public.get_page_view('밥') ->> 'found', 'false',
  'the removed redirect is a missing page to members');
select is_empty($$select 1 from public.pages where title = '밥'$$,
  'and its row is hidden from them');
select logout();
select is(
  (select revision.kind || ':' || revision.summary from public.pages as page
   join public.revisions as revision on revision.id = page.current_revision_id
   where page.id = :meal_alias_id and page.deleted_at is not null),
  'delete:안 쓰는 이름', 'the removal is kept as a delete revision for admins');

-- 그 제목은 빈 자리다. 새 문서를 쓰면 같은 문서 행이 이어진다.
select login(:bob);
select is((select page_id from public.save_revision('밥', null, wiki('밥 본문'))), :meal_alias_id::bigint,
  'another member can write a new page at the removed title');
select is((select redirect_target from public.pages where title = '밥'), null,
  'and it is a normal page again');

-- 이동은 빈 자리로 치지 않는다(자리에 있던 삭제 기록이 지워진다).
select page_id as lunch_alias_id, revision_id as lunch_alias_rev
from public.save_revision('점심', null, wiki('#넘겨주기 [[급식]]')) \gset
select public.remove_redirect('점심', :lunch_alias_rev);
select * from public.save_revision('중식', null, wiki('중식 본문'));
select throws_ok($$select * from public.move_page('중식', '점심', false)$$, 'WK009', null,
  'a member cannot move a page onto a removed redirect');
select logout();

-- 관리자에게는 삭제된 넘겨주기가 보인다. 따라가지 않고, 삭제 판을 기준으로 써도 자리가 되살아난다.
select login(:admin);
select is(public.get_page_view('점심') ->> 'title', '점심',
  'an admin is not redirected by a removed redirect');
select lives_ok(
  format($$select * from public.save_revision('점심', %s, wiki('점심 본문'))$$,
    (select current_revision_id from public.pages where id = :lunch_alias_id)),
  'an admin can write at the removed title from the delete revision');
select is((select deleted_at from public.pages where id = :lunch_alias_id), null,
  'and the page is no longer deleted');
select logout();
select login(:bob);

-- 보호된 넘겨주기는 관리자만 없애고, 없앤 뒤에도 빈 자리가 아니다.
select page_id as guarded_alias_id, revision_id as guarded_alias_rev
from public.save_revision('석식', null, wiki('#넘겨주기 [[급식]]')) \gset
select logout();
update public.pages set protection = 'admin' where id = :guarded_alias_id;
select login(:bob);
select throws_ok(format($$select public.remove_redirect('석식', %s)$$, :guarded_alias_rev),
  'WK003', null, 'a member cannot remove a protected redirect');
select logout();
select login(:admin);
select lives_ok(format($$select public.remove_redirect('석식', %s)$$, :guarded_alias_rev),
  'an admin can');
select logout();
select login(:bob);
select throws_ok($$select * from public.save_revision('석식', null, wiki('석식 본문'))$$,
  'WK008', null, 'a protected title stays taken after its redirect is removed');
select logout();

-- ── 특수 기능: 손볼 넘겨주기 ─────────────────────────────────────────────────
select login(:alice);
select set_eq(
  $$select title, target, next from public.redirect_issues()$$,
  $$values ('기숙'::text, '긱사'::text, '기숙사'::text),
           ('고리 1', '고리 2', '고리 1'),
           ('고리 2', '고리 1', '고리 2'),
           ('옛 넘겨주기', '옛 넘겨주기 2', '기숙사'),
           ('끊김', '없는 문서', null),
           ('없는 곳', '아직 없는 문서', null),
           ('사라짐', '사라질 문서', null)$$,
  'broken and double redirects are listed, deleted targets count as missing'
);

-- ── 넘겨주기 끝까지 따라가기 ─────────────────────────────────────────────────
select results_eq(
  $$select title, via, status from public.resolve_redirect('기숙')$$,
  $$values ('기숙사'::text, '기숙'::text, 'page'::text)$$,
  'resolve_redirect follows a chain to the final page and names the first redirect'
);
select results_eq(
  $$select title, via, status from public.resolve_redirect('기숙사')$$,
  $$values ('기숙사'::text, null::text, 'page'::text)$$,
  'a normal page resolves to itself'
);
select results_eq(
  $$select title, via, status from public.resolve_redirect('끊김')$$,
  $$values (null::text, '끊김'::text, 'missing'::text)$$,
  'a redirect to a missing page is missing'
);
select results_eq(
  $$select title, via, status from public.resolve_redirect('아무것도 없음')$$,
  $$values (null::text, null::text, 'missing'::text)$$,
  'a missing title is missing'
);
select results_eq(
  $$select title, via, status from public.resolve_redirect('기숙[사]')$$,
  $$values (null::text, null::text, 'missing'::text)$$,
  'an unusable title is missing, not a loop'
);
select results_eq(
  $$select title, via, status from public.resolve_redirect('기숙', '긱사')$$,
  $$values (null::text, '기숙'::text, 'stop'::text)$$,
  'following stops at the given page'
);
select results_eq(
  $$select title, via, status from public.resolve_redirect('고리 1')$$,
  $$values (null::text, '고리 1'::text, 'loop'::text)$$,
  'a redirect loop stops'
);

select logout();
select * from finish();
rollback;
