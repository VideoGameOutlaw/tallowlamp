import { test, expect } from "@playwright/test";

// Selecting an example loads its trace asynchronously; wait until the page shows it.
async function pick(page, name) {
  await page.getByRole("combobox", { name: "Example" }).selectOption(name);
  await expect(page.locator("main")).toHaveAttribute("data-example", name);
}

const examples = ["closures", "coroutine", "fib", "gc", "metatable", "patterns"];

test("loads and steps through a trace", async ({ page }) => {
  await page.goto("/");
  const status = page.getByText(/^Step \d+ of \d+$/);
  await expect(status).toHaveText(/^Step 1 of \d+$/);
  await page.getByRole("button", { name: "Next step" }).click();
  await expect(status).toHaveText(/^Step 2 of \d+$/);
  await page.getByRole("button", { name: "Previous step" }).click();
  await expect(status).toHaveText(/^Step 1 of \d+$/);
  const slider = page.getByRole("slider", { name: "Step" });
  const max = Number(await slider.getAttribute("max"));
  await slider.fill(String(Math.floor(max / 2)));
  await expect(status).toHaveText(new RegExp(`^Step ${Math.floor(max / 2) + 1} of`));
});

for (const name of examples) {
  test(`example ${name} shows code, bytecode and final output`, async ({ page }) => {
    await page.goto("/");
    await pick(page, name);
    const source = page.getByRole("region", { name: "Source" });
    await expect(source.getByRole("listitem").first()).toContainText("--");
    const bytecode = page.getByRole("region", { name: /Bytecode/ });
    await expect(bytecode.getByRole("listitem").first()).toBeVisible();
    const slider = page.getByRole("slider", { name: "Step" });
    await slider.fill(await slider.getAttribute("max"));
    await expect(page.locator("#output")).not.toBeEmpty();
  });
}

test("fib output and collector log", async ({ page }) => {
  await page.goto("/");
  await pick(page, "fib");
  const slider = page.getByRole("slider", { name: "Step" });
  await slider.fill(await slider.getAttribute("max"));
  await expect(page.locator("#output")).toHaveText("13\n");
  await pick(page, "gc");
  await slider.fill(await slider.getAttribute("max"));
  await expect(page.getByRole("region", { name: "Output" })).toContainText("gc done");
  await expect(page.locator("#output")).toContainText("weak entries left:\t0");
});

test("play advances on its own", async ({ page }) => {
  await page.goto("/");
  await page.getByRole("button", { name: "Play" }).click();
  await expect(page.getByRole("button", { name: "Pause" })).toBeVisible();
  await expect(page.getByText(/^Step \d+ of/)).not.toHaveText(/^Step 1 of/);
  await page.getByRole("button", { name: "Pause" }).click();
  await expect(page.getByRole("button", { name: "Play" })).toBeVisible();
});

for (const width of [375, 1024]) {
  for (const verdana of [false, true]) {
    test(`layout at ${width}px${verdana ? " with Verdana" : ""}`, async ({ page }) => {
      await page.setViewportSize({ width, height: 800 });
      await page.goto("/");
      if (verdana) await page.addStyleTag({ content: "*{font-family: Verdana, sans-serif !important}" });
      await expect(page.getByRole("heading", { name: "Tallowlamp" })).toBeVisible();
      await pick(page, "metatable");
      await page.getByRole("button", { name: "Next step" }).click();
      const m = await page.evaluate(() => ({ sw: document.documentElement.scrollWidth, iw: innerWidth }));
      expect(m.sw).toBeLessThanOrEqual(m.iw);
      for (const name of ["Example", "Step"]) {
        const box = await page.getByLabel(name, { exact: true }).boundingBox();
        expect(box.x).toBeGreaterThanOrEqual(0);
        expect(box.x + box.width).toBeLessThanOrEqual(width);
      }
      // Something is drawn: the flame canvas has painted pixels and the code panels have rows.
      const painted = await page.evaluate(() => {
        const c = document.getElementById("flame");
        const d = c.getContext("2d").getImageData(0, 0, c.width, c.height).data;
        let n = 0; for (let i = 3; i < d.length; i += 4) if (d[i] > 0) n++;
        return n;
      });
      expect(painted).toBeGreaterThan(50);
      await expect(page.locator("#source li.cur")).toHaveCount(1);
      await expect(page.locator("#regs tr").first()).toBeVisible();
    });
  }
}
