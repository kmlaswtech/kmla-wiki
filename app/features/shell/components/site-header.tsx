import {
  Bell,
  ChevronDown,
  History,
  LayoutList,
  Menu,
  MessagesSquare,
  PenLine,
  ShieldAlert,
  Shuffle,
  Star,
  User,
  type LucideIcon,
} from "lucide-react";
import {
  Fragment,
  useEffect,
  useLayoutEffect,
  useRef,
  useState,
  type ReactNode,
} from "react";
import { Link, NavLink } from "react-router";

import { SearchBox } from "./search-box";
import { SHELL_WIDTH } from "./shell-width";
import type { MemberStatus } from "~/features/auth";
import { cn } from "~/shared/lib/utils";
import { Button, buttonVariants } from "~/shared/ui/button";
import {
  DropdownMenu,
  DropdownMenuContent,
  DropdownMenuItem,
  DropdownMenuSeparator,
  DropdownMenuTrigger,
} from "~/shared/ui/dropdown-menu";

// 옆의 검색창과 높이를 맞춘다(`SearchBox`). 손가락으로 쓰는 화면에서는 단추가 커진다.
const NAV_BUTTON = "relative shrink-0 text-muted-foreground coarse:h-9";

/**
 * 모든 화면 위의 띠: 대문, 검색, 그리고 세 묶음.
 *   - 둘러보기(메뉴): 최근 변경, 최근 토론, 특수 기능, 무작위 문서
 *   - 알림(바로 가기)
 *   - 내 메뉴: 내 정보, 내 편집, 즐겨찾기, 관리(관리자만)
 * 좁은 화면에서는 두 줄이다. 첫 줄에 대문과 단추를, 둘째 줄에 검색창을 화면 폭 가득 둔다. 한 줄에
 * 모두 두면 검색창이 너무 좁아진다. 두 메뉴는 `☰` 하나로 합치고(묶음 사이에 줄을 긋는다), 알림은 읽지
 * 않은 수가 바로 보이게 밖에 둔다.
 *
 * 좁은 화면에서는 아래로 내리는 동안 머리띠가 위로 숨고, 위로 올리면 다시 나온다
 * (`useHiddenOnScrollDown`).
 *
 * `stickyOnNarrow`를 끄면 좁은 화면에서는 위에 붙지 않고 본문과 함께 올라간다. 편집 화면이 쓴다.
 * 폰에서는 편집기 툴바와 키보드까지 겹치면 글을 쓸 자리가 거의 남지 않는다.
 */
export function SiteHeader({
  status,
  openReports = 0,
  notifications = 0,
  stickyOnNarrow = true,
  tabToSearch = false,
}: {
  status: MemberStatus;
  /** 관리자에게 내 메뉴의 [관리] 옆에 보일 처리되지 않은 신고 수. */
  openReports?: number;
  /** [알림] 옆에 보일 읽지 않은 알림 수. */
  notifications?: number;
  stickyOnNarrow?: boolean;
  /** 포커스가 아무 데도 없을 때 Tab이 검색창으로 온다(`SearchBox`). */
  tabToSearch?: boolean;
}) {
  const header = useRef<HTMLElement>(null);
  const account = accountItems(status, openReports);
  const hidden = useHiddenOnScrollDown(header);

  // 머리띠 높이를 `--site-header-height`로 알린다(기본값은 app.css). `#주소` 이동 여백과 편집기
  // 툴바의 고정 위치가 이 값을 쓴다. 손가락으로 쓰는 화면에서는 단추가 커져 높이가 달라진다. 위에
  // 붙지 않을 때는 가리는 것이 없으므로 0이다.
  //
  // 레이아웃 효과로 처음 높이를 곧바로 적는다. `#주소`로 들어온 첫 화면에서 스크롤 복원
  // (`ScrollRestoration`, 이 뒤에 도는 레이아웃 효과)이 대상으로 옮겨 가기 전에 값이 있어야 한다.
  useLayoutEffect(() => {
    const element = header.current;
    if (!element) return;
    const root = window.document.documentElement;
    // 폭만 바뀌어도(창 크기 조절) 관찰이 불리므로, 높이가 그대로면 문서 전체에 걸린 변수를 다시
    // 쓰지 않는다.
    let current = -1;
    const setHeight = (height: number) => {
      const pinned =
        stickyOnNarrow ||
        window.getComputedStyle(element).position === "sticky";
      const rounded = pinned ? Math.round(height) : 0;
      if (rounded === current) return;
      current = rounded;
      root.style.setProperty("--site-header-height", `${rounded}px`);
    };
    setHeight(element.offsetHeight);
    const observer = new ResizeObserver(([entry]) => {
      const height = entry?.borderBoxSize[0]?.blockSize;
      if (height !== undefined) setHeight(height);
    });
    observer.observe(element);
    return () => {
      observer.disconnect();
      root.style.removeProperty("--site-header-height");
    };
  }, [stickyOnNarrow]);

  return (
    <header
      ref={header}
      className={cn(
        "sticky top-0 z-20 border-b bg-background/95 backdrop-blur transition-transform duration-200",
        // 좁은 화면에서만 숨긴다. `--site-header-height`는 그대로 둔다. `#주소` 이동이 남기는 여백이
        // 머리띠가 다시 나올 자리다.
        stickyOnNarrow ? hidden && "max-sm:-translate-y-full" : "max-sm:static",
      )}
    >
      <div
        className={cn(
          "mx-auto flex flex-wrap items-center gap-x-2 gap-y-2 px-4 py-2.5 sm:flex-nowrap sm:gap-x-3",
          SHELL_WIDTH,
        )}
      >
        <Link to="/" className="text-lg font-bold whitespace-nowrap">
          큼온 위키
        </Link>

        <SearchBox
          className="min-w-0 flex-1 max-sm:order-last max-sm:basis-full"
          tabToSearch={tabToSearch}
        />

        <div className="flex items-center gap-0.5 max-sm:ml-auto">
          <NavMenu
            label="둘러보기"
            groups={[BROWSE_ITEMS]}
            size="sm"
            className="max-sm:hidden"
          >
            둘러보기
            <ChevronDown aria-hidden />
          </NavMenu>

          {/* 다른 화면으로 가므로 단추가 아니라 링크다. 모양만 단추와 맞춘다. */}
          <NavLink
            to="/notifications"
            prefetch="intent"
            aria-label={
              notifications
                ? `알림 (읽지 않은 알림 ${notifications}건)`
                : "알림"
            }
            className={({ isActive }) =>
              cn(
                buttonVariants({ variant: "ghost", size: "icon-sm" }),
                NAV_BUTTON,
                "coarse:w-9",
                isActive && "text-foreground",
              )
            }
          >
            <Bell aria-hidden />
            <CountBadge count={notifications} corner />
          </NavLink>

          <NavMenu
            label="내 메뉴"
            groups={[account]}
            size="icon-sm"
            className="max-sm:hidden"
          >
            <User aria-hidden />
          </NavMenu>

          <NavMenu
            label="메뉴"
            groups={[BROWSE_ITEMS, account]}
            size="icon-sm"
            className="sm:hidden"
          >
            <Menu aria-hidden />
          </NavMenu>
        </div>
      </div>
    </header>
  );
}

/** 이보다 작은 움직임은 방향으로 치지 않는다. 손가락이 떨리는 정도로 머리띠가 드나들지 않게 한다. */
const SCROLL_SLACK_PX = 8;

/**
 * 아래로 내리는 동안 참이고, 위로 올리면 거짓이다. 좁은 화면의 머리띠가 읽는 동안 자리를 차지하지
 * 않게 한다. 맨 위 근처이거나 머리띠를 쓰는 중이면(검색창에 포커스, 메뉴나 추천 목록이 열림) 늘 거짓이다.
 */
function useHiddenOnScrollDown(header: { current: HTMLElement | null }) {
  const [hidden, setHidden] = useState(false);

  useEffect(() => {
    let last = window.scrollY;
    const update = () => {
      const element = header.current;
      const y = window.scrollY;
      if (!element || Math.abs(y - last) < SCROLL_SLACK_PX) return;
      const down = y > last;
      last = y;
      const inUse =
        element.contains(window.document.activeElement) ||
        element.querySelector('[aria-expanded="true"]') !== null;
      setHidden(down && y > element.offsetHeight && !inUse);
    };
    window.addEventListener("scroll", update, { passive: true });
    return () => window.removeEventListener("scroll", update);
  }, [header]);

  return hidden;
}

interface NavItem {
  to: string;
  label: string;
  icon: LucideIcon;
  /** 이름 옆에 붙일 수. 0이면 붙이지 않는다. */
  count?: number;
  /** 화면 낭독기가 수와 함께 읽는 말. "처리할 신고 3건"의 "처리할 신고". */
  countLabel?: string;
}

const BROWSE_ITEMS: NavItem[] = [
  { to: "/recent", label: "최근 변경", icon: History },
  { to: "/recent-discussions", label: "최근 토론", icon: MessagesSquare },
  { to: "/special", label: "특수 기능", icon: LayoutList },
  { to: "/random", label: "무작위 문서", icon: Shuffle },
];

/** 내 메뉴의 항목. 관리는 관리자에게만 있다. */
function accountItems(status: MemberStatus, openReports: number): NavItem[] {
  return [
    { to: "/me", label: "내 정보", icon: User },
    { to: "/me/edits", label: "내 편집", icon: PenLine },
    { to: "/favorites", label: "즐겨찾기", icon: Star },
    ...(status.isAdmin
      ? [
          {
            to: "/admin",
            label: "관리",
            icon: ShieldAlert,
            count: openReports,
            countLabel: "처리할 신고",
          },
        ]
      : []),
  ];
}

/** 화면 낭독기용 이름. 수가 있으면 무엇의 수인지 함께 읽는다. */
function navLabel(item: NavItem): string | undefined {
  return item.count
    ? `${item.label} (${item.countLabel} ${item.count}건)`
    : undefined;
}

/** 수 표시. `corner`면 아이콘 단추의 모서리에 얹는다. */
function CountBadge({
  count,
  corner = false,
}: {
  count: number | undefined;
  corner?: boolean;
}) {
  if (!count) return null;
  return (
    <span
      aria-hidden
      className={cn(
        "inline-flex min-w-4 items-center justify-center rounded-full bg-destructive px-1 text-[10px] leading-4 font-medium text-white",
        corner ? "absolute -top-0.5 -right-0.5" : "ml-1",
      )}
    >
      {count > 99 ? "99+" : count}
    </span>
  );
}

/** 머리띠의 메뉴 단추 하나. `children`이 단추 안에 보이는 것이다. 묶음 사이에는 줄을 긋는다. */
function NavMenu({
  label,
  groups,
  size,
  className,
  children,
}: {
  label: string;
  groups: NavItem[][];
  size: "sm" | "icon-sm";
  className?: string;
  children: ReactNode;
}) {
  // 메뉴 안에 수가 있으면 단추에 점을 찍고 이름에 수를 함께 읽는다.
  const counted = groups.flat().filter((item) => item.count);
  return (
    <DropdownMenu>
      <DropdownMenuTrigger
        render={
          <Button
            type="button"
            size={size}
            variant="ghost"
            aria-label={
              counted.length
                ? `${label} (${counted.map((item) => `${item.countLabel} ${item.count}건`).join(", ")})`
                : label
            }
            className={cn(
              NAV_BUTTON,
              size === "icon-sm" && "coarse:w-9",
              className,
            )}
          />
        }
      >
        {children}
        {counted.length ? (
          <span
            aria-hidden
            className="absolute top-1 right-1 size-2 rounded-full bg-destructive"
          />
        ) : null}
      </DropdownMenuTrigger>
      <DropdownMenuContent align="end" className="w-auto min-w-40">
        {groups.map((items, index) => (
          <Fragment key={items[0]?.to}>
            {index > 0 ? <DropdownMenuSeparator /> : null}
            {items.map((item) => (
              <DropdownMenuItem
                key={item.to}
                render={<Link to={item.to} aria-label={navLabel(item)} />}
              >
                <item.icon aria-hidden />
                {item.label}
                <CountBadge count={item.count} />
              </DropdownMenuItem>
            ))}
          </Fragment>
        ))}
      </DropdownMenuContent>
    </DropdownMenu>
  );
}
