const clampedFiniteFraction = value => {
    if (typeof value !== 'number' || !Number.isFinite(value)) return null
    return Math.max(0, Math.min(1, value))
}

export const ebookProgressFractionForRelocate = ({
    relocateFraction,
    authoritativeFraction,
}) => clampedFiniteFraction(relocateFraction) ?? clampedFiniteFraction(authoritativeFraction)

// Crossing the spine boundary uses navigation. Require the paginator's turn
// direction so a TOC jump, restored location or layout change is never a turn.
export const isForwardEbookPageTurn = location =>
    (location?.reason === 'page' || location?.reason === 'navigation')
    && location?.pageTurnDirection === 'forward'
