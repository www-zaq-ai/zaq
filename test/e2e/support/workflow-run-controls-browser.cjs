const { chromium, firefox, webkit, expect } = require("@playwright/test")
const readline = require("node:readline")
const { gotoBackOfficeLive, loginToBackOffice, waitForLiveViewConnected } = require("./bo")

async function main() {
  const lines = readline.createInterface({ input: process.stdin })[Symbol.asyncIterator]()
  const read = async () => JSON.parse((await lines.next()).value)
  const checkpoint = async (stage) => {
    console.log(JSON.stringify({ checkpoint: stage }))
    return read()
  }
  const opts = await read()
  const baseURL = process.argv[2]
  const browser = await ({ chromium, firefox, webkit }[opts.engine]).launch()
  const errors = []

  try {
    const operator = await browser.newPage({ baseURL })
    const reviewer = await browser.newPage({ baseURL })
    const updates = await deferLiveViewUpdates(reviewer)

    await Promise.all([operator, reviewer].map((page, index) => {
      page.on("pageerror", (error) => errors.push(error.message))
      return loginToBackOffice(page, {
        username: opts.users[index],
        password: "StrongPass1!",
        returnTo: "/bo/workflows",
      })
    }))

    await reviewRuns(operator, reviewer, updates, opts, checkpoint)
    await pauseAndResume(operator, opts.workflow_ids.pause, checkpoint)
    await retryFailure(operator, opts.workflow_ids.retry, checkpoint)

    expect(errors).toEqual([])
    console.log(`${opts.engine}: saved workflow run controls history journey passed`)
  } finally {
    await browser.close()
  }
}

async function reviewRuns(operator, reviewer, updates, opts, checkpoint) {
  const runURL = await launch(operator, opts.workflow_ids.review)
  await expectStatus(operator, "waiting")
  await operator.reload()
  await waitForLiveViewConnected(operator)
  await expect(operator.getByText(opts.review_prompt)).toBeVisible()
  await checkpoint("review-reloaded")

  await gotoBackOfficeLive(reviewer, runURL)
  await expect(reviewer.getByRole("button", { name: "Reject", exact: true })).toBeVisible()
  const restore = updates.hold()

  try {
    await operator.getByRole("button", { name: "Approve", exact: true }).click()
    await checkpoint("approval-reached-downstream")
    await reviewer.getByRole("button", { name: "Reject", exact: true }).click()
  } finally {
    restore()
  }

  await expect(reviewer.getByText("Failed to reject run.")).toBeVisible()
  await checkpoint("conflicting-rejection")
  await expectStatus(operator, "completed")
  await expectStatus(reviewer, "completed")
  await checkpoint("approval-finished")

  const rejectedURL = await launch(operator, opts.workflow_ids.review)
  expect(rejectedURL).not.toBe(runURL)
  await expectStatus(operator, "waiting")
  await operator.getByRole("button", { name: "Reject", exact: true }).click()
  await expectStatus(operator, "failed")
  await operator.reload()
  await waitForLiveViewConnected(operator)
  await expectStatus(operator, "failed")
  await expect(operator.getByRole("button", { name: "Approve", exact: true })).toHaveCount(0)
  await checkpoint("rejection-finished")
}

async function pauseAndResume(page, workflowId, checkpoint) {
  const runURL = await launch(page, workflowId)
  await expectStatus(page, "running")
  await checkpoint("pause-running")

  await page.getByRole("button", { name: "Pause", exact: true }).click()
  await expectStatus(page, "paused")
  await page.reload()
  await waitForLiveViewConnected(page)
  await expectStatus(page, "paused")
  await checkpoint("pause-reloaded")

  await page.getByRole("button", { name: "Resume", exact: true }).click()
  await expectStatus(page, "running")
  await checkpoint("resume-running")
  await expectStatus(page, "completed")
  await expect(page).toHaveURL(runURL)
  await checkpoint("resume-finished")
}

async function retryFailure(page, workflowId, checkpoint) {
  const failedURL = await launch(page, workflowId)
  await expectStatus(page, "failed")
  await checkpoint("failed-before-retry")
  await page.getByRole("button", { name: "Retry", exact: true }).first().click()
  await expect(page).not.toHaveURL(failedURL)
  await expectStatus(page, "completed")
  await checkpoint("retry-finished")

  await gotoBackOfficeLive(page, failedURL)
  await expectStatus(page, "failed")
}

async function launch(page, workflowId) {
  await gotoBackOfficeLive(page, `/bo/workflows/${workflowId}`)
  await page.getByRole("button", { name: "Run", exact: true }).click()
  await expect(page).toHaveURL(new RegExp(`/bo/workflows/${workflowId}/runs/[^/]+$`))
  await waitForLiveViewConnected(page)
  return page.url()
}

async function expectStatus(page, status) {
  await expect(page.locator("#bo-header").getByText(status, { exact: true })).toBeVisible()
}

async function deferLiveViewUpdates(page) {
  let defer = false
  let incoming = []
  let connected = false

  await page.routeWebSocket(/\/live\/websocket/, (browserSocket) => {
    connected = true
    const serverSocket = browserSocket.connectToServer()
    serverSocket.onMessage((message) => {
      if (defer) {
        incoming.push(() => browserSocket.send(message))
      } else {
        browserSocket.send(message)
      }
    })
  })

  return {
    hold() {
      expect(connected).toBe(true)
      defer = true
      return () => {
        defer = false
        for (const deliver of incoming) deliver()
        incoming = []
      }
    },
  }
}

main().then(() => process.exit(0)).catch((error) => {
  console.error(error.stack || error)
  process.exit(1)
})
