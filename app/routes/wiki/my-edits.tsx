import type { Route } from "./+types/my-edits";
import { withVerifiedMember } from "~/features/auth";
import { getMyEditTotals, listMyEdits, MyEditList } from "~/features/pages";
import { KeysetNav } from "~/shared/components/page-nav";
import { readPageCursor } from "~/shared/lib/keyset";

export const meta = () => [{ title: "내 편집 - 큼온 위키" }];

export async function clientLoader({ request }: Route.ClientLoaderArgs) {
  const cursor = readPageCursor(new URL(request.url).searchParams);
  return withVerifiedMember(request, async () => {
    const [page, totals] = await Promise.all([
      listMyEdits(cursor),
      getMyEditTotals(),
    ]);
    return { page, totals };
  });
}

const count = (value: number) => value.toLocaleString("ko");

/** 내가 쓴 판을 모든 문서에서 모아 본다. 문서마다 다른 내 가명을 여기서 확인한다. */
export default function MyEditsRoute({ loaderData }: Route.ComponentProps) {
  const { page, totals } = loaderData;

  return (
    <div>
      <header className="mb-4 border-b pb-3">
        <h1 className="text-2xl font-bold">내 편집</h1>
        <p className="mt-1 text-sm text-muted-foreground">
          편집 {count(totals.editCount)}건 · 문서 {count(totals.pageCount)}개
        </p>
      </header>

      <MyEditList edits={page.items} atStart={page.atStart} />
      <KeysetNav path="/me/edits" page={page} />
    </div>
  );
}
