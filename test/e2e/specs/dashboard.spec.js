const { test, expect } = require("@playwright/test");
const {
  gotoBackOfficeLive,
  loginToBackOffice,
  resetE2EState,
  waitForLiveViewSettled,
} = require("../support/bo");

test.describe("BO Dashboard", () => {
  test.beforeAll(async ({ playwright }) => {
    const req = await playwright.request.newContext();
    await resetE2EState(req);
    await req.dispose();
  });

  test("KPI metric links, cards, and sub-metric CTAs", async ({ page, request }) => {
    await resetE2EState(request);
    await loginToBackOffice(page);
    await gotoBackOfficeLive(page, "/bo/dashboard");

    await expect(page.locator("#dashboard-metric-documents-ingested")).toHaveAttribute(
      "href",
      "/bo/ingestion"
    );
    await expect(page.locator("#dashboard-metric-documents-ingested")).toContainText(
      "Documents ingested"
    );
    await expect(page.locator("#dashboard-metric-documents-ingested-card")).toBeVisible();
    await expect(page.locator("#dashboard-metric-documents-ingested")).toContainText("range: 30d");

    await expect(page.locator("#dashboard-metric-llm-api-calls")).toHaveAttribute(
      "href",
      "/bo/ai-diagnostics"
    );
    await expect(page.locator("#dashboard-metric-llm-api-calls")).toContainText("LLM API calls");

    await expect(page.locator("#dashboard-metric-qa-response-time")).toHaveAttribute(
      "href",
      "/bo/chat"
    );
    await expect(page.locator("#dashboard-metric-qa-response-time-card")).toBeVisible();

    await expect(page.locator("#dashboard-knowledge-base-metrics-link")).toHaveAttribute(
      "href",
      "/bo/dashboard/knowledge-base-metrics"
    );
    await expect(page.locator("#dashboard-llm-performance-link")).toHaveAttribute(
      "href",
      "/bo/dashboard/llm-performance"
    );
    await expect(page.locator("#dashboard-conversations-metrics-link")).toHaveAttribute(
      "href",
      "/bo/dashboard/conversations-metrics"
    );
  });

  test("services table lists core services with a status pill", async ({ page, request }) => {
    await resetE2EState(request);
    await loginToBackOffice(page);
    await gotoBackOfficeLive(page, "/bo/dashboard");

    await expect(page.getByText("Services", { exact: true })).toBeVisible();

    const names = ["Engine", "Agent", "Ingestion", "Channels", "Back Office"];
    for (const name of names) {
      await expect(page.locator("tbody tr").filter({ hasText: name })).toHaveCount(1);
    }

    const rows = page.locator("tbody tr");
    await expect(rows).toHaveCount(5);

    const statusCells = page.locator("tbody tr td:last-child");
    const statuses = await statusCells.allTextContents();
    expect(statuses.every((t) => /Running|Disabled/.test(t.trim()))).toBeTruthy();

    await expect(page.locator("tbody tr").filter({ hasText: "Back Office" })).toContainText(
      "Running"
    );
  });

  test("Gateway health and the Add-ons link are both visible", async ({ page, request }) => {
    await resetE2EState(request);
    await loginToBackOffice(page);
    await gotoBackOfficeLive(page, "/bo/dashboard");
    await waitForLiveViewSettled(page);

    await expect(page.locator("#dashboard-extension-health")).toBeVisible();
    const addons = page.getByTestId("dashboard-addons-section");
    await expect(addons.getByRole("heading", { name: "Add-ons" })).toBeVisible();
    await expect(addons.getByText("No Add-ons", { exact: true })).toBeVisible();
    await expect(addons.getByText("Running in basic mode")).toBeVisible();
    await expect(addons.locator("#dashboard-extension-health")).toBeVisible();
    await expect(addons.getByRole("link", { name: "View Add-ons" })).toHaveAttribute("href", "/bo/addons");
    await expect(page.locator("#header-settings-license-link")).toHaveAttribute("href", "/bo/addons");
  });
});
