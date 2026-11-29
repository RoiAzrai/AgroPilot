import { expect, test } from "@playwright/test";

// The grower's path: open the app, open North block, read today's recommendation.
test("grower opens North block and sees today's recommendation", async ({ page }) => {
  await page.goto("/");

  await page.getByRole("link", { name: /North block/ }).click();
  await expect(page).toHaveURL(/\/plots\/[0-9a-f-]+$/);

  const today = page.getByRole("region", { name: /^Today, \d{4}-\d{2}-\d{2}$/ });
  await expect(today).toBeVisible();
  await expect(today.getByText(/^(Water for .+|No irrigation today)$/)).toBeVisible();
});
