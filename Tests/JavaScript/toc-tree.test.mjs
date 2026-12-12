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
    contains(element) {
        for (let parent = element; parent; parent = parent.parentNode)
            if (parent === this) return true
        return false
    }
    focus() { document.activeElement = this }
    click() { this.onclick?.(new Event('click', { cancelable: true })) }
    scrollIntoView() {}
}
globalThis.NodeFilter = { FILTER_ACCEPT: 1, FILTER_SKIP: 3 }
globalThis.document = {
    createElement: name => new Element(name),
    createElementNS: (_namespace, name) => new Element(name),
    createTreeWalker(root, _whatToShow, { acceptNode }) {
        const descendants = element => element.children.flatMap(child => [child, ...descendants(child)])
        const find = (current, step) => {
            const elements = descendants(root)
            for (let i = elements.indexOf(current) + step; i >= 0 && i < elements.length; i += step)
                if (acceptNode(elements[i]) === NodeFilter.FILTER_ACCEPT) return elements[i]
            return null
        }
        return {
            currentNode: root,
            nextNode() { return find(this.currentNode, 1) },
            previousNode() { return find(this.currentNode, -1) },
        }
    },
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


test('a collapsed sibling does not hide the next item without action buttons', () => {
    const toc = createTOCView([
        { href: 'first', label: 'First', subitems: [{ href: 'child', label: 'Child' }] },
        { href: 'next', label: 'Next' },
    ], () => {})
    const [first, next] = toc.element.children.map(li => li.firstElementChild)
    first.focus()
    first.dispatchEvent(Object.assign(new Event('keydown'), { key: 'ArrowDown' }))
    assert.equal(document.activeElement, next)
    toc.setCurrentHref('next')
    assert.equal(next.tabIndex, 0)
    assert.equal(first.getAttribute('aria-expanded'), 'false')
})

test('linked TOC parents collapse their groups, keep focus visible, and reopen for the current chapter', () => {
    const navigated = []
    const actions = []
    const toc = createTOCView([
        { href: 'chapter.xhtml', label: 'Chapter', subitems: [
            { label: 'Section', subitems: [{ href: 'leaf.xhtml', label: 'Leaf' }] },
        ] },
        { href: 'next.xhtml', label: 'Next' },
    ], href => navigated.push(href), (href, action) => actions.push([href, action]))
    const [chapterLi, nextLi] = toc.element.children
    const [chapterRow, chapterGroup] = chapterLi.children
    const [chapter, markChapterRead] = chapterRow.children
    const [section, sectionGroup] = chapterGroup.children[0].children
    const [leaf, markLeafRead] = sectionGroup.children[0].children[0].children
    const [next] = nextLi.children[0].children
    const press = (item, key) => {
        const event = new Event('keydown', { cancelable: true })
        Object.defineProperty(event, 'key', { value: key })
        item.dispatchEvent(event)
        assert.equal(event.defaultPrevented, true)
    }

    assert.equal(chapterGroup.hidden, true)
    assert.equal(sectionGroup.hidden, true)
    assert.equal(chapter.getAttribute('aria-expanded'), 'false')
    press(chapter, 'ArrowDown')
    assert.equal(document.activeElement, next)

    toc.setCurrentHref('leaf.xhtml')
    assert.equal(chapterGroup.hidden, false)
    assert.equal(sectionGroup.hidden, false)
    assert.equal(chapter.getAttribute('aria-expanded'), 'true')
    assert.equal(section.getAttribute('aria-expanded'), 'true')
    assert.equal(leaf.getAttribute('aria-current'), 'page')
    assert.equal(leaf.tabIndex, 0)

    markLeafRead.focus()
    chapter.firstElementChild.click()
    assert.equal(chapterGroup.hidden, true)
    assert.equal(chapter.getAttribute('aria-expanded'), 'false')
    assert.equal(document.activeElement, chapter)
    assert.equal(chapter.tabIndex, 0)
    assert.equal(leaf.tabIndex, -1)
    assert.deepEqual(navigated, [])
    assert.deepEqual(actions, [])

    press(chapter, 'ArrowRight')
    assert.equal(chapterGroup.hidden, false)
    assert.equal(chapter.getAttribute('aria-expanded'), 'true')
    assert.equal(chapter.tabIndex, -1)
    assert.equal(leaf.tabIndex, 0)
    press(chapter, 'ArrowRight')
    assert.equal(document.activeElement, section)
    press(section, 'ArrowLeft')
    assert.equal(sectionGroup.hidden, true)
    assert.equal(section.getAttribute('aria-expanded'), 'false')
    assert.equal(section.tabIndex, 0)
    press(section, 'ArrowLeft')
    assert.equal(document.activeElement, chapter)

    markChapterRead.click()
    press(chapter, 'Enter')
    assert.deepEqual(actions, [['chapter.xhtml', 'markChapterAsRead']])
    assert.deepEqual(navigated, ['chapter.xhtml'])
    toc.setCurrentHref('next.xhtml')
    assert.equal(section.tabIndex, -1)
    assert.equal(next.tabIndex, 0)
})

test('a newly created tree has a keyboard entry before any location is known', () => {
    const toc = createTOCView([
        { label: 'Part one', subitems: [{ label: 'First', href: 'first' }] },
        { label: 'Second', href: 'second' },
    ], () => {})
    const [part, second] = toc.element.children.map(li => li.firstElementChild)
    assert.equal(part.tabIndex, 0)
    assert.equal(part.getAttribute('aria-current'), null)
    assert.equal(second.tabIndex, -1)
    toc.setCurrentHref('second')
    assert.equal(part.tabIndex, -1)
    assert.equal(second.tabIndex, 0)
})
