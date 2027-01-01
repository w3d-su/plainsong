import { normalizeIdentifier } from "micromark-util-normalize-identifier";
import type { Construct } from "micromark-util-types";
import type { Processor } from "unified";
import type { VFile } from "vfile";
import type { TreeNode } from "./mdx";
import type { RenderedSegment } from "./segment-assembly";

// A segment is parsed alone, but a link or a footnote call in it may refer to a definition anywhere
// in the document (docs/decisions/2026-12-31-link-definitions-in-segments.md).

export interface LinkDefinition {
  identifier: string;
  url: string;
  title?: string | null;
}

/** A guess for the first render, which saves the second pass when it is right. */
export function likelyFootnotes(text: string): KnownLabels {
  const labels = text.matchAll(/^ {0,3}\[\^((?:\\.|[^\]\\\s])+)\]:/gmu);
  const identifiers = Array.from(labels, ([, label]) => normalizeIdentifier(label!).toLowerCase());
  return new KnownLabels([], [...new Set(identifiers)]);
}

/** The labels that the segments of a document define. */
export function labelsDefined(segments: RenderedSegment[]): KnownLabels {
  const first = new Map<string, LinkDefinition>(),
    footnotes = new Set<string>();
  for (const segment of segments) {
    for (const definition of segment.definitions ?? [])
      if (!first.has(definition.identifier)) first.set(definition.identifier, definition);
    for (const { identifier } of segment.footnotes ?? []) footnotes.add(identifier);
  }
  return new KnownLabels([...first.values()], [...footnotes]);
}

/** A label without what a block prefix can put into it or its parser changes. */
function compactLabel(value: string): string {
  return value
    .replace(/\0/gu, "\ufffd")
    .replace(/[\s>]+/gu, "")
    .toLowerCase()
    .toUpperCase();
}

export interface UsedLabels {
  definitions: LinkDefinition[];
  /** Identifiers, without the caret. */
  footnotes: string[];
}

/** The labels a document defines, and which of them a text may refer to. */
export class KnownLabels {
  readonly json: string;
  private readonly byLabel = new Map<string, Array<LinkDefinition | string>>();
  private longestLabel = 0;

  constructor(definitions: LinkDefinition[], footnotes: string[]) {
    this.json = JSON.stringify([definitions, footnotes]);
    for (const entry of [...definitions, ...footnotes]) {
      const label = compactLabel(typeof entry === "string" ? `^${entry}` : entry.identifier),
        same = this.byLabel.get(label);
      if (same) same.push(entry);
      else this.byLabel.set(label, [entry]);
      this.longestLabel = Math.max(this.longestLabel, label.length);
    }
  }

  /** The definitions whose label may stand in brackets in `text`. A wrong guess only costs a render. */
  usedIn(text: string): UsedLabels {
    const definitions: LinkDefinition[] = [],
      footnotes: string[] = [];
    if (!this.byLabel.size || !text.includes("[")) return { definitions, footnotes };
    const compact = compactLabel(text),
      used = new Set<LinkDefinition | string>();
    // Where the label that the next `]` ends may start: inside a label a bracket follows a backslash.
    let starts: number[] = [];
    for (const { 0: bracket, index } of compact.matchAll(/[[\]]/gu)) {
      const escaped = compact[index - 1] === "\\";
      if (bracket === "[") {
        if (!escaped) starts = [];
        starts.push(index + 1);
        continue;
      }
      starts = starts.filter((start) => index - start <= this.longestLabel);
      for (const start of starts)
        for (const definition of this.byLabel.get(compact.slice(start, index)) ?? []) used.add(definition);
      if (!escaped) starts = [];
    }
    for (const entry of used) typeof entry === "string" ? footnotes.push(entry) : definitions.push(entry);
    return { definitions, footnotes };
  }
}

/** Lets a segment refer to link definitions and footnotes that stand elsewhere in the document. */
export function remarkKnownDefinitions(this: Processor) {
  let known: string[] = [],
    knownFootnotes: string[] = [];
  const seed: Construct = {
    partial: true,
    tokenize(_effects, _ok, nok) {
      for (const label of known) if (!this.parser.defined.includes(label)) this.parser.defined.push(label);
      if (knownFootnotes.length) (this.parser.gfmFootnotes ??= []).push(...knownFootnotes);
      known = knownFootnotes = [];
      return nok;
    },
  };
  (this.data().micromarkExtensions ??= []).push({ flowInitial: { null: seed } });
  const parse = this.parser!;
  this.parser = (document, file) => {
    known = (file.data.definitions ?? []).map(({ identifier }) => normalizeIdentifier(identifier));
    knownFootnotes = (file.data.footnoteLabels ?? []).map(normalizeIdentifier);
    return parse(document, file);
  };
  return (tree: TreeNode, file: VFile) => {
    const { definitions } = file.data;
    if (!definitions) return;
    const found: LinkDefinition[] = [];
    const take = (node: TreeNode): void => {
      for (const child of node.children ?? []) {
        if (child.type === "definition") found.push(child as unknown as LinkDefinition);
        else take(child);
      }
    };
    take(tree);
    file.data.foundDefinitions = found.map(({ identifier, url, title }) => ({ identifier, url, title }));
    // The first definition of a label wins, so these come before the segment's own. Those stay: a
    // component with nothing but a definition in it still has a body.
    tree.children?.unshift(...definitions.map((definition) => ({ type: "definition", ...definition })));
  };
}
