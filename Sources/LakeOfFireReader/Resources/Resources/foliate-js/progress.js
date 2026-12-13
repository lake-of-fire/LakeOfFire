// assign a unique ID for each TOC item
const assignIDs = toc => {
    let id = 0
    const assignID = item => {
        item.id = id++
        if (item.subitems) for (const subitem of item.subitems) assignID(subitem)
    }
    for (const item of toc) assignID(item)
    return toc
}

const flatten = items => items
    .map(item => item.subitems?.length
        ? [item, flatten(item.subitems)].flat()
        : item)
    .flat()

export class TOCProgress {
    constructor({ toc, ids, splitHref, getFragment }) {
        assignIDs(toc)
        const grouped = new Map()
        for (const item of flatten(toc)) {
            if (item.href == null) continue
            const [id, fragment] = splitHref(item.href) ?? []
            if (id == null) continue
            if (!grouped.has(id)) grouped.set(id, [])
            grouped.get(id).push({ fragment, item })
        }

        // Only spine entries can precede the current reading position.
        // Group labels and external links have no location in the book.
        let prev = null
        this.sections = ids.map(id => {
            const items = grouped.get(id)
            const section = { prev, items }
            if (items) prev = items[items.length - 1].item
            return section
        })
        this.getFragment = getFragment
    }
    getProgress(index, range) {
        const section = this.sections[index]
        if (!section) return null
        const { prev, items } = section
        if (!items) return prev
        if (!range) return items[0].item

        let current = prev
        let doc
        for (const { fragment, item } of items) {
            if (fragment != null && fragment !== '') {
                doc ??= range.startContainer.getRootNode()
                const el = this.getFragment(doc, fragment)
                if (!el) continue
                if (range.comparePoint(el, 0) > 0) break
            }
            current = item
        }
        return current
    }
}

const clampFraction = fraction => Number.isFinite(fraction)
    ? Math.max(0, Math.min(1, fraction))
    : (fraction === Number.POSITIVE_INFINITY ? 1 : 0)

export class SectionProgress {
    constructor(sections, sizePerLoc, sizePerTimeUnit) {
        this.sizes = sections.map(section => {
            const size = Number(section?.size)
            return section?.linear !== 'no' && Number.isFinite(size) && size > 0 ? size : 0
        })
        this.sizePerLoc = sizePerLoc
        this.sizePerTimeUnit = sizePerTimeUnit
        this.sizeTotal = this.sizes.reduce((a, b) => a + b, 0)
        this.sectionStarts = []
        this.linearSections = []
        let start = 0
        for (const [index, size] of this.sizes.entries()) {
            this.sectionStarts.push(start)
            if (size > 0) this.linearSections.push({ index, start, end: start + size, size })
            start += size
        }
    }
    // get progress given index of and fractions within a section
    getProgress(index, fractionInSection, pageFraction = 0, visibleEndIndex = index) {
        const { sizes, sizePerLoc, sizePerTimeUnit, sizeTotal } = this
        if (!Number.isInteger(index) || index < 0 || index >= Math.max(1, sizes.length)
            || !Number.isFinite(fractionInSection) || !Number.isFinite(pageFraction)) return null
        const sizeInSection = sizes[index] ?? 0
        const sizeBefore = this.sectionStarts[index] ?? 0
        const start = clampFraction(fractionInSection)
        const end = Math.min(1, start + clampFraction(pageFraction))
        const size = sizeBefore + start * sizeInSection
        // A fixed-layout spread can show two sections. Keep the selected
        // section as the bookmark, but measure completion through both pages.
        const nextSize = Number.isInteger(visibleEndIndex) && visibleEndIndex > index && sizes[visibleEndIndex] > 0
            ? this.sectionStarts[visibleEndIndex] + sizes[visibleEndIndex]
            : sizeBefore + end * sizeInSection
        // Fractional page widths can put a location one rounding error
        // below an exact boundary. Use the same tolerance as getSection.
        const locationAt = offset => {
            const location = offset / sizePerLoc
            return Math.floor(location + Number.EPSILON * location * 4)
        }
        const remainingTotal = sizeTotal - size
        const remainingSection = (1 - start) * sizeInSection
        return {
            fraction: sizeTotal > 0 ? nextSize / sizeTotal : 0,
            section: {
                current: index,
                total: sizes.length,
            },
            location: {
                current: locationAt(size),
                next: locationAt(nextSize),
                total: Math.ceil(sizeTotal / sizePerLoc),
            },
            time: {
                section: remainingSection / sizePerTimeUnit,
                total: remainingTotal / sizePerTimeUnit,
            },
        }
    }
    // the inverse of `getProgress`
    // get index of and fraction in section based on total fraction
    getSection(fraction) {
        const { linearSections, sizeTotal } = this
        if (linearSections.length === 0 || sizeTotal <= 0) return [0, 0]

        const normalizedFraction = clampFraction(fraction)
        if (normalizedFraction <= 0) return [linearSections[0].index, 0]
        if (normalizedFraction >= 1) {
            return [linearSections[linearSections.length - 1].index, 1]
        }

        const target = normalizedFraction * sizeTotal
        const boundaryEpsilon = Number.EPSILON * Math.max(1, sizeTotal) * 4
        let lowerBound = 0
        let upperBound = linearSections.length
        while (lowerBound < upperBound) {
            const middle = lowerBound + Math.floor((upperBound - lowerBound) / 2)
            if (linearSections[middle].end > target + boundaryEpsilon) upperBound = middle
            else lowerBound = middle + 1
        }

        const section = linearSections[Math.min(lowerBound, linearSections.length - 1)]
        const fractionInSection = Math.max(0, Math.min(1, (target - section.start) / section.size))
        return [section.index, fractionInSection]
    }
}
