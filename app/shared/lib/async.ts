/**
 * 항목마다 `run`을 부르되, 한 번에 `limit`개까지만 함께 돌린다. 모두 끝나면 끝난다.
 *
 * `run`이 던지면 그 오류로 끝난다(남은 항목은 새로 시작하지 않는다). 실패를 따로 다루려면 `run`
 * 안에서 잡는다.
 */
export async function forEachLimited<T>(
  items: readonly T[],
  limit: number,
  run: (item: T, index: number) => Promise<void>,
): Promise<void> {
  let next = 0;
  let failed = false;
  async function worker() {
    while (!failed && next < items.length) {
      const index = next;
      next += 1;
      try {
        await run(items[index]!, index);
      } catch (error) {
        failed = true;
        throw error;
      }
    }
  }
  const workers = Array.from(
    { length: Math.max(1, Math.min(limit, items.length)) },
    () => worker(),
  );
  await Promise.all(workers);
}
