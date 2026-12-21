import { Link } from "react-router";

import type { OpenLookup } from "../data/queries";
import { authorEditsHref } from "../model/author-lookup";
import { formatDateTime } from "~/shared/lib/time";

const MINUTE_MS = 60_000;

/**
 * 내가 연, 아직 유효한 "다른 편집 보기" 허가. 화면을 나갔어도 여기서 다시 들어간다. 허가는 10분짜리라
 * 끝나는 시각 옆에 남은 시간도 보인다.
 */
export function OpenLookupList({
  lookups,
  now,
}: {
  lookups: OpenLookup[];
  /** 목록을 읽은 시각(ms). 남은 시간을 이 시각부터 센다. */
  now: number;
}) {
  return (
    <ul className="divide-y rounded-md border text-sm">
      {lookups.map((lookup) => {
        // 화면을 열어 둔 동안 이 수는 낡는다. 그래서 끝나는 시각도 함께 보인다.
        const minutes = Math.ceil(
          (new Date(lookup.expiresAt).getTime() - now) / MINUTE_MS,
        );
        return (
          <li
            key={lookup.id}
            className="flex flex-wrap items-center gap-2 px-3 py-2"
          >
            <Link
              to={authorEditsHref(lookup.sourceRevisionId, lookup.id)}
              className="font-medium text-primary hover:underline"
            >
              {lookup.pseudonym ?? `r${lookup.sourceRevisionId}`}
              {lookup.pageTitle ? ` (${lookup.pageTitle})` : ""}
            </Link>
            <span className="ml-auto text-muted-foreground">
              {formatDateTime(lookup.expiresAt)}까지
              {minutes > 0 ? ` (약 ${minutes}분)` : " (만료)"}
            </span>
          </li>
        );
      })}
    </ul>
  );
}
