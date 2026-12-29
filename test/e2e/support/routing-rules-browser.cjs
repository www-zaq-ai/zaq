const { chromium, expect } = require("@playwright/test")
const readline = require("node:readline")
const { gotoBackOfficeLive, loginToBackOffice, pickSearchableSelect, waitForLiveViewConnected } = require("./bo")

const globalId = "global-incoming-routing"

async function main() {
  const input = readline.createInterface({ input: process.stdin })
  const lines = input[Symbol.asyncIterator]()
  const read = async () => JSON.parse((await lines.next()).value)
  const opts = await read()
  const baseURL = process.argv[2]
  const checkpoint = async stage => {
    console.log(JSON.stringify({ checkpoint: stage }))
    await read()
  }

  const browser = await chromium.launch()
  try {
    const context = await browser.newContext({ baseURL, viewport: { width: 1280, height: 1000 } })
    const page = await context.newPage()
    await loginToBackOffice(page, {
      realLogin: true,
      username: opts.admin,
      returnTo: "/bo/system-config?tab=global",
    })

    await authorGlobalRules(page, opts)
    await checkpoint("global-saved")
    await manageRetrievalRules(page, opts, checkpoint)
    await manageImapRules(page, opts)
    await manageWidgetRules(page, opts)
    await managePersonRules(page, opts)
    await checkpoint("other-scopes-saved")

    await gotoBackOfficeLive(page, "/bo/system-config?tab=global")
    const global = await openRules(page, globalId, 3)
    await global.getByRole("button", { name: "Remove rule 2", exact: true }).click()
    await saveRules(page, globalId, global, 2)
    await checkpoint("released")

    const staffContext = await browser.newContext({ baseURL })
    const staff = await staffContext.newPage()
    await loginToBackOffice(staff, {
      realLogin: true,
      username: opts.staff,
      returnTo: "/bo/system-config?tab=global",
    })
    await expect(staff.locator(`#${globalId}-manage`)).toHaveCount(0)
    console.log("Scoped routing history journey passed")
  } finally {
    input.close()
    await browser.close()
  }
}

async function authorGlobalRules(page, opts) {
  const dialog = await openRules(page, globalId, 0)
  await expect(page.locator(`#${globalId}-preview-form`)).toHaveCount(0)
  await dialog.getByRole("button", { name: "Add rule", exact: true }).click()
  await page.locator(`#${globalId}-conditions-root-group [phx-click="condition_group"]`).click()

  const nested = `#${globalId}-conditions-root-0`
  await pickSearchableSelect(page, `${nested}-match`, "Any condition (OR)", { searchable: false })
  await pickSearchableSelect(page, `${nested}-0-key`, "Direct message")
  await pickSearchableSelect(page, `${nested}-0-value`, "False", { searchable: false })
  await page.locator(`${nested}-group [phx-click="condition_add"]`).click()
  await pickSearchableSelect(page, `${nested}-1-key`, "Explicit bot mention")
  await pickSearchableSelect(page, `#${globalId}-destination`, opts.agent, { searchable: false })
  await applyRule(dialog)

  await addWorkflowRule(page, globalId, dialog, opts.workflow)
  await dialog.getByRole("button", { name: "Duplicate", exact: true }).first().click()
  await dialog.getByRole("button", { name: "Move rule 3 up", exact: true }).click()

  await openPreview(page, globalId, dialog)
  await pickSearchableSelect(page, `#${globalId}-preview-field`, "Direct message")
  await pickSearchableSelect(page, `#${globalId}-preview-is_dm`, "False", { searchable: false })
  await runPreview(page, globalId, dialog, opts.agent)
  await dialog.getByRole("button", { name: "Remove Direct message from preview" }).click()
  await runPreview(page, globalId, dialog, "Silent capture")
  await pickSearchableSelect(page, `#${globalId}-preview-field`, "Has attachments")
  await runPreview(page, globalId, dialog, "Workflow-only (None)")

  await saveRules(page, globalId, dialog, 3)
  await page.reload()
  await waitForLiveViewConnected(page)
  await expect(page.locator(`#${globalId}`)).toContainText("3 rules")
}

async function manageRetrievalRules(page, opts, checkpoint) {
  await gotoBackOfficeLive(page, "/bo/channels/retrieval/mattermost")
  const id = `retrieval-routing-${opts.retrieval_id}`
  const connector = page.locator(`#connector-routing-${opts.mattermost_id}`)
  const dialog = await openRules(page, id, 0)
  await addWorkflowRule(page, id, dialog, opts.workflow)
  await saveRules(page, id, dialog, 1)
  await expect(connector).toContainText("0 rules")

  await openPreview(page, id, dialog)
  await pickSearchableSelect(page, `#${id}-preview-field`, "Direct message")
  await pickSearchableSelect(page, `#${id}-preview-is_dm`, "False", { searchable: false })
  await runPreview(page, id, dialog, opts.agent)
  await expect(page.locator(`#${id}-preview-result`)).toContainText("global · Matched")

  await dialog.getByRole("button", { name: "Remove rule 1", exact: true }).click()
  await checkpoint("concurrent-retrieval-edit")
  await dialog.getByRole("button", { name: "Save rules", exact: true }).click()
  await expect(dialog).toContainText("These rules changed since you opened them.")
  await expect(dialog).toContainText("No rules at this scope.")
  await cancelRules(dialog)

  const refreshed = await openRules(page, id)
  await expect(page.locator(`#${id}`)).toContainText("2 rules")
  await refreshed.getByRole("button", { name: "Remove rule 2", exact: true }).click()
  await refreshed.getByRole("button", { name: "Remove rule 1", exact: true }).click()
  await saveRules(page, id, refreshed, 0)
  await checkpoint("retrieval-cleared")
}

async function manageImapRules(page, opts) {
  await gotoBackOfficeLive(page, "/bo/channels/retrieval/email/imap")
  const inbox = `imap-mailbox-routing-${opts.imap_id}-SU5CT1g`
  const support = `imap-mailbox-routing-${opts.imap_id}-U3VwcG9ydA`
  const dialog = await openRules(page, inbox, 0)
  await addAlwaysRule(page, inbox, dialog)
  await saveRules(page, inbox, dialog, 1)
  await expect(page.locator(`#${support}`)).toContainText("0 rules")
  await expect(page.locator(`#imap-connector-routing-${opts.imap_id}`)).toContainText("0 rules")
}

async function manageWidgetRules(page, opts) {
  await gotoBackOfficeLive(page, "/bo/channels/retrieval/web_widget")
  await page.locator(`#edit-widget-${opts.widget_id}`).click()
  const settings = page.locator("#widget-config-modal")
  await settings.getByRole("textbox", { name: "Configuration name" }).fill("Browser widget after routing")
  const id = `widget-routing-${opts.widget_id}`
  const dialog = await openRules(page, id, 0)
  await addAlwaysRule(page, id, dialog)
  await saveRules(page, id, dialog, 1)
  await page.keyboard.press("Escape")
  await expect(dialog).toHaveCount(0)
  await expect(settings.getByRole("textbox", { name: "Configuration name" })).toHaveValue("Browser widget after routing")
  await page.locator("form#widget-config-form").evaluate(form => form.requestSubmit())
  await expect(page.locator(`#widget-connector-${opts.widget_id}`)).toContainText("Browser widget after routing")
  await expect(page.locator(`#${id}`)).toContainText("1 rule")
}

async function managePersonRules(page, opts) {
  await gotoBackOfficeLive(page, "/bo/people")
  await page.locator(`[phx-click="select_person"][phx-value-id="${opts.person_id}"]`).click()
  const id = `person-routing-${opts.person_id}-connector-${opts.imap_id}-SU5CT1g`
  await expect(page.locator(`#person-routing-${opts.person_id}`)).toContainText("0 rules")
  await expect(page.locator(`#${id}`)).toHaveCount(0)
  await page.emulateMedia({ colorScheme: "dark" })
  await expect(page.locator("html")).toHaveAttribute("data-zaq-theme", "dark")
  await page.locator(`[phx-click="open_modal"][phx-value-action="edit"][phx-value-entity="channel"][phx-value-id="${opts.person_channel_id}"]`).click()
  await expect(page.locator(`#channel-modal-form #${id}`)).toContainText("0 rules")
  const dialog = await openRules(page, id, 0)
  await addAlwaysRule(page, id, dialog)
  await cancelRules(dialog)
  const reopened = await openRules(page, id, 0)
  await expect(reopened).toContainText("No rules at this scope.")
  await addAlwaysRule(page, id, reopened)
  await saveRules(page, id, reopened, 1)
  await page.keyboard.press("Escape")
  await expect(reopened).toHaveCount(0)
  await expect(page.locator("#people-modal-overlay")).toBeVisible()
}

async function openRules(page, id, count) {
  const root = page.locator(`#${id}`)
  if (count != null) await expect(root).toContainText(ruleCount(count))
  await root.getByRole("button", { name: "Manage rules", exact: true }).click()
  const dialog = page.locator(`#${id}-dialog`)
  await expect(dialog).toBeVisible()
  return dialog
}

async function saveRules(page, id, dialog, count) {
  await dialog.getByRole("button", { name: "Save rules", exact: true }).click()
  await expect(dialog).toContainText("Routing rules saved.")
  await expect(page.locator(`#${id}`)).toContainText(ruleCount(count))
}

async function cancelRules(dialog) {
  await dialog.getByRole("button", { name: "Cancel", exact: true }).click()
  await expect(dialog).toHaveCount(0)
}

async function applyRule(dialog) {
  await dialog.getByRole("button", { name: "Apply to draft", exact: true }).click()
  await expect(dialog.getByRole("button", { name: "Add rule", exact: true })).toBeVisible()
}

async function addAlwaysRule(page, id, dialog) {
  await dialog.getByRole("button", { name: "Add rule", exact: true }).click()
  await pickSearchableSelect(page, `#${id}-mode`, "Always", { searchable: false })
  await applyRule(dialog)
}

async function addWorkflowRule(page, id, dialog, workflow) {
  await dialog.getByRole("button", { name: "Add rule", exact: true }).click()
  await pickSearchableSelect(page, `#${id}-mode`, "Existing workflow", { searchable: false })
  await expect(page.locator(`#${id}-workflow [data-select-option="Browser ineligible condition"]`)).toHaveCount(0)
  await pickSearchableSelect(page, `#${id}-workflow`, workflow)
  await applyRule(dialog)
}

async function openPreview(page, id, dialog) {
  await dialog.getByRole("button", { name: "Preview rules", exact: true }).click()
  await expect(page.locator(`#${id}-preview-form`)).toBeVisible()
}

async function runPreview(page, id, dialog, result) {
  await dialog.getByRole("button", { name: "Run preview", exact: true }).click()
  await expect(page.locator(`#${id}-preview-result`)).toContainText(`Result: ${result}`)
}

function ruleCount(count) {
  return count === 1 ? "1 rule" : `${count} rules`
}

main().catch(error => {
  console.error(error)
  process.exit(1)
})
