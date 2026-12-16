const { test, expect, request: apiRequest } = require("@playwright/test")
const { expectFlashDuringAction } = require("../support/bo")
const {
  gotoBackOfficeLive,
  loginToBackOffice,
  resetE2EState,
  waitForLiveViewSettled,
  pickSearchableSelect,
  createAiCredential,
  createE2EAiCredential,
} = require("../support/bo")

// At least one of the two locators becomes visible. Use in place of
// `(await a.isVisible()) || (await b.isVisible())`, which is a point-in-time
// check and returns false if neither has had time to render yet.
async function expectEitherVisible(a, b, options = {}) {
  const timeout = options.timeout || 10_000
  await Promise.race([
    a.first().waitFor({ state: "visible", timeout }),
    b.first().waitFor({ state: "visible", timeout }),
  ])
}

async function switchSystemConfigTab(page, tabSelector, urlPattern, targetLocator) {
  await expect(async () => {
    await page.locator(tabSelector).click()
    await expect(page).toHaveURL(urlPattern, { timeout: 2_000 })
    await expect(targetLocator).toBeVisible({ timeout: 2_000 })
  }).toPass({ timeout: process.env.CI ? 20_000 : 15_000 })
}

async function openRetrievalSettings(page) {
  await gotoBackOfficeLive(page, `${CONFIG_PATH}?tab=rag`)
  const advanced = page.locator("#rag-retrieval-advanced")
  if (!(await advanced.evaluate(element => element.open))) {
    await advanced.locator("summary").click()
  }
}

const CONFIG_PATH = "/bo/system-config"
const E2E_ENDPOINT = "http://localhost:11434/v1"

// Selectors using phx-click/phx-value attributes — never rely on text position
const SEL = {
  tabTelemetry: '[phx-value-tab="telemetry"]',
  tabEmbedding: '[phx-value-tab="rag"]',
  tabImageToText: '[phx-value-tab="rag"]',
  tabAICredentials: '[phx-value-tab="ai_credentials"]',
  tabAuthCredentials: '[phx-value-tab="auth_credentials"]',
  tabGlobal: '[phx-value-tab="global"]',
  tabPeopleAccess: '[phx-value-tab="people_access"]',

  embeddingForm: "#embedding-config-form",
  imageToTextForm: "#image-to-text-config-form",
  telemetryForm: "#telemetry-config-form",
  aiCredentialForm: "#ai-credential-form",

  unlockTrigger: '[phx-click="unlock_embedding"]',
  cancelUnlock: 'button[phx-click="cancel_unlock_embedding"]:not([aria-label])',
  confirmUnlock: '[phx-click="confirm_unlock_embedding"]',
  cancelSave: 'button[phx-click="cancel_save_embedding"]',
  confirmSave: '[phx-click="confirm_save_embedding"]',

}

// Read the numeric value of an input and return an integer guaranteed != current
async function differentDimension(page) {
  const raw = await page.locator('input[name="embedding_config[dimension]"]').inputValue()
  const current = parseInt(raw, 10) || 3584
  // Use an alternating pair so re-runs always differ from the DB
  return current === 512 ? 768 : 512
}

test.describe("System Config", () => {
  let seededCredential

  test.beforeAll(async () => {
    const req = await apiRequest.newContext()
    await resetE2EState(req)
    await req.dispose()
    seededCredential = undefined
  })

  test.beforeEach(async ({ page }) => {
    await loginToBackOffice(page, { returnTo: CONFIG_PATH })

    if (!seededCredential) {
      seededCredential = await createE2EAiCredential(page, {
        name: `E2E System Config ${Date.now()}`,
        provider: "Custom",
        endpoint: E2E_ENDPOINT,
        api_key: `e2e-key-${Date.now()}`,
        description: "System Config prerequisite",
      })

      await gotoBackOfficeLive(page, CONFIG_PATH)
    }
  })

  // ── Tab navigation ─────────────────────────────────────────────────────

  test.describe("tab navigation", { tag: "@ui-parity" }, () => {
    test("default tab is AI Credentials", async ({ page }) => {
      await expect(page.getByRole("heading", { name: "AI Credentials" })).toBeVisible()
      await expect(page.locator('#llm-config-form')).toHaveCount(0)
      await expect(page.locator(SEL.embeddingForm)).not.toBeVisible()
      await expect(page.locator(SEL.imageToTextForm)).not.toBeVisible()
    })

    test("global LLM controls are no longer exposed", async ({ page }) => {
      await expect(page.locator('[phx-value-tab="llm"]')).toHaveCount(0)
      await expect(page.locator('#llm-config-form')).toHaveCount(0)
    })

    test("switching to Embedding shows only embedding form and updates URL", async ({ page }) => {
      await switchSystemConfigTab(
        page,
        SEL.tabEmbedding,
        /tab=rag/,
        page.locator(SEL.embeddingForm)
      )
    })

    test("switching to Image to Text shows only that form and updates URL", async ({ page }) => {
      await switchSystemConfigTab(
        page,
        SEL.tabImageToText,
        /tab=rag/,
        page.locator(SEL.imageToTextForm)
      )
    })

    test("switching to Auth Credentials shows auth credentials panel and updates URL", async ({
      page,
    }) => {
      await switchSystemConfigTab(
        page,
        SEL.tabAuthCredentials,
        /tab=auth_credentials/,
        page.getByRole("heading", { name: "Auth Credentials" })
      )
    })

    test("switching to AI Credentials shows credentials panel and updates URL", async ({ page }) => {
      await switchSystemConfigTab(
        page,
        SEL.tabAICredentials,
        /tab=ai_credentials/,
        page.getByRole("heading", { name: "AI Credentials" })
      )
    })

    test("direct URL ?tab=llm redirects to RAG", async ({ page }) => {
      await gotoBackOfficeLive(page, `${CONFIG_PATH}?tab=llm`)
      await expect(page).toHaveURL(/tab=rag/)
      await expect(page.locator('#rag-config')).toBeVisible()
      await expect(page.locator('#llm-config-form')).toHaveCount(0)
    })

    test("direct URL ?tab=embedding loads Embedding tab", async ({ page }) => {
      await gotoBackOfficeLive(page, `${CONFIG_PATH}?tab=embedding`)
      await expect(page.locator(SEL.embeddingForm)).toBeVisible()
    })

    test("direct URL ?tab=image_to_text loads Image to Text tab", async ({ page }) => {
      await gotoBackOfficeLive(page, `${CONFIG_PATH}?tab=image_to_text`)
      await expect(page.locator(SEL.imageToTextForm)).toBeVisible()
    })

    test("direct URL ?tab=ai_credentials loads AI Credentials tab", async ({ page }) => {
      await gotoBackOfficeLive(page, `${CONFIG_PATH}?tab=ai_credentials`)
      await expect(page.getByRole("heading", { name: "AI Credentials" })).toBeVisible()
    })

    test("unknown ?tab value falls back to AI Credentials", async ({ page }) => {
      await gotoBackOfficeLive(page, `${CONFIG_PATH}?tab=nonexistent`)
      await expect(page.getByRole("heading", { name: "AI Credentials" })).toBeVisible()
    })
  })

  test("custom Authorization schemes and provider selection persist across reloads", async ({ page }) => {
    const path = `${CONFIG_PATH}?tab=outbound_http`
    const scheme = "GatewayEnrollment"
    const providerName = `E2E enrollment provider ${Date.now()}`
    await gotoBackOfficeLive(page, path)

    const schemes = page.getByRole("textbox", { name: "Permitted custom Authorization schemes" })
    const savePolicy = page.getByRole("button", { name: "Save policy" })
    const originalSchemes = await schemes.inputValue()
    const provider = page.getByRole("row").filter({ hasText: providerName })

    try {
      await schemes.fill(`${scheme}\n${scheme.toLowerCase()}`)
      await savePolicy.click()
      await expect(page.getByText("must contain up to 32 unique custom HTTP scheme names")).toBeVisible()

      await schemes.fill(scheme)
      await expectFlashDuringAction(page, "Outbound HTTP policy saved.", () => savePolicy.click())
      await gotoBackOfficeLive(page, path)
      await expect(schemes).toHaveValue(scheme)

      await page.getByRole("button", { name: "New provider" }).click()
      const dialog = page.getByRole("dialog", { name: "New HTTP Provider" })
      await dialog.getByRole("textbox", { name: "Name", exact: true }).fill(providerName)
      await dialog.locator('select[name="http_credential_provider[auth_kind]"]').selectOption("custom")
      await dialog.getByRole("textbox", { name: "Custom Authorization scheme" }).fill(scheme)
      await dialog.getByRole("textbox", { name: "Host patterns" }).fill("portal.example.com")
      await expectFlashDuringAction(page, "HTTP credential provider saved.", () =>
        dialog.getByRole("button", { name: "Save provider" }).click()
      )
      await gotoBackOfficeLive(page, path)
      await expect(provider).toContainText(`custom · authorization · ${scheme}`)

      await schemes.fill("")
      await expectFlashDuringAction(page, "Outbound HTTP policy saved.", () => savePolicy.click())
      await gotoBackOfficeLive(page, path)
      await expect(schemes).toHaveValue("")
      await expect(provider).toContainText(`custom · authorization · ${scheme}`)
    } finally {
      await gotoBackOfficeLive(page, path)
      if (await provider.count()) {
        await expectFlashDuringAction(page, "HTTP credential provider deleted.", () =>
          provider.getByRole("button", { name: "Delete" }).click()
        )
      }
      if ((await schemes.inputValue()) !== originalSchemes) {
        await schemes.fill(originalSchemes)
        await expectFlashDuringAction(page, "Outbound HTTP policy saved.", () => savePolicy.click())
      }
    }
  })

  test.describe("RAG configuration", () => {
    test("specialized models filter by purpose, persist independently, reset and clear", async ({ page }) => {
      const credential = await createE2EAiCredential(page, {
        name: `RAG catalog ${Date.now()}`,
        provider: "openrouter",
        endpoint: "http://127.0.0.1:4002/e2e/llm",
        auth_kind: "none",
      })
      await gotoBackOfficeLive(page, `${CONFIG_PATH}?tab=rag`)

      const selections = [
        { kind: "reranking", title: "Re-ranking", model: "cohere/rerank-v3.5", label: "Cohere: Rerank v3.5", excluded: "liquid/d1.2" },
      ]
      for (const selection of selections) {
        const prefix = `#rag-${selection.kind}`
        await expect(page.locator(`${prefix}-section`)).toContainText("Not active in the RAG pipeline.")
        await page.locator(`${prefix}-section`).scrollIntoViewIfNeeded()
        await pickSearchableSelect(page, `${prefix}-credential-select`, credential.name)
        await waitForLiveViewSettled(page)
        await expect(page.locator(`${prefix}-model-select li[data-select-value="${selection.model}"]`)).toHaveCount(1)
        await expect(page.locator(`${prefix}-model-select li[data-select-value="${selection.excluded}"]`)).toHaveCount(0)
        await expect(page.locator(`${prefix}-model-select li[data-select-value="openai/gpt-4o"]`)).toHaveCount(0)
        await pickSearchableSelect(page, `${prefix}-model-select`, selection.label)
        await page.locator(`${prefix}-form`).getByRole("button", { name: `Save ${selection.title} Settings` }).click()
        await expect(page.getByText("RAG model settings saved. Not active in the pipeline.")).toBeVisible()
      }

      await gotoBackOfficeLive(page, `${CONFIG_PATH}?tab=rag`)
      await expect(page.locator("#rag-decision-section")).toHaveCount(0)
      for (const selection of selections) {
        await expect(page.locator(`#rag-${selection.kind}-credential-select input[data-select-value]`)).toHaveValue(String(credential.id))
        await expect(page.locator(`#rag-${selection.kind}-model-select input[data-select-value]`)).toHaveValue(selection.model)
      }

      // A forged selection must be rejected by the server, not merely hidden by the dropdown.
      await page.locator('#rag-reranking-model-select input[data-select-value]').evaluate(input => {
        input.value = "liquid/d1.2"
      })
      await page.locator("#rag-reranking-form").getByRole("button", { name: "Save Re-ranking Settings" }).click()
      await expect(page.locator("#rag-reranking-section .zaq-field-error")).toContainText("is not a compatible model")
      await gotoBackOfficeLive(page, `${CONFIG_PATH}?tab=rag`)
      await expect(page.locator("#rag-reranking-model-select input[data-select-value]")).toHaveValue("cohere/rerank-v3.5")

      await page.locator("#rag-reranking-section").scrollIntoViewIfNeeded()
      await pickSearchableSelect(page, "#rag-reranking-credential-select", seededCredential.name)
      await expect(page.locator('#rag-reranking-form input[type="text"][name="rag_model_config[model]"]')).toHaveValue("")
      await expect(page.locator("#rag-reranking-section")).not.toContainText("No compatible models.")
      await expect(page.locator("#rag-reranking-model-select")).toHaveCount(0)
      await pickSearchableSelect(page, "#rag-reranking-credential-select", "Not configured")
      await page.locator("#rag-reranking-form").getByRole("button", { name: "Save Re-ranking Settings" }).click()
      await expect(page.getByText("RAG model settings saved. Not active in the pipeline.")).toBeVisible()
      await gotoBackOfficeLive(page, `${CONFIG_PATH}?tab=rag`)
      await expect(page.locator("#rag-reranking-model-select input[data-select-value]")).toHaveValue("")
      await expect(page.locator("#rag-reranking-credential-select input[data-select-value]")).toHaveValue("")
      await expect(page.locator("#rag-decision-section")).toHaveCount(0)
    })

    test("advanced retrieval saves complementary weights without unlocking embeddings", async ({ page }) => {
      await gotoBackOfficeLive(page, `${CONFIG_PATH}?tab=rag`)
      const advanced = page.locator("#retrieval-section #rag-retrieval-advanced")
      await expect(advanced).not.toHaveAttribute("open", "")
      await advanced.locator("summary").focus()
      await page.keyboard.press("Enter")
      await expect(page.locator("#retrieval-config-form")).toBeVisible()
      const dimension = page.locator('input[name="embedding_config[dimension]"]')
      const savedDimension = await dimension.inputValue()
      await expect(dimension).toBeDisabled()
      await page.locator('input[name="retrieval_config[max_cosine_distance]"]').fill("0.6")
      await page.locator('input[name="retrieval_config[fusion_bm25_weight]"]').fill("0.35")
      await expect(page.locator('input[name="retrieval_config[fusion_vector_weight]"]')).toHaveValue("0.65")
      await page.getByRole("button", { name: "Save Retrieval Settings" }).click()
      await expect(page.getByText("Retrieval settings saved.")).toBeVisible()
      await expect(page.locator("#embedding-save-confirm-modal")).toHaveCount(0)
      await expect(dimension).toBeDisabled()
      await expect(dimension).toHaveValue(savedDimension)
      await openRetrievalSettings(page)
      await expect(page.locator('input[name="retrieval_config[max_cosine_distance]"]')).toHaveValue("0.6")
      await expect(page.locator('input[name="retrieval_config[fusion_bm25_weight]"]')).toHaveValue("0.35")
      await expect(page.locator('input[name="retrieval_config[fusion_vector_weight]"]')).toHaveValue("0.65")
      await expect(dimension).toHaveValue(savedDimension)
      await expect(dimension).toBeDisabled()
    })

    for (const theme of ["light", "dark"]) {
      test(`${theme} theme keeps RAG controls readable at desktop and mobile widths`, { tag: "@ui-parity" }, async ({ page }, testInfo) => {
        await gotoBackOfficeLive(page, `${CONFIG_PATH}?tab=rag`)
        await page.getByRole("button", { name: `Use ${theme} theme`, exact: true }).click()
        await expect(page.locator("html")).toHaveAttribute("data-theme", theme)
        for (const width of [1280, 390]) {
          await page.setViewportSize({ width, height: 900 })
          if (width === 390) {
            if (!(await page.locator("#bo-sidebar").evaluate(element => element.classList.contains("collapsed")))) {
              await page.locator("#sidebar-toggle").click()
            }
            await expect(page.locator("#bo-main")).toHaveCSS("margin-left", "60px")
          }
          for (const section of ["embedding", "image-to-text", "rag-reranking"]) {
            await expect(page.locator(`#${section}-section h2`)).toBeVisible()
          }
          const layout = await page.locator("#rag-config").evaluate(root => {
            const embedding = root.querySelector("#embedding-section")
            const input = root.querySelector('input[name="embedding_config[chunk_min_tokens]"]')
            const style = getComputedStyle(input)
            return {
              overflow: document.documentElement.scrollWidth > innerWidth,
              width: embedding.getBoundingClientRect().width,
              text: style.color,
              background: style.backgroundColor,
              cards: ["reranking"].map(kind => {
                const rect = root.querySelector(`#rag-${kind}-section`).getBoundingClientRect()
                return { x: rect.x, y: rect.y, right: rect.right }
              }),
              offscreen: [...root.querySelectorAll("input,button")].filter(element => element.getBoundingClientRect().right > innerWidth + 1).length,
            }
          })
          expect(layout.overflow).toBe(false)
          expect(layout.offscreen).toBe(0)
          expect(layout.width).toBeGreaterThan(240)
          expect(layout.text).not.toBe(layout.background)
          expect(layout.text).toBe(theme === "dark" ? "rgb(243, 245, 247)" : "rgb(12, 19, 36)")
          expect(layout.cards).toHaveLength(1)
          expect(layout.cards[0].right).toBeLessThanOrEqual(width)
          await page.locator("#rag-config").screenshot({ path: testInfo.outputPath(`rag-${theme}-${width}.png`) })
          await gotoBackOfficeLive(page, `${CONFIG_PATH}?tab=global`)
          await expect(page.locator("#decision-model-section")).toBeVisible()
          const globalLayout = await page.locator("#global-model-row").evaluate(row => ({
            overflow: document.documentElement.scrollWidth > innerWidth,
            cards: ["small", "decision"].map(kind => {
              const rect = row.querySelector(`#${kind}-model-section`).getBoundingClientRect()
              return { left: rect.left, top: rect.top, bottom: rect.bottom, right: rect.right, width: rect.width }
            }),
            stackedSelectors: row.querySelectorAll(".zaq-ai-model-selector--stacked").length,
            offscreen: [...row.querySelectorAll("input,button")].filter(element => element.getBoundingClientRect().right > innerWidth + 1).length,
          }))
          expect(globalLayout.overflow).toBe(false)
          expect(globalLayout.offscreen).toBe(0)
          expect(globalLayout.stackedSelectors).toBe(2)
          const [small, decision] = globalLayout.cards
          for (const card of globalLayout.cards) expect(card.right).toBeLessThanOrEqual(width)
          expect(Math.abs(small.width - decision.width)).toBeLessThanOrEqual(1)
          if (width === 390) {
            expect(decision.left).toBe(small.left)
            expect(decision.top).toBeGreaterThan(small.bottom)
          } else {
            expect(Math.abs(decision.top - small.top)).toBeLessThanOrEqual(1)
            expect(decision.left).toBeGreaterThan(small.right)
          }
          await page.locator("#global-model-row").screenshot({ path: testInfo.outputPath(`global-models-${theme}-${width}.png`) })
          await gotoBackOfficeLive(page, `${CONFIG_PATH}?tab=rag`)
        }
      })
    }
  })

  // ── People access ──────────────────────────────────────────────────────

  test("Global decision models filter, persist, reject forged models, reset and clear independently", async ({ page }) => {
    const credential = await createE2EAiCredential(page, {
      name: `Decision catalog ${Date.now()}`,
      provider: "openrouter",
      endpoint: "http://127.0.0.1:4002/e2e/llm",
      auth_kind: "none",
    })
    await gotoBackOfficeLive(page, `${CONFIG_PATH}?tab=global`)
    const section = page.locator("#decision-model-section")
    await expect(section).toContainText("Used by workflows and enabled agent tools")
    await pickSearchableSelect(page, "#decision-credential-select", credential.name)
    await expect(page.locator('#decision-model-select li[data-select-value="liquid/d1.2"]')).toHaveCount(1)
    await expect(page.locator('#decision-model-select li[data-select-value="cohere/rerank-v3.5"]')).toHaveCount(0)
    await expect(page.locator('#decision-model-select li[data-select-value="openai/gpt-4o"]')).toHaveCount(0)
    await pickSearchableSelect(page, "#decision-model-select", "LiquidAI: d1.2")
    await section.getByRole("button", { name: "Save Decision Model Settings" }).click()
    await expect(page.getByText("Decision model settings saved.")).toBeVisible()
    await gotoBackOfficeLive(page, `${CONFIG_PATH}?tab=global`)
    await expect(page.locator("#decision-credential-select input[data-select-value]")).toHaveValue(String(credential.id))
    await expect(page.locator("#decision-model-select input[data-select-value]")).toHaveValue("liquid/d1.2")
    await page.locator("#decision-model-select input[data-select-value]").evaluate(input => { input.value = "cohere/rerank-v3.5" })
    await section.getByRole("button", { name: "Save Decision Model Settings" }).click()
    await expect(section.locator(".zaq-field-error")).toContainText("is not a compatible model")
    await gotoBackOfficeLive(page, `${CONFIG_PATH}?tab=global`)
    await expect(page.locator("#decision-model-select input[data-select-value]")).toHaveValue("liquid/d1.2")

    const smallModel = await page.locator('#small-model-section input[name="operation_model_config[model]"]').inputValue()
    await pickSearchableSelect(page, "#decision-credential-select", seededCredential.name)
    await expect(page.locator('input[name="decision_model_config[model]"]')).toHaveValue("")
    await expect(page.locator("#decision-model-select")).toHaveCount(0)
    await pickSearchableSelect(page, "#decision-credential-select", "Not configured")
    await section.getByRole("button", { name: "Save Decision Model Settings" }).click()
    await expect(page.getByText("Decision model settings saved.")).toBeVisible()
    await gotoBackOfficeLive(page, `${CONFIG_PATH}?tab=global`)
    await expect(page.locator("#decision-model-select input[data-select-value]")).toHaveValue("")
    await expect(page.locator("#decision-credential-select input[data-select-value]")).toHaveValue("")
    await expect(page.locator('#small-model-section input[name="operation_model_config[model]"]')).toHaveValue(smallModel)
    await gotoBackOfficeLive(page, `${CONFIG_PATH}?tab=rag`)
    await expect(page.locator("#rag-decision-section,#decision-model-section")).toHaveCount(0)
    await expect(page.locator("#rag-reranking-section")).toBeVisible()
  })

  test("People access cold defaults, atomic save, reload, validation and keyboard layout", async ({ page }, testInfo) => {
    await switchSystemConfigTab(page, SEL.tabPeopleAccess, /tab=people_access/, page.locator("#people-access-config-form"))
    const defaults = {
      otp_validity_seconds: "300",
      otp_max_attempts: "5",
      unknown_email_attempt_limit: "10",
      unknown_email_window_seconds: "600",
      otp_send_person_limit: "5",
      otp_send_ip_limit: "20",
      otp_send_window_seconds: "900",
      session_lifetime_seconds: "604800",
    }
    const input = (field) => page.locator(`#people_access_config_${field}`)
    await expect(input("unknown_email_cooldown_seconds")).toHaveCount(0)
    for (const [field, value] of Object.entries(defaults)) {
      await expect(input(field)).toHaveValue(value)
      await expect(input(field)).toHaveAttribute("step", "1")
    }
    await expect(page.locator("#session-lifetime-hint")).toHaveText("Default: 7 days.")
    await page.locator("#people-access-panel").screenshot({ path: testInfo.outputPath("people-access-desktop.png") })

    await input("otp_validity_seconds").focus()
    await page.keyboard.press("Tab")
    await expect(input("otp_max_attempts")).toBeFocused()

    const updated = {
      otp_validity_seconds: "420", otp_max_attempts: "7",
      unknown_email_attempt_limit: "12", unknown_email_window_seconds: "720",
      otp_send_person_limit: "8",
      otp_send_ip_limit: "25", otp_send_window_seconds: "1800",
      session_lifetime_seconds: "864000",
    }
    for (const [field, value] of Object.entries(updated)) await input(field).fill(value)
    await waitForLiveViewSettled(page)
    await expectFlashDuringAction(page, "People access settings saved", () => page.locator("#people-access-save").click(), { exact: true })
    await gotoBackOfficeLive(page, `${CONFIG_PATH}?tab=people_access`)
    for (const [field, value] of Object.entries(updated)) await expect(input(field)).toHaveValue(value)

    await input("otp_max_attempts").fill("0")
    await input("otp_send_ip_limit").fill("99")
    await waitForLiveViewSettled(page)
    await expect(page.locator("#people-access-config-form .zaq-field-error")).toContainText("must be greater than 0")
    // Bypass native min validation to exercise authoritative server validation.
    await page.locator("#people-access-config-form").evaluate((form) => { form.noValidate = true })
    await page.locator("#people-access-save").click()
    await waitForLiveViewSettled(page)
    await expect(input("otp_send_ip_limit")).toHaveValue("99")
    await gotoBackOfficeLive(page, `${CONFIG_PATH}?tab=people_access`)
    for (const [field, value] of Object.entries(updated)) await expect(input(field)).toHaveValue(value)

    await page.locator(SEL.tabGlobal).click()
    await expect(page).toHaveURL(/tab=global/)
    await page.goBack()
    await expect(page.locator("#people-access-config-form")).toBeVisible()
    await expect(input("session_lifetime_seconds")).toHaveValue("864000")

    await page.setViewportSize({ width: 390, height: 844 })
    await page.locator("#sidebar-toggle").click()
    await expect(page.locator("#bo-sidebar")).toHaveClass(/collapsed/)
    await page.locator("#people-access-panel").scrollIntoViewIfNeeded()
    await expect(input("session_lifetime_seconds")).toBeVisible()
    const panel = await page.locator("#people-access-panel").boundingBox()
    expect(panel.width).toBeGreaterThan(200)
    expect(panel.x + panel.width).toBeLessThanOrEqual(390)
    await page.locator("#people-access-panel").screenshot({ path: testInfo.outputPath("people-access-mobile.png") })
  })

  test.describe("Retrieval settings", () => {
    test.beforeEach(async ({ page }) => {
      await openRetrievalSettings(page)
    })

    test("renders all required form fields", async ({ page }) => {
      const cosineDistance = page.locator('input[name="retrieval_config[max_cosine_distance]"]')
      await expect(cosineDistance).toBeVisible()
      await expect(cosineDistance).toHaveAttribute("min", "0")
      await expect(cosineDistance).toHaveAttribute("max", "2")
    })

    test("successful retrieval save shows flash message", async ({ page }) => {
      await expectFlashDuringAction(page, "Retrieval settings saved.", () => page.getByRole("button", { name: "Save Retrieval Settings" }).click())
    })

    test("flash auto-dismisses without user interaction", { tag: "@ui-parity" }, async ({ page }) => {
      await page.clock.install()
      await page.clock.pauseAt(new Date(Date.now() + 1_000))
      await page.getByRole("button", { name: "Save Retrieval Settings" }).click()
      await expect(page.getByText("Retrieval settings saved.")).toBeVisible()
      // Run the real auto-dismiss timer without relying on CI wall-clock scheduling.
      // Must disappear on its own — do not click dismiss.
      await page.clock.runFor(5_000)
      await expect(page.getByText("Retrieval settings saved.")).not.toBeVisible({ timeout: 10_000 })
    })

    for (const boundary of ["0", "2"]) {
      test(`cosine distance boundary ${boundary} saves and persists`, async ({ page }) => {
        const field = page.locator('input[name="retrieval_config[max_cosine_distance]"]')
        await field.fill(boundary)
        await field.press("Tab")
        await waitForLiveViewSettled(page)
        await expectFlashDuringAction(page, "Retrieval settings saved.", () => page.getByRole("button", { name: "Save Retrieval Settings" }).click())
        await openRetrievalSettings(page)
        await expect(page.locator('input[name="retrieval_config[max_cosine_distance]"]')).toHaveJSProperty("valueAsNumber", Number(boundary))
      })
    }

    for (const invalid of ["-0.01", "2.01"]) {
      test(`cosine distance ${invalid} is rejected without changing persisted settings`, async ({ page }) => {
        const field = page.locator('input[name="retrieval_config[max_cosine_distance]"]')
        const persisted = await field.evaluate(input => input.valueAsNumber)
        await field.fill(invalid)
        await field.press("Tab")
        await waitForLiveViewSettled(page)
        await page.getByRole("button", { name: "Save Retrieval Settings" }).click()
        await expect(page.getByText("Retrieval settings saved.")).not.toBeVisible()
        await openRetrievalSettings(page)
        await expect(page.locator('input[name="retrieval_config[max_cosine_distance]"]')).toHaveJSProperty("valueAsNumber", persisted)
      })
    }

  })

  // ── Embedding tab ──────────────────────────────────────────────────────

  test.describe("Embedding tab", () => {
    test.beforeEach(async ({ page }) => {
      await page.locator(SEL.tabEmbedding).click()
      await expect(page.locator(SEL.embeddingForm)).toBeVisible()
      await waitForLiveViewSettled(page)
      await pickSearchableSelect(page, "#embedding-credential-select", seededCredential.name)
      await waitForLiveViewSettled(page, { timeout: process.env.CI ? 20_000 : 10_000 })
    })

    test("renders all required form fields", async ({ page }) => {
      await expect(page.locator("#embedding-credential-select [data-select-trigger]")).toBeVisible()
      await expect(page.locator('input[name="embedding_config[dimension]"]')).toBeVisible()
      await expect(page.locator('input[name="embedding_config[chunk_min_tokens]"]')).toBeVisible()
      await expect(page.locator('input[name="embedding_config[chunk_max_tokens]"]')).toBeVisible()
    })

    test("credential selector opens and accepts option filtering", async ({ page }) => {
      await page.locator(SEL.tabEmbedding).click()
      await expect(page.locator(SEL.embeddingForm)).toBeVisible()

      await pickSearchableSelect(page, "#embedding-credential-select", seededCredential.name)
      await expect(page.locator("#embedding-credential-select [data-select-label]")).toContainText(
        seededCredential.name
      )
    })

    // ── Lock / Unlock ─────────────────────────────────────────────────────

    test("model is locked by default: unlock button present, dimension disabled", async ({ page }) => {
      await expect(page.locator(SEL.unlockTrigger)).toBeVisible()
      await expect(page.locator('input[name="embedding_config[dimension]"]')).toBeDisabled()
    })

    test("unlock modal opens on Unlock click", async ({ page }) => {
      await page.locator(SEL.unlockTrigger).click()
      // Use heading role to avoid strict-mode violation from case-insensitive substring match on <p>
      await expect(page.getByRole("heading", { name: "Unlock Model Selection" })).toBeVisible()
      await expect(page.getByText("permanently delete all existing embeddings")).toBeVisible()
    })

    test("cancel unlock: modal closes and model stays locked", { tag: "@ui-parity" }, async ({ page }) => {
      await page.locator(SEL.unlockTrigger).click()
      await expect(page.getByRole("heading", { name: "Unlock Model Selection" })).toBeVisible()

      await page.locator(SEL.cancelUnlock).click()

      await expect(page.getByRole("heading", { name: "Unlock Model Selection" })).not.toBeVisible()
      await expect(page.locator(SEL.unlockTrigger)).toBeVisible()
      await expect(page.locator('input[name="embedding_config[dimension]"]')).toBeDisabled()
    })

    test("confirm unlock: modal closes, unlock button gone, dimension enabled", async ({ page }) => {
      await page.locator(SEL.unlockTrigger).click()
      await page.locator(SEL.confirmUnlock).click()

      await expect(page.getByRole("heading", { name: "Unlock Model Selection" })).not.toBeVisible()
      await expect(page.locator(SEL.unlockTrigger)).not.toBeVisible()
      await expect(page.locator('input[name="embedding_config[dimension]"]')).not.toBeDisabled()
    })

    // NOTE: handle_params only assigns active_tab — it does NOT reload the embedding form.
    // Only a full page navigation (mount) resets embedding_locked to true.
    test("full page reload re-engages the lock after it was unlocked", async ({ page }) => {
      await page.locator(SEL.unlockTrigger).click()
      await page.locator(SEL.confirmUnlock).click()
      await expect(page.locator(SEL.unlockTrigger)).not.toBeVisible()

      // Full reload — triggers mount → load_embedding_form → embedding_locked: true
      await gotoBackOfficeLive(page, `${CONFIG_PATH}?tab=embedding`)

      await expect(page.locator(SEL.unlockTrigger)).toBeVisible()
      await expect(page.locator('input[name="embedding_config[dimension]"]')).toBeDisabled()
    })

    // ── Save without model change ─────────────────────────────────────────
    // NOTE: Changing endpoint while locked triggers phx-change, which excludes the disabled
    // model input from params → params["model"] = nil ≠ saved_model → model_changed = true.
    // To test a genuinely non-destructive save, submit without triggering phx-change.

    test("saving with current config (no field change) succeeds without confirm modal", async ({ page }) => {
      // model_changed is false at mount; no phx-change fired → goes straight to do_save_embedding
      await expectFlashDuringAction(page, "Embedding settings saved.", () => page.getByRole("button", { name: "Save Embedding Settings" }).click())

      await expect(page.getByRole("heading", { name: "Delete All Embeddings?" })).not.toBeVisible()
    })

    // ── Destructive save flow ─────────────────────────────────────────────

    test("changing dimension after unlock marks save button red and triggers confirm modal", async ({ page }) => {
      await page.locator(SEL.unlockTrigger).click()
      await page.locator(SEL.confirmUnlock).click()

      const dimInput = page.locator('input[name="embedding_config[dimension]"]')
      const newDim = await differentDimension(page)
      await dimInput.fill(String(newDim))
      await dimInput.press("Tab")

      const saveBtn = page.getByRole("button", { name: "Save Embedding Settings" })
      // Wait for server to process validate_embedding and set model_changed: true
      await expect(saveBtn).toHaveClass(/zaq-btn-danger/)

      await saveBtn.click()
      await expect(page.getByRole("heading", { name: "Delete All Embeddings?" })).toBeVisible()
      await expect(page.getByText("This cannot be undone")).toBeVisible()
    })

    test("cancel destructive save: modal closes, form intact, no success flash", async ({ page }) => {
      await page.locator(SEL.unlockTrigger).click()
      await page.locator(SEL.confirmUnlock).click()

      const dimInput = page.locator('input[name="embedding_config[dimension]"]')
      const newDim = await differentDimension(page)
      await dimInput.fill(String(newDim))
      await dimInput.press("Tab")

      await page.getByRole("button", { name: "Save Embedding Settings" }).click()
      await expect(page.getByRole("heading", { name: "Delete All Embeddings?" })).toBeVisible()

      await page.locator(SEL.cancelSave).click()

      await expect(page.getByRole("heading", { name: "Delete All Embeddings?" })).not.toBeVisible()
      await expect(page.locator(SEL.embeddingForm)).toBeVisible()
      await expect(page.getByText("Embedding settings saved.")).not.toBeVisible()
    })

    test("confirm destructive save: modal closes and save succeeds", async ({ page }) => {
      await page.locator(SEL.unlockTrigger).click()
      await page.locator(SEL.confirmUnlock).click()

      const dimInput = page.locator('input[name="embedding_config[dimension]"]')
      const newDim = await differentDimension(page)
      await dimInput.fill(String(newDim))
      await dimInput.press("Tab")

      await page.getByRole("button", { name: "Save Embedding Settings" }).click()
      await expect(page.getByRole("heading", { name: "Delete All Embeddings?" })).toBeVisible()

      await expectFlashDuringAction(page, "Embedding settings saved.", () => page.locator(SEL.confirmSave).click())

      await expect(page.getByRole("heading", { name: "Delete All Embeddings?" })).not.toBeVisible()
    })

    // ── Validation: required & numeric ───────────────────────────────────

    test("dimension of 0 is rejected after unlock", async ({ page }) => {
      await page.locator(SEL.unlockTrigger).click()
      await page.locator(SEL.confirmUnlock).click()

      const dimInput = page.locator('input[name="embedding_config[dimension]"]')
      await dimInput.fill("0")
      await dimInput.press("Tab")
      await page.getByRole("button", { name: "Save Embedding Settings" }).click()

      // If the confirm modal appears (model_changed = true), proceed through it
      const modal = page.getByRole("heading", { name: "Delete All Embeddings?" })
      if (await modal.isVisible()) {
        await page.locator(SEL.confirmSave).click()
      }
      await expect(page.getByText("Embedding settings saved.")).not.toBeVisible()
    })

    test("chunk_min_tokens equal to chunk_max_tokens shows order error", async ({ page }) => {
      const minInput = page.locator('input[name="embedding_config[chunk_min_tokens]"]')
      const maxInput = page.locator('input[name="embedding_config[chunk_max_tokens]"]')

      await minInput.fill("500")
      await minInput.press("Tab")
      await maxInput.fill("500")
      await maxInput.press("Tab")

      await page.getByRole("button", { name: "Save Embedding Settings" }).click()
      await expect(page.getByText("must be greater than min tokens")).toBeVisible()
      await expect(page.getByText("Embedding settings saved.")).not.toBeVisible()
    })

    test("chunk_min_tokens greater than chunk_max_tokens shows order error", async ({ page }) => {
      const minInput = page.locator('input[name="embedding_config[chunk_min_tokens]"]')
      const maxInput = page.locator('input[name="embedding_config[chunk_max_tokens]"]')

      await minInput.fill("900")
      await minInput.press("Tab")
      await maxInput.fill("400")
      await maxInput.press("Tab")

      await page.getByRole("button", { name: "Save Embedding Settings" }).click()
      await expect(page.getByText("must be greater than min tokens")).toBeVisible()
      await expect(page.getByText("Embedding settings saved.")).not.toBeVisible()
    })

    test("chunk_min_tokens of 0 is rejected (must be > 0)", async ({ page }) => {
      const minInput = page.locator('input[name="embedding_config[chunk_min_tokens]"]')
      await minInput.fill("0")
      await minInput.press("Tab")
      await page.getByRole("button", { name: "Save Embedding Settings" }).click()
      await expect(page.getByText("Embedding settings saved.")).not.toBeVisible()
    })

    // ── API key persistence ───────────────────────────────────────────────

    test("changing credential saves and persists after page reload", async ({ page }) => {
      await page.locator(SEL.tabEmbedding).click()
      await pickSearchableSelect(page, "#embedding-credential-select", seededCredential.name)

      await expectFlashDuringAction(page, "Embedding settings saved.", () => page.getByRole("button", { name: "Save Embedding Settings" }).click())

      // Full reload — triggers mount → load_embedding_form → reads from DB
      await gotoBackOfficeLive(page, `${CONFIG_PATH}?tab=embedding`)
      await expect(page.locator(SEL.embeddingForm)).toBeVisible()
      await expect(
        page.locator("#embedding-credential-select [data-select-label]")
      ).toContainText(seededCredential.name)
    })
  })

  // ── Image to Text tab ──────────────────────────────────────────────────

  test.describe("Image to Text tab", () => {
    test.beforeEach(async ({ page }) => {
      await page.locator(SEL.tabImageToText).click()
      await expect(page.locator(SEL.imageToTextForm)).toBeVisible()
      await waitForLiveViewSettled(page)
      await pickSearchableSelect(page, "#image-to-text-credential-select", seededCredential.name)
      await waitForLiveViewSettled(page, { timeout: process.env.CI ? 20_000 : 10_000 })
    })

    test("renders credential and model fields", async ({ page }) => {
      await expect(page.locator("#image-to-text-credential-select [data-select-trigger]")).toBeVisible()

      const textInput = page.locator('input[type="text"][name="image_to_text_config[model]"]')
      const dropdown = page.locator("#image-to-text-model-select [data-select-trigger]")
      await expectEitherVisible(textInput, dropdown)
    })

    test("credential selector opens and accepts option filtering", async ({ page }) => {
      await page.locator(SEL.tabImageToText).click()
      await expect(page.locator(SEL.imageToTextForm)).toBeVisible()

      await pickSearchableSelect(
        page,
        "#image-to-text-credential-select",
        seededCredential.name
      )
      await expect(
        page.locator("#image-to-text-credential-select [data-select-label]")
      ).toContainText(seededCredential.name)
    })

    test("successful save shows flash message", async ({ page }) => {
      await page.locator(SEL.tabImageToText).click()
      await pickSearchableSelect(
        page,
        "#image-to-text-credential-select",
        seededCredential.name
      )

      await expectFlashDuringAction(page, "Image-to-Text settings saved.", () => page.getByRole("button", { name: "Save Image to Text Settings" }).click())
    })

    test("either model text input or model dropdown is present", async ({ page }) => {
      const textInput = page.locator('input[name="image_to_text_config[model]"]')
      const dropdown = page.locator("#image-to-text-model-select")
      await expectEitherVisible(textInput, dropdown)
    })

    // ── API key persistence ───────────────────────────────────────────────

    test("changing credential saves and persists after page reload", async ({ page }) => {
      await page.locator(SEL.tabImageToText).click()
      await pickSearchableSelect(
        page,
        "#image-to-text-credential-select",
        seededCredential.name
      )

      await expectFlashDuringAction(page, "Image-to-Text settings saved.", () => page.getByRole("button", { name: "Save Image to Text Settings" }).click())

      // Full reload — triggers mount → load_image_to_text_form → reads from DB
      await gotoBackOfficeLive(page, `${CONFIG_PATH}?tab=image_to_text`)
      await expect(page.locator(SEL.imageToTextForm)).toBeVisible()
      await expect(
        page.locator("#image-to-text-credential-select [data-select-label]")
      ).toContainText(seededCredential.name)
    })
  })

  // ── AI Credentials tab ─────────────────────────────────────────────────

  test.describe("AI Credentials tab", () => {
    test.beforeEach(async ({ page }) => {
      await page.locator(SEL.tabAICredentials).click()
      await expect(page).toHaveURL(/tab=ai_credentials/)
      await expect(page.getByRole("heading", { name: "AI Credentials" })).toBeVisible()
    })

    test("create credential shows success and renders in list", async ({ page }) => {
      const credential = await createAiCredential(page, {
        provider: "Custom",
        endpoint: E2E_ENDPOINT,
      })

      const row =
        page
          .locator('button[phx-click="edit_ai_credential"]')
          .filter({ hasText: credential.name })
          .first()

      await expect(row).toBeVisible()
      await expect(row).toContainText("Non-sovereign")
    })

    test("no-auth AI credential and linked Auth Credential reflect edits in either form", async ({ page }) => {
      const name = `E2E No Auth ${Date.now()}`
      await page.locator('[phx-click="new_ai_credential"]').click()
      await page.locator('input[name="ai_credential[name]"]').fill(name)
      await pickSearchableSelect(page, "#ai-credential-provider-select", "Custom")
      await page.locator('input[name="ai_credential[endpoint]"]').fill(E2E_ENDPOINT)
      await page.locator('select[name="ai_credential[auth_mode]"]').selectOption("none")
      await expect(page.locator("#ai-credential-api-key-input")).toHaveCount(0)
      await expect(page.locator('[name="ai_credential[personal_credential_policy]"]')).toHaveCount(0)
      await page.locator("#ai-credential-modal").getByRole("button", { name: "Save credential" }).click()

      const aiRow = page.locator('button[phx-click="edit_ai_credential"]').filter({ hasText: name })
      await expect(aiRow).toContainText("No authentication")
      await gotoBackOfficeLive(page, `${CONFIG_PATH}?tab=auth_credentials`)

      const authRow = page.getByText(`AI: ${name}`, { exact: true }).locator("..").locator("..")
      await expect(authRow).toContainText("custom · none")
      await authRow.getByRole("button", { name: "Edit" }).click()
      await expect(page.locator('select[name="credential[auth_kind]"]')).toHaveValue("none")
      await expect(page.locator('[name="credential[api_key]"]')).toHaveCount(0)

      await page.locator('select[name="credential[auth_kind]"]').selectOption("api_key")
      await page.locator('[name="credential[api_key]"]').fill("e2e-linked-key")
      await page.locator("#edit-connect-credential-modal").getByRole("button", { name: "Save", exact: true }).click()
      await expect(authRow).toContainText("custom · api_key")

      await gotoBackOfficeLive(page, `${CONFIG_PATH}?tab=ai_credentials`)
      await expect(aiRow).toContainText("API key configured")
      await aiRow.click()
      await expect(page.locator('select[name="ai_credential[auth_mode]"]')).toHaveValue("api_key")
      await page.locator('select[name="ai_credential[auth_mode]"]').selectOption("none")
      await page.locator("#ai-credential-modal").getByRole("button", { name: "Save credential" }).click()
      await expect(aiRow).toContainText("No authentication")

      await gotoBackOfficeLive(page, `${CONFIG_PATH}?tab=auth_credentials`)
      await expect(authRow).toContainText("custom · none")
      await authRow.getByRole("button", { name: "View grants" }).click()
      await expect(page.getByText("No grants for this credential.")).toBeVisible()
    })

    test("new API-key credential requires a key, while blank edit retains the saved key", async ({ page }) => {
      const name = `E2E API validation ${Date.now()}`
      await page.locator('[phx-click="new_ai_credential"]').click()
      await page.locator('input[name="ai_credential[name]"]').fill(name)
      await pickSearchableSelect(page, "#ai-credential-provider-select", "Custom")
      await page.locator('input[name="ai_credential[endpoint]"]').fill(E2E_ENDPOINT)
      await page.locator("#ai-credential-modal").getByRole("button", { name: "Save credential" }).click()
      await expect(page.locator("#ai-credential-modal")).toContainText("enter an API key or choose No authentication")

      await page.locator("#ai-credential-api-key-input").fill("e2e-preserved-key")
      await page.locator("#ai-credential-modal").getByRole("button", { name: "Save credential" }).click()
      const aiRow = page.locator('button[phx-click="edit_ai_credential"]').filter({ hasText: name })
      await expect(aiRow).toContainText("API key configured")

      await aiRow.click()
      await page.locator('input[name="ai_credential[endpoint]"]').fill(`${E2E_ENDPOINT}/updated`)
      await page.locator("#ai-credential-api-key-input").fill("")
      await expect(page.locator("#ai-credential-api-key-input")).toHaveValue("")
      await page.locator("#ai-credential-modal").getByRole("button", { name: "Save credential" }).click()
      await gotoBackOfficeLive(page, `${CONFIG_PATH}?tab=ai_credentials`)
      await expect(aiRow).toContainText("API key configured")

      await gotoBackOfficeLive(page, `${CONFIG_PATH}?tab=auth_credentials`)
      const authRow = page.getByText(`AI: ${name}`, { exact: true }).locator("..").locator("..")
      await expect(authRow).toContainText("custom · api_key")
      await authRow.getByRole("button", { name: "View grants" }).click()
      await expect(page.getByText("No grants for this credential.")).toHaveCount(0)
      await expect(page.locator("#connect-grants-modal")).toContainText("owner=org:nil · status=active")
    })

    test("OAuth-only provider cannot select no authentication", async ({ page }) => {
      await page.locator('[phx-click="new_ai_credential"]').click()
      await pickSearchableSelect(page, "#ai-credential-provider-select", "OpenAI Codex")
      await expect(page.locator('select[name="ai_credential[auth_mode]"]')).toBeDisabled()
      await expect(page.locator('input[name="ai_credential[auth_mode]"]')).toHaveValue("oauth2")
      await expect(page.locator('select[name="ai_credential[auth_mode]"] option[value="none"]')).toHaveCount(0)
    })

    test("personal policy and masked global API-key grant persist", async ({ page }) => {
      const required = { name: `E2E Required Personal ${Date.now()}` }
      await page.locator('[phx-click="new_ai_credential"]').click()
      await page.locator('input[name="ai_credential[name]"]').fill(required.name)
      await pickSearchableSelect(page, "#ai-credential-provider-select", "Custom")
      await page.locator('input[name="ai_credential[endpoint]"]').fill(E2E_ENDPOINT)
      await page.locator('select[name="ai_credential[auth_mode]"]').selectOption("oauth2")
      await page.locator('textarea[name="ai_credential[metadata]"]').fill('{"client_id":"e2e-client"}')
      await page.locator('[name="ai_credential[personal_credential_policy]"]').selectOption("required")
      await expectFlashDuringAction(page, "AI credential saved.", () => page.locator("#ai-credential-modal").getByRole("button", { name: "Save credential" }).click())
      const requiredRow = page
        .locator('button[phx-click="edit_ai_credential"]')
        .filter({ hasText: required.name })
      await expect(requiredRow).toContainText("No bearer grant")
      await requiredRow.click()
      await expect(page.locator('[name="ai_credential[personal_credential_policy]"]')).toHaveValue("required")
      await expect(page.getByText("Without a global credential")).toBeVisible()
      await page.locator("#ai-credential-modal button[aria-label='Close dialog']").click()

      const globalSecret = `GLOBAL-POLICY-SECRET-${Date.now()}`
      const optional = await createAiCredential(page, {
        name: `E2E Optional Personal ${Date.now()}`,
        provider: "Custom",
        endpoint: E2E_ENDPOINT,
        apiKey: globalSecret,
        personalCredentialPolicy: "optional",
      })
      const optionalRow = page
        .locator('button[phx-click="edit_ai_credential"]')
        .filter({ hasText: optional.name })
      await expect(optionalRow).toContainText("API key configured")
      await expect(page.locator("body")).not.toContainText(globalSecret)

      await gotoBackOfficeLive(page, `${CONFIG_PATH}?tab=ai_credentials`)
      await optionalRow.click()
      await expect(page.locator('[name="ai_credential[personal_credential_policy]"]')).toHaveValue("optional")
      await expect(page.locator("#ai-credential-api-key-input")).toHaveAttribute("style", /-webkit-text-security: disc/)
      await expect(page.locator("body")).not.toContainText(globalSecret)
    })

    test("api key is masked by default; show/hide toggles the mask", async ({ page }) => {
      await page.locator('[phx-click="new_ai_credential"]').click()
      await expect(page.locator(SEL.aiCredentialForm)).toBeVisible()

      const input = page.locator("#ai-credential-api-key-input")
      const showBtn = page.locator("#ai-credential-api-key-show")
      const hideBtn = page.locator("#ai-credential-api-key-hide")

      await expect(input).toHaveAttribute("style", /-webkit-text-security: disc/)
      await expect(hideBtn).toHaveClass(/hidden/)

      await showBtn.click()
      await expect(input).not.toHaveAttribute("style", /-webkit-text-security/)
      await expect(showBtn).toHaveClass(/hidden/)
      await expect(hideBtn).not.toHaveClass(/hidden/)

      await hideBtn.click()
      await expect(input).toHaveAttribute("style", /-webkit-text-security: disc/)
      await expect(hideBtn).toHaveClass(/hidden/)
      await expect(showBtn).not.toHaveClass(/hidden/)
    })

    test("new credential can be selected for the Small model and saved", async ({ page }) => {
      const credential = await createAiCredential(page, {
        provider: "Custom",
        endpoint: E2E_ENDPOINT,
      })

      await page.locator(SEL.tabGlobal).click()
      await waitForLiveViewSettled(page)
      await pickSearchableSelect(page, "#small-credential-select", credential.name)
      await waitForLiveViewSettled(page)
      const form = page.locator("#small-model-form")
      const model = form.locator('input[name="operation_model_config[model]"]')
      await model.fill("e2e-fake")
      await model.press("Tab")
      await waitForLiveViewSettled(page)
      await expect(form.getByText("can't be blank", { exact: true })).toHaveCount(0)
      await expectFlashDuringAction(page, "Model settings saved.", () => page.getByRole("button", { name: "Save Small Model Settings" }).click())
    })
  })

  // ── Global tab ──────────────────────────────────────────────────────────

  test.describe("Global tab", () => {
    test.beforeEach(async ({ page }) => {
      await page.locator(SEL.tabGlobal).click()
      await expect(page).toHaveURL(/tab=global/)
      await expect(page.getByRole("heading", { name: "Global" })).toBeVisible()
    })

    test("gRPC limit defaults to 64 MiB, rejects invalid values, and persists with a restart hint", async ({ page }) => {
      const input = page.locator("#global-grpc-limit-input")
      const save = page.locator("#global-grpc-limit-form button[type='submit']")

      await expect(input).toHaveValue("64")
      await expect(page.locator("#global-grpc-limit-hint")).toContainText("Engine restart required")

      await input.fill("0")
      await save.click()
      await expect.poll(() => input.evaluate(element => element.validity.rangeUnderflow)).toBe(true)
      await gotoBackOfficeLive(page, `${CONFIG_PATH}?tab=global`)
      await expect(input).toHaveValue("64")

      await input.fill("32")
      await expectFlashDuringAction(
        page,
        "gRPC message size saved. Restart each Engine node to apply it.",
        () => save.click()
      )

      await gotoBackOfficeLive(page, `${CONFIG_PATH}?tab=global`)
      await expect(input).toHaveValue("32")
      await expect(page.locator("#global-grpc-limit-hint")).toContainText("Engine restart required")
    })

    test("renders Language and TimeZone fields", async ({ page }) => {
      await expect(page.locator("#global-language-select")).toBeVisible()
      await expect(page.locator("#global-timezone-select")).toBeVisible()
      await expect(page.locator("#global-language-select li[data-select-value='en']")).toBeAttached()
      await expect(page.locator("#global-language-select li[data-select-value='fr']")).toBeAttached()
    })

    test("French language option is disabled", async ({ page }) => {
      await expect(page.locator("#global-language-select li[data-select-value='fr']")).toHaveAttribute("data-select-disabled", "true")
      const selected = page.locator("#global-language-select input[data-select-value]")
      const value = await selected.inputValue()
      await page.locator("#global-language-select-trigger").click()
      await page.locator("#global-language-select li[data-select-value='fr']").click()
      await expect(selected).toHaveValue(value)
      await page.locator("#global-language-select-trigger").click()
    })

    test("saves language and persists after page reload", async ({ page }) => {
      await pickSearchableSelect(page, "#global-language-select", "English", { searchable: false })
      await expectFlashDuringAction(page, "Language saved.", () => page.locator('form[phx-submit="save_global_language"] button[type="submit"]').click())

      await gotoBackOfficeLive(page, `${CONFIG_PATH}?tab=global`)
      await expect(page.locator("#global-language-select input[data-select-value]")).toHaveValue("en")
    })

    test("shows GMT offsets in timezone dropdown", async ({ page }) => {
      const options = page.locator("#global-timezone-select li[data-select-option]")
      await expect(options).toContainText(["GMT-12:00", "GMT+00:00", "GMT+14:00"])
    })

    test("saves timezone and persists after page reload", async ({ page }) => {
      await pickSearchableSelect(page, "#global-timezone-select", "GMT+03:00", { searchable: false })
      await expectFlashDuringAction(page, "Timezone saved.", () => page.locator('form[phx-submit="save_global_timezone"] button[type="submit"]').click())

      await gotoBackOfficeLive(page, `${CONFIG_PATH}?tab=global`)
      await expect(page.locator("#global-timezone-select input[data-select-value]")).toHaveValue("GMT+03:00")
    })
  })
})
