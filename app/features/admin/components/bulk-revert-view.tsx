import { ChevronDown } from "lucide-react";
import { useState } from "react";
import { Link, useNavigate } from "react-router";

import { bulkRevert } from "../data/mutations";
import {
  BULK_REVERT_PREVIEW_LIMIT,
  listAuthorEdits,
  type LookupSource,
} from "../data/queries";
import { authorEditsHref } from "../model/author-lookup";
import {
  BULK_REVERT_MAX,
  bulkRevertHref,
  clearSelection,
  describeBulkRevertResult,
  firstEditSince,
  isSelectable,
  markProcessed,
  selectedRows,
  type BulkRevertOutcome,
  type BulkRevertRow,
  type BulkRevertStatus,
} from "../model/bulk-revert";
import { describeAdminError } from "../model/log";
import { InlineRevisionDiff } from "./inline-revision-diff";
import { BanEditorDialog } from "./ban-length-dialog";
import { ReasonDialog } from "./reason-dialog";
import { pageHref } from "~/features/markup";
import { formatDateTime } from "~/shared/lib/time";
import { Badge } from "~/shared/ui/badge";
import { Button } from "~/shared/ui/button";
import { Spinner } from "~/shared/ui/spinner";

interface BulkRevertViewProps {
  lookupId: string;
  /** 조회의 근거 판. 허가가 끝나면 이 판에서 다시 조회한다. */
  sourceRevisionId: number;
  source: LookupSource;
  expiresAt: string;
  /** 시작점. `null`이면 대상의 모든 편집. */
  fromRevisionId: number | null;
  /** 시작점 판의 문서와 시각. 범위가 맞는지 관리자가 확인한다. */
  fromEdit: { pageTitle: string; createdAt: string } | null;
  rows: BulkRevertRow[];
  /** 마지막 실행의 요약. 라우트가 가진다(다시 읽을 때 허가가 끝나도 남게). */
  result: string | null;
  onResult: (summary: string) => void;
  /** 실행한 뒤 미리보기를 다시 읽는다. */
  onDone: () => void;
}

const HOUR_MS = 60 * 60 * 1000;
/** 시작점을 찾을 때 한 번에 읽는 편집 수. 서버의 최대치(`list_author_edits`)와 같다. */
const EDITS_PER_READ = 500;

/**
 * 한 사람이 시작점부터 쓴 편집을 여러 문서에서 한 번에 걷어 낸다(관리자 전용). 문서마다 무엇을 할지
 * 미리 보이고, 관리자가 고른 문서만 처리한다. 계획은 실행할 때 서버가 다시 세운다.
 */
export function BulkRevertView({
  lookupId,
  sourceRevisionId,
  source,
  expiresAt,
  fromRevisionId,
  fromEdit,
  rows: loadedRows,
  result,
  onResult,
  onDone,
}: BulkRevertViewProps) {
  const navigate = useNavigate();
  // 관리자가 바꾼 칸(문서 id → 고름). 나머지는 기본값을 따른다. 다시 읽은 뒤 고를 수 없게 된 줄은
  // 저절로 빠진다.
  const [overrides, setOverrides] = useState<ReadonlyMap<number, boolean>>(
    new Map(),
  );
  // 이 화면에서 처리한 문서와 결과. 다시 읽은 줄에 덧씌운다(`markProcessed`).
  const [processed, setProcessed] = useState<
    ReadonlyMap<number, BulkRevertOutcome>
  >(new Map());
  const [expanded, setExpanded] = useState<ReadonlySet<number>>(new Set());
  const [confirming, setConfirming] = useState(false);
  const [banning, setBanning] = useState(false);
  const [banned, setBanned] = useState(false);
  const [moving, setMoving] = useState(false);
  const [error, setError] = useState<string | null>(null);

  const rows = markProcessed(loadedRows, processed);
  const selected = selectedRows(rows, overrides);
  const selectedIds = new Set(selected.map((row) => row.pageId));
  // 세 묶음: 처리할 문서(고를 수 있음), 손으로 확인할 문서, 할 일이 없는 문서. 순서는 묶음 안에서
  // 그대로다(기본 선택이 위에서부터 고른다).
  const todoRows = rows.filter(isSelectable);
  const checkRows = rows.filter(needsManualCheck);
  const idleRows = rows.filter(
    (row) => !isSelectable(row) && !needsManualCheck(row),
  );
  const revertCount = selected.filter((row) => row.status === "revert").length;
  const tooMany = selected.length > BULK_REVERT_MAX;

  function setChecked(pageId: number, checked: boolean) {
    setOverrides((current) => new Map(current).set(pageId, checked));
  }

  function toggleExpanded(pageId: number) {
    setExpanded((current) => {
      const next = new Set(current);
      if (!next.delete(pageId)) next.add(pageId);
      return next;
    });
  }

  /** 시작점을 `since` 뒤의 첫 편집으로 옮긴다. `null`이면 모든 편집. */
  async function moveStart(since: number | null) {
    setError(null);
    if (since === null) {
      void navigate(bulkRevertHref(lookupId, sourceRevisionId));
      return;
    }
    setMoving(true);
    try {
      // 편집은 최신순으로 500개씩 온다. 그 시각보다 오래된 편집이 나오거나 목록이 끝날 때까지 읽는다.
      let first: number | null = null;
      let before: number | undefined;
      for (;;) {
        const edits = await listAuthorEdits(lookupId, before, EDITS_PER_READ);
        first = firstEditSince(edits, since) ?? first;
        const oldest = edits.at(-1);
        if (
          !oldest ||
          edits.length < EDITS_PER_READ ||
          new Date(oldest.createdAt).getTime() < since
        )
          break;
        before = oldest.id;
      }
      if (first === null) {
        setError("선택한 시간대에 작성자의 편집이 없습니다.");
        return;
      }
      void navigate(bulkRevertHref(lookupId, sourceRevisionId, first));
    } catch (caught) {
      setError(describeAdminError(caught));
    } finally {
      setMoving(false);
    }
  }

  return (
    <div>
      <h1 className="mb-4 border-b pb-3 text-2xl font-bold">일괄 되돌리기</h1>

      <div className="mb-4 space-y-2 text-sm">
        <div className="flex flex-wrap items-center gap-2">
          <p className="text-muted-foreground">
            대상 · ‘{source.pageTitle}’의 가명 ‘{source.authorPseudonym}’으로
            편집한 작성자. {formatDateTime(expiresAt)}까지 조회 가능.
          </p>
          {banned ? (
            <span role="status">차단했습니다.</span>
          ) : (
            <Button
              size="xs"
              variant="outline"
              onClick={() => setBanning(true)}
            >
              작성자 차단
            </Button>
          )}
        </div>
        <div className="flex flex-wrap items-center gap-2">
          <span className="font-medium">
            범위:{" "}
            {fromRevisionId === null
              ? "모든 편집"
              : `r${fromRevisionId}${
                  fromEdit
                    ? `(${fromEdit.pageTitle}, ${formatDateTime(fromEdit.createdAt)})`
                    : ""
                }부터의 편집`}
          </span>
          <Button
            size="xs"
            variant="outline"
            disabled={moving}
            onClick={() => void moveStart(Date.now() - HOUR_MS)}
          >
            최근 1시간
          </Button>
          <Button
            size="xs"
            variant="outline"
            disabled={moving}
            onClick={() => void moveStart(new Date().setHours(0, 0, 0, 0))}
          >
            오늘
          </Button>
          {/* 지금 범위가 전체면 눌린 모양으로 보인다(꺼진 단추로 보이지 않게). */}
          <Button
            size="xs"
            variant={fromRevisionId === null ? "secondary" : "outline"}
            aria-pressed={fromRevisionId === null}
            disabled={moving}
            onClick={() => void moveStart(null)}
          >
            전체
          </Button>
          {moving ? <Spinner /> : null}
          <Link
            to={authorEditsHref(sourceRevisionId, lookupId)}
            className="text-primary hover:underline"
          >
            목록에서 시작 판 선택
          </Link>
        </div>
        <p className="text-muted-foreground">
          문서마다 시작점 직전 판의 내용으로 되돌립니다. 이동한 문서의 제목은
          유지됩니다.
        </p>
      </div>

      {result ? (
        <p role="status" className="mb-3 rounded-md bg-muted px-3 py-2 text-sm">
          작업 완료 · {result}
        </p>
      ) : null}
      {error ? (
        <p role="alert" className="mb-3 text-sm text-destructive">
          {error}
        </p>
      ) : null}

      {/* 결과와 오류가 설명에 밀리지 않게 그 아래에 둔다. */}
      <StatusLegend />

      {rows.length >= BULK_REVERT_PREVIEW_LIMIT ? (
        <p role="status" className="mb-3 text-sm">
          최근에 편집한 문서 {BULK_REVERT_PREVIEW_LIMIT}개까지 표시합니다.
          처리한 뒤 다음 문서를 확인할 수 있습니다.
        </p>
      ) : null}

      {rows.length === 0 ? (
        <p className="py-6 text-center text-muted-foreground">
          선택한 범위에서 되돌릴 편집이 없습니다.
        </p>
      ) : (
        <div className="space-y-6 text-sm">
          {/* 할 수 있는 일이 먼저다. 고를 수 없는 줄이 섞이면 처리할 문서가 목록 아래로 밀린다. */}
          <section>
            <h2 className="mb-2 text-base font-semibold">
              처리할 문서 {todoRows.length}개
            </h2>
            {todoRows.length === 0 ? (
              <p className="rounded-md border border-dashed px-3 py-6 text-center text-muted-foreground">
                처리할 문서가 없습니다.
              </p>
            ) : (
              <>
                <div className="mb-2 flex flex-wrap items-center gap-2">
                  <Button
                    size="xs"
                    variant="outline"
                    onClick={() => setOverrides(new Map())}
                  >
                    기본 선택
                  </Button>
                  <Button
                    size="xs"
                    variant="outline"
                    onClick={() => setOverrides(clearSelection(rows))}
                  >
                    선택 해제
                  </Button>
                  {todoRows.length > BULK_REVERT_MAX ? (
                    <span className="text-muted-foreground">
                      목록 위에서부터 최대 {BULK_REVERT_MAX}개를 자동
                      선택합니다. 처리 후 다음 문서를 선택합니다.
                    </span>
                  ) : null}
                </div>
                <ul className="divide-y rounded-md border">
                  {todoRows.map((row) => (
                    <BulkRevertItem
                      key={row.pageId}
                      row={row}
                      checked={selectedIds.has(row.pageId)}
                      onCheckedChange={(checked) =>
                        setChecked(row.pageId, checked)
                      }
                      open={expanded.has(row.pageId)}
                      onToggle={() => toggleExpanded(row.pageId)}
                    />
                  ))}
                </ul>
              </>
            )}
          </section>

          {checkRows.length > 0 ? (
            <section>
              <h2 className="mb-1 text-base font-semibold">
                직접 확인할 문서 {checkRows.length}개
              </h2>
              <p className="mb-2 text-xs text-muted-foreground">
                자동으로 되돌릴 수 없습니다. 문서의 편집 기록에서 처리해 주세요.
              </p>
              <ul className="divide-y rounded-md border">
                {checkRows.map((row) => (
                  <BulkRevertItem key={row.pageId} row={row} />
                ))}
              </ul>
            </section>
          ) : null}

          {idleRows.length > 0 ? (
            <details>
              <summary className="cursor-pointer text-muted-foreground select-none hover:text-foreground">
                할 일이 없는 문서 {idleRows.length}개 (이미 처리했거나 바뀔
                내용이 없음)
              </summary>
              <ul className="mt-2 divide-y rounded-md border">
                {idleRows.map((row) => (
                  <BulkRevertItem
                    key={row.pageId}
                    row={row}
                    // 건너뛴 문서는 이 화면이 처리한 것이 아니다.
                    done={
                      (processed.get(row.pageId) ?? "skipped") !== "skipped"
                    }
                  />
                ))}
              </ul>
            </details>
          ) : null}
        </div>
      )}

      {/* 목록이 길어도 고른 수와 실행 단추가 늘 보이게 화면 아래에 붙인다. */}
      {todoRows.length > 0 ? (
        <div className="sticky bottom-0 z-10 mt-4 flex flex-wrap items-center gap-x-3 gap-y-2 border-t bg-background py-3 text-sm">
          <Button
            variant="destructive"
            disabled={selected.length === 0 || tooMany}
            onClick={() => setConfirming(true)}
          >
            선택한 문서 {selected.length}개 처리
          </Button>
          <span className="text-muted-foreground">
            {selected.length === 0
              ? "문서를 선택해 주세요."
              : `되돌리기 ${revertCount}개 · 삭제 ${selected.length - revertCount}개`}
          </span>
          {tooMany ? (
            <span className="text-destructive">
              한 번에 {BULK_REVERT_MAX}개까지 처리할 수 있습니다.
            </span>
          ) : null}
        </div>
      ) : null}

      <ReasonDialog
        open={confirming}
        onOpenChange={setConfirming}
        title="일괄 되돌리기"
        description={`선택한 문서 ${selected.length}개를 처리합니다(되돌리기 ${revertCount}개, 삭제 ${selected.length - revertCount}개). 새 판의 작성자는 내 관리자 이름(예: ‘관리자 B’)으로 표시되며, 관리 기록에도 그 이름으로 한 건 남습니다. 여러 문서가 동시에 변경되므로 기록을 보는 사람이 문서별 가명을 같은 작성자로 추정할 수 있습니다.`}
        confirmLabel="처리"
        destructive
        onConfirm={async (reason) => {
          const results = await bulkRevert(
            lookupId,
            fromRevisionId,
            selected.map((row) => ({
              pageId: row.pageId,
              currentRevisionId: row.currentRevisionId,
            })),
            reason,
          );
          setProcessed((current) => {
            const next = new Map(current);
            for (const { pageId, outcome } of results)
              next.set(pageId, outcome);
            return next;
          });
          onResult(
            describeBulkRevertResult(
              results.map((item) => item.outcome),
              selected.length,
            ),
          );
          setExpanded(new Set());
        }}
        onDone={onDone}
      />

      <BanEditorDialog
        open={banning}
        onOpenChange={setBanning}
        revisionId={sourceRevisionId}
        target={`${source.authorPseudonym} (${source.pageTitle})`}
        onDone={() => setBanned(true)}
      />
    </div>
  );
}

/** 자동으로 되돌릴 수 없어 관리자가 편집 기록에서 직접 볼 줄. */
function needsManualCheck(row: BulkRevertRow): boolean {
  return row.status === "conflict" || row.status === "hidden";
}

/**
 * 문서 한 줄. `onCheckedChange`를 주면 고를 수 있는 줄이고, 바뀔 내용을 펼쳐 볼 수 있다. 주지 않으면
 * 상태만 보인다.
 */
function BulkRevertItem({
  row,
  checked = false,
  onCheckedChange,
  open = false,
  onToggle,
  done = false,
}: {
  row: BulkRevertRow;
  checked?: boolean;
  onCheckedChange?: (checked: boolean) => void;
  open?: boolean;
  onToggle?: () => void;
  /** 이 화면에서 방금 처리한 문서다. */
  done?: boolean;
}) {
  return (
    <li className="px-3 py-2">
      <div className="flex flex-wrap items-center gap-2">
        {onCheckedChange ? (
          <input
            type="checkbox"
            aria-label={`‘${row.pageTitle}’ 선택`}
            checked={checked}
            onChange={(event) => onCheckedChange(event.target.checked)}
            className="size-4 accent-primary coarse:size-5"
          />
        ) : null}
        <Link
          to={pageHref(row.pageTitle, "history")}
          className="font-medium text-primary hover:underline"
        >
          {row.pageTitle}
        </Link>
        <StatusBadge
          status={row.status}
          restore={`r${row.restoreRevisionId}`}
          done={done}
        />
        <span className="text-muted-foreground">편집 {row.editCount}개</span>
        {onToggle ? (
          <Button
            type="button"
            size="xs"
            variant="ghost"
            className="ml-auto"
            aria-expanded={open}
            aria-label={
              open
                ? `${row.pageTitle} 바뀔 내용 접기`
                : `${row.pageTitle} 바뀔 내용 펼치기`
            }
            onClick={onToggle}
          >
            바뀔 내용
            <ChevronDown
              className={open ? "rotate-180 transition" : "transition"}
            />
          </Button>
        ) : null}
      </div>
      <RowNote row={row} indent={onCheckedChange !== undefined} />
      {open ? (
        <div className="pt-1">
          <InlineRevisionDiff
            pageId={row.pageId}
            beforeId={row.currentRevisionId}
            afterId={row.restoreRevisionId}
          />
        </div>
      ) : null}
    </li>
  );
}

/**
 * 줄의 상태. 할 일("되돌리기", "문서 삭제")과 이미 그런 것("이미 삭제됨")을 말로 구분한다. 둘 다
 * "삭제"로 쓰면 무엇이 실행되는지 헷갈린다.
 */
function StatusBadge({
  status,
  restore,
  done = false,
}: {
  status: BulkRevertStatus;
  /** 돌아갈 판의 이름("r15"). 설명에서는 "앞 판"처럼 쓴다. */
  restore: string;
  /** 이 화면에서 방금 처리했다. */
  done?: boolean;
}) {
  switch (status) {
    case "revert":
      return <Badge variant="secondary">{restore}로 되돌리기</Badge>;
    case "delete":
      return <Badge variant="destructive">문서 삭제</Badge>;
    case "same":
      return <Badge variant="outline">변경 없음</Badge>;
    case "clean":
      return <Badge variant="outline">이미 되돌려짐</Badge>;
    case "hidden":
      return <Badge variant="outline">숨긴 판</Badge>;
    case "conflict":
      return <Badge variant="outline">충돌</Badge>;
    case "deleted":
      return (
        <Badge variant="outline">{done ? "삭제 완료" : "이미 삭제됨"}</Badge>
      );
    case "reverted":
      return <Badge variant="outline">되돌리기 완료</Badge>;
  }
}

/** 설명에 보일 배지와 그 문서가 어떻게 처리되는지. 목록의 묶음과 같은 순서다. */
const LEGEND: {
  status: BulkRevertStatus;
  done?: boolean;
  text: string;
}[] = [
  {
    status: "revert",
    text: "작성자의 편집을 걷어 내고, 그 앞 판의 내용으로 새 판을 씁니다. 배지의 번호가 돌아갈 판입니다.",
  },
  {
    status: "delete",
    text: "작성자가 만든 문서라 돌아갈 판이 없습니다. 문서를 삭제합니다. 관리자는 나중에 복구할 수 있습니다.",
  },
  {
    status: "conflict",
    text: "작성자의 편집 뒤에 다른 사람이 편집했습니다. 처리하지 않습니다. 편집 기록에서 직접 고쳐 주세요.",
  },
  {
    status: "hidden",
    text: "돌아갈 판이 숨긴 판입니다. 숨긴 내용이 다시 공개되지 않게 처리하지 않습니다.",
  },
  {
    status: "same",
    text: "되돌려도 본문이 같습니다(이동만 했거나 작성자가 스스로 되돌림). 할 일이 없습니다.",
  },
  {
    status: "clean",
    text: "다른 사람이 이미 작성자의 편집 앞 내용으로 되돌렸습니다. 할 일이 없습니다.",
  },
  { status: "deleted", text: "이미 삭제된 문서입니다. 할 일이 없습니다." },
  { status: "reverted", text: "이 화면에서 방금 되돌렸습니다." },
  { status: "deleted", done: true, text: "이 화면에서 방금 삭제했습니다." },
];

/** 가능한 배지를 모두 보이고, 배지마다 무엇이 실행되는지 적는다. */
function StatusLegend() {
  return (
    <details open className="mb-4 rounded-md border px-3 py-2 text-sm">
      <summary className="cursor-pointer font-medium select-none">
        배지 설명
      </summary>
      <dl className="mt-2 space-y-1.5">
        {LEGEND.map((item) => (
          <div
            key={`${item.status}${item.done ? "-done" : ""}`}
            className="gap-2 sm:flex sm:items-baseline"
          >
            <dt className="shrink-0 sm:w-36">
              <StatusBadge
                status={item.status}
                restore="r번호"
                done={item.done}
              />
            </dt>
            <dd className="text-muted-foreground">{item.text}</dd>
          </div>
        ))}
      </dl>
      <p className="mt-2 text-xs text-muted-foreground">
        ‘되돌리기’와 ‘문서 삭제’만 선택할 수 있습니다. 선택한 문서만 처리합니다.
      </p>
    </details>
  );
}

/**
 * 줄 아래의 안내. 관리자가 손으로 할 일이 있으면 알린다. 모든 삭제 줄에 같은 말("복구할 수 있다")은
 * 배지 설명(`StatusLegend`)에 한 번만 둔다.
 */
function RowNote({ row, indent }: { row: BulkRevertRow; indent: boolean }) {
  const notes: string[] = [];
  if (row.status === "conflict") {
    notes.push(
      "작성자의 편집 뒤에 다른 편집이 있습니다. 편집 기록에서 확인해 주세요.",
    );
  }
  if (row.status === "delete" && row.moveLeftover) {
    notes.push(
      "문서 이동 시 이전 제목에 남긴 넘겨주기입니다. 이동으로 대체할 수 있어 자동 선택에서 제외합니다.",
    );
  }
  if (row.status === "hidden") {
    notes.push(
      `되돌릴 판 r${row.restoreRevisionId}가 숨겨져 있어 이 문서를 건너뜁니다. 편집 기록에서 확인해 주세요.`,
    );
  }
  if (row.keptCount > 0) {
    notes.push(
      `다른 작성자가 그 뒤에 편집한 기록이 있어 앞선 편집 ${row.keptCount}건은 남습니다.`,
    );
  }
  if (row.hasMove) {
    notes.push(
      "문서 이동 기록이 있습니다. 제목을 되돌리려면 문서 이동 기능을 사용해 주세요.",
    );
  }
  if (notes.length === 0) return null;
  return (
    <p
      className={
        indent
          ? "mt-1 pl-6 text-xs text-muted-foreground"
          : "mt-1 text-xs text-muted-foreground"
      }
    >
      {notes.join(" ")}
    </p>
  );
}
