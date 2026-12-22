// Maps a point in the reading pane back to the Markdown it came from, for the
// double-click that puts the editor's caret there. Bundled into preview.js with
// the rest of Web/.
//
// The parser knows which line every block starts on, and `sourceLines` writes
// that onto the block's element. Inside a block the page still carries the
// source's own line breaks — hard-wrapped Markdown keeps them in its text nodes
// — so counting them gives the exact line. Only the column is a guess: the word
// that was clicked, looked for on that line.

import { fold, SKIP } from './find.js'

/** The attribute every rendered block carries its first source line in. */
const ATTRIBUTE = 'data-source-line'

/**
 * Stamps each block token with the source line its text starts on.
 *
 * Lines are counted from 0, as markdown-it counts them. A fence's own first
 * line is the ``` that opens it, so its text starts one line further down.
 *
 * @param {object} state - markdown-it's core state, after block parsing.
 *   Its tokens are mutated in place.
 */
function stamp(state) {
  for (const token of state.tokens) {
    if (!token.block || !token.map || token.nesting < 0) continue
    const first = token.type === 'fence' ? token.map[0] + 1 : token.map[0]
    token.attrSet(ATTRIBUTE, String(first))
  }
}

/**
 * Wraps a renderer rule that drops a token's attributes, so its output carries
 * the source line after all.
 *
 * Two kinds of block are written out without looking at their attributes:
 * markdown-it-texmath renders display maths from a fixed template, and a block
 * of raw HTML is passed through as the author wrote it. The stamp goes into the
 * first tag of either. Raw HTML that does not open with a tag, such as a
 * comment, is left as it is.
 *
 * @param {Function} rule - A markdown-it renderer rule.
 * @returns {Function} The same rule, with the source line on its first element.
 */
function keepingSourceLine(rule) {
  return (tokens, index, options, env, renderer) => {
    const html = rule(tokens, index, options, env, renderer)
    const line = tokens[index].attrGet(ATTRIBUTE)
    if (line === null) return html
    return html.replace(/^(\s*<[a-z][a-z0-9-]*)/i, `$1 ${ATTRIBUTE}="${line}"`)
  }
}

/**
 * A markdown-it plugin that writes each block's first source line onto its
 * element, as `data-source-line`.
 *
 * Use it after markdown-it-texmath, whose display-maths rules it wraps.
 *
 * @param {object} md - The markdown-it instance. Mutated in place.
 */
export function sourceLines(md) {
  md.core.ruler.push('source_lines', stamp)
  for (const name of ['math_block', 'math_block_eqno', 'html_block']) {
    if (md.renderer.rules[name]) md.renderer.rules[name] = keepingSourceLine(md.renderer.rules[name])
  }
}

/**
 * The text a reader sees in a range, without the TeX that KaTeX hides in it.
 *
 * @param {Range} range - Any range in the document.
 * @returns {string} Its visible text, line breaks included.
 */
function visibleText(range) {
  const copy = range.cloneContents()
  for (const hidden of copy.querySelectorAll(SKIP)) hidden.remove()
  return copy.textContent
}

/**
 * How often `word` occurs in `text`, without overlaps.
 *
 * @param {string} text - Where to look.
 * @param {string} word - A non-empty string.
 * @returns {number} The number of occurrences.
 */
function occurrences(text, word) {
  return text.split(word).length - 1
}

/**
 * The source position of a point in the rendered document.
 *
 * @param {Range} range - The word a double-click selected, or a collapsed range
 *   at the pointer when it selected nothing.
 * @returns {{line: number, word: string, before: number} | null} The source
 *   line, counted from 0; the word as rendered, empty when no word was hit; and
 *   how many times that word occurs earlier on the same rendered line, which
 *   tells repeats apart. Null when the point is in nothing that came from the
 *   source.
 */
export function positionOf(range) {
  const node = range.startContainer
  const element = node.nodeType === Node.ELEMENT_NODE ? node : node.parentElement
  const block = element?.closest(`[${ATTRIBUTE}]`)
  if (!block) return null

  const lead = document.createRange()
  lead.setStart(block, 0)
  lead.setEnd(range.startContainer, range.startOffset)
  const text = visibleText(lead)
  // A table row is one source line. The line breaks between its cells are the
  // renderer's formatting, not the author's.
  const lines = block.tagName === 'TR' ? [text] : text.split('\n')

  const word = range.toString().trim()
  const before = word ? occurrences(fold(lines[lines.length - 1]), fold(word)) : 0
  return { line: Number(block.getAttribute(ATTRIBUTE)) + lines.length - 1, word, before }
}
