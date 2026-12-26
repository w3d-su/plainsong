// Preview text editing (docs/preview-text-editing-design.md §2.5): the chain of source edits
// the page sends, and the document's source as the page believes it is after them. Only a
// render Swift names after the chain shows its edits; any other render starts a new chain.

import type { PreviewFileKind, RenderPayload, TextEditUndoStep, TextEditedPayload } from "./bridge";
import { type PreviewLineBreaks, previewLineBreaks } from "./line-breaks";
import type { SourceEdit } from "./text-edit-active";
import type { BlockKey } from "./text-edit-dom";
import { type EditScope, type SourceNode, type SourceRegion, neighboursIn, parseSource, scopeForBlock } from "./text-edit-source";

export interface ChainHost {
  /** The rendered segment of `source` that has `line`, when there is one. */
  region(source: string, line: number): SourceRegion | undefined;
  post(payload: TextEditedPayload): void;
}

/** An edit the page shows and the last render's line numbers do not. */
interface Unrendered {
  sequence: number;
  offset: number;
  length: number;
  replacement: string;
  /** A block written before the line that starts at `from`: the source of that line is on
   * the line that starts at `to` now. */
  moved?: { from: number; to: number };
}

/** The edits sent since the last render that showed a change the preview did not make. */
interface Chain {
  renderID: number;
  version: number;
  posted: number;
}

export class SourceChain {
  private chain: Chain | undefined;
  /** The document's source as the preview believes it is: the chain's render and edits. */
  private shadow = "";
  /** The source of the last render patched, whose lines the page's `data-line`s count, and
   * the chain's edits after it, which the page shows and its line numbers do not. */
  private rendered = "";
  private unrendered: Unrendered[] = [];
  private fileKind: PreviewFileKind = "md";
  /** How the patched page shows a soft line break, which decides the blocks' own text. */
  private shownBreaks: PreviewLineBreaks = "standard";

  constructor(private readonly host: ChainHost) {}

  get started(): boolean {
    return this.chain !== undefined;
  }

  get hasUnrenderedEdits(): boolean {
    return this.unrendered.length !== 0;
  }

  get lineBreaks(): PreviewLineBreaks {
    return this.shownBreaks;
  }

  /** A render of an edit the page has since built on. The page already shows more than
   * it, and the render of the chain's last edit follows, so it is not shown: patching it
   * would take other blocks back to an earlier text. */
  isSuperseded(payload: RenderPayload): boolean {
    const chain = this.chain;
    const name = payload.textEdit;
    return !!chain && !!name && payload.fileKind === this.fileKind
      && name.renderID === chain.renderID && name.sequence < chain.posted;
  }

  /** Only a render Swift names after the chain shows its edits. The same text without a
   * name can be another document's, or the editor's change and its undo. */
  isOwn(payload: RenderPayload): boolean {
    const chain = this.chain;
    const name = payload.textEdit;
    if (!chain || !name || payload.fileKind !== this.fileKind) return false;
    if (name.renderID !== chain.renderID || name.sequence > chain.posted) return false;
    return name.sequence < chain.posted || payload.text === this.shadow;
  }

  /** After a render is patched. A render that was not the chain's (`own`) starts a new one. */
  patched(payload: RenderPayload, own: boolean): void {
    this.rendered = payload.text;
    this.shownBreaks = previewLineBreaks(payload.lineBreaks);
    const sequence = own ? payload.textEdit?.sequence ?? 0 : Number.POSITIVE_INFINITY;
    this.unrendered = this.unrendered.filter((edit) => edit.sequence > sequence);
    if (own) return;
    this.chain = { renderID: payload.renderID, version: payload.version, posted: 0 };
    this.shadow = payload.text;
    this.fileKind = payload.fileKind;
  }

  /** The page shows another source than the document's: no edit can be planned on it. */
  stop(): void {
    this.chain = undefined;
  }

  /** Sends `edit` as the chain's next. Typing leaves out the undo step (protocol 12). */
  send(edit: SourceEdit, undoStep?: TextEditUndoStep): void {
    const chain = this.chain;
    if (!chain) return;
    chain.posted += 1;
    this.host.post({
      renderID: chain.renderID,
      version: chain.version,
      sequence: chain.posted,
      offset: edit.offset,
      length: edit.length,
      replacement: edit.replacement,
      expected: this.shadow.slice(edit.offset, edit.offset + edit.length),
      ...(undoStep ? { undoStep } : {}),
    });
    const moved = edit.rest === undefined ? undefined
      : { from: lineStartBefore(this.shadow, edit.offset), to: edit.offset + lineStartBefore(edit.replacement, edit.rest) };
    this.shadow = this.shadow.slice(0, edit.offset) + edit.replacement + this.shadow.slice(edit.offset + edit.length);
    this.unrendered.push({ sequence: chain.posted, offset: edit.offset, length: edit.length, replacement: edit.replacement, moved });
  }

  /**
   * The scope of the block `key` names, with `neighbours` blocks on each side, which a join
   * or a removal changes too. It is found in the block's rendered segment, with the segment
   * beside it when a neighbour is there, and in the whole document when the render was not
   * cut into segments.
   */
  scope(key: BlockKey, neighbours = 0): EditScope | undefined {
    if (!this.chain) return undefined;
    const found = neighbours > 0 ? this.regionWithNeighbours(key, neighbours) : { region: this.region(key.line), tree: undefined };
    const region = found?.region ?? { source: this.shadow, offset: 0, line: 1 };
    const scope = scopeForBlock(this.fileKind, region, key, found?.region && found.tree, neighbours);
    return scope && { ...scope, lineBreaks: this.shownBreaks };
  }

  /** The segment of `key`'s block, and the one before or after it when that has a block
   * the scope needs. Two segments side by side parse as the document does: each starts
   * where nothing continues from before. */
  private regionWithNeighbours(key: BlockKey, neighbours: number): { region: SourceRegion; tree: SourceNode } | undefined {
    let region = this.region(key.line);
    for (let joined = 0; region && joined < 2; joined++) {
      let tree: SourceNode;
      try {
        tree = parseSource(this.fileKind, region.source);
      } catch {
        return undefined;
      }
      const sides = neighboursIn(tree, key, region.line, neighbours);
      if (!sides) return undefined;
      const end = region.offset + region.source.length;
      const before = !sides.before && region.offset > 0 ? this.region(region.line - 1) : region;
      const after = !sides.after && end < this.shadow.length ? this.region(lineOf(this.shadow, end)) : region;
      if (before === region && after === region) return { region, tree };
      if (!before || !after) return undefined;
      const from = before === region ? region.offset : before.offset;
      const to = after === region ? end : after.offset + after.source.length;
      if ((before !== region && before.offset + before.source.length !== region.offset) || (after !== region && after.offset !== end)) {
        return undefined;
      }
      region = { source: this.shadow.slice(from, to), offset: from, line: before.line };
    }
    return undefined;
  }

  /**
   * The segment of the last render that has `line` of the shadow, with the chain's edits
   * since then in it. An edit is accepted only when it changes nothing around the blocks it
   * was planned in, so the segment's bounds are still block bounds unless an edit reached
   * one. Text an edit wrote at a bound is in the segment after it, which it starts. Undefined
   * when an edit reached a bound from either side, or the render was not cut.
   */
  private region(line: number): SourceRegion | undefined {
    if (this.unrendered.length === 0) return this.host.region(this.shadow, line);
    let offset = lineStart(this.shadow, line);
    if (offset === undefined) return undefined;
    // Back to the last render's text, undoing the edits from the last.
    for (const edit of [...this.unrendered].reverse()) {
      const written = edit.offset + edit.replacement.length;
      if (written <= offset) offset -= edit.replacement.length - edit.length;
      else if (edit.offset < offset) offset = edit.offset;
    }
    const found = this.host.region(this.rendered, lineOf(this.rendered, offset));
    if (!found) return undefined;
    let from = found.offset;
    let to = found.offset + found.source.length;
    // The document's end is no bound: what is written there is the last segment's.
    const last = to === this.rendered.length;
    for (const edit of this.unrendered) {
      const delta = edit.replacement.length - edit.length;
      const end = edit.offset + edit.length;
      if (end < from) {
        // Before the segment.
        from += delta;
        to += delta;
      } else if (edit.offset > to || (edit.offset === to && !last)) {
        // After it, or the next segment's from its start.
        continue;
      } else if (edit.offset >= from && (end < to || last)) {
        to += delta;
      } else {
        return undefined;
      }
    }
    return { source: this.shadow.slice(from, to), offset: from, line: lineOf(this.shadow, from) };
  }

  /**
   * `key` with its line in the shadow. The page's line numbers are the last render's, and an
   * edit since that added or removed a line ending moved the lines after it: the line `key`
   * names there can hold another block of the same text. So does a block written before
   * the block, on its line. Undefined when an edit since covers the start of the block's
   * line.
   */
  sourceKey(key: BlockKey): BlockKey | undefined {
    if (this.unrendered.length === 0) return key;
    let offset = lineStart(this.rendered, key.line);
    if (offset === undefined) return undefined;
    for (const edit of this.unrendered) {
      if (edit.moved?.from === offset) {
        offset = edit.moved.to;
        continue;
      }
      if (edit.offset >= offset) continue;
      if (edit.offset + edit.length > offset) return undefined;
      offset += edit.replacement.length - edit.length;
    }
    return { ...key, line: lineOf(this.shadow, offset) };
  }
}

const lineEnding = /\r\n|\r|\n/g;

/** The offset at which 1-based `line` of `text` starts, its lines ended as the parser ends
 * them. Undefined past the last line. */
function lineStart(text: string, line: number): number | undefined {
  if (line === 1) return 0;
  let count = 1;
  for (const match of text.matchAll(lineEnding)) {
    count += 1;
    if (count === line) return match.index + match[0].length;
  }
  return undefined;
}

/** The offset at which the line `offset` of `text` is on starts. */
function lineStartBefore(text: string, offset: number): number {
  return offset === 0 ? 0 : Math.max(text.lastIndexOf("\n", offset - 1), text.lastIndexOf("\r", offset - 1)) + 1;
}

/** The 1-based line of `text` that `offset` is on. */
function lineOf(text: string, offset: number): number {
  return (text.slice(0, offset).match(lineEnding)?.length ?? 0) + 1;
}
