const { defineConfig, devices } = require("@playwright/test");
const path = require("path");

const storybookOnly = !!process.env.STORYBOOK_ONLY;
const storybookBrowser = process.env.STORYBOOK_BROWSER || "chromium";
const storybookDevices = {
  chromium: "Desktop Chrome",
  firefox: "Desktop Firefox",
  webkit: "Desktop Safari",
};
if (!Object.hasOwn(storybookDevices, storybookBrowser)) {
  throw new Error("STORYBOOK_BROWSER must be chromium, firefox, or webkit");
}
const boAdminStorageState = path.join(__dirname, ".auth", "bo-admin.json");

// Retries are deliberately 0. Do NOT bump this to mask flakes — the plan
// `docs/exec-plans/active/2026-04-20-fix-e2e-flakiness.md` explicitly forbids
// hiding real races behind retries.
module.exports = defineConfig({
  globalSetup: require.resolve("./support/global-setup"),
  fullyParallel: false,
  workers: 1,
  retries: 0,
  timeout: 30_000,
  expect: {
    timeout: process.env.CI ? 20_000 : 15_000,
  },
  reporter: [
    ["list"],
    ...(process.env.CI ? [["html", { open: "never", outputFolder: "playwright-report" }]] : []),
    ...(process.env.PLAYWRIGHT_JSON_OUTPUT_NAME ? [["json"]] : []),
  ],
  use: {
    baseURL: "http://localhost:4002",
    trace: "retain-on-failure",
    screenshot: "only-on-failure",
    video: "retain-on-failure",
    headless: !process.env.SLOW,
    launchOptions: {
      slowMo: process.env.SLOW ? (parseInt(process.env.SLOW, 10) >= 100 ? parseInt(process.env.SLOW, 10) : 1000) : 0,
    },
  },
  webServer: [
    ...(!storybookOnly ? [{
      command:
        "sh -c 'cd ../.. && PORT=4002 MIX_ENV=test E2E=1 MIX_BUILD_PATH=_build/test-e2e mix phx.server'",
      url: "http://localhost:4002/bo/login",
      reuseExistingServer: !process.env.CI,
      timeout: 180_000,
      stdout: "pipe",
      stderr: "pipe",
    }] : []),
    ...(storybookOnly ? [{
      command: "sh -c 'cd ../.. && PORT=4000 MIX_ENV=dev mix phx.server'",
      url: "http://localhost:4000/storybook",
      reuseExistingServer: true,
      timeout: 180_000,
      stdout: "pipe",
      stderr: "pipe",
    }] : []),
  ],
  projects: [
    {
      name: "journeys-firefox",
      testDir: "./specs",
      use: { ...devices["Desktop Firefox"], storageState: boAdminStorageState },
    },
    {
      name: "journeys-webkit",
      testDir: "./specs",
      use: { ...devices["Desktop Safari"], storageState: boAdminStorageState },
    },
    {
      name: "journeys-chromium",
      testDir: "./specs",
      use: { ...devices["Desktop Chrome"], storageState: boAdminStorageState },
    },
    {
      name: "storybook",
      testDir: "./storybook-specs",
      use: { ...devices[storybookDevices[storybookBrowser]], baseURL: "http://localhost:4000" },
    },
  ],
});
