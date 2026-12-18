import { expect, test, type Page } from "@playwright/test";

/** 테스트끼리, 그리고 앞선 실행과 겹치지 않는 문서 이름. */
const RUN = Date.now().toString(36);
const title = (name: string) => `UX ${name} ${RUN}`;
const path = (name: string, action = "w") =>
  `/${action}/${encodeURIComponent(title(name).replaceAll(" ", "_"))}`;

async function loginAsMember(page: Page) {
  await page.goto("/login");
  await page.getByLabel("개발용 계정").selectOption("alice@wiki.test");
  await page.getByRole("button", { name: "로그인", exact: true }).click();
  await expect(page.getByRole("link", { name: "큼온 위키" })).toBeVisible();
}

const editorOf = (page: Page) => page.locator(".wiki-editor");

/** 편집기에 글을 넣는다. 기존 내용은 지운다. 줄마다 친다(빈 줄은 건너뛴다). */
async function writeBody(page: Page, body: string) {
  await editorOf(page).click();
  await page.keyboard.press("ControlOrMeta+a");
  await page.keyboard.press("Delete");
  const lines = body.split("\n").filter((line) => line !== "");
  for (const [index, line] of lines.entries()) {
    if (index > 0) await page.keyboard.press("Enter");
    await page.keyboard.type(line);
  }
}

async function createPage(page: Page, name: string, body: string) {
  await page.goto(path(name, "edit"));
  await writeBody(page, body);
  await page.getByRole("button", { name: "저장" }).click();
  await expect(page.getByRole("heading", { level: 1 })).toHaveText(title(name));
}

test("편집 중 글을 잃지 않는다: 취소 확인, 나가기 확인, 단축키 저장", async ({
  page,
}) => {
  await loginAsMember(page);
  await page.goto(path("편집 보호", "edit"));
  await writeBody(page, "첫 내용");

  // 고친 뒤 취소하면 묻는다.
  await page.getByRole("link", { name: "취소" }).click();
  await expect(page.getByText("편집 내용을 버릴까요?")).toBeVisible();
  await page.getByRole("button", { name: "계속 편집" }).click();
  await expect(page).toHaveURL(/\/edit\//);

  // Ctrl/⌘+S로 저장한다.
  await editorOf(page).click();
  await page.keyboard.press("ControlOrMeta+s");
  await expect(page.getByRole("heading", { level: 1 })).toHaveText(
    title("편집 보호"),
  );
  await expect(page.locator(".wiki-content")).toContainText("첫 내용");

  // 고치던 중 다른 화면으로 가면 묻고, 나가도 임시 저장이 남는다.
  await page.goto(path("편집 보호", "edit"));
  await writeBody(page, "둘째 내용");
  await page.getByRole("button", { name: "둘러보기", exact: true }).click();
  await page.getByRole("menuitem", { name: "최근 변경" }).click();
  await expect(page.getByText("편집 화면에서 나갈까요?")).toBeVisible();
  await page.getByRole("button", { name: "나가기" }).click();
  await expect(page).toHaveURL(/\/recent$/);

  await page.goto(path("편집 보호", "edit"));
  await expect(
    page.getByText("이 브라우저의 임시 저장 내용을 불러왔습니다."),
  ).toBeVisible();
  await page.getByRole("button", { name: "임시 저장 내용 버리기" }).click();
  await expect(editorOf(page)).toHaveText("첫 내용");

  // 고친 것이 없으면 묻지 않고 나간다.
  await page.getByRole("link", { name: "취소" }).click();
  await expect(page).toHaveURL(/\/w\//);
});

test("검색창: 후보를 골라 바로 가고, 정확한 제목은 Enter로 바로 연다", async ({
  page,
}) => {
  await loginAsMember(page);
  await createPage(page, "검색 대상", "검색 본문");

  const search = page.getByRole("combobox", { name: "문서 검색" });
  await search.fill(`검색 대상 ${RUN}`);
  await page
    .getByRole("option", { name: title("검색 대상"), exact: true })
    .click();
  await expect(page).toHaveURL(new RegExp(path("검색 대상")));

  await page.goto("/recent");
  await search.fill(title("검색 대상"));
  await search.press("Enter");
  await expect(page.getByRole("heading", { level: 1 })).toHaveText(
    title("검색 대상"),
  );

  // 결과 목록을 보고 싶으면 "검색 결과 보기"를 고른다.
  await search.fill(`대상 ${RUN}`);
  await page.getByRole("option", { name: /검색 결과 보기/ }).click();
  await expect(page).toHaveURL(/\/search\?q=/);
  await expect(
    page.getByRole("main").getByRole("link", { name: title("검색 대상") }),
  ).toBeVisible();
});

test("검색창: 한글을 조합하는 중에도 후보가 뜬다", async ({ page }) => {
  await loginAsMember(page);
  const search = page.getByRole("combobox", { name: "문서 검색" });
  await search.click();

  // 입력기가 "신성"을 치는 도중의 모습. 조합을 끝내지 않은 채로 둔다. 앞 단계의 후보가 남아
  // 있으면 이 단계의 패턴이 틀려도 통과하므로, 단계마다 비우고 후보가 사라진 것을 본 뒤 조합한다.
  const cdp = await page.context().newCDPSession(page);
  /** 조합 중인 글자를 `text`로 둔다(빈 글자면 조합을 거둔다). */
  const compose = (text: string) =>
    cdp.send("Input.imeSetComposition", {
      text,
      selectionStart: text.length,
      selectionEnd: text.length,
    });
  const option = page.getByRole("option", { name: "신성", exact: true });
  for (const text of ["신", "신ㅅ", "신서"]) {
    await compose("");
    await search.fill("");
    await expect(option).toBeHidden();

    await compose(text);
    await expect(search).toHaveValue(text);
    // seed의 "신성" 문서.
    await expect(option).toBeVisible();
  }
});

test("검색창: 정규식 기호가 든 제목도 글자 그대로 찾는다", async ({ page }) => {
  await loginAsMember(page);
  // 앞선 실행이 남긴 비슷한 제목에 밀리지 않게 이번 실행의 표시를 검색어 안에 넣는다.
  const name = `괄호${RUN}(시험). 문서`;
  await createPage(page, name, "본문");

  const search = page.getByRole("combobox", { name: "문서 검색" });
  const option = page.getByRole("option", { name: title(name), exact: true });
  // 마지막 글자 "시"는 넓혀 찾고, 앞의 `(`는 글자 그대로 찾는다.
  await search.fill(`괄호${RUN}(시`);
  await expect(option).toBeVisible();
  await search.fill(`괄호${RUN}(시험). 문`);
  await expect(option).toBeVisible();
  // `)`와 `.`이 정규식 기호로 쓰이면 엉뚱한 글자도 맞는다. 글자 그대로여야 한다.
  await search.fill(`괄호${RUN}(시험)x`);
  await expect(option).toBeHidden();
});

test("문서 읽기: 최근 수정 시각, 제목 번호, 문단 접기, 각주 미리보기와 이동", async ({
  page,
}) => {
  await loginAsMember(page);
  await page.goto(path("읽기", "edit"));
  await writeBody(page, "## 가\n가 본문");
  // 각주는 툴바로 넣는다.
  await page.getByRole("button", { name: "각주", exact: true }).click();
  await page
    .getByRole("dialog")
    .getByLabel("각주 내용")
    .fill("각주 내용입니다");
  await page.getByRole("dialog").getByRole("button", { name: "삽입" }).click();
  await editorOf(page).press("End");
  await page.keyboard.press("Enter");
  await page.keyboard.type("### 가 아래");
  await page.keyboard.press("Enter");
  await page.keyboard.type("아래 본문");
  await page.keyboard.press("Enter");
  await page.keyboard.type("## 나");
  await page.keyboard.press("Enter");
  await page.keyboard.type("나 본문");
  await page.getByRole("button", { name: "저장" }).click();
  await expect(page.getByRole("heading", { level: 1 })).toHaveText(
    title("읽기"),
  );

  await expect(page.getByText(/^최근 수정 /)).toBeVisible();

  // 제목 번호는 목차와 같고, 누르면 목차로 간다.
  const heading = page.getByRole("heading", { name: /가 아래/ });
  await expect(heading).toContainText("1.1.");
  await heading.getByRole("link", { name: "1.1." }).click();
  await expect(page).toHaveURL(/#toc$/);

  // 문단을 접으면 하위 문단까지 숨는다.
  await page.getByRole("button", { name: "가 문단 접기" }).click();
  await expect(page.getByText("가 본문")).toBeHidden();
  await expect(page.getByText("아래 본문")).toBeHidden();
  await expect(page.getByText("나 본문")).toBeVisible();
  await page.getByRole("button", { name: "가 문단 펼치기" }).click();
  await expect(page.getByText("아래 본문")).toBeVisible();

  // 각주 번호에 마우스를 올리면 그 자리에 내용이 뜬다.
  await page.goto(path("읽기"));
  const footnote = page.getByRole("button", { name: "각주 1" });
  await footnote.hover();
  await expect(
    page.locator("[data-slot=popover-content]").getByText("각주 내용입니다"),
  ).toBeVisible();
  await expect(page).not.toHaveURL(/#/);

  // 마우스로 누르면 아래 각주 목록으로 가고, 목록의 번호를 누르면 본문으로 돌아온다.
  await footnote.click();
  await expect(page).toHaveURL(/#fn-1$/);
  await page.getByRole("link", { name: "본문으로 돌아가기" }).click();
  await expect(page).toHaveURL(/#fnref-1$/);
});
