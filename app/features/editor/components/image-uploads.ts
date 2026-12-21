import { Extension, type Editor, type JSONContent } from "@tiptap/core";
import type { Node as PMNode } from "@tiptap/pm/model";
import { Plugin, PluginKey, type EditorState } from "@tiptap/pm/state";
import { Decoration, DecorationSet } from "@tiptap/pm/view";

import { inCaption, mediaDepth } from "../model/schema";
import { ImageUploadRefused, type UploadedImage } from "~/features/images";
import { EMPTY_CAPTION, NODE } from "~/features/markup";
import { forEachLimited } from "~/shared/lib/async";
import { randomUUID } from "~/shared/lib/random-uuid";

type UploadAction = { add: { id: string; pos: number } } | { remove: string };

const uploadsKey = new PluginKey<DecorationSet>("imageUploads");

/**
 * 올리는 중인 이미지가 들어갈 자리. 문서 내용이 아니라 표시(decoration)라 저장·임시 저장에 들어가지
 * 않는다. 다른 편집이 있어도 자리가 따라 움직이므로, 업로드가 끝났을 때의 커서 자리에 기대지 않는다.
 * (그러면 올리는 동안 그림을 눌러 고른 경우 다음 그림이 그 그림을 덮어쓴다.)
 */
export const ImageUploads = Extension.create({
  name: "imageUploads",

  addProseMirrorPlugins() {
    return [
      new Plugin<DecorationSet>({
        key: uploadsKey,
        state: {
          init: () => DecorationSet.empty,
          apply(tr, set) {
            let next = set.map(tr.mapping, tr.doc);
            const action = tr.getMeta(uploadsKey) as UploadAction | undefined;
            if (action && "add" in action) {
              // side 1: 이 자리에 그림을 넣으면 표시는 그 뒤로 간다. 다음 그림이 고른 순서대로 이어진다.
              next = next.add(tr.doc, [
                Decoration.widget(action.add.pos, uploadMarker, {
                  id: action.add.id,
                  side: 1,
                }),
              ]);
            } else if (action) {
              next = next.remove(
                next.find(
                  undefined,
                  undefined,
                  (spec) => spec.id === action.remove,
                ),
              );
            }
            return next;
          },
        },
        props: {
          decorations: (state) => uploadsKey.getState(state),
        },
      }),
    ];
  },
});

function uploadMarker(): HTMLElement {
  // 글자 사이에도 놓이므로 span으로 만들고 한 줄을 차지하게 한다.
  const marker = document.createElement("span");
  marker.className = "my-1 block text-sm text-muted-foreground";
  marker.setAttribute("contenteditable", "false");
  marker.setAttribute("aria-hidden", "true");
  marker.textContent = "이미지 올리는 중…";
  return marker;
}

/**
 * 그림을 넣을 자리.
 *
 * - 글자 가운데면 그 자리다. 넣을 때 문단이 거기서 갈린다(커서 자리에 넣는 것이 자연스럽다).
 * - 문단 맨 앞이면 문단 앞, 맨 끝이면 문단 뒤다. 빈 문단을 하나 더 만들지 않는다.
 * - 캡션 안이면 그 그림 뒤다. 캡션 안에는 블록을 넣지 않는다(`keepsMediaShape`가 막는다).
 * - 코드 블록은 가르지 않고 그 뒤다.
 * - 그 자리의 부모가 그림을 받지 않으면, 받는 조상까지 올라가 그 자식 바로 뒤에 둔다.
 *
 * 그림을 하나 넣으면 표시는 그 뒤(다음 문단의 맨 앞)로 옮겨 가므로, 다음 그림은 앞 그림 바로 뒤에
 * 붙는다.
 */
export function imageInsertPos(doc: PMNode, pos: number): number {
  const $pos = doc.resolve(Math.min(Math.max(pos, 0), doc.content.size));
  const { parent } = $pos;
  if (inCaption($pos)) {
    return acceptingPos(doc, $pos.after(mediaDepth($pos) ?? $pos.depth - 1));
  }
  if (!parent.inlineContent) return acceptingPos(doc, $pos.pos);
  if ($pos.parentOffset === 0) return acceptingPos(doc, $pos.before());
  const after = $pos.after();
  if ($pos.parentOffset === parent.content.size || parent.type.spec.code) {
    return acceptingPos(doc, after);
  }
  // 가운데: 문단 바깥이 그림을 받을 때만 가른다.
  const outside = acceptingPos(doc, after);
  return outside === after ? $pos.pos : outside;
}

function acceptingPos(doc: PMNode, pos: number): number {
  const image = doc.type.schema.nodes[NODE.image];
  if (!image) return pos;
  const $pos = doc.resolve(pos);
  for (let depth = $pos.depth; depth >= 0; depth--) {
    const inner = depth === $pos.depth;
    const index = inner ? $pos.index(depth) : $pos.indexAfter(depth);
    if ($pos.node(depth).canReplaceWith(index, index, image)) {
      return inner ? pos : $pos.after(depth + 1);
    }
  }
  return doc.content.size;
}

/** 지금 선택한 자리에서 그림을 넣을 자리. 그림을 골랐으면 그 뒤다. */
function selectionInsertPos(state: EditorState): number {
  const { selection } = state;
  return imageInsertPos(
    state.doc,
    selection.empty ? selection.from : selection.to,
  );
}

/** 올리기를 시작하며 그 편집기의 지금 자리에 표시를 둔다. 끝나면 `endImageUpload`로 뗀다. */
function startImageUpload(editor: Editor, id: string): void {
  const { state } = editor;
  editor.view.dispatch(
    state.tr.setMeta(uploadsKey, {
      add: { id, pos: selectionInsertPos(state) },
    } satisfies UploadAction),
  );
}

function endImageUpload(editor: Editor, id: string): void {
  if (editor.isDestroyed) return;
  editor.view.dispatch(
    editor.state.tr.setMeta(uploadsKey, { remove: id } satisfies UploadAction),
  );
}

/** 그림이 어디에 들어갔나. `atEnd`면 제자리에 넣지 못해 문서 끝에 넣었다. */
type PlaceResult = "placed" | "atEnd" | "failed";

/**
 * 올린 그림을 표시 자리에 넣는다. 표시가 없으면(다른 편집기이거나 그 둘레를 지웠으면) 지금 선택한
 * 자리에 넣는다. 커서와 초점은 옮기지 않는다. 사용자가 다른 곳에서 쓰고 있을 수 있다.
 */
function placeUploadedImage(
  editor: Editor,
  id: string,
  node: JSONContent,
): PlaceResult {
  try {
    const { state } = editor;
    const marker = uploadsKey
      .getState(state)
      ?.find(undefined, undefined, (spec) => spec.id === id)[0];
    const pos = marker
      ? imageInsertPos(state.doc, marker.from)
      : selectionInsertPos(state);
    const options = { updateSelection: false };
    if (editor.chain().insertContentAt(pos, node, options).run()) {
      return "placed";
    }
    // 그래도 들어가지 않는 드문 경우에는 문서 끝에 넣어 그림을 잃지 않는다.
    const end = editor.state.doc.content.size;
    return editor.chain().insertContentAt(end, node, options).run()
      ? "atEnd"
      : "failed";
  } catch {
    return "failed";
  }
}

/** 함께 올리는 이미지 수. 하나씩 올리면 느리고, 너무 많으면 휴대폰에서 압축이 메모리를 넘는다. */
const UPLOAD_CONCURRENCY = 3;

export interface ImageUploadBatch {
  /** 표시를 두고 그림을 넣을 편집기. */
  editor: Editor;
  /** 그 편집기가 올리는 동안 사라지면(프로필을 뺐을 때) 대신 넣을 편집기. */
  fallback: () => Editor | null;
  files: readonly File[];
  /** 한 장을 올린다. 실패하면 던진다. */
  upload: (file: File) => Promise<UploadedImage>;
  notify: (level: "error" | "info", message: string) => void;
}

/**
 * 고른 이미지를 올려, 고를 때 커서가 있던 자리에 고른 순서대로 넣는다. 몇 장씩 함께 올리고, 먼저
 * 끝난 그림도 앞 그림이 들어갈 때까지 기다린다. 한 장이 실패해도 나머지는 넣는다. 올리기 정책이
 * 거부하면 남은 파일도 거부되므로 더 올리지 않고 한 번만 알린다.
 */
export async function uploadImagesInto({
  editor,
  fallback,
  files,
  upload,
  notify,
}: ImageUploadBatch): Promise<void> {
  if (files.length === 0) return;
  const batch = randomUUID();
  startImageUpload(editor, batch);

  const results = new Array<UploadedImage | null | undefined>(files.length);
  let placed = 0;
  let refused = false;

  const placeReady = () => {
    while (placed < files.length && results[placed] !== undefined) {
      const uploaded = results[placed];
      placed += 1;
      if (!uploaded) continue;
      const into = editor.isDestroyed ? fallback() : editor;
      const result = into
        ? placeUploadedImage(into, batch, {
            type: NODE.image,
            attrs: { id: uploaded.id, alt: uploaded.alt, size: "small" },
            content: [...EMPTY_CAPTION],
          })
        : "failed";
      if (result === "atEnd") {
        notify(
          "info",
          `선택한 위치에 이미지를 넣을 수 없어 문서 끝에 추가했습니다: ${uploaded.alt}`,
        );
      } else if (result === "failed") {
        notify("error", `이미지를 넣지 못했습니다: ${uploaded.alt}`);
      }
    }
  };

  const fail = (caught: unknown) => {
    const refusal = caught instanceof ImageUploadRefused;
    if (!(refusal && refused)) {
      notify(
        "error",
        caught instanceof Error
          ? caught.message
          : "이미지를 올리지 못했습니다.",
      );
    }
    refused ||= refusal;
    return null;
  };

  try {
    await forEachLimited(files, UPLOAD_CONCURRENCY, async (file, index) => {
      results[index] = refused ? null : await upload(file).catch(fail);
      placeReady();
    });
  } finally {
    endImageUpload(editor, batch);
  }
}
