const { chromium, firefox, webkit, expect } = require("@playwright/test")
const readline = require("node:readline")
const { loginToBackOffice, pickSearchableSelect, waitForLiveViewConnected, waitForLiveViewSettled } = require("./bo")

async function main() {
  const lines = readline.createInterface({ input: process.stdin })[Symbol.asyncIterator]()
  const read = async () => JSON.parse((await lines.next()).value)
  const checkpoint = async stage => { console.log(JSON.stringify({ checkpoint: stage })); return read() }
  const opts = await read()
  const baseURL = process.argv[2]
  const browser = await ({ chromium, firefox, webkit }[opts.engine]).launch()
  try {
    const context = await browser.newContext({ baseURL, viewport: { width: 1280, height: 900 } })
    const page = await context.newPage()
    await loginToBackOffice(page, { username: opts.username, password: "StrongPass1!", returnTo: `${baseURL}/bo/system-config?tab=global` })
    const global = page.locator("#global-incoming-routing")
    await expect(global).toContainText("Unconfigured")
    await expect(global).not.toContainText("Default Zaq Agent")
    await saveGlobalRoute(page, opts.agent_name)
    await page.reload()
    await waitForLiveViewConnected(page)
    await expectGlobalRoute(page, opts.agent_name)

    await page.goto(`${baseURL}/bo/chat`)
    await waitForLiveViewConnected(page)
    await expect(page.locator("#chat-agent-select-trigger")).toContainText("Default (routing)")
    await expect(page.locator("#chat-agent-select")).not.toContainText("Default pipeline")
    await ask(page, "Find routingneedle using inherited routing")
    await checkpoint("inherited-answer")

    await page.goto(`${baseURL}/bo/system-config?tab=global`)
    await waitForLiveViewConnected(page)
    await global.getByRole("button", { name: "Manage rules" }).click()
    await page.locator("#global-incoming-routing-dialog").getByRole("button", { name: "Remove rule 1" }).click()
    await page.locator("#global-incoming-routing-dialog").getByRole("button", { name: "Save rules" }).click()
    await expect(global).toContainText("Unconfigured")
    await page.reload()
    await waitForLiveViewConnected(page)
    await expect(global).toContainText("Unconfigured")
    await checkpoint("global-clear")

    // Explicit None is not the cleared root: it survives activation and a retry.
    await saveGlobalRoute(page, "None")
    await page.reload()
    await waitForLiveViewConnected(page)
    await expectGlobalRoute(page, "None")
    await checkpoint("explicit-global-none")

    await page.goto(`${baseURL}/bo/dashboard`)
    await waitForLiveViewConnected(page)
    await page.locator("#portal-consent [phx-click='show_portal_consent']").click()
    await page.locator("#portal-consent [phx-click='accept_portal_consent']").click()
    await expect(page.locator("#portal-consent")).toContainText("Please try again later.")
    await checkpoint("activation-failed")
    await page.locator("#portal-consent [phx-click='accept_portal_consent']").click()
    await expect(page.locator("#portal-consent [phx-click='close_post_accept_modal']")).toBeVisible()
    await checkpoint("activation-recovered")

    await page.goto(`${baseURL}/bo/system-config?tab=global`)
    await waitForLiveViewConnected(page)
    await expectGlobalRoute(page, "None")

    // A deliberate configured selection still works even when the root is None.
    await page.goto(`${baseURL}/bo/chat`)
    await waitForLiveViewConnected(page)
    await page.getByRole("button", { name: "New", exact: true }).click()
    await waitForLiveViewSettled(page)
    await pickSearchableSelect(page, "#chat-agent-select", opts.agent_name, { searchable: false })
    await ask(page, "Find routingneedle using explicit selection")
    await checkpoint("explicit-answer")

    // Keep the mounted selection stale while deleting the actual stored agent.
    await checkpoint("delete-selected")
    const answersBeforeDeletion = await page.getByTestId("chat-assistant-bubble").count()
    await page.locator("#chat-input").fill("Deleted selection must not start a hidden fallback")
    await page.locator("#chat-form").evaluate(form => form.requestSubmit())
    await expect(page.locator("#chat-messages")).toContainText("Deleted selection must not start a hidden fallback")
    await waitForLiveViewSettled(page)
    await expect(page.locator("#chat-input")).toBeEnabled()
    await expect(page.getByTestId("chat-assistant-bubble")).toHaveCount(answersBeforeDeletion)
    await checkpoint("deleted-selection")

    await page.goto(`${baseURL}/bo/chat`)
    await waitForLiveViewConnected(page)
    await expect(page.locator(`#chat-agent-select [data-select-value='${opts.agent_id}']`)).toHaveCount(0)
    await page.getByRole("button", { name: "New", exact: true }).click()
    await waitForLiveViewSettled(page)
    await expect(page.locator("#chat-agent-select-trigger")).toContainText("Default (routing)")
    const answersBeforeUnassigned = await page.getByTestId("chat-assistant-bubble").count()
    await page.locator("#chat-input").fill("Unassigned route must not invent an agent")
    await page.locator("#chat-form").evaluate(form => form.requestSubmit())
    await expect(page.locator("#chat-messages")).toContainText("Unassigned route must not invent an agent")
    await waitForLiveViewSettled(page)
    await expect(page.locator("#chat-input")).toBeEnabled()
    await expect(page.getByTestId("chat-assistant-bubble")).toHaveCount(answersBeforeUnassigned)
    await expect(page.locator("#chat-messages")).not.toContainText("Configured routing evidence delivered.")
    await checkpoint("no-fallback")

    await page.goto(`${baseURL}/bo/ai-diagnostics`)
    await waitForLiveViewConnected(page)
    await expect(page.locator("button[phx-click='test_llm']")).toHaveCount(0)
    await expect(page.locator("button[phx-click='test_embedding']")).toBeVisible()
    console.log(`${opts.engine}: history journey passed`)
  } finally {
    await browser.close()
  }
}

async function saveGlobalRoute(page, destination) {
  const global = page.locator("#global-incoming-routing")
  const dialog = page.locator("#global-incoming-routing-dialog")
  await global.getByRole("button", { name: "Manage rules" }).click()
  await dialog.getByRole("button", { name: "Add rule" }).click()
  await pickSearchableSelect(page, "#global-incoming-routing-mode", "Always", { searchable: false })
  await pickSearchableSelect(page, "#global-incoming-routing-destination", destination, { searchable: false })
  await dialog.getByRole("button", { name: "Apply to draft" }).click()
  await dialog.getByRole("button", { name: "Save rules" }).click()
  await expect(global).toContainText("1 rule")
}

async function expectGlobalRoute(page, destination) {
  const global = page.locator("#global-incoming-routing")
  const dialog = page.locator("#global-incoming-routing-dialog")
  await expect(global).toContainText("1 rule")
  await global.getByRole("button", { name: "Manage rules" }).click()
  await expect(dialog.locator("ol > li")).toContainText(`Always → ${destination}`)
  await dialog.getByRole("button", { name: "Cancel", exact: true }).click()
}

async function ask(page, question) {
  await page.locator("#chat-input").fill(question)
  await page.locator("#chat-form").evaluate(form => form.requestSubmit())
  await expect(page.locator("#chat-messages")).toContainText("Configured routing evidence delivered.", { timeout: 15000 })
  await expect(page.locator("#chat-input")).toBeEnabled()
}

main().then(() => process.exit(0)).catch(error => { console.error(error.stack || error); process.exit(1) })
