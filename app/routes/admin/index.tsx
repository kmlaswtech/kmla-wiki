import { useState, type ReactNode } from "react";
import { Link, redirect, useRevalidator } from "react-router";

import type { Route } from "./+types/index";
import {
  AdminNicknameForm,
  listAdmins,
  listMyAuthorLookups,
  listOpenReports,
  listRestorableRevocations,
  OpenLookupList,
  OpenReportList,
  ReasonDialog,
  revokeAdmin,
  RestorableRevocationList,
} from "~/features/admin";
import { loadMemberStatus, withVerifiedMember } from "~/features/auth";
import { listOpenPostReports, PostReportList } from "~/features/discussions";
import { LinkButton } from "~/shared/components/link-button";
import { Badge } from "~/shared/ui/badge";
import { Button } from "~/shared/ui/button";

export async function clientLoader({ request }: Route.ClientLoaderArgs) {
  // 화면을 가리는 검사다. 실제 권한은 각 RPC가 검사한다.
  const status = await loadMemberStatus();
  if (!status?.isAdmin) throw redirect("/");
  const [admins, revocations, lookups, reports, postReports] =
    await withVerifiedMember(request, () =>
      Promise.all([
        listAdmins(),
        listRestorableRevocations(),
        listMyAuthorLookups(),
        listOpenReports(),
        listOpenPostReports(),
      ]),
    );
  // 조회의 남은 시간은 읽은 시점을 기준으로 센다(렌더 중에 시계를 읽지 않는다).
  return {
    admins,
    revocations,
    lookups,
    reports,
    postReports,
    now: Date.now(),
  };
}

export const meta: Route.MetaFunction = () => [{ title: "관리 - 큼온 위키" }];

/**
 * 관리자 화면. 조치 대부분은 대상이 있는 자리(판 기록, 문서)에서 하고, 여기에는 대상이 없는
 * 것(신고, 관리자 목록)과 다른 화면으로 가는 길만 둔다.
 *
 * 순서는 "지금 할 일"이 먼저다: 신고, 열어 둔 조회, 관리자, 그리고 맨 아래에 다른 관리 기능의 위치.
 */
export default function AdminRoute({ loaderData }: Route.ComponentProps) {
  const { admins, revocations, lookups, reports, postReports, now } =
    loaderData;
  const reportCount = reports.length + postReports.length;
  const revalidator = useRevalidator();
  const reload = () => void revalidator.revalidate();
  const [revoking, setRevoking] = useState<string | null>(null);
  const me = admins.find((admin) => admin.isMe);
  const canRevoke = admins.length > 1;

  return (
    <div className="max-w-3xl space-y-8">
      <div className="flex flex-wrap items-center gap-2 border-b pb-3">
        <h1 className="mr-auto text-2xl font-bold">관리</h1>
        <LinkButton to="/bans" size="sm" variant="outline">
          차단 내역
        </LinkButton>
        <LinkButton to="/log" size="sm" variant="outline">
          관리 기록
        </LinkButton>
      </div>

      <section>
        <h2 className="mb-2 flex items-center gap-2 text-lg font-semibold">
          신고
          {reportCount > 0 ? (
            <Badge variant="destructive">{reportCount}건</Badge>
          ) : null}
        </h2>
        {reportCount === 0 ? (
          <p className="rounded-md border border-dashed px-3 py-6 text-center text-sm text-muted-foreground">
            처리할 신고가 없습니다.
          </p>
        ) : (
          <div className="space-y-4">
            {reports.length > 0 ? (
              <div>
                <h3 className="mb-2 text-sm font-semibold">
                  판 {reports.length}건
                </h3>
                <OpenReportList reports={reports} onChanged={reload} />
              </div>
            ) : null}
            {postReports.length > 0 ? (
              <div>
                <h3 className="mb-2 text-sm font-semibold">
                  토론 글 {postReports.length}건
                </h3>
                <PostReportList reports={postReports} onChanged={reload} />
              </div>
            ) : null}
          </div>
        )}
        <details className="mt-3 text-sm text-muted-foreground">
          <summary className="cursor-pointer select-none hover:text-foreground">
            신고 처리 방법
          </summary>
          <ul className="mt-2 list-disc space-y-1 pl-5">
            <li>
              신고 대상이 판 숨김, 문서 삭제, 일괄 되돌리기, 토론 글 숨김 또는
              토론 지우기로 제거되면 신고가 자동으로 처리됩니다.
            </li>
            <li>
              별도로 조치했다면 ‘처리 완료’, 조치가 필요 없다면 ‘기각’을
              선택하세요.
            </li>
            <li>
              신고가 기각되면 같은 회원은 해당 판이나 글을 다시 신고할 수
              없습니다.
            </li>
            <li>신고 처리 결과는 공개 기록에 남지 않습니다.</li>
          </ul>
        </details>
      </section>

      {lookups.length > 0 ? (
        <section>
          <h2 className="mb-2 text-lg font-semibold">열어 둔 편집 조회</h2>
          <p className="mb-3 text-sm text-muted-foreground">
            남은 시간 동안 사유를 다시 입력하지 않고 조회할 수 있습니다.
          </p>
          <OpenLookupList lookups={lookups} now={now} />
        </section>
      ) : null}

      <section>
        <h2 className="mb-2 text-lg font-semibold">관리자 {admins.length}명</h2>
        <ul className="divide-y rounded-md border text-sm">
          {admins.map((admin) => (
            <li
              key={admin.handle}
              className="flex min-h-10 items-center gap-2 px-3 py-2"
            >
              <span className="font-medium">{admin.handle}</span>
              {admin.nickname ? (
                <span className="min-w-0 truncate text-muted-foreground">
                  ({admin.nickname})
                </span>
              ) : null}
              {admin.isMe ? <Badge variant="secondary">나</Badge> : null}
              {canRevoke ? (
                <Button
                  className="ml-auto"
                  size="xs"
                  variant="ghost"
                  aria-label={`${admin.handle} 권한 해제`}
                  onClick={() => setRevoking(admin.handle)}
                >
                  권한 해제
                </Button>
              ) : null}
            </li>
          ))}
        </ul>
        <p className="mt-2 text-xs text-muted-foreground">
          {canRevoke
            ? "새 관리자는 문서의 편집 기록에서 그 사람이 쓴 판의 방패 버튼으로 지정합니다."
            : "마지막 관리자의 권한은 해제할 수 없습니다. 새 관리자는 문서의 편집 기록에서 그 사람이 쓴 판의 방패 버튼으로 지정합니다."}
        </p>
        <AdminNicknameForm
          key={me?.nickname ?? ""}
          nickname={me?.nickname ?? null}
          onChanged={reload}
        />
        <p className="mt-3 text-xs text-muted-foreground">
          관리자 이름은 관리자로 한 일(판, 토론 글, 관리 기록)에 공개로 남지만
          문서의 가명과 연결되지 않습니다. 한 번 받은 이름은 다른 사람에게 주지
          않습니다.
        </p>
      </section>

      {revocations.length > 0 ? (
        <section>
          <h2 className="mb-2 text-lg font-semibold">최근 해제</h2>
          <p className="mb-3 text-sm text-muted-foreground">
            잘못 해제했다면 7일 안에 되돌릴 수 있습니다. 같은 사람이 같은
            이름으로 다시 관리자가 됩니다. 7일이 지나면 판 기록에서 다시
            지정해야 합니다. 그때도 같은 이름을 받습니다.
          </p>
          <RestorableRevocationList
            revocations={revocations}
            onChanged={reload}
          />
        </section>
      ) : null}

      <section>
        <h2 className="mb-2 text-lg font-semibold">다른 관리 기능</h2>
        <p className="mb-3 text-sm text-muted-foreground">
          조치는 대상이 있는 화면에서 합니다.
        </p>
        <dl className="divide-y rounded-md border text-sm">
          <Place task="작성자 차단, 판 숨기기, 관리자 지정">
            문서의 편집 기록에서 해당 판의 방패 버튼
          </Place>
          <Place task="여러 문서 되돌리기">
            방패 버튼의 ‘작성자의 다른 편집 조회’에서 ‘일괄 되돌리기’. 특정
            판부터 되돌리려면 ‘이 판부터 되돌리기’
          </Place>
          <Place task="문서 보호, 삭제·복구">문서 화면의 [관리] 버튼</Place>
          <Place task="차단 기간 변경, 해제">
            <Link to="/bans" className="text-primary hover:underline">
              차단 내역
            </Link>
          </Place>
          <Place task="지금까지의 조치">
            <Link to="/log" className="text-primary hover:underline">
              관리 기록
            </Link>{" "}
            (모든 회원에게 공개)
          </Place>
        </dl>
      </section>

      <ReasonDialog
        open={revoking !== null}
        onOpenChange={(open) => !open && setRevoking(null)}
        title="관리자 권한 해제"
        description={`‘${revoking ?? ""}’의 관리자 권한을 해제합니다. 공개 기록에는 해제한 관리자와 해제된 관리자의 이름이 표시됩니다. 별명은 지워집니다. 잘못 해제했다면 7일 안에 이 화면에서 되돌릴 수 있습니다.`}
        confirmLabel="해제"
        destructive
        onConfirm={(reason) => revokeAdmin(revoking ?? "", reason)}
        onDone={reload}
      />
    </div>
  );
}

/** "무엇을 → 어디서" 한 줄. 좁은 화면에서는 두 줄로 쌓는다. */
function Place({ task, children }: { task: string; children: ReactNode }) {
  return (
    <div className="gap-3 px-3 py-2 sm:flex">
      <dt className="shrink-0 font-medium sm:w-56">{task}</dt>
      <dd className="text-muted-foreground">{children}</dd>
    </div>
  );
}
