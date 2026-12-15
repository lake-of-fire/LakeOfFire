// Forked from https://github.com/mozilla/firefox-ios/blob/f0aa52986f0ae7e44d45ede0ff0ef31fa9eb4783/Client/Frontend/Reader/ReaderMode.js

/* This Source Code Form is subject to the terms of the Mozilla Public
 * License, v. 2.0. If a copy of the MPL was not distributed with this
 * file, You can obtain one at http://mozilla.org/MPL/2.0/. */

(function () {
    let isEbook = false;
    try {
        isEbook = window.top?.location?.origin?.startsWith('ebook://') === true;
    } catch (_error) {
        isEbook = false;
    }
    if (isEbook) {
        return;
    }
 
    const inlineWrapperClass = 'mnb-vertical-inline-image-wrapper'
    const inlineWrapperSelector = '#reader-content .' + inlineWrapperClass
    const managedSizing = 'mnbManagedReaderImageSizing'

    // Older cached articles may retain the inline declarations without their
    // dataset markers. Only remove the specific formulas Reader used to write.
    function isLegacyReaderSize(style, property) {
        if (style.getPropertyPriority?.(property) !== 'important') return false
        const value = style.getPropertyValue(property).replace(/\s+/g, '').toLowerCase()
        if (value === 'min(850px,100%)') return true
        if (property !== 'width') return false
        if (/^min\(850px,45%,\d+(?:\.\d+)?px\)$/.test(value)
            || /^min\(\d+(?:\.\d+)?px,850px,\d+(?:\.\d+)?px\)$/.test(value)) return true

        // WebKit folds the two pixel arguments in min(850px, 45%, Npx).
        // Only recognize the reduced form alongside Reader's max-width and
        // a cap produced from an integer image width by the 1.3 multiplier.
        const folded = /^min\((\d+(?:\.\d+)?)px,45%\)$/.exec(value)
        if (!folded || !isLegacyReaderSize(style, 'max-width')) return false
        const pixels = Number(folded[1])
        return pixels === 850 || (pixels < 850 && Number.isInteger(pixels * 10 / 13))
    }

    function clearReaderSizing(img) {
        const managed = img.dataset[managedSizing] === '1' || img.dataset.manabiManagedReaderImageSizing === '1'
            || Object.prototype.hasOwnProperty.call(img.dataset, 'mnbLastCss')
            || Object.prototype.hasOwnProperty.call(img.dataset, 'manabiLastCss')
        for (const property of ['width', 'max-width']) {
            if (managed || isLegacyReaderSize(img.style, property)) img.style.removeProperty(property)
        }
        delete img.dataset[managedSizing]
        delete img.dataset.manabiManagedReaderImageSizing
        delete img.dataset.mnbLastCss
        delete img.dataset.manabiLastCss
    }

    function applyVerticalImageFlow(img) {
        clearReaderSizing(img)
        if (!img.matches('#reader-content img')) return
        img.style.setProperty('border-radius', '6px', 'important')
        let node = img
        while (['PICTURE', 'A'].includes(node.parentElement?.tagName)) {
            const parent = node.parentElement
            if (parent.textContent.trim() || Array.from(parent.children).some(child =>
                child !== node && !(parent.tagName === 'PICTURE' && child.tagName === 'SOURCE'))) return
            node = parent
        }
        const wrapper = node.parentElement
        if (wrapper && wrapper.id !== 'reader-content' && ['P', 'DIV'].includes(wrapper.tagName)
            && wrapper.children.length === 1 && !wrapper.textContent.trim()) {
            wrapper.classList.add(inlineWrapperClass)
        }
    }

    function updateImageMargins(event) {
        var BLOCK_IMAGES_SELECTOR = "#reader-header > img, " +
        "#reader-content p > img:only-child, " +
        "#reader-content p > a:only-child > img:only-child, " +
        "#reader-content div > img:only-child, " +
        "#reader-content div > a:only-child > img:only-child, " +
        "#reader-content > img, " +
        "#reader-content .wp-caption img, " +
        "#reader-content figure img";
        const loadedImage = event?.type === 'load' && event.target?.tagName?.toUpperCase() === 'IMG'
            ? event.target
            : null
        
        if (!document.body?.classList.contains('readability-mode')) {
            return;
        }
        const contentElement = document.getElementById("reader-content");
        if (contentElement === null) {
            return;
        }
        const direction = document.body.dataset?.mnbWritingDirection
        const vertical = direction === 'vertical'
            || (direction !== 'horizontal' && document.body.classList.contains('reader-vertical-writing'))
        if (loadedImage) {
            // A caption may have arrived since the first pass. Recheck this
            // wrapper before the image's load handlers restore the reading position.
            loadedImage.closest?.(inlineWrapperSelector)?.classList.remove(inlineWrapperClass)
        } else {
            document.querySelectorAll(inlineWrapperSelector)
                .forEach(wrapper => wrapper.classList.remove(inlineWrapperClass))
        }
        if (vertical) {
            const selector = '#reader-header > img, #reader-content img'
            if (loadedImage) {
                if (loadedImage.matches(selector)) applyVerticalImageFlow(loadedImage)
            } else {
                document.querySelectorAll(selector).forEach(applyVerticalImageFlow)
            }
            return
        }
        if (loadedImage && !loadedImage.matches(BLOCK_IMAGES_SELECTOR)) {
            return
        }
        
        var contentWidth = contentElement.offsetWidth;
        
        function setImageMargins(img) {
            const imgWidth = img.naturalWidth || img.offsetWidth
            let width = ''
            if (imgWidth < contentWidth * 0.2) {
                width = "min(850px, 45%, " + imgWidth * 1.3 + "px)"
            } else if (imgWidth < contentWidth * 0.5) {
                width = "min(" + contentWidth + "px, 850px, " + imgWidth * 2 + "px)"
            } else if (imgWidth < contentWidth) {
                width = "min(850px, 100%)"
            }
            img.style.setProperty('max-width', 'min(850px, 100%)', 'important')
            if (width) img.style.setProperty('width', width, 'important')
            else if (img.dataset[managedSizing]) img.style.removeProperty('width')
            img.dataset[managedSizing] = '1'
        }

        var candidateImages = loadedImage
            ? [loadedImage]
            : Array.from(document.querySelectorAll(BLOCK_IMAGES_SELECTOR));
        for (var i = candidateImages.length - 1; i >= 0; i--) {
            var img = candidateImages[i];
            if (img.width > 0 || (img === loadedImage && img.naturalWidth > 0)) {
                setImageMargins(img);
            }
        }
    };
    
    var timer;
    function debounce(func){
        return function(event){
            if (timer) clearTimeout(timer);
            timer = setTimeout(func, 250, event);
        };
    }
    
    window.manabiUpdateReadabilityImageMargins = updateImageMargins
    const debouncedUpdateImageMargins = debounce(updateImageMargins);
    
    function initialize() {
        var observer = new MutationObserver(function (mutations) {
            mutations.forEach(function (mutation) {
                // An already decoded image gets no further load event when its
                // publisher appends a caption to the wrapper or its link.
                const target = mutation.target
                if (mutation.addedNodes.length && (target?.classList?.contains(inlineWrapperClass)
                    || target?.tagName === 'A' || target?.tagName === 'PICTURE')
                    && document.body?.classList.contains('readability-mode')) {
                    const wrapper = target.closest(inlineWrapperSelector)
                    if (wrapper?.textContent.trim()) wrapper.classList.remove(inlineWrapperClass)
                }
                mutation.addedNodes.forEach(addedNode => {
                    if (addedNode.tagName?.toUpperCase() === 'IMG' || addedNode.querySelector?.('img')) {
                        debouncedUpdateImageMargins()
                    }
                });
            })
        })
        observer.observe(document.documentElement, {
            attributes: false,
            childList: true,
            subtree: true,
        })
        window.addEventListener('resize', debouncedUpdateImageMargins);
        
        updateImageMargins()
    }

    // Size even newly inserted images before their load handlers resume saved-position recall.
    document.addEventListener('load', event => {
        if (event.target?.tagName?.toUpperCase() === 'IMG') updateImageMargins(event)
    }, true)
    
    if (document.readyState === 'complete') {
        initialize()
    } else {
        document.addEventListener("DOMContentLoaded", function (event) {
            initialize()
        }, false)
    };
})();
