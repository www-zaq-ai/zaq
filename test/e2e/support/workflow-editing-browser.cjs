const { chromium, firefox, webkit, expect } = require("@playwright/test")
const readline = require("node:readline")
const { once } = require("node:events")
const {
  expectFlashDuringAction,
  gotoBackOfficeLive,
  loginToBackOffice,
  waitForLiveViewConnected,
  waitForLiveViewSettled,
} = require("./bo")

const editor = page => page.locator("#workflow-step-editor")
const stepButton = (page, name) => page.getByRole("button", { name: `Inspect ${name}`, exact: true })
const saveButton = page => editor(page).getByRole("button", { name: "Save step", exact: true })
const field = (page, name) => editor(page).locator(`[name="${name}"]`)
const parts = page => field(page, "inputs[0][value]")
const originalParts = JSON.stringify(["Case: {{label}}"])
const editedParts = JSON.stringify(["Review: {{review_label}}"])

async function main() {
  const input = readline.createInterface({ input: process.stdin })
  const [line] = await once(input, "line")
  input.close()
  const { engine, username, staff_username, password, workflow_id, batch_workflow_id } = JSON.parse(line)
  const baseURL = process.argv[2]
  const workflowPath = `/bo/workflows/${workflow_id}`
  const browser = await ({ chromium, firefox, webkit }[engine]).launch()

  try {
    const context = await browser.newContext({ baseURL, viewport: { width: 1366, height: 900 } })
    const page = await context.newPage()
    await loginToBackOffice(page, { username, password, returnTo: workflowPath })
    console.log(`${engine}: workflow editor opened`)

    // Establish real run history before changing the definition.
    const originalRun = await completeRun(page)
    await expectFinish(page, "Case: ZAQ-528 (local)")
    await gotoBackOfficeLive(page, workflowPath)

    await openStep(page, "format_label", "Enter")
    await expect(parts(page)).toHaveValue(originalParts)
    await parts(page).fill('["invalid",]')
    await saveButton(page).click()
    await waitForLiveViewSettled(page)
    await expect(editor(page).getByRole("alert")).toHaveText("parts must be a valid JSON value.")
    await expect(parts(page)).toHaveAttribute("aria-invalid", "true")
    await expect(parts(page)).toHaveAttribute("aria-describedby", "workflow-step-field-error")
    await expect(parts(page)).toHaveValue('["invalid",]')
    await parts(page).fill(originalParts)
    const op = field(page, "edges[0][condition][op]")
    const conditionField = field(page, "edges[0][condition][field]")
    await op.selectOption("in")
    await conditionField.fill("make_label.result")
    await saveButton(page).click()
    await waitForLiveViewSettled(page)
    await expect(editor(page).getByRole("alert")).toHaveText(
      "make_label → format_label: value must be a list when op is in."
    )
    await expect(field(page, "edges[0][condition][value]")).toHaveAttribute("aria-invalid", "true")
    await editor(page).getByRole("button", { name: "Cancel", exact: true }).press("Enter")
    await expect(editor(page)).toBeHidden()
    await waitForLiveViewSettled(page)

    console.log(`${engine}: baseline run and validation verified`)
    const stale = await context.newPage()
    await gotoBackOfficeLive(stale, workflowPath)
    await openStep(stale, "format_label")
    await parts(stale).fill(JSON.stringify(["Stale draft"]))

    await openStep(page, "format_label")
    await expect(parts(page)).toHaveValue(originalParts)
    await parts(page).fill(editedParts)
    const incomingTarget = field(page, "edges[0][mapping][0][key]")
    await expect(incomingTarget).toHaveValue("label")
    await incomingTarget.fill("review_label")
    await expect(op).toHaveValue("")
    await op.selectOption("not_empty")
    await conditionField.fill("make_label.result")
    await saveStep(page)

    await saveButton(stale).click()
    await waitForLiveViewSettled(stale)
    await expect(editor(stale).getByRole("alert")).toContainText("Another edit changed this workflow")
    await expect(parts(stale)).toHaveValue('["Stale draft"]')
    await gotoBackOfficeLive(stale, workflowPath)
    await openStep(stale, "format_label")
    await expect(parts(stale)).toHaveValue(editedParts)
    await expect(field(stale, "edges[0][mapping][0][key]")).toHaveValue("review_label")
    await expect(field(stale, "edges[0][condition][op]")).toHaveValue("not_empty")
    await stale.close()

    const editedRun = await completeRun(page)
    expect(editedRun).not.toBe(originalRun)
    await expectFinish(page, "Review: ZAQ-528 (local)")
    await gotoBackOfficeLive(page, originalRun)
    await expectFinish(page, "Case: ZAQ-528 (local)")

    const batchPath = `/bo/workflows/${batch_workflow_id}`
    await gotoBackOfficeLive(page, batchPath)
    await editBatch(page)
    console.log(`${engine}: saved step, mapping, condition, batch, and history verified`)
    await checkReadOnlyStaff(browser, baseURL, batchPath, staff_username, password)

    console.log(`${engine}: workflow editing and run history journey passed`)
  } finally {
    await browser.close()
  }
}

async function openStep(page, name, key) {
  const button = stepButton(page, name)
  if (key) {
    await button.press(key)
  } else {
    await button.click()
  }
  await expect(editor(page).getByRole("heading", { name, exact: true })).toBeVisible()
  await waitForLiveViewSettled(page)
}

async function saveStep(page) {
  await expectFlashDuringAction(page, "Workflow step updated.", () => saveButton(page).click())
  await expect(editor(page)).toBeHidden()
  await waitForLiveViewSettled(page)
}

async function completeRun(page) {
  await page.getByRole("button", { name: "Run", exact: true }).click()
  await page.waitForURL(/\/bo\/workflows\/[^/]+\/runs\/[^/]+$/)
  await waitForLiveViewConnected(page)
  await expect(page.locator("#bo-header").getByText("completed", { exact: true })).toBeVisible()
  const runPath = new URL(page.url()).pathname
  // A completed run opened from history has no active step selected.
  await gotoBackOfficeLive(page, runPath)
  return runPath
}

async function expectFinish(page, result) {
  await stepButton(page, "finish").click()
  const output = page.getByRole("button", { name: "Output", exact: true })
  await output.click()
  const outputPanel = page.locator('[id^="step-output-"]:visible')
  await expect(outputPanel).toContainText(result)
}

async function editBatch(page) {
  await openStep(page, "batch", "Space")
  const size = field(page, "inputs[0][value]")
  const separator = field(page, "children[process][0][0][value]")
  await expect(field(page, "inputs[0][key]")).toHaveValue("batch_size")
  await expect(size).toHaveValue("3")
  await expect(separator).toHaveValue('"|"')
  await size.fill("2")
  await separator.fill('"/"')
  await saveStep(page)
  await completeRun(page)
  await stepButton(page, "batch").click()
  await page.getByRole("button", { name: "Full Output", exact: true }).click()
  const output = page.locator('[id^="batch-output-"]:visible')
  await expect(output).toBeVisible()
  await expect(output).toContainText(/count:\s*3/)
  await expect(output).toContainText(/errors:\s*\[\]/)
  const results = output.locator(".jt-entry").filter({
    has: page.getByText("results:", { exact: true }),
  })
  const chunks = results.locator(":scope > .jt-block > .jt-entry > button")
  await expect(chunks).toHaveCount(3)
  const collapsed = results.getByRole("button", { name: "+", exact: true })
  while (await collapsed.count() > 0) {
    const toggle = collapsed.first()
    const target = await toggle.getAttribute("data-toggle")
    await toggle.click()
    await expect(results.locator(`[id="${target}"]`)).toBeVisible()
  }
  for (const result of ['"A/B"', '"C/D"', '"E"']) {
    await expect(results.getByText(result, { exact: true })).toBeVisible()
  }
}

async function checkReadOnlyStaff(browser, baseURL, path, username, password) {
  const staff = await browser.newPage({ baseURL })
  await loginToBackOffice(staff, { username, password, returnTo: path })
  await expect(staff.getByRole("button", { name: "Edit workflow", exact: true })).toHaveCount(0)
  await openStep(staff, "batch")
  await expect(field(staff, "inputs[0][value]")).toBeDisabled()
  await expect(saveButton(staff)).toHaveCount(0)
  await expect(editor(staff).getByRole("button", { name: "Close", exact: true })).toBeVisible()
  await staff.close()
}

main().catch(error => {
  console.error(error)
  process.exitCode = 1
})
