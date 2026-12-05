// Preview text editing (docs/preview-text-editing-design.md §2.6): the block being edited.
// A render must not patch it: that would remove the editing attribute, the caret, and any
// marked text, and end a composition.

export const textEditGuard: { block: Element | undefined } = { block: undefined };
