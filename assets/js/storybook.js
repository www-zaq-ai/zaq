// Injected before PhoenixStorybook's bundled JS. Must NOT create a LiveSocket or call `connect()` —
// see https://hexdocs.pm/phoenix_storybook/sandboxing.html — otherwise search, sidebar, and color
// mode hooks break (double LiveSocket / view binding races).
import { liveViewHooks } from "./liveview_hooks"
import { installStorybookIframeResize } from "./storybook_iframes"

installStorybookIframeResize(document)

window.storybook = {
  Hooks: { ...liveViewHooks }
}

// Storybook dark mode bridge: maps PhoenixStorybook color mode to app token attributes.
;(() => {
  const systemTheme = window.matchMedia("(prefers-color-scheme: dark)")
  const applyPsbTheme = (mode) => {
    const dark = mode === "dark" || (mode === "system" && systemTheme.matches)
    if (dark) {
      document.documentElement.setAttribute("data-theme", "dark")
      document.documentElement.setAttribute("data-zaq-theme", "dark")
    } else {
      document.documentElement.removeAttribute("data-theme")
      document.documentElement.removeAttribute("data-zaq-theme")
    }
  }
  const applySelectedTheme = () =>
    applyPsbTheme(localStorage.getItem("psb_selected_color_mode") || "system")

  applySelectedTheme()
  systemTheme.addEventListener("change", applySelectedTheme)
  window.addEventListener("psb:set-color-mode", (e) => applyPsbTheme(e.detail?.mode || "system"))
})()
