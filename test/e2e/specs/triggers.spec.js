const { randomUUID } = require("node:crypto")
const { test, expect } = require("@playwright/test")
const {
  gotoBackOfficeLive,
  loginToBackOffice,
  pickSearchableSelect,
  waitForServerRoundTrip,
} = require("../support/bo")

const TRIGGERS_PATH = "/bo/triggers"
const INHERITED_AUDIT = "Inherit from execution mode"

test.beforeEach(async ({ page }) => {
  await loginToBackOffice(page, { returnTo: TRIGGERS_PATH })
})

test("event trigger keeps inherited audit on create and saves explicit audit on edit", async ({ page }) => {
  const eventName = `e2e.event.${randomUUID()}`
  const create = await openCreate(page)

  await expect(create.getByRole("radio", { name: "Event", exact: true })).toBeChecked()
  await expectExecutionSettings(create, "Persisted", INHERITED_AUDIT)

  const eventSelect = create.locator("#trigger-event-name-select")
  await eventSelect.locator("[data-select-trigger]").click()
  await eventSelect.getByPlaceholder("Search events...").fill(eventName)
  await eventSelect.locator("[data-select-create]").click()
  await waitForServerRoundTrip(page)
  await expect(eventSelect.locator("[data-select-trigger]")).toHaveText(eventName)

  await pickSearchableSelect(page, "#trigger_execution_mode", "Ephemeral", { searchable: false })
  await waitForServerRoundTrip(page)
  await saveTrigger(page, create, "Create")

  await gotoBackOfficeLive(page, TRIGGERS_PATH)
  const edit = await openEdit(page, eventName)
  await expectExecutionSettings(edit, "Ephemeral", INHERITED_AUDIT)
  await pickSearchableSelect(page, "#trigger_audit_destination", "None", { searchable: false })
  await waitForServerRoundTrip(page)
  await saveTrigger(page, edit, "Save")

  await gotoBackOfficeLive(page, TRIGGERS_PATH)
  await expectExecutionSettings(await openEdit(page, eventName), "Ephemeral", "None")
})

test("cron trigger keeps explicit audit when switching mode and can restore inheritance", async ({ page }) => {
  const eventName = `e2e.cron.${randomUUID()}`
  const create = await openCreate(page)

  await create.getByRole("radio", { name: "Cron schedule" }).check()
  await waitForServerRoundTrip(page)
  await create.getByPlaceholder("e.g. cron.daily_report").fill(eventName)
  await create.locator("#trigger_cron_preset").selectOption({ label: "Hourly" })
  await waitForServerRoundTrip(page)
  await pickSearchableSelect(page, "#trigger_audit_destination", "Database", { searchable: false })
  await waitForServerRoundTrip(page)
  await saveTrigger(page, create, "Create")

  await gotoBackOfficeLive(page, TRIGGERS_PATH)
  const edit = await openEdit(page, eventName)
  await expect(edit.getByRole("radio", { name: "Cron schedule" })).toBeChecked()
  await expect(edit.locator("#trigger_cron_preset")).toHaveValue("0 * * * *")
  await expectExecutionSettings(edit, "Persisted", "Database")

  await pickSearchableSelect(page, "#trigger_execution_mode", "Ephemeral", { searchable: false })
  await waitForServerRoundTrip(page)
  await saveTrigger(page, edit, "Save")

  await gotoBackOfficeLive(page, TRIGGERS_PATH)
  await expectExecutionSettings(await openEdit(page, eventName), "Ephemeral", "Database")
  await pickSearchableSelect(page, "#trigger_audit_destination", INHERITED_AUDIT, { searchable: false })
  await waitForServerRoundTrip(page)
  await saveTrigger(page, edit, "Save")

  await gotoBackOfficeLive(page, TRIGGERS_PATH)
  const reopened = await openEdit(page, eventName)
  await expect(reopened.locator("#trigger_cron_preset")).toHaveValue("0 * * * *")
  await expectExecutionSettings(reopened, "Ephemeral", INHERITED_AUDIT)
})

async function openCreate(page) {
  await page.getByRole("button", { name: "+ New Trigger", exact: true }).click()
  await waitForServerRoundTrip(page)
  return page.getByRole("dialog", { name: "New Trigger" })
}

async function openEdit(page, eventName) {
  const triggerHeader = page.getByText(eventName, { exact: true }).locator("..")
  await triggerHeader.getByRole("button", { name: "Edit", exact: true }).click()
  await waitForServerRoundTrip(page)
  return page.getByRole("dialog", { name: "Edit Trigger" })
}

async function saveTrigger(page, dialog, button) {
  await dialog.getByRole("button", { name: button, exact: true }).click()
  await waitForServerRoundTrip(page)
  await expect(dialog).toBeHidden()
}

async function expectExecutionSettings(dialog, mode, audit) {
  await expect(dialog.locator("#trigger_execution_mode-trigger")).toHaveText(mode)
  await expect(dialog.locator("#trigger_audit_destination-trigger")).toHaveText(audit)
}
