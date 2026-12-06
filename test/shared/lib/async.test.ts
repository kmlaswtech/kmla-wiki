import { describe, expect, it } from "vitest";

import { forEachLimited } from "~/shared/lib/async";

describe("forEachLimited", () => {
  it("runs every item with at most the given number at once", async () => {
    let running = 0;
    let peak = 0;
    const done: number[] = [];
    await forEachLimited([30, 10, 20, 5, 15], 3, async (delay, index) => {
      running += 1;
      peak = Math.max(peak, running);
      await new Promise((resolve) => setTimeout(resolve, delay));
      done.push(index);
      running -= 1;
    });
    expect(peak).toBe(3);
    expect([...done].sort((a, b) => a - b)).toEqual([0, 1, 2, 3, 4]);
  });

  it("stops starting new items after a failure", async () => {
    const started: number[] = [];
    await expect(
      forEachLimited([1, 2, 3, 4], 1, async (item) => {
        started.push(item);
        if (item === 2) throw new Error("실패");
      }),
    ).rejects.toThrow("실패");
    expect(started).toEqual([1, 2]);
  });
});
