import type { PreviewLineBreaks } from "./line-breaks";

export const PROTOCOL_VERSION = 12;

export const MESSAGE_NAMES = [
  "ready",
  "render",
  "renderComplete",
  "scrollToLine",
  "previewScrolled",
  "linkClicked",
  "checkboxToggled",
  "textEdited",
  "setTheme",
  "exportHTML",
  "exportHTMLResult",
] as const;

export type BridgeMessageName = (typeof MESSAGE_NAMES)[number];
export type PreviewFileKind = "md" | "mdx";

export interface ReadyPayload {
  protocolVersion: number;
}

export interface RenderPayload {
  // Globally monotonic render-request id (stale-drop key); ordered across
  // document switches. `version` resets per document and must not drive dropping.
  renderID: number;
  // Document version, used only for checkbox writeback round-tripping.
  version: number;
  fileKind: PreviewFileKind;
  text: string;
  baseDir: string | null;
  assetRootID: string;
  theme: string;
  allowRemoteImages: boolean;
  // v9: how a single line ending inside a paragraph shows (`line-breaks.ts`).
  lineBreaks: PreviewLineBreaks;
  // v10: the text edit made in the preview whose result `text` is, when it is one. A render
  // without it carries a change the preview's edits did not make.
  textEdit?: TextEditReference | null;
  // v11: whether text in the preview may be edited (`setTheme` carries it too).
  textEditing?: boolean;
}

// An edit of a chain of text edits made in the preview: the render the chain started from,
// and the edit's 1-based place in it. `sequence` 0 is the chain's starting text.
export interface TextEditReference {
  renderID: number;
  sequence: number;
}

export interface RenderCompletePayload {
  renderID: number;
  version: number;
  blockCount: number;
}

export interface ScrollToLinePayload {
  line: number;
  animated: boolean;
}

export interface PreviewScrolledPayload {
  topVisibleLine: number;
}

export interface LinkClickedPayload {
  href: string;
}

export interface CheckboxToggledPayload {
  renderID: number;
  line: number;
  checked: boolean;
  version: number;
}

// v10: one edit of the source, planned in the preview. `renderID` and `version` name the
// render the chain of edits started from. `offset` and `length` are a UTF-16 range of the
// source after the chain's earlier edits, and `expected` is the text that range holds.
export interface TextEditedPayload {
  renderID: number;
  version: number;
  sequence: number;
  offset: number;
  length: number;
  replacement: string;
  expected: string;
  // v12: how the edit groups with the editor's undo steps. Missing is typing: an insertion
  // continues the run of insertions it ends, or starts one. `own` is a step nothing joins
  // (Return, Shift-Return, a Backspace that joins or removes blocks); `first` starts a step
  // the typing after it joins (the first text of a block that is in the page only).
  undoStep?: TextEditUndoStep;
}

export type TextEditUndoStep = "own" | "first";

export interface SetThemePayload {
  theme: string;
  allowRemoteImages: boolean;
  // v11: whether text in the preview may be edited.
  textEditing?: boolean;
}

export type ExportHTMLPhase = "discovery" | "finalization";
export type ExportResourceKind = "image" | "font";
export type ExportResourceAction = "embed" | "omit";

export interface ExportResourceDescriptor {
  resourceID: string;
  kind: ExportResourceKind;
  src: string;
}

export interface ExportResourceOutcome {
  resourceID: string;
  kind: ExportResourceKind;
  action: ExportResourceAction;
  dataURI?: string | null;
  // v8: a repeated accepted resource names the earlier outcome that carries its bytes.
  dataURIFrom?: string | null;
  reason?: string | null;
}

export interface ExportHTMLPayload {
  exportID: number;
  renderID: number;
  phase: ExportHTMLPhase;
  documentTitle?: string | null;
  resourceOutcomes: ExportResourceOutcome[];
}

export type ExportHTMLResultState =
  | { kind: "resourcesNeeded"; resources: ExportResourceDescriptor[] }
  | { kind: "ready"; html: string }
  | { kind: "failed"; reason: string };

export interface ExportHTMLResultPayload {
  exportID: number;
  renderID: number;
  state: ExportHTMLResultState;
}

export type BridgeMessage =
  | { name: "ready"; payload: ReadyPayload }
  | { name: "render"; payload: RenderPayload }
  | { name: "renderComplete"; payload: RenderCompletePayload }
  | { name: "scrollToLine"; payload: ScrollToLinePayload }
  | { name: "previewScrolled"; payload: PreviewScrolledPayload }
  | { name: "linkClicked"; payload: LinkClickedPayload }
  | { name: "checkboxToggled"; payload: CheckboxToggledPayload }
  | { name: "textEdited"; payload: TextEditedPayload }
  | { name: "setTheme"; payload: SetThemePayload }
  | { name: "exportHTML"; payload: ExportHTMLPayload }
  | { name: "exportHTMLResult"; payload: ExportHTMLResultPayload };

declare global {
  interface Window {
    PlainsongBridge: {
      receive(message: BridgeMessage): void;
    };
    PlainsongPreview: {
      PROTOCOL_VERSION: number;
    };
    webkit?: {
      messageHandlers?: {
        bridge?: {
          postMessage(message: BridgeMessage): void;
        };
      };
    };
  }
}

export function postBridgeMessage(message: BridgeMessage): void {
  window.webkit?.messageHandlers?.bridge?.postMessage(message);
}
