import { Pencil } from "lucide-react";
import {
  Fragment,
  useEffect,
  useMemo,
  useRef,
  useState,
  type CSSProperties,
  type ReactNode,
  type RefObject,
} from "react";
import { Link } from "react-router";

import {
  MARK,
  NODE,
  numberAttr,
  SAFE_HREF,
  stringAttr,
  type WikiMark,
  type WikiNode,
} from "../model/doc";
import { sectionAnchor } from "../model/heading-id";
import {
  captionText,
  mediaAlign,
  mediaCaption,
  mediaSize,
} from "../model/media";
import {
  backgroundVars,
  cellVAlignOf,
  parseBackground,
  parseTextColor,
  textAlignOf,
  textColorVars,
  textSizeOf,
  type TextAlign,
} from "../model/style";
import { normalizeStart, YOUTUBE_ID, youtubeEmbedUrl } from "../model/youtube";
import { headingNumberMap } from "../model/heading-number";
import {
  MISSING_TEMPLATE,
  type HeadingInfo,
  type ParsedDocument,
  type RenderBlock,
} from "../model/parse";
import { pageHref, parseTitle, titleKey } from "../model/title";
import {
  FoldableSection,
  FoldToggle,
  SectionBody,
  useFoldOnHeadingClick,
} from "./section-fold";
import { TOC_ID } from "./table-of-contents";
import { cn } from "~/shared/lib/utils";
import { Popover, PopoverContent, PopoverTrigger } from "~/shared/ui/popover";

interface WikiContentProps {
  document: ParsedDocument;
  /** 실제로 있는 문서의 제목 키. 여기에 없는 내부 링크는 빨간 링크다. */
  existing: ReadonlySet<string>;
  /** 문단 제목 옆 [편집]의 주소. 주지 않으면 편집 링크를 그리지 않는다(예전 판 등). */
  sectionEditHref?: (sectionIndex: number) => string;
  /** 올린 이미지를 그리는 방법. 이미지 기능이 정한다. */
  renderImage?: (imageId: string, alt: string) => ReactNode;
  /**
   * 문서 보기처럼 목차가 함께 그려지는 화면인가. 그러면 제목 번호를 눌러 목차로 돌아가고, 제목을
   * 눌러 문단을 접을 수 있다.
   */
  withToc?: boolean;
  /**
   * 다른 화면 안에 끼워 그리는 미리보기인가(편집기 안의 틀 등). 그러면 각주 목록을 그리지 않고,
   * 제목·각주에 `id`를 달지 않는다. 바깥 문서의 `id`와 겹치면 `#fn-1` 같은 이동이 틀어진다.
   */
  embedded?: boolean;
  /**
   * 본문 앞에 그릴 것(문서 보기의 목차). 목차가 있는 문서에서는 첫 제목 앞의 글(머리말) 아래,
   * 첫 제목 위에 온다. 프로필이 있으면 프로필 왼쪽에 나란히 둔다. 본문 규칙(`.wiki-content`) 밖에
   * 그린다.
   */
  beforeBody?: ReactNode;
  className?: string;
}

interface RenderContext {
  existing: ReadonlySet<string>;
  renderImage?: (imageId: string, alt: string) => ReactNode;
  embedded: boolean;
}

/**
 * 위키 본문을 그린다.
 *
 * 저장된 구조를 React 요소로 바로 바꾼다. 아는 노드와 마크만 그리고(모르는 것은 버린다), 주소는
 * 여기서 거른다. HTML 문자열을 거치지 않으므로 `dangerouslySetInnerHTML`이 없다.
 */
export function WikiContent({
  document,
  existing,
  sectionEditHref,
  renderImage,
  withToc = false,
  embedded = false,
  beforeBody,
  className,
}: WikiContentProps) {
  const content = useMemo(() => {
    const context: RenderContext = {
      existing,
      renderImage,
      embedded,
    };
    // 목차와 같은 번호. 목차를 그리지 않을 만큼 제목이 적으면 번호도 붙이지 않는다.
    const numbers = headingNumberMap(document.headings);

    const renderHeading = (block: RenderBlock, key: number) => {
      const heading = block.heading!;
      return (
        <WikiHeading
          key={key}
          heading={heading}
          number={numbers?.get(heading.index)}
          numberLinksToToc={withToc}
          withId={!embedded}
          align={textAlignOf(block.node)}
          editHref={
            sectionEditHref && heading.sectionIndex !== null
              ? sectionEditHref(heading.sectionIndex)
              : undefined
          }
        >
          {renderInline(block.node.content ?? [], context)}
        </WikiHeading>
      );
    };

    // 목차를 그리는 문서는 나무위키처럼 첫 제목 앞의 글(머리말)을 목차 위에 둔다. 목차가 없는
    // 문서는 나눌 것이 없다.
    const firstHeading = document.blocks.findIndex((block) => block.heading);
    const leadCount = withToc && numbers && firstHeading > 0 ? firstHeading : 0;
    const lead =
      leadCount > 0 ? (
        <div className="wiki-content wiki-lead">
          {document.blocks
            .slice(0, leadCount)
            .map((block, index) => renderBlock(block.node, index, context))}
        </div>
      ) : null;

    const body = withToc
      ? renderSections(document.blocks.slice(leadCount), context, renderHeading)
      : document.blocks.map((block, index) =>
          block.heading
            ? renderHeading(block, index)
            : renderBlock(block.node, index, context),
        );

    // 프로필은 문서 머리에 둔다. 끼워 그리는 미리보기(틀)에는 그리지 않는다.
    const profile =
      document.profile && !embedded ? (
        <aside aria-label="프로필" className="wiki-content wiki-profile">
          {renderBlocks(document.profile, context)}
        </aside>
      ) : null;

    const rest = (
      <>
        {body}
        {document.footnotes.length > 0 && !embedded ? (
          <section data-footnotes className="wiki-footnotes">
            <h2>각주</h2>
            <ol>
              {document.footnotes.map((footnote) => (
                <li key={footnote.number} id={`fn-${footnote.number}`}>
                  <a
                    href={`#fnref-${footnote.number}`}
                    className="mr-1"
                    aria-label="본문으로 돌아가기"
                  >
                    [{footnote.number}]
                  </a>
                  {renderInline(footnote.content, context)}
                </li>
              ))}
            </ol>
          </section>
        ) : null}
      </>
    );
    return { profile, lead, rest };
  }, [document, existing, sectionEditHref, renderImage, withToc, embedded]);

  const root = useRef<HTMLDivElement>(null);
  useRevealStrikeOnTap(root);
  useResetStrikeOnChange(root, document);

  return (
    <div ref={root} className={className}>
      {content.lead}
      {content.profile ? (
        // 나무위키처럼 프로필은 오른쪽, 목차는 그 왼쪽에 윗선을 맞춰 나란히 둔다. 첫 제목부터는
        // 프로필이 끝난 뒤에 온다(프로필 옆으로 흐르지 않는다). 좁은 화면은 머리말, 프로필, 목차,
        // 본문 순서로 쌓는다.
        <div className="wiki-head">
          {content.profile}
          {beforeBody}
        </div>
      ) : (
        beforeBody
      )}
      <div className="wiki-content">{content.rest}</div>
    </div>
  );
}

/**
 * 취소선 글자. 마우스를 쓰는 화면은 올렸을 때 선을 걷는다(CSS). 손가락으로 쓰는 화면에는 올릴
 * 마우스가 없으므로 누를 때마다 선을 걷고 되돌린다(`data-revealed`). 링크 안의 취소선은 누르면
 * 링크로 간다.
 *
 * 취소선마다 단추를 달지 않고 본문 하나에서 받는다. `<s>`는 누르는 요소가 아니므로 역할을 바꾸지
 * 않는다.
 */
function useRevealStrikeOnTap(root: RefObject<HTMLElement | null>) {
  useEffect(() => {
    const element = root.current;
    if (!element) return;
    /** 지금 누르는 것이 손가락(또는 펜)인지. `pointerdown`이 `click`보다 먼저 온다. */
    let touchPress = false;
    const onPointerDown = (event: PointerEvent) => {
      touchPress = event.pointerType !== "mouse";
    };
    const onClick = (event: MouseEvent) => {
      if (!touchPress || !(event.target instanceof Element)) return;
      const strike = event.target.closest("s");
      // 링크·각주 단추·접기 제목 안이면 그쪽 동작이 먼저다.
      if (
        !strike ||
        !element.contains(strike) ||
        event.target.closest("a, button, summary")
      )
        return;
      strike.setAttribute("data-touched", "");
      strike.toggleAttribute("data-revealed");
    };
    element.addEventListener("pointerdown", onPointerDown);
    element.addEventListener("click", onClick);
    return () => {
      element.removeEventListener("pointerdown", onPointerDown);
      element.removeEventListener("click", onClick);
    };
  }, [root]);
}

/**
 * 다른 문서·판으로 바뀌면 걷어 둔 취소선을 되돌린다. React가 같은 `<s>` 요소를 다른 글자에 다시
 * 쓰면 손으로 붙인 속성이 남기 때문이다.
 */
function useResetStrikeOnChange(
  root: RefObject<HTMLElement | null>,
  document: ParsedDocument,
) {
  useEffect(() => {
    const element = root.current;
    return () => {
      for (const strike of element?.querySelectorAll("s[data-touched]") ?? []) {
        strike.removeAttribute("data-touched");
        strike.removeAttribute("data-revealed");
      }
    };
    // 문서가 바뀔 때마다 앞 문서에서 걷어 둔 것을 지우려고 `document`를 둔다.
    // oxlint-disable-next-line react/exhaustive-effect-dependencies
  }, [root, document]);
}

/**
 * 맨 바깥 제목마다 그 문단을 하나로 묶는다(문단 접기). 다음 같은 단계 제목 전까지가 한 문단이고,
 * 하위 문단은 그 안에 들어간다.
 */
function renderSections(
  blocks: readonly RenderBlock[],
  context: RenderContext,
  renderHeading: (block: RenderBlock, key: number) => ReactNode,
): ReactNode[] {
  interface Open {
    depth: number;
    children: ReactNode[];
  }
  const root: ReactNode[] = [];
  const open: { depth: number; heading: ReactNode; body: Open; key: number }[] =
    [];

  const close = () => {
    const section = open.pop()!;
    const parent = open.at(-1)?.body.children ?? root;
    parent.push(
      <FoldableSection key={`s${section.key}`} data-wiki-section="">
        {section.heading}
        <SectionBody data-section-body="">{section.body.children}</SectionBody>
      </FoldableSection>,
    );
  };

  blocks.forEach((block, index) => {
    if (block.heading) {
      while (open.length > 0 && open.at(-1)!.depth >= block.heading.depth) {
        close();
      }
      open.push({
        depth: block.heading.depth,
        heading: renderHeading(block, index),
        body: { depth: block.heading.depth, children: [] },
        key: index,
      });
      return;
    }
    const parent = open.at(-1)?.body.children ?? root;
    parent.push(renderBlock(block.node, index, context));
  });
  while (open.length > 0) close();

  return root;
}

function renderBlocks(
  nodes: readonly WikiNode[],
  context: RenderContext,
): ReactNode[] {
  return nodes.map((node, index) => renderBlock(node, index, context));
}

function renderBlock(
  node: WikiNode,
  key: number,
  context: RenderContext,
): ReactNode {
  const children = node.content ?? [];
  switch (node.type) {
    case NODE.paragraph:
      return (
        <p key={key} style={alignStyle(textAlignOf(node))}>
          {renderInline(children, context)}
        </p>
      );
    case NODE.heading: {
      // 인용·접기 안의 제목. 문단을 나누지 않고 모양만 제목이다.
      const level = numberAttr(node, "level") ?? 2;
      const Tag = level >= 4 ? "h4" : level === 3 ? "h3" : "h2";
      return (
        <Tag key={key} style={alignStyle(textAlignOf(node))}>
          {renderInline(children, context)}
        </Tag>
      );
    }
    case NODE.bulletList:
      return <ul key={key}>{renderBlocks(children, context)}</ul>;
    case NODE.orderedList: {
      const start = numberAttr(node, "start");
      return (
        <ol key={key} start={start && start !== 1 ? start : undefined}>
          {renderBlocks(children, context)}
        </ol>
      );
    }
    case NODE.listItem:
      return <li key={key}>{renderBlocks(children, context)}</li>;
    case NODE.blockquote:
      return (
        <blockquote key={key}>{renderBlocks(children, context)}</blockquote>
      );
    case NODE.codeBlock:
      return (
        <pre key={key}>
          <code>{children.map((child) => child.text ?? "").join("")}</code>
        </pre>
      );
    case NODE.horizontalRule:
      return <hr key={key} />;
    case NODE.table:
      // 좁은 화면에서 표가 본문 폭을 밀어내지 않게 한다.
      return (
        <div key={key} className="wiki-table-scroll">
          <table>
            <tbody>
              {children.map((row, rowIndex) => (
                <tr key={rowIndex}>
                  {(row.content ?? []).map((cell, cellIndex) => (
                    <TableCell key={cellIndex} cell={cell}>
                      {renderBlocks(cell.content ?? [], context)}
                    </TableCell>
                  ))}
                </tr>
              ))}
            </tbody>
          </table>
        </div>
      );
    case NODE.fold:
      return (
        <details key={key}>
          <summary>{stringAttr(node, "title") || "펼치기"}</summary>
          {renderBlocks(children, context)}
        </details>
      );
    case NODE.image: {
      const id = stringAttr(node, "id");
      const rawAlt = stringAttr(node, "alt");
      // 설명(화면 낭독기용)을 비워 두었으면 캡션을 대신 읽게 한다.
      const alt = rawAlt || captionText(node);
      return (
        <MediaFigure
          key={key}
          node={node}
          context={context}
          data-wiki-image={id}
          data-alt={rawAlt}
        >
          {context.renderImage ? (
            context.renderImage(id, alt)
          ) : (
            <span className="text-muted-foreground">[이미지: {alt}]</span>
          )}
        </MediaFigure>
      );
    }
    case NODE.youtube: {
      const videoId = stringAttr(node, "videoId");
      if (!YOUTUBE_ID.test(videoId)) return null;
      const start = normalizeStart(numberAttr(node, "start"));
      return (
        <MediaFigure
          key={key}
          node={node}
          context={context}
          data-youtube={videoId}
          data-start={start}
        >
          <span className="wiki-youtube">
            <iframe
              src={youtubeEmbedUrl({ videoId, start })}
              title={captionText(node) || "유튜브 영상"}
              loading="lazy"
              // 유튜브는 어느 사이트에 끼웠는지 알아야 재생한다(리퍼러가 없으면 오류 153).
              referrerPolicy="strict-origin-when-cross-origin"
              allow="accelerometer; clipboard-write; encrypted-media; gyroscope; picture-in-picture; web-share"
              allowFullScreen
              // 재생에 필요한 것만 연다. 유튜브 재생기는 스크립트와 자기 저장소가 있어야 돈다. 두 가지를 함께
              // 여는 것이 위험한 경우는 같은 출처의 글을 끼울 때뿐이다. 이 틀은 늘 유튜브 주소(다른 출처)라
              // 이 사이트에 닿지 못한다.
              // oxlint-disable-next-line react/iframe-missing-sandbox
              sandbox="allow-scripts allow-same-origin allow-presentation allow-popups allow-popups-to-escape-sandbox"
            />
          </span>
        </MediaFigure>
      );
    }
    case MISSING_TEMPLATE: {
      const title = stringAttr(node, "title");
      return (
        <p key={key}>
          <WikiLink title={title} section="" context={context}>
            {title}
          </WikiLink>
        </p>
      );
    }
    default:
      // 모르는 블록(새 판의 기능, 깨진 값)은 버린다. 안의 글자는 살린다.
      return children.length > 0 ? (
        <Fragment key={key}>{renderBlocks(children, context)}</Fragment>
      ) : null;
  }
}

/** 문단·제목 정렬. 왼쪽(기본)이면 `style`을 두지 않는다. */
function alignStyle(align: TextAlign | null): CSSProperties | undefined {
  return align ? { textAlign: align } : undefined;
}

/**
 * 표 칸: 합치기, 배경. `data-bg`는 이 글을 복사해 편집기에 붙여넣을 때 배경을 되살리는 데
 * 쓴다(`features/editor/model/schema.ts`).
 */
function TableCell({
  cell,
  children,
}: {
  cell: WikiNode;
  children: ReactNode;
}) {
  const Cell = cell.type === NODE.tableHeader ? "th" : "td";
  const colSpan = numberAttr(cell, "colspan");
  const rowSpan = numberAttr(cell, "rowspan");
  const { style, ...fill } = backgroundProps(cell);
  return (
    <Cell
      colSpan={colSpan && colSpan > 1 ? colSpan : undefined}
      rowSpan={rowSpan && rowSpan > 1 ? rowSpan : undefined}
      {...fill}
      style={{ ...style, verticalAlign: cellVAlignOf(cell) ?? undefined }}
    >
      {children}
    </Cell>
  );
}

/**
 * 표 칸·캡션 띠의 배경(`background` 속성). 값이 없거나 모르는 값이면 아무것도 없다. `data-bg`는 이 글을
 * 복사해 편집기에 붙여넣을 때 배경을 되살리는 데 쓴다.
 */
function backgroundProps(node: WikiNode | null): {
  "data-bg"?: string;
  "data-bg-strong"?: "";
  style?: CSSProperties;
} {
  const background = node ? parseBackground(node.attrs?.background) : null;
  if (!background) return {};
  const { vars, strong } = backgroundVars(background);
  return {
    "data-bg": stringAttr(node!, "background"),
    "data-bg-strong": strong ? "" : undefined,
    style: vars,
  };
}

/**
 * 이미지·영상 상자: 크기·정렬과, 그림 아래의 캡션(비어 있으면 그리지 않는다). `data-*`는 이 글을
 * 복사해 편집기에 붙여넣을 때 노드로 되살리는 데 쓴다(`features/editor/model/schema.ts`).
 */
function MediaFigure({
  node,
  context,
  children,
  ...data
}: {
  node: WikiNode;
  context: RenderContext;
  children: ReactNode;
  [dataAttribute: `data-${string}`]: string | number;
}) {
  const captionNode = mediaCaption(node);
  const caption = captionNode?.content ?? [];
  return (
    <figure
      className="wiki-media"
      data-size={mediaSize(node) ?? undefined}
      data-align={mediaAlign(node)}
      {...data}
    >
      <div className="wiki-media-item">
        {children}
        {caption.some(isVisibleInline) ? (
          // 띠 배경은 표 칸과 같은 값·팔레트다.
          <figcaption
            className="wiki-media-caption"
            {...backgroundProps(captionNode)}
          >
            {renderInline(caption, context)}
          </figcaption>
        ) : null}
      </div>
    </figure>
  );
}

/** 빈칸과 줄바꿈만 있는 캡션은 그리지 않는다. 각주 번호는 보이는 것이다. */
function isVisibleInline(node: WikiNode): boolean {
  if (node.type === NODE.text) return (node.text ?? "").trim() !== "";
  return node.type !== NODE.hardBreak;
}

function renderInline(
  nodes: readonly WikiNode[],
  context: RenderContext,
): ReactNode[] {
  return nodes.map((node, index) => {
    switch (node.type) {
      case NODE.text:
        return (
          <Fragment key={index}>
            {applyMarks(node.text ?? "", node.marks ?? [], context)}
          </Fragment>
        );
      case NODE.hardBreak:
        return <br key={index} />;
      case NODE.footnote: {
        const number = numberAttr(node, "number");
        return number === null ? null : (
          <FootnoteRef
            key={index}
            number={number}
            content={node.content ?? []}
            embedded={context.embedded}
          >
            {renderInline(node.content ?? [], context)}
          </FootnoteRef>
        );
      }
      case NODE.templateParam:
        // 틀 문서 자체를 볼 때. 쓰는 문서에서는 값으로 바뀌어 여기 오지 않는다.
        return (
          <code
            key={index}
            className="wiki-template-param"
            data-template-param={numberAttr(node, "index") ?? 1}
          >
            {`{{{${numberAttr(node, "index") ?? 1}}}}`}
          </code>
        );
      default:
        return node.content ? (
          <Fragment key={index}>{renderInline(node.content, context)}</Fragment>
        ) : null;
    }
  });
}

/** 바깥에서 안으로 감싸는 순서. 링크가 가장 바깥이다. */
const MARK_ORDER: readonly string[] = [
  MARK.wikiLink,
  MARK.link,
  MARK.textSize,
  MARK.textColor,
  MARK.bold,
  MARK.italic,
  MARK.underline,
  MARK.strike,
  MARK.code,
];

function applyMarks(
  text: string,
  marks: readonly WikiMark[],
  context: RenderContext,
): ReactNode {
  const sorted = marks
    .filter((mark) => MARK_ORDER.includes(mark.type))
    .sort((a, b) => MARK_ORDER.indexOf(b.type) - MARK_ORDER.indexOf(a.type));

  return sorted.reduce<ReactNode>((inner, mark) => {
    switch (mark.type) {
      case MARK.bold:
        return <strong>{inner}</strong>;
      case MARK.italic:
        return <em>{inner}</em>;
      case MARK.underline:
        return <u>{inner}</u>;
      case MARK.strike:
        return <s>{inner}</s>;
      case MARK.code:
        return <code>{inner}</code>;
      case MARK.textColor: {
        // `data-text-color`는 복사해 붙여넣을 때 색을 되살리는 데 쓴다.
        const color = parseTextColor(mark.attrs?.color);
        return color ? (
          <span
            className="wiki-color"
            data-text-color={stringAttr(mark, "color")}
            style={textColorVars(color)}
          >
            {inner}
          </span>
        ) : (
          inner
        );
      }
      case MARK.textSize: {
        const size = textSizeOf(mark);
        return size ? <span data-text-size={size}>{inner}</span> : inner;
      }
      case MARK.link: {
        const href = stringAttr(mark, "href");
        return SAFE_HREF.test(href) ? (
          <a href={href} target="_blank" rel="noopener noreferrer nofollow">
            {inner}
          </a>
        ) : (
          inner
        );
      }
      case MARK.wikiLink:
        return (
          <WikiLink
            title={stringAttr(mark, "target")}
            section={stringAttr(mark, "section")}
            context={context}
          >
            {inner}
          </WikiLink>
        );
      default:
        return inner;
    }
  }, text);
}

/**
 * 위키 문서 링크. 없는 문서면 빨간 링크다.
 *
 * `data-wiki-target`·`data-wiki-section`은 이 글을 복사해 편집기에 붙여넣을 때 위키 링크로
 * 되살리는 데 쓴다.
 */
function WikiLink({
  title: rawTitle,
  section,
  context,
  children,
}: {
  title: string;
  section: string;
  context: RenderContext;
  children: ReactNode;
}) {
  const anchor = sectionAnchor(section);
  const title = parseTitle(rawTitle);

  // 같은 문서 안의 문단.
  if (rawTitle.trim() === "" && anchor) {
    return (
      <a href={anchor} data-wiki-target="" data-wiki-section={section}>
        {children}
      </a>
    );
  }
  if (!title) return <>{children}</>;

  const missing = !context.existing.has(titleKey(title));
  return (
    <Link
      to={`${pageHref(title)}${anchor}`}
      className={cn(missing && "wiki-link-missing")}
      title={missing ? `${title} (없는 문서)` : title}
      data-wiki-target={title}
      data-wiki-section={section || undefined}
    >
      {children}
    </Link>
  );
}

/**
 * 각주 번호. 마우스를 올리면 그 자리에 내용을 띄우고, 마우스나 키보드로 누르면 아래 각주 목록으로
 * 내려간다. 목록의 번호를 누르면 다시 이 자리로 올라온다. 폰과 패드에서는 올릴 마우스가 없으므로
 * 손가락으로 누르면 목록으로 내려가지 않고 그 자리에 내용을 띄운다.
 */
function FootnoteRef({
  number,
  content,
  embedded,
  children,
}: {
  number: number;
  /** 각주 내용(노드). 복사해 붙여넣을 때 되살리도록 속성에 싣는다. */
  content: readonly WikiNode[];
  embedded: boolean;
  /** 그린 각주 내용. */
  children: ReactNode;
}) {
  const [open, setOpen] = useState(false);
  /** 지금 누르는 것이 손가락(또는 펜)인지. 누르기는 `pointerdown`이 먼저 오므로 거기서 정한다. */
  const touchPress = useRef(false);
  // 목록이 없는 곳(끼워 넣은 틀)이거나 손가락으로 누르면, 누르기로 미리보기를 연다.
  const pressOpens = () => embedded || touchPress.current;
  return (
    // `data-*`는 이 글을 복사해 편집기에 붙여넣을 때 각주로 되살리는 데 쓴다.
    <sup
      className="wiki-footnote-ref"
      data-footnote=""
      data-footnote-content={JSON.stringify(content)}
    >
      <Popover
        open={open}
        onOpenChange={(next, details) => {
          // 마우스와 키보드의 누르기는 목록으로 내려가는 데 쓴다.
          if (next && details.reason === "trigger-press" && !pressOpens())
            return;
          setOpen(next);
        }}
      >
        <PopoverTrigger
          openOnHover
          delay={150}
          closeDelay={150}
          nativeButton={false}
          render={
            <a
              href={embedded ? undefined : `#fn-${number}`}
              id={embedded ? undefined : `fnref-${number}`}
              aria-label={`각주 ${number}`}
              onPointerDown={(event) => {
                touchPress.current = event.pointerType !== "mouse";
              }}
              onKeyDown={() => {
                touchPress.current = false;
              }}
              onClick={(event) => {
                if (pressOpens()) event.preventDefault();
                else setOpen(false);
              }}
            />
          }
        >
          [{number}]
        </PopoverTrigger>
        <PopoverContent
          side="top"
          // 출처 한 줄이 한 줄에 들어가게 기본 팝오버보다 넓게 둔다. 좁은 화면에서는 화면 너비를 따른다.
          className="wiki-content wiki-footnote max-w-[min(40rem,var(--available-width))] py-2"
        >
          <p>
            <span className="mr-2 text-primary tabular-nums">[{number}]</span>
            {children}
          </p>
        </PopoverContent>
      </Popover>
    </sup>
  );
}

type HeadingTag = "h2" | "h3" | "h4";

/**
 * 문단 제목: 번호, 제목, 그리고 오른쪽 끝의 [편집]과 접기 단추.
 *
 * 단추를 제목 앞에 두면 제목 글자가 본문보다 안쪽으로 밀려 왼쪽 줄이 어긋난다. 그래서 둘 다 오른쪽
 * 끝으로 보낸다(나무위키와 같다). [편집]은 마우스를 쓰는 화면에서는 제목에 올렸을 때만 보인다.
 */
function WikiHeading({
  heading,
  number,
  numberLinksToToc,
  withId,
  align,
  editHref,
  children,
}: {
  heading: HeadingInfo;
  number?: string;
  numberLinksToToc: boolean;
  withId: boolean;
  align: TextAlign | null;
  editHref?: string;
  children?: ReactNode;
}) {
  const onClick = useFoldOnHeadingClick();
  const Tag: HeadingTag =
    heading.depth >= 4 ? "h4" : heading.depth === 3 ? "h3" : "h2";
  return (
    <Tag
      id={withId ? heading.id : undefined}
      className={cn(
        "group flex items-center gap-2",
        onClick && "cursor-pointer",
      )}
      onClick={onClick}
    >
      <span className="min-w-0 flex-1" style={alignStyle(align)}>
        {number ? (
          numberLinksToToc ? (
            <a href={`#${TOC_ID}`} className="heading-number" title="목차로">
              {number}.
            </a>
          ) : (
            <span className="heading-number">{number}.</span>
          )
        ) : null}
        {children}
      </span>
      {editHref ? (
        <Link
          to={editHref}
          className="inline-flex shrink-0 items-center gap-1 text-xs font-normal text-muted-foreground no-underline transition-opacity group-focus-within:opacity-100 group-hover:opacity-100 hover:text-primary coarse:-my-2 coarse:px-2 coarse:py-2.5 [@media(hover:hover)]:opacity-0"
        >
          <Pencil className="size-3" aria-hidden />
          편집
        </Link>
      ) : null}
      <FoldToggle label={heading.text} />
    </Tag>
  );
}
