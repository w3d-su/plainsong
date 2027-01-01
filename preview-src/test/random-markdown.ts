// A fixed-seed generator of small Markdown documents: ordinary blocks, with now and then a
// piece from the edges of CommonMark, GFM and math.

const plainWords = ["a", "b2", "foo bar", "重點", "中文字"];
const oddWords = [
  "「重點」", "（註）", "注意！", "。", "：", '"foo"', "(bar)", "A & B", "&copy", "&amp;", "www.a.b", "https://e.com", "x@y.zz", "1.", "2) x", "a | b", "|",
  "\\*", "\\", "<b>", "_u_", "~~s~~", "[x]", "[^1]", "🙂", "\u3000", "\u00a0", "\t", "  ", "#", "=", ":", "$5", "!", "'", "", "{a}", "{", "}", "import a", "export",
];
const plainURLs = ["https://e.com/?a=1&b=2", "https://e.com/?a&copy", "a.md#b", "images/a_b*c.png", "?a=$b"];
const oddURLs = ["?a&copy;", "a[0]", "it's", "", "a b", "<a>", "中.md", 'a "t"', "a%20b", "mailto:a@b.cc", "tel:1", "b:c", "HTTP://b"];
const oddCharacters = [..."*`$[]()!|:-=+#>~_&;<{}\\ \t\n\u3000\u00a0「。1.a"];
const oddIndents = [" ", "  ", "   ", "    ", "\t"];

type Source = () => string;

/** Returns a function that yields the next random document. */
export function randomMarkdown(seed: number): Source {
  let state = seed;
  const random = (): number => {
    state = (state + 0x6d2b79f5) | 0;
    let mixed = Math.imul(state ^ (state >>> 15), 1 | state);
    mixed = (mixed + Math.imul(mixed ^ (mixed >>> 7), 61 | mixed)) ^ mixed;
    return ((mixed ^ (mixed >>> 14)) >>> 0) / 4_294_967_296;
  };
  const below = (limit: number): number => Math.floor(random() * limit);
  const pick = <T>(values: readonly T[]): T => values[below(values.length)]!;
  const usually = <T>(plain: readonly T[], odd: readonly T[]): T => pick(random() < 0.95 ? plain : odd);
  const many = (least: number, most: number, make: Source, joint = ""): string =>
    Array.from({ length: least + below(most - least + 1) }, make).join(joint);

  const word = (): string => usually(plainWords, oddWords);
  const target = (): string => `[${word()}](${usually(plainURLs, oddURLs)})`;
  const inline = (): string => {
    const mark = usually(["", "", "", "*", "**", "`", "$"], ["***", "``", "$$", "~"]);
    return usually([mark + word() + mark, mark + word() + mark, target(), `!${target()}`], [mark + word()]);
  };
  const text = (): string => usually(plainWords, [""]) + many(0, 3, inline, pick(["", " "]));
  const lines = (prefix: string): string => many(1, 3, () => prefix + text() + usually([""], [" ", "  ", "\t"]), "\n");
  const items = (marker: Source): string => many(1, 3, () => marker() + text(), usually(["\n"], ["\n\n", "\n \n"]));
  const table = (): string => {
    const columns = 1 + below(3);
    const edge = usually(["|"], [""]);
    const row = (cell: Source): string =>
      edge + Array.from({ length: columns }, () => usually(["", " "], ["\u3000", "\t"]) + cell()).join("|") + edge + usually([""], [" ", "\u3000"]);
    return [row(text), row(() => pick(["-", "---", ":-", "-:", ":-:"])), ...Array.from({ length: below(3) }, () => row(text))].join("\n");
  };
  const fenced = (mark: string, info: string): string => {
    const body = many(0, 3, () => usually([text(), "", " "], [mark, `${mark}${mark[0]}`, `  ${mark}`, `${mark} a`]) + "\n");
    return `${mark}${info}\n${body}${usually([""], oddIndents)}${mark}${usually([""], [mark[0]!, " ", "\t", "\u3000"])}`;
  };
  const plainBlocks: Source[] = [
    () => lines(""), () => lines(""), () => lines("> "), table,
    () => `${"#".repeat(1 + below(6))} ${text()}`,
    () => items(() => "- "), () => items(() => usually(["- [ ] ", "- [x] ", "- [X] "], ["- [ ]", "- [ ]  "])),
    () => fenced("```", usually(["", "js", "swift x", "math", "mermaid", " a+b "], ["c#", "\u3000js", "\u3000"])), () => fenced("$$", usually([""], [" ", " x"])),
  ];
  const oddBlocks: Source[] = [
    () => items(() => pick(["- ", "* ", "+ ", "1. ", "2) ", "-", "1.", "  - "])), () => lines(pick([">", "> - ", "> 1. ", "  "])),
    () => fenced(pick(["````", "~~~", "$$$"]), ""), () => `${text()}\n${pick(["===", "---", ":-", ":-:", "- - -", "***"])}`,
    () => `${"#".repeat(1 + below(7))}${pick(["", " ", "  ", "\t"])}${pick(["", " ", "a #"])}`, () => pick(["1.", "-", "- 1. foo", "|\n| - |", "<div>", "    code", "import a from 'b'", "export const a = 1", "{a}"]),
  ];
  const typo = (source: string): string => {
    const at = below(source.length + 1);
    return source.slice(0, at) + pick(["", pick(oddCharacters)]) + source.slice(at + below(2));
  };
  return () => {
    const document = many(1, 3, () => usually(plainBlocks, oddBlocks)(), usually(["\n\n"], ["\n"])) + pick(["", "\n", "\n\n"]);
    return random() < 0.3 ? typo(document) : document;
  };
}
