const { test, expect } = require("@playwright/test");

// Matches the transient LiveSocket init race filtered in stories.spec.js
const LIVESOCKET_INIT_ERROR = /Cannot bind multiple views|already been bound to a view/;

// Foundation token values from foundations.css
const LIGHT = {
  blue400: "rgb(2, 117, 137)",      // #027589
  black400: "rgb(12, 19, 36)",      // #0C1324
};
const DARK = {
  blue400: "rgb(10, 173, 202)",     // #0aadca
  black400: "rgb(243, 245, 247)",   // #F3F5F7
};

const FEEDBACK_COLORS = {
  light: {
    danger: { text: "rgb(183, 0, 48)", border: "rgb(234, 0, 62)", surface: "rgb(255, 250, 250)" },
    success: { text: "rgb(0, 124, 107)", border: "rgb(0, 186, 166)", surface: "rgb(239, 255, 253)" },
    warning: { text: "rgb(132, 63, 0)", border: "rgb(223, 111, 0)", surface: "rgb(255, 251, 240)" },
  },
  dark: {
    danger: { text: "rgb(255, 107, 130)", border: "rgb(127, 29, 47)", surface: "rgb(32, 13, 18)" },
    success: { text: "rgb(52, 217, 154)", border: "rgb(15, 74, 47)", surface: "rgb(10, 33, 24)" },
    warning: { text: "rgb(255, 170, 77)", border: "rgb(122, 61, 0)", surface: "rgb(30, 18, 8)" },
  },
};

async function waitForStory(page, url) {
  const errors = [];
  page.on("pageerror", (e) => {
    if (!LIVESOCKET_INIT_ERROR.test(e.message)) errors.push(e.message);
  });
  await page.goto(url);
  await page.locator("div#psb-story-live").waitFor({ timeout: 10_000 });
  await page.waitForLoadState("networkidle");
  await page.addStyleTag({ content: "*, *::before, *::after { transition-duration: 0ms !important; }" });
  if (errors.length > 0) throw new Error(`Page error at ${url}:\n${errors.join("\n")}`);
}

async function setDarkMode(page) {
  await page.evaluate(() => {
    window.dispatchEvent(new CustomEvent("psb:set-color-mode", { detail: { mode: "dark" } }));
  });
}

async function setLightMode(page) {
  await page.evaluate(() => {
    window.dispatchEvent(new CustomEvent("psb:set-color-mode", { detail: { mode: "light" } }));
  });
}

async function getTokenValue(page, token) {
  return page.evaluate((t) => {
    const el = document.createElement("div");
    el.style.cssText = `display:none;background-color:var(${t})`;
    document.documentElement.appendChild(el);
    const rgb = getComputedStyle(el).backgroundColor;
    el.remove();
    return rgb;
  }, token);
}

test.describe("Storybook dark mode bridge", () => {
  for (const theme of ["light", "dark"]) {
    test(`feedback banners render approved colors in ${theme} mode`, async ({ page }) => {
      await waitForStory(page, "/storybook/components/feedback/flash");
      if (theme === "dark") await setDarkMode(page);
      else await setLightMode(page);

      for (const [tone, colors] of Object.entries(FEEDBACK_COLORS[theme])) {
        const banner = page.locator(`.zaq-feedback-banner.zaq-${tone}`).first();
        await expect(banner).toBeVisible();
        await expect(banner).toHaveCSS("color", colors.text);
        await expect(banner).toHaveCSS("background-color", colors.surface);
        await expect(banner).toHaveCSS("border-top-color", colors.border);
      }
    });
  }

  test("on-load sync: data-theme=dark is applied from localStorage before navigation", async ({ page }) => {
    // Set the Storybook localStorage key before navigating — tests the bridge's load-time path
    await page.addInitScript(() => {
      localStorage.setItem("psb_selected_color_mode", "dark");
    });

    await waitForStory(page, "/storybook/foundations/palette");

    await expect(page.locator("html")).toHaveAttribute("data-zaq-theme", "dark");
  });

  test("toggle: psb:set-color-mode switches data-theme on and off", async ({ page }) => {
    await waitForStory(page, "/storybook/foundations/palette");

    // Start in light (no data-zaq-theme)
    await expect(page.locator("html")).not.toHaveAttribute("data-zaq-theme");

    // Switch to dark
    await setDarkMode(page);
    await expect(page.locator("html")).toHaveAttribute("data-zaq-theme", "dark");

    // Switch back to light
    await setLightMode(page);
    await expect(page.locator("html")).not.toHaveAttribute("data-zaq-theme");
  });

  test("palette: foundation tokens resolve to correct values per theme", async ({ page }) => {
    await waitForStory(page, "/storybook/foundations/palette");

    // Light mode values
    const lightBlue = await getTokenValue(page, "--zaq-color-blue-400");
    expect(lightBlue).toBe(LIGHT.blue400);

    const lightBlack = await getTokenValue(page, "--zaq-color-black-400");
    expect(lightBlack).toBe(LIGHT.black400);

    // Dark mode values
    await setDarkMode(page);

    const darkBlue = await getTokenValue(page, "--zaq-color-blue-400");
    expect(darkBlue).toBe(DARK.blue400);

    const darkBlack = await getTokenValue(page, "--zaq-color-black-400");
    expect(darkBlack).toBe(DARK.black400);
  });

  test("sandbox: text color switches in dark mode (regression guard for legacy --zaq-color-ink)", async ({ page }) => {
    await waitForStory(page, "/storybook/foundations/palette");

    const sandbox = page.locator(".zaq-sandbox").first();

    // Light mode — text should be dark ink (black-400 light value)
    const lightColor = await sandbox.evaluate((el) =>
      getComputedStyle(el).color
    );
    expect(lightColor).toBe(LIGHT.black400);

    // Dark mode — text should flip to light (black-400 dark value)
    await setDarkMode(page);
    const darkColor = await sandbox.evaluate((el) =>
      getComputedStyle(el).color
    );
    expect(darkColor).toBe(DARK.black400);
  });

  test("button playground: primary button background and secondary text switch in dark mode", async ({ page }) => {
    await waitForStory(page, "/storybook/components/forms/button");

    const primaryBtn = page.locator(".zaq-btn-primary").first();
    const secondaryBtn = page.locator(".zaq-btn-secondary").first();

    // Light: primary border = blue-300 light (#03b6d4)
    // Background is a gradient — getComputedStyle.backgroundColor can't resolve it.
    const lightPrimaryBorder = await primaryBtn.evaluate((el) =>
      getComputedStyle(el).borderColor
    );
    expect(lightPrimaryBorder).toBe("rgb(3, 182, 212)");

    // Light: secondary text = black-200 light = rgb(67, 83, 109) (#43536d)
    const lightSecondaryText = await secondaryBtn.evaluate((el) =>
      getComputedStyle(el).color
    );
    expect(lightSecondaryText).toBe("rgb(67, 83, 109)");

    // Dark
    await setDarkMode(page);

    // Dark: primary border = blue-300 dark (#3dd5ee)
    const darkPrimaryBorder = await primaryBtn.evaluate((el) =>
      getComputedStyle(el).borderColor
    );
    expect(darkPrimaryBorder).toBe("rgb(61, 213, 238)");

    // Dark: secondary text = black-200 dark = rgb(160, 178, 200) (#A0B2C8)
    const darkSecondaryText = await secondaryBtn.evaluate((el) =>
      getComputedStyle(el).color
    );
    expect(darkSecondaryText).toBe("rgb(160, 178, 200)");

    // Dark: secondary border = neutral-400 dark = rgb(31, 43, 53) (#1f2b35)
    const darkSecondaryBorder = await secondaryBtn.evaluate((el) =>
      getComputedStyle(el).borderColor
    );
    expect(darkSecondaryBorder).toBe("rgb(31, 43, 53)");
  });
});
