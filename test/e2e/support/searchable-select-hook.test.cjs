const { test } = require("node:test")
const assert = require("node:assert/strict")
const { readFileSync } = require("node:fs")
const { resolve } = require("node:path")
const vm = require("node:vm")

function mount({ searchable = true, choices = [["Catalog", "108", false]], viewportWidth = 720, triggerLeft = 10, triggerWidth = 200 } = {}) {
  const rootListeners = new Map()
  const focused = []
  const dispatched = []
  const documentListeners = new Map()
  const windowListeners = new Map()
  const triggerListeners = new Map()
  const searchListeners = new Map()
  const classes = new Set(["hidden"])
  const attributes = new Map()
  const options = choices.map(([label, value, disabled]) => ({
    dataset: { selectOption: label, selectValue: value, selectDisabled: String(disabled) },
    style: {}, scrollWidth: 180,
    focus() { focused.push(this) },
    closest() { return this }
  }))
  const option = options[0]
  const panel = {
    style: {},
    offsetHeight: 100,
    classList: { add: value => classes.add(value), remove: value => classes.delete(value) }
  }
  const trigger = {
    getBoundingClientRect: () => ({ left: triggerLeft, top: 10, bottom: 40, width: triggerWidth }),
    setAttribute: (name, value) => attributes.set(name, value),
    addEventListener: (name, fn) => triggerListeners.set(name, fn),
    closest() { return null },
    focus() { focused.push(this) }
  }
  const search = {
    value: "",
    focus() {}, closest() { return null },
    addEventListener: (name, fn) => searchListeners.set(name, fn)
  }
  const list = {
    style: {},
    querySelectorAll: () => options,
    addEventListener() {}
  }
  const elements = {
    "[data-select-trigger]": trigger,
    "[data-select-panel]": panel,
    "[data-select-search]": searchable ? search : null,
    "[data-select-list]": list,
    "input[type=hidden][data-select-value]": { value: "", dispatchEvent(event) { dispatched.push(event.type) } },
    "[data-select-label]": { textContent: "" }
  }
  const el = {
    dataset: {},
    addEventListener: (name, fn) => rootListeners.set(name, fn),
    removeEventListener: name => rootListeners.delete(name),
    querySelector: selector => elements[selector] || null,
    contains: target => Object.values(elements).includes(target) || target === option
  }
  const path = resolve(__dirname, "../../../assets/js/hooks/searchable_select_hook.js")
  const source = readFileSync(path, "utf8")
  const hooks = vm.runInNewContext(
    source.replace("export const", "const") + "; SearchableSelectHook",
    {
      document: {
        addEventListener: (name, fn) => documentListeners.set(name, fn),
        removeEventListener: name => documentListeners.delete(name)
      },
      window: {
        innerHeight: 720,
        innerWidth: viewportWidth,
        addEventListener: (name, fn) => windowListeners.set(name, fn),
        removeEventListener: name => windowListeners.delete(name)
      },
      clearTimeout() {},
      Event: class { constructor(type) { this.type = type } }
    },
    { filename: path }
  )
  const hook = { ...hooks, el }
  hook.mounted()
  triggerListeners.get("click")({ preventDefault() {} })
  if (searchable) {
    search.value = "Catalog"
    searchListeners.get("input")({ stopPropagation() {} })
  }
  return { hook, classes, attributes, search, option, options, trigger, rootListeners, focused, dispatched, panel,
    hidden: elements["input[type=hidden][data-select-value]"], documentListeners, windowListeners }
}

test("synthetic outside clicks from flash auto-dismiss preserve the open dropdown and search", () => {
  const fixture = mount()
  fixture.documentListeners.get("click")({ target: {}, isTrusted: false })
  assert.equal(fixture.hook._open, true)
  assert.equal(fixture.classes.has("hidden"), false)
  assert.equal(fixture.attributes.get("aria-expanded"), "true")
  assert.equal(fixture.search.value, "Catalog")
  assert.equal(fixture.hook._search, "Catalog")
  fixture.hook.destroyed()
})

test("trusted outside clicks still dismiss the dropdown", () => {
  const fixture = mount()
  fixture.documentListeners.get("click")({ target: {}, isTrusted: true })
  assert.equal(fixture.hook._open, false)
  assert.equal(fixture.classes.has("hidden"), true)
  assert.equal(fixture.attributes.get("aria-expanded"), "false")
  fixture.hook.destroyed()
  assert.equal(fixture.documentListeners.size, 0)
  assert.equal(fixture.windowListeners.size, 0)
})

test("trusted inside clicks do not dismiss before option selection", () => {
  const fixture = mount()
  fixture.documentListeners.get("click")({ target: fixture.option, isTrusted: true })
  assert.equal(fixture.hook._open, true)
  assert.equal(fixture.classes.has("hidden"), false)
  fixture.hook.destroyed()
})

test("non-searchable action menus navigate enabled choices and select with the keyboard", () => {
  const fixture = mount({ searchable: false, choices: [["Keep", "keep", false], ["Remove", "remove", true], ["Add", "add", false]] })
  const key = (value, target) => fixture.rootListeners.get("keydown")({ key: value, target, preventDefault() {}, stopPropagation() {} })
  key("ArrowDown", fixture.trigger)
  assert.equal(fixture.focused.at(-1), fixture.options[0])
  key("ArrowDown", fixture.options[0])
  assert.equal(fixture.focused.at(-1), fixture.options[2])
  key("Home", fixture.options[2])
  assert.equal(fixture.focused.at(-1), fixture.options[0])
  key("End", fixture.options[0])
  assert.equal(fixture.focused.at(-1), fixture.options[2])
  key("Enter", fixture.options[2])
  assert.equal(fixture.hidden.value, "add")
  assert.deepEqual(fixture.dispatched, ["input", "change"])
  assert.equal(fixture.hook._open, false)
  assert.equal(fixture.focused.at(-1), fixture.trigger)
  fixture.hook.destroyed()
  assert.equal(fixture.rootListeners.size, 0)
})

test("Escape dismisses an action menu without changing its value and restores trigger focus", () => {
  const fixture = mount({ searchable: false })
  fixture.rootListeners.get("keydown")({ key: "Escape", target: fixture.trigger, preventDefault() {}, stopPropagation() {} })
  assert.equal(fixture.hook._open, false)
  assert.equal(fixture.hidden.value, "")
  assert.equal(fixture.focused.at(-1), fixture.trigger)
  fixture.hook.destroyed()
})

test("action menus are kept inside narrow viewports when the trigger is near the right edge", () => {
  const fixture = mount({ searchable: false, viewportWidth: 240, triggerLeft: 190, triggerWidth: 40 })
  assert.equal(fixture.panel.style.width, "212px")
  assert.equal(fixture.panel.style.left, "24px")
  fixture.hook.destroyed()
})
