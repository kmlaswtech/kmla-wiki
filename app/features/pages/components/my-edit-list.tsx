import { Link } from "react-router";

import { RevisionList } from "./revision-list";
import type { MyEdit } from "../model/types";
import { pageHref } from "~/features/markup";
import { LinkButton } from "~/shared/components/link-button";
import { Badge } from "~/shared/ui/badge";

/**
 * 내가 쓴 판의 목록. 최근 변경과 같은 줄 모양이고, 이름 칸은 그 문서에서의 내 가명이다.
 *
 * 가장 새로운 쪽(`atStart`)이 비었으면 편집이 하나도 없는 것이라 시작하는 길을 안내한다. 다른 쪽이
 * 비었으면(지난 주소) 목록의 빈 문구만 보인다.
 */
export function MyEditList({
  edits,
  atStart,
}: {
  edits: readonly MyEdit[];
  /** `KeysetPage.atStart`. */
  atStart: boolean;
}) {
  return (
    <RevisionList
      revisions={edits}
      empty={
        atStart ? (
          <div className="py-10 text-center text-sm">
            <p className="text-muted-foreground">
              아직 편집한 문서가 없습니다.
            </p>
            <LinkButton
              className="mt-3"
              variant="outline"
              size="sm"
              to="/recent"
            >
              최근 변경 보기
            </LinkButton>
          </div>
        ) : undefined
      }
      pageTitle={(edit) => edit.pageTitle}
      showPage
      actions={(edit) => (
        <>
          {edit.isCurrent ? <Badge variant="secondary">현재 판</Badge> : null}
          {edit.pageDeleted ? (
            <Badge variant="outline">삭제된 문서</Badge>
          ) : null}
          <Link
            to={pageHref(edit.pageTitle, "history")}
            className="rounded px-1.5 py-0.5 text-primary hover:bg-muted"
          >
            기록
          </Link>
        </>
      )}
    />
  );
}
