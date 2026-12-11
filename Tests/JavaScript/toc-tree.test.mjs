import assert from 'node:assert/strict'
import test from 'node:test'

class Element extends EventTarget {
    constructor(name) { super(); this.localName = name; this.children = []; this.attributes = new Map(); this.style = {} }
    append(...children) { for (const child of children) { child.parentNode = this; this.children.push(child) } }
    prepend(...children) { for (const child of children) child.parentNode = this; this.children.unshift(...children) }
    replaceChildren(...children) { this.children = []; this.append(...children) }
    setAttribute(name, value) { this.attributes.set(name, String(value)) }
    getAttribute(name) { return this.attributes.get(name) ?? null }
    removeAttribute(name) { this.attributes.delete(name) }
    get firstElementChild() { return this.children[0] ?? null }
    get previousElementSibling() {
        const siblings = this.parentNode?.children
        if (!siblings) return null
        const idx = siblings.indexOf(this)
        return idx > 0 ? siblings[idx - 1] : null
    }
    scrollIntoView() {}
}
globalThis.document = {
    createElement: name => new Element(name),
    createElementNS: (_namespace, name) => new Element(name),
    createTreeWalker: () => ({ currentNode: null }),
}
const { createTOCView } = await import('../../Sources/LakeOfFireReader/Resources/Resources/foliate-js/ui/tree.js')

test('an empty TOC can receive repeated current-location updates', () => {
    const toc = createTOCView([], () => assert.fail('Empty TOC navigated'))
    for (const href of ['chapter.xhtml', null, undefined, 'another.xhtml']) {
        assert.doesNotThrow(() => toc.setCurrentHref(href))
        assert.equal(toc.element.children.length, 0)
    }
})

test('a nonempty TOC keeps current-item and missing-target focus behavior', () => {
    const toc = createTOCView([{ href: 'one.xhtml', label: 'One' }], () => {})
    const item = toc.element.children[0].children[0]
    toc.setCurrentHref('one.xhtml')
    assert.equal(item.getAttribute('aria-current'), 'page')
    assert.equal(item.tabIndex, 0)
    toc.setCurrentHref('missing.xhtml')
    assert.equal(item.getAttribute('aria-current'), null)
    assert.equal(item.tabIndex, 0)
})

test('TOC reflects per-chapter read statuses, hides controls for empty chapters, and dispatches chapter actions', () => {
    const navigated = []
    const actions = []
    const toc = createTOCView(
        [
            { href: 'cover.xhtml', label: 'Cover' },
            {
                href: 'ch1.xhtml#start',
                label: 'Chapter 1',
                subitems: [{ href: 'ch1-sub.xhtml', label: 'Section 1.1' }],
            },
            { href: 'ch2.xhtml', label: 'Chapter 2' },
            { href: 'ch3.xhtml', label: 'Chapter 3' },
        ],
        href => navigated.push(href),
        (href, action) => actions.push({ href, action })
    )
    toc.setChapterReadStatuses({
        'cover.xhtml': 'empty',
        'ch1.xhtml': 'read',
        'ch2.xhtml': 'inProgress',
    })
    const rows = toc.element.children.map(li => li.children[0])
    assert.equal(rows[0].className, 'toc-item-row')
    const anchors = rows.map(row => row.children[0])
    const buttons = rows.map(row => row.children[1])
    assert.equal(anchors[0].localName, 'a')
    assert.equal(buttons[0].localName, 'button')
    assert.equal(anchors[0].getAttribute('data-read-status'), 'empty')
    assert.equal(buttons[0].hidden, true)

    assert.equal(anchors[1].getAttribute('data-read-status'), 'read')
    assert.equal(buttons[1].hidden, false)
    assert.equal(buttons[1].getAttribute('data-toc-action'), 'startChapterOver')

    assert.equal(anchors[2].getAttribute('data-read-status'), 'inProgress')
    assert.equal(buttons[2].hidden, false)
    assert.equal(buttons[2].getAttribute('data-toc-action'), 'markChapterAsRead')

    assert.equal(anchors[3].getAttribute('data-read-status'), 'unread')
    assert.equal(buttons[3].hidden, false)

    // Selecting a nested subitem expands the parent treeitem across .toc-item-row.
    toc.setCurrentHref('ch1-sub.xhtml')
    assert.equal(anchors[1].getAttribute('aria-expanded'), 'true')

    let prevented = false, stopped = false
    buttons[1].onclick({ preventDefault: () => { prevented = true }, stopPropagation: () => { stopped = true } })
    buttons[2].onclick({ preventDefault: () => {}, stopPropagation: () => {} })
    assert.equal(prevented, true)
    assert.equal(stopped, true)
    assert.deepEqual(navigated, [])
    assert.deepEqual(actions, [
        { href: 'ch1.xhtml#start', action: 'startChapterOver' },
        { href: 'ch2.xhtml', action: 'markChapterAsRead' },
    ])
})
