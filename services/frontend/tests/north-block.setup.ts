import { expect, test as setup } from "@playwright/test";
import { REGISTRY_URL } from "../playwright.config";

// The seed plants North block (tomato, 135-day season) on 2026-03-01, so on most days its
// season has ended and there is no recommendation to read. Move only the planting date,
// through the API, to today - 80 days: season day 81, mid stage (days 71-110), so the
// whole 7-day plan is in season. The seed itself is not changed (judgment log 52).
const DAYS_AGO = 80;

// The planner's "today" is the forecast's today, which is in Asia/Jerusalem.
function plantingDate(): string {
  const today = new Intl.DateTimeFormat("en-CA", { timeZone: "Asia/Jerusalem" }).format(new Date());
  const date = new Date(`${today}T00:00:00Z`);
  date.setUTCDate(date.getUTCDate() - DAYS_AGO);
  return date.toISOString().slice(0, 10);
}

setup("North block is in season", async ({ request }) => {
  const plots = await request.get(`${REGISTRY_URL}/v1/plots`);
  expect(plots.ok()).toBe(true);
  const north = (await plots.json()).filter((p: { name: string }) => p.name === "North block");
  expect(north).toHaveLength(1);

  const date = plantingDate();
  const response = await request.patch(`${REGISTRY_URL}/v1/plots/${north[0].id}`, {
    data: { planting_date: date },
  });
  expect(response.status()).toBe(200);
  expect((await response.json()).planting_date).toBe(date);
});
