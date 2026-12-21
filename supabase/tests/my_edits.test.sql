-- 내 편집: 내가 쓴 판만 모아 보기, 쪽 넘기기, 합계, 숨긴 판과 삭제된 문서 빼기.
begin;
\ir helpers.inc
select * from no_plan();

-- alice가 두 문서에 세 번, bob이 한 번, admin이 한 번 쓴다.
select login(:alice);
select page_id as p1, revision_id as a1 from public.save_revision('내 편집 하나', null, wiki('첫 판')) \gset
select page_id as p2, revision_id as a2 from public.save_revision('내 편집 둘', null, wiki('첫 판')) \gset
select logout();
select login(:bob);
select revision_id as b1 from public.save_revision('내 편집 하나', :a1, wiki('bob의 판')) \gset
select logout();
select login(:alice);
select revision_id as a3 from public.save_revision('내 편집 하나', :b1, wiki('alice의 셋째 판'), '고침') \gset
select logout();
select login(:admin);
select revision_id as d1 from public.save_revision('내 편집 둘', :a2, wiki('admin의 판')) \gset
select logout();

-- ── 권한 ─────────────────────────────────────────────────────────────────────
select throws_ok($$select * from public.list_my_edits()$$, '42501', null,
  'a visitor without membership cannot list edits');
select throws_ok($$select * from public.my_edit_totals()$$, '42501', null,
  'a visitor without membership cannot count edits');
select login(:expired);
select throws_ok($$select * from public.list_my_edits()$$, '42501', null,
  'an expired member cannot list edits');
select throws_ok($$select * from public.my_edit_totals()$$, '42501', null,
  'an expired member cannot count edits');
select logout();

-- ── 목록 ─────────────────────────────────────────────────────────────────────
select login(:alice);
select results_eq(
  $$select id, page_title, is_current, summary from public.list_my_edits()$$,
  format(
    $$values (%s::bigint, '내 편집 하나'::text, true, '고침'::text),
             (%s::bigint, '내 편집 둘'::text, false, ''::text),
             (%s::bigint, '내 편집 하나'::text, false, ''::text)$$,
    :a3, :a2, :a1),
  'a member lists only their own edits, newest first'
);
select results_eq(
  $$select author_pseudonym from public.list_my_edits() order by id$$,
  format(
    $$values (public.my_pseudonym(%s)), (public.my_pseudonym(%s)), (public.my_pseudonym(%s))$$,
    :p1, :p2, :p1),
  'each row carries my pseudonym on that page'
);
select isnt(public.my_pseudonym(:p1), public.my_pseudonym(:p2), 'the pseudonym differs between pages');
select results_eq(
  $$select edit_count, page_count from public.my_edit_totals()$$,
  $$values (3, 2)$$,
  'the totals count my edits and the pages they are on'
);

-- 쪽 넘기기.
select results_eq(
  format($$select id from public.list_my_edits(%s)$$, :a3),
  format($$values (%s::bigint), (%s::bigint)$$, :a2, :a1),
  'before reads the older side, newest first'
);
select results_eq(
  format($$select id from public.list_my_edits(null, %s)$$, :a1),
  format($$values (%s::bigint), (%s::bigint)$$, :a2, :a3),
  'after reads the newer side, nearest first'
);
select results_eq(
  format($$select id from public.list_my_edits(null, %s, 1)$$, :a1),
  format($$values (%s::bigint)$$, :a2),
  'after with a limit keeps the rows nearest to the cursor'
);
select is((select count(*) from public.list_my_edits(null, null, 0)), 1::bigint,
  'a limit below one reads one row');
select results_eq(
  format($$select id from public.list_my_edits(%s, %s)$$, :a3, :a1),
  format($$values (%s::bigint), (%s::bigint)$$, :a2, :a1),
  'before wins when both cursors are given'
);
select logout();

select login(:bob);
select results_eq(
  $$select id from public.list_my_edits()$$,
  format($$values (%s::bigint)$$, :b1),
  'another member sees only their own edit'
);
select logout();

-- ── 숨긴 판과 삭제된 문서 ────────────────────────────────────────────────────
update public.revisions set hidden_at = now() where id in (:a3, :d1);
select login(:alice);
select results_eq(
  $$select id from public.list_my_edits()$$,
  format($$values (%s::bigint), (%s::bigint)$$, :a2, :a1),
  'a hidden revision is not in my list'
);
select results_eq(
  $$select edit_count, page_count from public.my_edit_totals()$$,
  $$values (2, 2)$$,
  'and is not counted'
);
select logout();
update public.pages set deleted_at = now() where id = :p2;
select login(:alice);
select results_eq(
  $$select id from public.list_my_edits()$$,
  format($$values (%s::bigint)$$, :a1),
  'revisions on a deleted page are not in my list'
);
select results_eq(
  $$select edit_count, page_count from public.my_edit_totals()$$,
  $$values (1, 1)$$,
  'and are not counted'
);
select logout();

select login(:admin);
select results_eq(
  $$select id, hidden_at is not null, page_deleted from public.list_my_edits()$$,
  format($$values (%s::bigint, true, true)$$, :d1),
  'an admin still sees their own hidden revision on a deleted page'
);
select results_eq(
  $$select edit_count, page_count from public.my_edit_totals()$$,
  $$values (1, 1)$$,
  'and it is counted'
);
select logout();

select * from finish();
rollback;
