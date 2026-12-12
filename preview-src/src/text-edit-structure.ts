// Preview text editing (docs/preview-text-editing-design.md §2.10): the source edits that
// change which blocks there are. Return splits a block or starts one, Shift-Return breaks
// a line, Backspace at the start of a block joins it to the one before, and deleting a
// block's last character removes it. A plan is accepted only when the edited source
// parses to the blocks it was planned to make, with the text they are to show, and to
// nothing else that differs. text-edit-structure-keys.ts shows the plans in the page.

import {
  type Unit,
  blockOf,
  cutsAt,
  endOf,
  isLoose,
  keyOf,
  linePrefix,
  lineStartGuards,
  nextMarker,
  renumberedTail,
  startOf,
  unitOf,
} from "./text-edit-blocks";
import type { BlockKey } from "./text-edit-dom";
import { type BlockTextModel, modelIn } from "./text-edit-plan";
import {
  type EditScope,
  type SourceNode,
  collectRuns,
  findSourceBlock,
  islandList,
  nodeFields,
  outline,
  parseScope,
} from "./text-edit-source";

/**
 * A block that is in the page without text. Markdown has no empty paragraph, so the block
 * Return starts, and the paragraph whose last character was deleted, are not in the
 * source: their first text writes them. A heading or a list item left without text keeps
 * its marker in the source, and its first text goes after the marker.
 */
export interface PendingBlock {
  scope: EditScope;
  /** Where the block's text goes: an offset in the scope's source. */
  at: number;
  /** What the source gets before the block's text and after it: line endings, the prefix
   * of the lines of what the block is in, a list marker. */
  lead: string;
  trail: string;
  kind: Unit["kind"];
  /** Whether the source has the block's marker, and only its text is to come. */
  inside: boolean;
  /** Whether the preview wraps the text of the item in a paragraph. */
  loose: boolean;
  /** The source after `at` that is written again with the block: the numbers of the items
   * after a new one. */
  tail?: { end: number; text: string };
  /** For an item at the end of its list: the paragraph after the list that Return in the
   * empty item makes of it. */
  leaving?: PendingBlock;
}

interface SourceEdit {
  /** UTF-16 range of the document and its replacement. */
  offset: number;
  length: number;
  replacement: string;
}

export type StructurePlan =
  | (SourceEdit & {
      kind: "edit";
      /** The block the caret is in after the edit, and the caret's place in its text. */
      model: BlockTextModel;
      caret: number;
      preferredRun?: number;
      /** The text left in the block the caret was in, when the caret is in another now. */
      stays?: string;
      /** For a block written before the source at the edit's offset: where in the
       * replacement that source goes on. The block it starts is on a later line then. */
      rest?: number;
    })
  /** Nothing is written yet: the page gets an empty block. After the block Return was in,
   * the caret goes into it; before it, the caret stays at the start of the block's text. */
  | { kind: "pending"; block: PendingBlock; side: "after" | "before" }
  /** The block's text is gone from the source, and the block stays in the page, empty. */
  | (SourceEdit & { kind: "removed"; block: PendingBlock })
  /** What was left of an empty block is gone from the source, and the block from the page. */
  | (SourceEdit & { kind: "dropped" })
  | { kind: "rejected"; reason: string };

const rejected = (reason: string): StructurePlan => ({ kind: "rejected", reason });

interface Parsed {
  scope: EditScope;
  tree: SourceNode;
}

function parse(scope: EditScope, source = scope.source): Parsed | undefined {
  const next = source === scope.source ? scope : { ...scope, source };
  try {
    return { scope: next, tree: parseScope(next) };
  } catch {
    return undefined;
  }
}

function replaced(source: string, from: number, to: number, replacement: string): string {
  return source.slice(0, from) + replacement + source.slice(to);
}

/** What `block` shows of its own text. As in `modelIn`, a soft line break's CR LF or CR
 * shows as LF, and with `preserve` as a `<br>`, outside the text. */
function ownText(block: SourceNode, scope: EditScope): string {
  let text = "";
  collectRuns(block, (node) => {
    const value = (node.value ?? "").replace(/\r\n?/g, "\n");
    text += scope.lineBreaks === "preserve" ? value.replaceAll("\n", "") : value;
  });
  return text;
}

/** The line endings and line prefix that start a block after `unit`, among its siblings. */
function leadAfter(unit: Unit, scope: EditScope): string {
  const source = scope.source;
  if (unit.kind !== "item") {
    const prefix = linePrefix(source, startOf(unit.content));
    return `${scope.eol}${prefix.trimEnd()}${scope.eol}${prefix}`;
  }
  const prefix = linePrefix(source, startOf(unit.node));
  const marker = nextMarker(source.slice(startOf(unit.node), startOf(unit.content)));
  return `${scope.eol}${unit.parent.spread === true ? `${prefix.trimEnd()}${scope.eol}` : ""}${prefix}${marker}`;
}

/** The numbers of the items after `unit`, counted on from the item a Return adds. */
function tailAfter(unit: Unit, source: string, from: number): PendingBlock["tail"] {
  if (unit.kind !== "item") return undefined;
  const number = /^\d{1,9}/.exec(source.slice(startOf(unit.node), startOf(unit.node) + 9));
  const index = (unit.parent.children ?? []).indexOf(unit.node);
  return number ? renumberedTail(source, unit.parent, index, Number(number[0]) + 2, from) : undefined;
}

/**
 * Return with the caret at `caret` of the block's own text. With text on both sides the
 * block is split: a paragraph into two, a heading into a heading and a paragraph, a list
 * item into two items. At the end of the text nothing is written and the page gets an
 * empty block after the block; at its start, an empty block before it.
 */
export function planReturn(model: BlockTextModel, caret: number, preferredRun?: number): StructurePlan {
  const before = parse(model.scope);
  const block = before && findSourceBlock(before.tree, model.key, model.scope.line);
  const unit = before && block && unitOf(before.tree, block, model.scope.source);
  if (!before || !block || !unit || unit.content.position?.start.line !== unit.node.position?.start.line) {
    return rejected("Return does not split this block");
  }
  const source = model.scope.source;
  const inline = unit.content.children ?? [];
  const first = startOf(inline[0] ?? unit.content);
  const last = endOf(inline[inline.length - 1] ?? unit.content);
  // A closing sequence of `#` would be text of the paragraph a heading's end became.
  if (unit.kind === "heading" && last !== endOf(unit.node)) return rejected("the heading has a closing sequence");
  const cuts = cutsAt(model, block, caret, preferredRun);
  const lead = leadAfter(unit, model.scope);
  if (cuts.length > 0 && cuts.every((cut) => cut.to >= last)) {
    const pending = pendingAfter(unit, before, lead);
    // An empty block that could not be written would be a dead end.
    return planFill(pending, "x").kind === "edit"
      ? { kind: "pending", block: pending, side: "after" }
      : rejected("no block can follow this one");
  }
  if (cuts.length > 0 && cuts.every((cut) => cut.from <= first)) return pendingBefore(unit, before);

  for (const cut of cuts) {
    // Nothing would stay before the cut, or nothing would move.
    if (cut.from <= first || cut.to >= last) continue;
    for (const { skip, guard } of cut.open ? [{ skip: 0, guard: "" }] : lineStartGuards(source.slice(cut.to, cut.to + 12))) {
      const tail = tailAfter(unit, source, cut.to + skip);
      const edit = {
        from: cut.from,
        to: tail?.end ?? cut.to + skip,
        replacement: `${cut.close}${lead}${cut.open}${guard}${tail?.text ?? ""}`,
      };
      const plan = splitAs(model, before, unit, block, edit, cut.stays, cut.moves);
      if (plan) return plan;
    }
  }
  return rejected("no source edit splits the block here");
}

function splitAs(
  model: BlockTextModel, before: Parsed, unit: Unit, block: SourceNode,
  edit: { from: number; to: number; replacement: string }, stays: string, moves: string,
): StructurePlan | undefined {
  const scope = model.scope;
  const after = parse(scope, replaced(scope.source, edit.from, edit.to, edit.replacement));
  const kept = after && findSourceBlock(after.tree, model.key, scope.line);
  const keptUnit = after && kept && unitOf(after.tree, kept, after.scope.source);
  if (!after || !kept || !keptUnit || keptUnit.kind !== unit.kind) return undefined;
  const siblings = keptUnit.parent.children ?? [];
  const added = siblings[siblings.indexOf(keptUnit.node) + 1];
  const addedUnit = added && unitOf(after.tree, added, after.scope.source);
  if (!added || !addedUnit || addedUnit.kind !== (unit.kind === "item" ? "item" : "paragraph")) return undefined;
  if (nodeFields(keptUnit.node) !== nodeFields(unit.node) || !sameItemKind(unit, addedUnit)) return undefined;

  const addedBlock = blockOf(addedUnit);
  const islands = [...islandList(kept), ...islandList(addedBlock)].join(",");
  if (islands !== islandList(block).join(",")) return undefined;
  if (outline(before.tree, new Set([unit.node])) !== outline(after.tree, new Set([keptUnit.node, addedUnit.node]))) return undefined;
  if (!modelIn(after.scope, after.tree, model.key, stays)) return undefined;
  const moved = modelIn(after.scope, after.tree, keyOf(after.tree, addedBlock, scope.line), moves);
  return moved && {
    kind: "edit",
    offset: scope.offset + edit.from,
    length: edit.to - edit.from,
    replacement: edit.replacement,
    model: moved,
    caret: 0,
    stays,
  };
}

/** An item made from another has its kind: a task item makes an unchecked one. */
function sameItemKind(from: Unit, made: Unit): boolean {
  if (from.kind !== "item") return true;
  const checked = from.node.checked;
  return (made.node.checked ?? null) === (checked === true ? false : checked ?? null);
}

function pendingAfter(unit: Unit, parsed: Parsed, lead: string): PendingBlock {
  const { scope } = parsed;
  const at = endOf(unit.node);
  const block: PendingBlock = {
    scope,
    at,
    lead,
    trail: "",
    kind: unit.kind === "item" ? "item" : "paragraph",
    inside: false,
    loose: unit.kind === "item" && isLoose(unit.parent),
    tail: tailAfter(unit, scope.source, at),
  };
  const items = unit.parent.children ?? [];
  if (unit.kind === "item" && items[items.length - 1] === unit.node) {
    const prefix = linePrefix(scope.source, startOf(unit.parent));
    const lead = `${scope.eol}${prefix.trimEnd()}${scope.eol}${prefix}`;
    block.leaving = { scope, at, lead, trail: "", kind: "paragraph", inside: false, loose: false };
  }
  return block;
}

/** Return at the start of a block: a paragraph before a paragraph or heading, and an item
 * with the item's marker before an item, which is numbered on with the items after it. */
function pendingBefore(unit: Unit, parsed: Parsed): StructurePlan {
  const { scope } = parsed;
  const source = scope.source;
  const at = startOf(unit.node);
  const prefix = linePrefix(source, at);
  const item = unit.kind === "item";
  const index = (unit.parent.children ?? []).indexOf(unit.node);
  const number = item ? /^\d{1,9}/.exec(source.slice(at, at + 9)) : null;
  const block: PendingBlock = {
    scope,
    at,
    lead: item ? source.slice(at, startOf(unit.content)).replace(/\[[xX]\]/, "[ ]") : "",
    trail: `${scope.eol}${!item || unit.parent.spread === true ? `${prefix.trimEnd()}${scope.eol}` : ""}${prefix}`,
    kind: item ? "item" : "paragraph",
    inside: false,
    loose: item && isLoose(unit.parent),
    tail: number ? renumberedTail(source, unit.parent, index - 1, Number(number[0]) + 1, at) : undefined,
  };
  // A paragraph's line right before the block (a heading needs no blank line after one)
  // would take in the new paragraph: a blank line goes before it then. The scope has that
  // line, as it runs back to a blank line.
  for (const pending of item ? [block] : [block, { ...block, lead: `${scope.eol}${prefix}` }]) {
    if (planFill(pending, "x").kind === "edit") return { kind: "pending", block: pending, side: "before" };
  }
  return rejected("no block can go before this one");
}

const asciiPunctuation = /[!-/:-@[-`{-~]/;

/** Ways to write `text` at the start of a line: as it is, guarded at its start, and with
 * all its punctuation escaped. */
function lineStartTexts(text: string): string[] {
  const written = lineStartGuards(text).map(({ skip, guard }) => guard + text.slice(skip));
  written.push(text.replace(new RegExp(asciiPunctuation.source, "g"), "\\$&"));
  return written.filter((value, index) => written.indexOf(value) === index);
}

/** The first text of a pending block: the block is written with it. */
export function planFill(pending: PendingBlock, text: string): StructurePlan {
  const { scope, at, lead } = pending;
  const before = parse(scope);
  if (!before || text === "" || /[\r\n]/.test(text)) return rejected("no text to start the block with");
  for (const candidate of lineStartTexts(text)) {
    const replacement = `${lead}${candidate}${pending.trail}${pending.tail?.text ?? ""}`;
    const end = pending.tail?.end ?? at;
    const after = parse(scope, replaced(scope.source, at, end, replacement));
    const made = after && unitStartingAt(after, at + lead.length, pending.kind);
    if (!after || !made) continue;
    // All that is new is the block, or its text where the source had its marker.
    const added = !pending.inside ? [made.node] : made.kind === "heading" ? made.node.children ?? [] : [made.content];
    if (outline(before.tree, new Set()) !== outline(after.tree, new Set(), new Set(added))) continue;
    const block = blockOf(made);
    const model = islandList(block).length === 0 && modelIn(after.scope, after.tree, keyOf(after.tree, block, scope.line), text);
    // A trail is what goes between the block and the source after it, which it is written before.
    const rest = pending.trail === "" ? {} : { rest: lead.length + candidate.length + pending.trail.length };
    if (model) return { kind: "edit", offset: scope.offset + at, length: end - at, replacement, model, caret: text.length, ...rest };
  }
  return rejected("no source edit starts a block with this text");
}

/** The unit of `kind` whose text starts at `offset` of the source. */
function unitStartingAt(parsed: Parsed, offset: number, kind: Unit["kind"]): Unit | undefined {
  let found: Unit | undefined;
  const visit = (node: SourceNode) => {
    if (found || startOf(node) > offset || endOf(node) < offset) return;
    const content = node.type === "heading" ? node.children?.[0] : node;
    if ((node.type === "paragraph" || node.type === "heading") && content && startOf(content) === offset) {
      const unit = unitOf(parsed.tree, node, parsed.scope.source);
      if (unit?.kind === kind) found = unit;
    }
    (node.children ?? []).forEach(visit);
  };
  visit(parsed.tree);
  return found;
}

const breakIsland = '{type:"break"[]}';

/**
 * Shift-Return at `caret` of the block's own text: a hard line break, written as a
 * backslash before the line ending. The blanks around the caret go, as they would not
 * show at the end and the start of a line. At the end of the text there is nothing for a
 * break to come before, so the break is planned with `typed`, the text typed after it.
 */
export function planBreak(model: BlockTextModel, caret: number, preferredRun?: number, typed = ""): StructurePlan {
  const scope = model.scope;
  const source = scope.source;
  const before = parse(scope);
  const block = before && findSourceBlock(before.tree, model.key, scope.line);
  const content = block?.type === "paragraph" ? block : block?.type === "listItem" ? block.children?.[0] : undefined;
  if (!block || content?.type !== "paragraph") return rejected("a line cannot be broken in this block");
  const cuts = cutsAt(model, block, caret, preferredRun);
  const atEnd = cuts.length > 0 && cuts.every((cut) => cut.to >= endOf(content));
  if (cuts.length === 0 || atEnd !== (typed !== "")) return rejected("a break needs text after it, typed or there already");
  const line = `\\${scope.eol}${linePrefix(source, startOf(content))}`;
  const islands = islandList(block);

  const accept = (from: number, to: number, replacement: string, stays: string, moves: string): StructurePlan | undefined => {
    const text = stays + typed + moves;
    const after = parse(scope, replaced(source, from, to, replacement));
    const made = after && findSourceBlock(after.tree, model.key, scope.line);
    const next = after && modelIn(after.scope, after.tree, model.key, text);
    if (!made || !next || next.outside !== model.outside) return undefined;
    // The block's islands are what they were, with one break more.
    const found = islandList(made);
    const index = found.findIndex((island, position) => island !== islands[position]);
    if (found[index] !== breakIsland || [...found.slice(0, index), ...found.slice(index + 1)].join(",") !== islands.join(",")) {
      return undefined;
    }
    // The caret is in the run after the break, at the start of its line or after `typed`.
    const run = next.runs.findIndex((candidate) => candidate.textStart === stays.length && startOf(candidate.node) >= from + line.length);
    return {
      kind: "edit", offset: scope.offset + from, length: to - from, replacement, model: next,
      caret: stays.length + typed.length, preferredRun: run < 0 ? undefined : run,
    };
  };

  for (const cut of cuts) {
    if (cut.from <= startOf(content)) continue;
    if (atEnd) {
      for (const candidate of lineStartTexts(typed)) {
        const plan = accept(cut.from, endOf(content), line + candidate, cut.stays, "");
        if (plan) return plan;
      }
      continue;
    }
    for (const { skip, guard } of lineStartGuards(source.slice(cut.to, cut.to + 12))) {
      const plan = accept(cut.from, cut.to + skip, line + guard, cut.stays, cut.moves);
      if (plan) return plan;
    }
  }
  return rejected("no source edit breaks the line here");
}

/**
 * Backspace at the start of the paragraph `key` names: its text joins the paragraph or
 * heading before it. `scope` has the block before it (`scopeForBlock` with a neighbour).
 */
export function planJoin(scope: EditScope, key: BlockKey): StructurePlan {
  const source = scope.source;
  const before = parse(scope);
  const block = before && findSourceBlock(before.tree, key, scope.line);
  const unit = before && block && unitOf(before.tree, block, source);
  if (!before || !block || unit?.kind !== "paragraph") return rejected("only a paragraph joins the block before it");
  const siblings = unit.parent.children ?? [];
  const previous = siblings[siblings.indexOf(block) - 1];
  const target = previous && unitOf(before.tree, previous, source);
  const last = previous?.children?.[previous.children.length - 1];
  if (!previous || !last || !target || target.kind === "item" || target.node !== previous) {
    return rejected("the block before is not a paragraph or a heading");
  }
  const targetKey = keyOf(before.tree, previous, scope.line);
  const stays = ownText(previous, scope);
  const text = stays + ownText(block, scope);
  const islands = [...islandList(previous), ...islandList(block)].join(",");
  const from = endOf(last);
  const to = startOf(block);
  // As it is; then with the character after the seam escaped, the one before it, or both.
  const head = asciiPunctuation.test(source[to] ?? "") ? "\\" : "";
  const tailEscapes = last.type === "text" && asciiPunctuation.test(source[from - 1] ?? "") && source[from - 2] !== "\\";
  const seams = [{ from, replacement: "" }];
  if (head) seams.push({ from, replacement: head });
  if (tailEscapes) {
    seams.push({ from: from - 1, replacement: `\\${source[from - 1]}` });
    if (head) seams.push({ from: from - 1, replacement: `\\${source[from - 1]}${head}` });
  }
  for (const seam of seams) {
    const after = parse(scope, replaced(source, seam.from, to, seam.replacement));
    const joined = after && findSourceBlock(after.tree, targetKey, scope.line);
    const model = after && joined && modelIn(after.scope, after.tree, targetKey, text);
    if (!after || !joined || !model || nodeFields(joined) !== nodeFields(previous)) continue;
    if (islandList(joined).join(",") !== islands) continue;
    if (outline(before.tree, new Set([previous, block])) !== outline(after.tree, new Set([joined]))) continue;
    const run = model.runs.findIndex((candidate) => candidate.textStart <= stays.length && stays.length < candidate.textEnd);
    return {
      kind: "edit", offset: scope.offset + seam.from, length: to - seam.from, replacement: seam.replacement,
      model, caret: stays.length, preferredRun: run < 0 ? undefined : run,
    };
  }
  return rejected("no source edit joins the blocks");
}

/**
 * The block `key` names is left without text. A paragraph goes from the source with the
 * line endings before it, and stays in the page as a pending block. A heading or a list
 * item keeps its marker in the source and loses its text, as does a paragraph that cannot
 * go without changing what is around it. Where the marker cannot stay (a task item's box
 * needs text after it), the heading or item goes whole. `scope` has the block's
 * neighbours.
 */
export function planRemove(scope: EditScope, key: BlockKey): StructurePlan {
  const source = scope.source;
  const before = parse(scope);
  const block = before && findSourceBlock(before.tree, key, scope.line);
  const unit = before && block && unitOf(before.tree, block, source);
  if (!before || !unit) return rejected("the block cannot be left empty");
  const removal = (from: number, to: number, gone: SourceNode[], pending: Pick<PendingBlock, "at" | "lead" | "trail" | "inside">) => {
    const after = parse(scope, replaced(source, from, to, ""));
    if (!after || outline(before.tree, new Set(), new Set(gone)) !== outline(after.tree, new Set())) return undefined;
    const left: PendingBlock = { ...pending, scope: after.scope, kind: unit.kind, loose: unit.kind === "item" && isLoose(unit.parent) };
    // Its next text must be able to write it back.
    return planFill(left, "x").kind === "edit"
      ? { kind: "removed" as const, offset: scope.offset + from, length: to - from, replacement: "", block: left }
      : undefined;
  };

  const whole = () => {
    const siblings = unit.parent.children ?? [];
    const index = siblings.indexOf(unit.node);
    const [previous, next] = [siblings[index - 1], siblings[index + 1]];
    const from = previous ? endOf(previous) : startOf(unit.node);
    const to = previous ? endOf(unit.node) : next ? startOf(next) : undefined;
    return to === undefined ? undefined : removal(from, to, [unit.node], {
      at: from,
      lead: source.slice(from, startOf(unit.content)),
      trail: previous ? "" : source.slice(endOf(unit.node), to),
      inside: false,
    });
  };
  const textOnly = () => {
    const inline = unit.kind === "heading" ? unit.node.children ?? [] : [unit.content];
    const from = startOf(inline[0] ?? unit.content);
    return removal(from, endOf(inline[inline.length - 1] ?? unit.content), inline, { at: from, lead: "", trail: "", inside: true });
  };
  const plan = unit.kind === "paragraph" ? whole() ?? textOnly() : textOnly() ?? whole();
  return plan ?? rejected("removing the block would change what is around it");
}

/**
 * Backspace in a heading or list item that has only its marker left: the marker goes
 * too. A block that is in the page only needs no edit to be dropped.
 */
export function planDrop(pending: PendingBlock): StructurePlan {
  const { scope, at } = pending;
  const source = scope.source;
  const before = parse(scope);
  const type = pending.kind === "heading" ? "heading" : pending.kind === "item" ? "listItem" : undefined;
  if (!before || !pending.inside || !type) return rejected("the block has nothing left in the source");
  let found: { node: SourceNode; parent: SourceNode } | undefined;
  const visit = (parent: SourceNode) => {
    for (const node of parent.children ?? []) {
      if (startOf(node) > at) continue;
      // The marker is on the line of the text it was left without.
      if (node.type === type && (node.children ?? []).length === 0 && !/[\r\n]/.test(source.slice(startOf(node), at))) found = { node, parent };
      visit(node);
    }
  };
  visit(before.tree);
  if (!found) return rejected("the empty block is not in the source");
  const siblings = found.parent.children ?? [];
  const index = siblings.indexOf(found.node);
  const [previous, next] = [siblings[index - 1], siblings[index + 1]];
  const range = previous ? { from: endOf(previous), to: Math.max(endOf(found.node), at) }
    : next ? { from: startOf(found.node), to: startOf(next) } : undefined;
  const after = range && parse(scope, replaced(source, range.from, range.to, ""));
  if (!range || !after || outline(before.tree, new Set(), new Set([found.node])) !== outline(after.tree, new Set())) {
    return rejected("removing the block would change what is around it");
  }
  return { kind: "dropped", offset: scope.offset + range.from, length: range.to - range.from, replacement: "" };
}
