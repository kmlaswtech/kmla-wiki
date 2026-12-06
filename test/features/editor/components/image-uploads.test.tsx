import { Editor } from "@tiptap/core";
import { afterEach, describe, expect, it } from "vitest";

import { caption, doc, para, text } from "../../markup/model/doc-builders";
import {
  ImageUploads,
  uploadImagesInto,
} from "~/features/editor/components/image-uploads";
import { schemaExtensions } from "~/features/editor/model/schema";
import { ImageUploadRefused, type UploadedImage } from "~/features/images";
import type { WikiDoc } from "~/features/markup";

const IDS = [
  "0b9f4c1e-8a57-4c8f-9b0a-1f2e3d4c5b6a",
  "1b9f4c1e-8a57-4c8f-9b0a-1f2e3d4c5b6a",
  "2b9f4c1e-8a57-4c8f-9b0a-1f2e3d4c5b6a",
  "3b9f4c1e-8a57-4c8f-9b0a-1f2e3d4c5b6a",
];

const files = (count: number) =>
  Array.from({ length: count }, (_, index) => new File([""], `${index}.png`));

const uploaded = (index: number): UploadedImage => ({
  id: IDS[index]!,
  alt: String(index),
  path: `2026/${IDS[index]}.webp`,
  width: 1,
  height: 1,
});

/** 끝나는 때를 시험이 정하는 업로드. `finish(i)`로 i번째 파일을 끝낸다. */
function controlledUpload() {
  const pending = new Map<
    string,
    {
      resolve: (image: UploadedImage) => void;
      reject: (error: unknown) => void;
    }
  >();
  return {
    upload: (file: File) =>
      new Promise<UploadedImage>((resolve, reject) => {
        pending.set(file.name, { resolve, reject });
      }),
    finish: async (index: number) => {
      pending.get(`${index}.png`)!.resolve(uploaded(index));
      await settle();
    },
    refuse: async (index: number) => {
      pending.get(`${index}.png`)!.reject(new ImageUploadRefused());
      await settle();
    },
    started: () => [...pending.keys()],
  };
}

const settle = () => new Promise((resolve) => setTimeout(resolve, 0));

describe("uploadImagesInto", () => {
  let editor: Editor | undefined;
  afterEach(() => editor?.destroy());

  function open(content: WikiDoc): Editor {
    editor = new Editor({
      extensions: [...schemaExtensions(), ImageUploads],
      content,
    });
    return editor;
  }

  /** 문서 맨 위 단계의 노드: 그림은 id 앞 두 글자, 문단은 글자. */
  const blocks = (current: Editor) => {
    const top: string[] = [];
    current.state.doc.forEach((node) => {
      top.push(
        node.type.name === "image"
          ? String(node.attrs.id).slice(0, 2)
          : node.textContent,
      );
    });
    return top;
  };

  function run(
    current: Editor,
    count: number,
    upload: ReturnType<typeof controlledUpload>,
  ) {
    const notices: string[] = [];
    const done = uploadImagesInto({
      editor: current,
      fallback: () => null,
      files: files(count),
      upload: upload.upload,
      notify: (_level, message) => notices.push(message),
    });
    return { done, notices };
  }

  it("splits the paragraph at the cursor and keeps pick order when uploads finish out of order", async () => {
    const current = open(doc(para(text("앞뒤"))));
    current.commands.setTextSelection(2);
    const upload = controlledUpload();
    const { done } = run(current, 3, upload);
    await settle();

    await upload.finish(1);
    expect(blocks(current)).toEqual(["앞뒤"]);
    await upload.finish(0);
    // 올리는 동안 사용자가 방금 들어간 그림을 누른다. 그래도 덮어쓰지 않는다.
    current.commands.setNodeSelection(3);
    await upload.finish(2);
    await done;

    expect(blocks(current)).toEqual(["앞", "0b", "1b", "2b", "뒤"]);
  });

  it("does not leave an empty paragraph when the cursor is at the end", async () => {
    const current = open(doc(para(text("앞")), para(text("뒤"))));
    current.commands.setTextSelection(2);
    const upload = controlledUpload();
    const { done } = run(current, 1, upload);
    await settle();
    await upload.finish(0);
    await done;

    expect(blocks(current)).toEqual(["앞", "0b", "뒤"]);
  });

  it("keeps the spot while the user writes above it", async () => {
    const current = open(doc(para(text("앞")), para(text("뒤"))));
    current.commands.setTextSelection(2);
    const upload = controlledUpload();
    const { done } = run(current, 1, upload);
    await settle();
    current.commands.insertContentAt(1, "더 ");
    current.commands.setTextSelection(current.state.doc.content.size - 1);
    await upload.finish(0);
    await done;

    expect(blocks(current)).toEqual(["더 앞", "0b", "뒤"]);
  });

  it("puts the image under a picture whose caption holds the cursor", async () => {
    const current = open(
      doc(
        { type: "image", attrs: { id: IDS[3] }, content: caption("본관") },
        para(text("뒤")),
      ),
    );
    current.commands.setTextSelection(3);
    const upload = controlledUpload();
    const { done } = run(current, 1, upload);
    await settle();
    await upload.finish(0);
    await done;

    expect(blocks(current)).toEqual(["3b", "0b", "뒤"]);
  });

  it("stops after a refusal and says so once", async () => {
    const current = open(doc(para(text("앞")), para(text("뒤"))));
    current.commands.setTextSelection(2);
    const upload = controlledUpload();
    const { done, notices } = run(current, 4, upload);
    await settle();
    expect(upload.started()).toEqual(["0.png", "1.png", "2.png"]);

    await upload.refuse(0);
    await upload.refuse(1);
    await upload.finish(2);
    await done;

    // 네 번째 파일은 올리지 않는다.
    expect(upload.started()).toEqual(["0.png", "1.png", "2.png"]);
    expect(notices).toHaveLength(1);
    expect(blocks(current)).toEqual(["앞", "2b", "뒤"]);
  });
});
