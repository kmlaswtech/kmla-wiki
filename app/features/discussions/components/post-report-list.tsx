import { useState } from "react";
import { Link } from "react-router";

import { resolvePostReports, setPostHidden } from "../data/mutations";
import { describeDiscussionError } from "../model/errors";
import { postHref } from "../model/rules";
import type { OpenPostReport } from "../model/types";
import { PostText } from "./post-text";
import { ReasonDialog, useResolveReport } from "~/features/admin";
import { ReportNoteList } from "~/features/reports";
import { LinkButton } from "~/shared/components/link-button";
import { formatDateTime } from "~/shared/lib/time";
import { Badge } from "~/shared/ui/badge";
import { Button } from "~/shared/ui/button";

/**
 * 처리되지 않은 토론 글 신고를 글별로 보인다(관리자 전용). 글 본문을 바로 보이고, [글 숨기기]로
 * 숨기면 신고도 닫힌다. 다른 조치를 했거나 조치할 일이 없으면 [처리 완료]이나 [기각]으로 닫는다.
 */
export function PostReportList({
  reports,
  onChanged,
}: {
  reports: OpenPostReport[];
  /** 조치하거나 닫은 뒤 목록을 다시 읽는다. */
  onChanged: () => void;
}) {
  // 빈 상태의 말은 부르는 화면이 정한다(판과 토론 글이 모두 없을 때 한 번).
  if (reports.length === 0) return null;
  return (
    <ul className="divide-y rounded-md border text-sm">
      {reports.map((report) => (
        <PostReportItem
          key={report.postId}
          report={report}
          onChanged={onChanged}
        />
      ))}
    </ul>
  );
}

function PostReportItem({
  report,
  onChanged,
}: {
  report: OpenPostReport;
  onChanged: () => void;
}) {
  const [hiding, setHiding] = useState(false);
  const { pending, error, resolve } = useResolveReport(
    (resolution) => resolvePostReports(report.postId, resolution),
    describeDiscussionError,
    onChanged,
  );

  const title = `${report.pageTitle} · ${report.discussionTitle}`;
  return (
    <li className="px-3 py-2">
      <div className="flex flex-wrap items-center gap-x-2 gap-y-1">
        <Link
          to={postHref(report.discussionId, report.postId)}
          className="font-medium text-primary hover:underline"
        >
          {title}
        </Link>
        <span className="text-muted-foreground">{report.authorName}</span>
        <span className="text-muted-foreground">
          {formatDateTime(report.postCreatedAt)}
        </span>
        {report.kind === "open" ? (
          <Badge variant="secondary">첫 글</Badge>
        ) : null}
        {report.dismissedCount > 0 ? (
          <Badge variant="outline">이전 기각 {report.dismissedCount}건</Badge>
        ) : null}
      </div>

      <div className="mt-1 border-l-2 pl-3 text-muted-foreground">
        <PostText text={report.body} />
      </div>

      <ReportNoteList notes={report.reports} />

      {/* 글과 신고 내용을 읽은 뒤에 누르도록 조치는 아래 줄에 둔다. */}
      <div className="mt-2 flex flex-wrap items-center gap-1">
        <LinkButton
          to={postHref(report.discussionId, report.postId)}
          size="xs"
          variant="outline"
        >
          토론에서 보기
        </LinkButton>
        <span className="ml-auto flex flex-wrap items-center gap-1">
          <Button
            size="xs"
            variant="destructive"
            disabled={pending}
            onClick={() => setHiding(true)}
          >
            글 숨기기
          </Button>
          <Button
            size="xs"
            variant="outline"
            disabled={pending}
            onClick={() => void resolve("handled")}
          >
            처리 완료
          </Button>
          <Button
            size="xs"
            variant="ghost"
            disabled={pending}
            onClick={() => void resolve("dismissed")}
          >
            기각
          </Button>
        </span>
      </div>

      {error ? (
        <p role="alert" className="mt-1 text-destructive">
          {error}
        </p>
      ) : null}

      <ReasonDialog
        open={hiding}
        onOpenChange={setHiding}
        title="글 숨기기"
        description={`${report.authorName}의 글을 숨깁니다. 회원에게는 "관리자가 숨긴 글"로 보이고, 이 글에 대한 신고는 ‘처리 완료’로 표시됩니다.`}
        confirmLabel="숨기기"
        destructive
        onConfirm={(reason) => setPostHidden(report.postId, true, reason)}
        onDone={onChanged}
      />
    </li>
  );
}
