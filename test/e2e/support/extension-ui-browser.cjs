const { chromium, firefox, webkit, expect } = require("@playwright/test");
const { basename } = require("node:path");
const readline = require("node:readline");
const { gotoBackOfficeLive, loginToBackOffice } = require("./bo");

const inventory = "/bo/extensions/checkpoint.inventory-b";
const intro = "#addons-extension-intro";
const history = "#addons-extension-content";
const uploads = "#addons-upload-outcomes";

async function upload(page, file) {
  const form = page.locator(`${intro} form`);
  const input = form.getByLabel("Select .zaqlic file");
  await expect(input).toBeEnabled();
  await input.setInputFiles(file);
  await expect(form).toContainText(basename(file));
  const submit = form.getByRole("button", { name: "Upload license" });
  await expect(submit).toBeEnabled();
  await submit.click();
}

async function inventoryNavigation(page) {
  const sidebar = page.locator("#extension-sidebar");
  await sidebar.locator(`a[href='${inventory}/inventory']`).click();
  const surface = page.locator("#extension-page-content");
  await expect(surface.getByRole("heading", { name: "Inventory", exact: true })).toBeVisible();
  const edit = surface.getByRole("button", { name: "Edit settings" });
  await edit.focus();
  await page.keyboard.press("Enter");
  const drawer = page.getByRole("dialog");
  await expect(drawer.getByRole("checkbox", { name: "Show low stock" })).toBeVisible();
  await expect(page.locator("#extension-page-content-drawer")).toHaveAttribute("data-return-focus-id", await edit.getAttribute("id"));
  await expect(drawer.getByRole("button", { name: "Close drawer" })).toBeFocused();
  await page.keyboard.press("Escape");
  await expect(drawer).toHaveCount(0);
  await expect(edit).toBeFocused();

  await surface.getByRole("link", { name: "Item 7" }).click();
  await expect(page).toHaveURL(/\/item\?item=7$/);
  await expect(surface.getByRole("heading", { name: "Inventory item" })).toBeVisible();
  await gotoBackOfficeLive(page, `${inventory}/item/8`);
  await expect(surface.getByText("8", { exact: true })).toBeVisible();
  await gotoBackOfficeLive(page, `${inventory}/item?item=7&item=8`);
  await expect(page.getByText("This extension page is unavailable.")).toBeVisible();
  await expect(surface.getByRole("heading", { name: "Inventory item" })).toHaveCount(0);

  await gotoBackOfficeLive(page, "/bo/system-config");
  const tab = page.getByRole("button", { name: "Inventory settings" });
  await tab.click();
  await expect(tab).toHaveAttribute("aria-current", "page");
  const settings = page.locator("#system-configuration-extension");
  await expect(settings.getByRole("checkbox", { name: "Show low stock" })).not.toBeChecked();
  await settings.getByRole("button", { name: "Save preview" }).click();
  await expect(settings.getByRole("status")).toContainText("No changes were applied.");
  await page.locator("#ai-credentials-tab").click();
  await expect(settings.locator("form")).toHaveCount(0);
  await tab.click();
  await expect(settings.getByRole("checkbox", { name: "Show low stock" })).toBeVisible();
  await expect(settings.getByRole("status").filter({ hasText: "No changes were applied." })).toHaveCount(0);
}

async function selectedLicense(page) {
  const content = page.locator(history);
  await expect(content.getByRole("heading", { name: "Add-ons for the current license" })).toBeVisible();
  const selection = /View add-ons for license/;
  const upcoming = content.getByRole("row").filter({ hasText: "Upcoming" }).getByRole("button", { name: selection });
  const current = content.getByRole("row").filter({ hasText: "Current" }).getByRole("button", { name: selection });
  await expect(content.getByRole("columnheader")).toHaveText(["License", "Status", "Expires"]);
  await expect(current).toHaveAttribute("aria-pressed", "true");
  await expect(upcoming).toHaveAttribute("aria-pressed", "false");
  await upcoming.focus();
  await page.keyboard.press("Enter");
  await expect(content.getByRole("heading", { name: "Add-ons for selected license" })).toBeVisible();
  await expect(upcoming).toHaveAttribute("aria-pressed", "true");
  await expect(upcoming).toBeFocused();
  await expect(content.getByText("Not effective in this snapshot")).toBeVisible();
  await expect(content.getByText("Unsupported version", { exact: true })).toBeVisible();
  await expect(content.getByRole("dialog")).toHaveCount(0);
  await current.click();
  await expect(content.getByRole("heading", { name: "Add-ons for the current license" })).toBeVisible();
  await expect(current).toHaveAttribute("aria-pressed", "true");

  await page.locator("[data-phx-theme='dark']").click();
  await expect(page.locator("html")).toHaveAttribute("data-theme", "dark");
  await page.getByTitle("Toggle sidebar").click();
  await expect(page.locator("#bo-sidebar")).toHaveClass(/\bcollapsed\b/);
  await page.setViewportSize({ width: 390, height: 844 });
  const detail = content.getByRole("heading", { name: "Add-ons for the current license" });
  const master = content.getByRole("heading", { name: "Loaded on this Gateway" });
  expect((await detail.boundingBox()).y).toBeLessThan((await master.boundingBox()).y);
  await expect.poll(() => page.evaluate(() => document.documentElement.scrollWidth)).toBe(390);
  await expect(content.getByRole("link")).toHaveCount(0);
  await upcoming.tap();
  await expect(content.getByRole("heading", { name: "Add-ons for selected license" })).toBeVisible();
  await expect(upcoming).toHaveAttribute("aria-pressed", "true");
  await page.setViewportSize({ width: 1400, height: 1040 });
}

async function dashboard(page) {
  await gotoBackOfficeLive(page, "/bo/dashboard");
  const addons = page.getByTestId("dashboard-addons-section");
  await expect(addons.getByText("Active Gateway license", { exact: true })).toBeVisible();
  await expect(addons.locator("dt")).toHaveText(["Entitlements", "Days Left"]);
  await expect(addons.locator("dd").first()).toHaveText("2");
  await expect(addons.locator("#dashboard-extension-health")).toBeVisible();
  await expect(addons.getByRole("link", { name: "View Add-ons" })).toHaveAttribute("href", "/bo/addons");
  await expect(page.locator("#header-settings-license-link")).toHaveAttribute("href", "/bo/addons");
  await expect(addons.locator("input, button, form")).toHaveCount(0);
}

async function readCurrentAfterRefresh(page, checkpoint) {
  await checkpoint("licensing-refresh-due");
  const selected = page.locator(`${history} button[aria-pressed=true]`);
  const previous = await selected.getAttribute("phx-click");
  await selected.click();
  await expect(selected).not.toHaveAttribute("phx-click", previous);
  await expect(page.locator(history).getByRole("heading", { name: "Add-ons for the current license" })).toBeVisible();
}

async function expectNoLicensingControls(page) {
  await expect(page.getByLabel("Select .zaqlic file")).toHaveCount(0);
  for (const name of ["Upload license", "Fetch licenses", "Reload history"]) {
    await expect(page.getByRole("button", { name, exact: true })).toHaveCount(0);
  }
  await expect(page.locator(`${history} table`)).toHaveCount(0);
  await expect(page.getByRole("heading", { name: "Loaded on this Gateway" })).toHaveCount(0);
}

async function unconfiguredJourney(page) {
  const addons = page.getByTestId("dashboard-addons-section");
  await expect(addons.locator("#dashboard-extension-health")).toHaveAttribute("data-status", "unconfigured");
  await expect(addons).toContainText("Running in basic mode");
  await addons.getByRole("link", { name: "View Add-ons" }).click();
  await expect(page.getByRole("link", { name: "Request Add-ons" })).toBeVisible();
  await expect(page.locator("#addon-example-ontology")).toBeVisible();
  await expect(page.getByRole("link", { name: "Contact Sales" })).toBeVisible();
  await expect(page.locator("#addons-gateway-connection")).toHaveCount(0);
  await expectNoLicensingControls(page);
}

async function enrollmentJourney(page, checkpoint) {
  await gotoBackOfficeLive(page, "/bo/addons");
  const content = page.locator(history);
  const notice = content.getByText("Gateway enrollment required", { exact: true });
  await expect(notice).toBeVisible();
  await expect(page.locator("#addons-gateway-connection")).toHaveCount(0);
  await expectNoLicensingControls(page);

  const enrollment = await page.context().newPage();
  try {
    await gotoBackOfficeLive(enrollment, "/bo/addons");
    const link = enrollment.getByRole("link", { name: "Go to Gateway enrollment" });
    await expect(link).toHaveAttribute("href", "/bo/gateway-enrollment");
    await link.click();
    await expect(enrollment).toHaveURL(/\/bo\/gateway-enrollment$/);
    const prepare = enrollment.getByRole("button", { name: "Prepare identity" });
    await expect(prepare).toBeEnabled();

    await checkpoint("verified-enrollment-binding");
    await prepare.click();
    await expect(enrollment.locator("#gateway-enrollment-progress")).toContainText("Enrolled");

    await expect(notice).toHaveCount(0);
    await expect(page.getByRole("link", { name: "Go to Gateway enrollment" })).toHaveCount(0);
    await expect(page.locator(intro).getByLabel("Select .zaqlic file")).toBeEnabled();
    await expect(page.locator(intro).getByRole("button", { name: "Upload license" })).toBeDisabled();
    await expect(content.getByRole("button", { name: "Fetch licenses" })).toBeEnabled();
    await expect(content.getByText("No licenses in this snapshot.")).toBeVisible();
  } finally {
    await enrollment.close();
  }
}

async function combinedJourney(page, files, checkpoint) {
  await inventoryNavigation(page);
  await gotoBackOfficeLive(page, "/bo/addons");
  const picker = page.locator(intro);
  const content = page.locator(history);
  const results = page.locator(uploads).getByRole("listitem");
  await expect(content.getByText("No licenses in this snapshot.")).toBeVisible();
  const input = picker.getByLabel("Select .zaqlic file");
  const submit = picker.getByRole("button", { name: "Upload license" });
  await expect(submit).toBeDisabled();
  await expect(input).toBeEnabled();
  await input.setInputFiles(files.initial);
  await picker.getByRole("button", { name: "Remove file" }).click();
  await expect(submit).toBeDisabled();
  await expect(results).toHaveCount(0);

  await upload(page, files.initial);
  await expect(results).toHaveCount(1);
  await expect(results.first()).toContainText("Activated by Gateway");
  await expect(content.getByRole("heading", { name: "Add-ons for the current license" })).toBeVisible();
  await readCurrentAfterRefresh(page, checkpoint);
  await upload(page, files.initial);
  await expect(results.first()).toContainText("Already loaded");
  await readCurrentAfterRefresh(page, checkpoint);
  await upload(page, files.renewal);
  await expect(results.first()).toContainText("Loaded, not active");
  await selectedLicense(page);
  await dashboard(page);

  await checkpoint("disconnect");
  const addons = page.getByTestId("dashboard-addons-section");
  const addonsLink = addons.getByRole("link", { name: "View Add-ons" });
  const connection = page.locator("#addons-gateway-connection");
  await expect(addons.getByText("Gateway connection unavailable", { exact: true })).toBeVisible();
  await addonsLink.click();
  await expect(connection).toContainText("Gateway connection unavailable.");
  await expect(connection.getByRole("button", { name: "Check connection" })).toBeEnabled();
  await expectNoLicensingControls(page);
  await checkpoint("reconnect");
  await expect(content.getByRole("heading", { name: "Add-ons for the current license" })).toBeVisible();
  await expect(content.getByRole("row")).toHaveCount(3);
  await expect(connection).toHaveCount(0);
  await expect(results).toHaveCount(0);
  const inventoryPage = await page.context().newPage();
  try {
    await gotoBackOfficeLive(inventoryPage, `${inventory}/inventory`);
    await expect(inventoryPage.locator("#extension-page-content").getByRole("heading", { name: "Inventory" })).toBeVisible();
    await checkpoint("authorization");
    await expect(inventoryPage.locator("#extension-sidebar a")).toHaveCount(0);
    await expect(inventoryPage.getByText("This extension page is unavailable.")).toBeVisible();
    await expect(page.getByRole("link", { name: "Request Add-ons" })).toBeVisible();
    await expectNoLicensingControls(page);
  } finally {
    await inventoryPage.close();
  }
}

async function fetchJourney(page, checkpoint) {
  const addons = page.getByTestId("dashboard-addons-section");
  await expect(addons.getByText("Running in basic mode")).toBeVisible();
  await expect(addons.locator("#dashboard-extension-health")).toBeVisible();
  await addons.getByRole("link", { name: "View Add-ons" }).click();
  const content = page.locator(history);
  const fetch = content.getByRole("button", { name: "Fetch licenses" });
  const results = page.locator(`${history}-outcomes`).getByRole("listitem");
  await fetch.click();
  await expect(results).toHaveText([/Activated by Gateway/, /Loaded, not active/], { timeout: 15_000 });
  await expect(content.getByRole("heading", { name: "Add-ons for the current license" })).toBeVisible();
  await checkpoint("fetched");
  for (let attempt = 0; attempt < 2; attempt += 1) {
    await readCurrentAfterRefresh(page, checkpoint);
    await expect(fetch).toBeEnabled();
    const previousControl = await fetch.getAttribute("phx-click");
    await fetch.click();
    await expect(fetch).not.toHaveAttribute("phx-click", previousControl, { timeout: 15_000 });
    await expect(results).toHaveText([/Already loaded/, /Already loaded/], { timeout: 15_000 });
    await expect(content.getByRole("heading", { name: "Add-ons for the current license" })).toBeVisible();
    await checkpoint("fetched-again");
  }
  await dashboard(page);
}

async function historyJourney(page, opts, checkpoint) {
  const other = await page.context().newPage();
  try {
    await gotoBackOfficeLive(other, "/bo/addons");
    await expect(other.locator(history).locator("tbody tr")).toHaveCount(20);
    await recoverHistory(page, other, opts.renewal, checkpoint);
  } finally {
    await other.close();
  }
}

async function recoverHistory(page, other, renewal, checkpoint) {
  const addons = page.getByTestId("dashboard-addons-section");
  await expect(addons.getByText("No active add-ons", { exact: true })).toBeVisible();
  await addons.getByRole("link", { name: "View Add-ons" }).click();
  const content = page.locator(history);
  const rows = content.locator("tbody tr");
  const next = content.getByRole("button", { name: "Next page" });
  const detail = content.getByRole("heading", { name: "Add-ons for selected license" });
  await expect(rows).toHaveCount(20);
  await expect(rows.first()).toContainText("0001");
  await expect(rows.last()).toContainText("0020");
  await expect(detail).toHaveCount(0);
  await next.click();
  await expect(rows).toHaveCount(1);
  await expect(rows.first()).toContainText("0021");
  await expect(rows.first()).toContainText("Expired");
  await expect(detail).toHaveCount(0);
  await rows.first().getByRole("button", { name: /View add-ons for license/ }).click();
  await expect(detail).toBeVisible();
  await content.getByRole("button", { name: "First page" }).click();
  await expect(rows).toHaveCount(20);
  await expect(detail).toHaveCount(0);

  await upload(other, renewal);
  await expect(other.locator(uploads).getByRole("listitem")).toContainText("Loaded, not active");
  await checkpoint("renewal-installed");

  await next.click();
  await expect(content.getByText("The selected snapshot expired. Loading current history.")).toBeVisible();
  await expect(rows).toHaveCount(20);
  await expect(rows.first()).toContainText("Upcoming");
  await expect(content.locator("button[aria-pressed=true]")).toHaveCount(0);
  await expect(detail).toHaveCount(0);
  await checkpoint("stale-recovered");
}

async function validationJourney(page, checkpoint) {
  await gotoBackOfficeLive(page, "/bo/system-config");
  const tab = page.getByRole("button", { name: "Validation settings" });
  const settings = page.locator("#system-configuration-extension");
  const count = settings.getByRole("spinbutton", { name: "Count" });
  const secret = settings.getByLabel("Access value");
  const submit = settings.getByRole("button", { name: "Submit" });

  await tab.click();
  await checkpoint("configuration-opened");
  await count.fill("0");
  await secret.fill("synthetic-browser-value");
  await submit.click();
  await checkpoint("configuration-rejected");
  await expect(settings.getByText("This value is invalid.")).toBeVisible();
  await expect(count).toHaveValue("0");
  await expect(secret).toHaveValue("");
  await expect(submit).toBeDisabled();
  await expect(settings.getByText("Changes applied.")).toHaveCount(0);

  await page.locator("#ai-credentials-tab").click();
  await expect(settings.locator("form")).toHaveCount(0);
  await tab.click();
  await checkpoint("configuration-opened");
  await count.fill("1");
  await secret.fill("synthetic-browser-value");
  await submit.click();
  await checkpoint("configuration-saved");
  await expect(settings.getByRole("status")).toContainText("Changes applied.");
  await expect(secret).toHaveValue("");
}

async function main() {
  const input = readline.createInterface({ input: process.stdin });
  const lines = input[Symbol.asyncIterator]();
  const read = async () => JSON.parse((await lines.next()).value);
  const opts = await read();
  const checkpoint = async stage => {
    console.log(JSON.stringify({ checkpoint: stage }));
    return read();
  };
  const browser = await ({ chromium, firefox, webkit }[opts.engine]).launch();
  let page;
  try {
    const context = await browser.newContext({
      baseURL: process.argv[2],
      viewport: { width: 1400, height: 1040 },
      hasTouch: true
    });
    page = await context.newPage();
    await loginToBackOffice(page, { username: opts.username, password: "StrongPass1!" });
    switch (opts.flow) {
      case "unconfigured":
        await unconfiguredJourney(page);
        break;
      case "enrollment":
        await enrollmentJourney(page, checkpoint);
        break;
      case "combined":
        await combinedJourney(page, opts, checkpoint);
        break;
      case "fetch":
        await fetchJourney(page, checkpoint);
        break;
      case "history":
        await historyJourney(page, opts, checkpoint);
        break;
      case "validation":
        await validationJourney(page, checkpoint);
        break;
      default:
        throw new Error(`Unknown extension UI journey: ${opts.flow}`);
    }
    console.log(`${opts.engine}: ${opts.flow} extension UI history journey passed`);
  } catch (error) {
    if (page) {
      const state = await page.evaluate(() => ({
        path: location.pathname,
        activity: [...document.querySelectorAll("#addons-extension-intro, #addons-extension-content")].map(
          host => [host.id, host.getAttribute("aria-busy"), [...host.querySelectorAll("[role=status]")].map(status => status.textContent.trim())]
        )
      })).catch(() => null);
      console.error(JSON.stringify({ state }));
    }
    throw error;
  } finally {
    input.close();
    await browser.close();
  }
}

main().catch(error => {
  console.error(error.stack || error.message);
  process.exitCode = 1;
});
