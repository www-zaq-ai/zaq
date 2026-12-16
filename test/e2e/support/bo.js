const { expect } = require("@playwright/test");
const { installFlashObserver } = require("./flash-observer");
const flashObserverPages = new WeakSet();

// Observes actual rendered notifications before the action, retaining evidence
// after auto-dismissal. The collector lives only for this test's page lifetime.
async function expectFlashDuringAction(page, text, action, { timeout = process.env.CI ? 20_000 : 15_000, exact = false } = {}) {
  if (!flashObserverPages.has(page)) {
    await page.addInitScript(installFlashObserver);
    flashObserverPages.add(page);
  }
  await page.evaluate(installFlashObserver);
  await page.evaluate(() => window.__e2eArmFlashes());
  await action();
  await page.waitForFunction(({ text, exact }) => window.__e2eFlashes?.some(message => exact ? message === text : message.includes(text)), { text, exact }, { timeout });
}

async function waitForLiveViewConnected(page, options = {}) {
  const timeout = options.timeout || 15_000;
  const root = page.locator("[data-phx-main]").first();

  await expect(root).toBeVisible({ timeout });

  await page.waitForFunction(
    () => {
      const liveRoot = document.querySelector("[data-phx-main]");

      if (!liveRoot) {
        return false;
      }

      const socket = window.liveSocket;
      const socketConnected =
        socket && typeof socket.isConnected === "function" && socket.isConnected();

      // phx-connected means the LiveView channel has joined — a connected
      // socket alone still drops phx-click events fired before the join.
      return liveRoot.classList.contains("phx-connected") && socketConnected === true;
    },
    undefined,
    { timeout }
  );
}

// Waits until no LiveView component on the page carries a `phx-*-loading` class.
// Use after any phx-change / phx-click / phx-submit that mutates state the next
// assertion depends on. Safer than a fixed sleep and much safer than
// `isVisible()` probes on half-rendered markup.
async function waitForLiveViewSettled(page, options = {}) {
  const timeout = options.timeout || 10_000;
  await page.waitForFunction(
    () => {
      const loading = document.querySelectorAll(
        ".phx-change-loading, .phx-click-loading, .phx-submit-loading, .phx-disconnected"
      );
      return loading.length === 0;
    },
    undefined,
    { timeout }
  );
}

async function gotoBackOfficeLive(page, path, options = {}) {
  // Cancel the outgoing view's recovery reload before starting a full navigation.
  await page.evaluate(() => new Promise(resolve => {
    if (typeof window.liveSocket?.disconnect === "function") {
      window.liveSocket.disconnect(resolve);
    } else {
      resolve();
    }
  }));
  await page.goto(path);

  if (options.ensureConnected !== false) {
    await waitForLiveViewConnected(page, options);
  }
}

// Signs the page in to the BO through the regular login form, as `username` with
// `password`. `returnTo` lands directly on the page under test.
async function loginToBackOffice(page, options = {}) {
  await page.context().clearCookies();
  return loginViaForm(page, options);
}

async function loginViaForm(page, options = {}) {
  const { username, password } = options;
  const maxAttempts = options.maxAttempts || 4;

  await gotoBackOfficeLive(page, "/bo/login", options);

  for (let attempt = 0; attempt < maxAttempts; attempt += 1) {
    // Wait for LiveView to attach BEFORE touching the form — otherwise
    // .fill() fires a phx-change that the channel is not yet listening for,
    // and the subsequent submit becomes a plain POST that races with mount.
    await waitForLiveViewConnected(page, options);

    const userField = page.locator('input[name="username"]');
    const passField = page.locator('input[name="password"]');

    await expect(userField).toBeVisible({ timeout: 5_000 });
    await userField.fill(username);
    await passField.fill(password);
    await page.getByRole("button", { name: "Sign In to Dashboard" }).click();

    try {
      await expect(page).toHaveURL(/\/bo\/(dashboard|change-password)/, {
        timeout: 7_000 + attempt * 2_000,
      });
      await waitForLiveViewConnected(page, options);
      await maybeNavigateAfterLogin(page, options);
      return;
    } catch (_error) {
      // Exponential-ish backoff: 0, 500, 1000, 1500 ms
      await page.waitForTimeout(attempt * 500);
      await gotoBackOfficeLive(page, "/bo/login", options);
    }
  }

  // Final assertion gives a clean failure message if all retries fell through.
  await expect(page).toHaveURL(/\/bo\/(dashboard|change-password)/);
  await waitForLiveViewConnected(page, options);
  await maybeNavigateAfterLogin(page, options);
}

async function maybeNavigateAfterLogin(page, options = {}) {
  const returnTo = options.returnTo;

  if (!returnTo || returnTo === "/bo/dashboard" || /\/bo\/change-password/.test(page.url())) {
    return;
  }

  await gotoBackOfficeLive(page, returnTo, options);
}

// Dismisses any visible flash toast so the NEXT test does not match on a
// leftover success message. Safe to call when no flash is present.
async function dismissFlash(page) {
  const flash = page.locator("#ingest-toast, [id^='flash-']").filter({ hasText: /./ });
  const count = await flash.count();
  if (count === 0) return;

  for (let i = 0; i < count; i += 1) {
    const item = flash.nth(i);
    const close = item.getByRole("button", { name: /close|dismiss/i });
    if (await close.count()) {
      await close.first().click().catch(() => {});
    }
  }

  await expect(flash).toHaveCount(0, { timeout: 5_000 }).catch(() => {});
}

// Small helper for the common "server just processed a phx event" wait.
// Returns a promise that resolves when the page is connected AND idle.
async function waitForServerRoundTrip(page) {
  await waitForLiveViewConnected(page);
  await waitForLiveViewSettled(page);
}

// ZaqWeb.Select uses the same hook with search disabled; existing searchable callers keep filtering.
async function pickSearchableSelect(page, containerSel, optionLabel, { searchable = true } = {}) {
  const trigger = page.locator(`${containerSel} [data-select-trigger]`)
  const panel = page.locator(`${containerSel} [data-select-panel]`)
  const search = page.locator(`${containerSel} [data-select-search]`)
  const option = page.locator(`${containerSel} [data-select-option="${optionLabel}"]`)

  await expect(trigger).toBeVisible()

  // LiveView can patch/remount this hook while dependent fields update.
  // Retry opening several times until the panel is actually visible.
  let opened = false
  for (let attempt = 0; attempt < 5; attempt += 1) {
    await trigger.click({ force: true })
    try {
      await expect(panel).toBeVisible({ timeout: 600 })
      if (searchable) await expect(search).toBeVisible({ timeout: 600 })
      opened = true
      break
    } catch (_error) {
      await page.waitForTimeout(120)
    }
  }

  expect(opened).toBeTruthy()
  if (searchable) await search.fill(optionLabel)
  await expect(option).toBeVisible({ timeout: process.env.CI ? 10_000 : 5_000 })
  await option.click()
}

// Creates an AI credential via the System Config AI Credentials tab.
// Caller must already be on the /bo/system-config page.
// Returns the credential object so callers can reference its name/provider.
async function createAiCredential(page, overrides = {}) {
  const unique = `${Date.now()}-${Math.floor(Math.random() * 10000)}`
  const credential = {
    name: overrides.name || `E2E Credential ${unique}`,
    provider: overrides.provider || "Custom",
    endpoint: overrides.endpoint,
    apiKey: Object.hasOwn(overrides, "apiKey") ? overrides.apiKey : `e2e-key-${unique}`,
    personalCredentialPolicy: overrides.personalCredentialPolicy || "disabled",
    sovereign: overrides.sovereign || false,
    description: overrides.description || "E2E credential",
  }

  await expect(async () => {
    await page.locator('[phx-value-tab="ai_credentials"]').click()
    await expect(page).toHaveURL(/tab=ai_credentials/, { timeout: 2_000 })
    await expect(page.locator('[phx-click="new_ai_credential"]')).toBeVisible({ timeout: 2_000 })
  }).toPass({ timeout: process.env.CI ? 20_000 : 15_000 })

  await expect(async () => {
    await page.locator('[phx-click="new_ai_credential"]').click()
    await expect(page.locator("#ai-credential-form")).toBeVisible({ timeout: 2_000 })
  }).toPass({ timeout: process.env.CI ? 20_000 : 15_000 })

  await page.locator('input[name="ai_credential[name]"]').fill(credential.name)
  await pickSearchableSelect(page, "#ai-credential-provider-select", credential.provider)
  if (credential.endpoint !== undefined) {
    await page.locator('input[name="ai_credential[endpoint]"]').fill(credential.endpoint)
  }
  await page.locator("#ai-credential-api-key-input").fill(credential.apiKey)
  await page
    .locator('[name="ai_credential[personal_credential_policy]"]')
    .selectOption(credential.personalCredentialPolicy)

  if (credential.sovereign) {
    await page.locator('label:has(input[name="ai_credential[sovereign]"][type="checkbox"])').click()
  }

  await page.locator('textarea[name="ai_credential[description]"]').fill(credential.description)
  await page.locator("#ai-credential-modal").getByRole("button", { name: "Save credential" }).click()

  await expect(page.getByText("AI credential saved.")).toBeVisible()
  await expect(page.locator("#ai-credential-form")).not.toBeVisible()
  await waitForLiveViewSettled(page)

  return credential
}

async function selectPersonChannelConnector(page, platform, connectorId) {
  await page.locator('select[name="channel[platform]"]').selectOption(platform);
  const connector = page.locator('select[name="channel[channel_config_id]"]');
  await expect(connector.locator(`option[value="${connectorId}"]`)).toHaveCount(1);
  await connector.selectOption(String(connectorId));
  await expect(connector).toHaveValue(String(connectorId));
  await waitForLiveViewSettled(page);
}

async function openPromptTemplate(page, slug) {
  await gotoBackOfficeLive(page, "/bo/prompt-templates");
  await page.locator(`#prompt-tab-${slug}`).click();
  await waitForLiveViewSettled(page);
  return page.locator('textarea[name="prompt_template[body]"]');
}

module.exports = {
  expectFlashDuringAction,
  openPromptTemplate,
  gotoBackOfficeLive,
  loginToBackOffice,
  waitForLiveViewConnected,
  waitForLiveViewSettled,
  waitForServerRoundTrip,
  dismissFlash,
  selectPersonChannelConnector,
  pickSearchableSelect,
  createAiCredential,
};
