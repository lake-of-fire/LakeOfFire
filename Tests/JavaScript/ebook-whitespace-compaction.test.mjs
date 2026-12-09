import assert from 'node:assert/strict';
import fs from 'node:fs';
import path from 'node:path';
import test from 'node:test';
import vm from 'node:vm';
import { fileURLToPath } from 'node:url';

const __dirname = path.dirname(fileURLToPath(import.meta.url));
const ebookViewerSourcePath = path.resolve(
    __dirname,
    '../../Sources/LakeOfFireReader/Resources/Resources/foliate-js/ebook-viewer.js'
);
const ebookViewerSource = fs.readFileSync(ebookViewerSourcePath, 'utf8');

function extractNormalizeWhitespaceBlock() {
    const start = ebookViewerSource.indexOf('const manabiElementTextContainsJapanese =');
    const end = ebookViewerSource.indexOf('\nconst isCacheWarmerDocument =', start);
    if (start < 0 || end < 0) {
        throw new Error('Could not locate normalizeManabiSegmentWhitespace block');
    }
    return `${ebookViewerSource.slice(start, end)}\nglobalThis.__normalizeManabiSegmentWhitespace = normalizeManabiSegmentWhitespace;`;
}

function makeFakeDOM() {
    const Node = { ELEMENT_NODE: 1, TEXT_NODE: 3 };
    class FakeNode {
        constructor(nodeType) {
            this.nodeType = nodeType;
            this.parentNode = null;
            this.childNodes = [];
        }
        get firstChild() { return this.childNodes[0] ?? null; }
        get nextSibling() {
            if (!this.parentNode) return null;
            const idx = this.parentNode.childNodes.indexOf(this);
            return idx >= 0 ? (this.parentNode.childNodes[idx + 1] ?? null) : null;
        }
        appendChild(child) {
            child.parentNode = this;
            this.childNodes.push(child);
            return child;
        }
        remove() {
            if (!this.parentNode) return;
            const idx = this.parentNode.childNodes.indexOf(this);
            if (idx >= 0) this.parentNode.childNodes.splice(idx, 1);
            this.parentNode = null;
        }
    }
    class FakeText extends FakeNode {
        constructor(value) {
            super(Node.TEXT_NODE);
            this.nodeValue = value;
        }
        get textContent() { return this.nodeValue; }
    }
    class FakeElement extends FakeNode {
        constructor(tagName) {
            super(Node.ELEMENT_NODE);
            this.localName = tagName.toLowerCase();
            this.tagName = tagName.toUpperCase();
            this.dataset = {};
            this.classList = { contains: () => false };
            this.querySelectorAllCalls = 0;
        }
        get textContent() {
            return this.childNodes.map((child) => child.textContent).join('');
        }
        querySelectorAll() {
            this.querySelectorAllCalls += 1;
            throw new Error('Expected zero nested querySelectorAll calls inside <m-m>');
        }
    }
    return { Node, FakeText, FakeElement };
}

test('normalizeManabiSegmentWhitespace compacts ruby/m-m whitespace and trims m-t/rt without nested querySelectorAll', () => {
    const { Node, FakeText, FakeElement } = makeFakeDOM();
    const body = new FakeElement('body');
    const seg = new FakeElement('m-m');
    const ws1 = new FakeText('  \n  ');
    const ruby = new FakeElement('ruby');
    const ws2 = new FakeText('\t ');
    const mt = new FakeElement('m-t');
    const mtText = new FakeText(' 食べる ');
    mt.appendChild(mtText);
    const rt = new FakeElement('rt');
    const rtText = new FakeText('\nたべる\n');
    rt.appendChild(rtText);
    const ws3 = new FakeText('   ');
    ruby.appendChild(ws2);
    ruby.appendChild(mt);
    ruby.appendChild(rt);
    ruby.appendChild(ws3);
    seg.appendChild(ws1);
    seg.appendChild(ruby);
    body.appendChild(seg);

    const doc = {
        body,
        getElementsByTagName(tag) {
            return tag === 'm-m' ? [seg] : [];
        },
        querySelectorAll() {
            throw new Error('Expected getElementsByTagName reuse instead of doc.querySelectorAll');
        },
    };
    const context = vm.createContext({
        Node,
        isCacheWarmerDocument: () => false,
    });
    vm.runInContext(extractNormalizeWhitespaceBlock(), context);
    context.__normalizeManabiSegmentWhitespace(doc);

    assert.equal(seg.childNodes.length, 1);
    assert.equal(seg.childNodes[0], ruby);
    assert.equal(ruby.childNodes.length, 2);
    assert.equal(mtText.nodeValue, '食べる');
    assert.equal(rtText.nodeValue, 'たべる');
    assert.equal(seg.querySelectorAllCalls, 0);
});
