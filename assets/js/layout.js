// Preserve manual sidebar toggles across LiveView patches. A newly active
// extension link opens its section even if it was previously closed.
export function preserveSidebarState(from, to) {
  if (from.id === "bo-sidebar" || from.id === "bo-main") {
    to.classList.toggle("collapsed", from.classList.contains("collapsed"))
  }

  const sectionId = to.dataset?.sidebarSection
  if (!sectionId || to.dataset.extensionActive) return

  const state = localStorage.getItem("section-" + sectionId)
  if (!state) return

  if (to.id === sectionId + "-items") {
    to.classList.toggle("closed", state === "closed")
  } else {
    to.classList.toggle("open", state === "open")
  }
}
