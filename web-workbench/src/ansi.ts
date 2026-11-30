export interface AnsiSpan {
  text: string;
  fg?: string;
  bg?: string;
  bold?: boolean;
  dim?: boolean;
  underline?: boolean;
}

const ANSI_16 = [
  '#23262e',
  '#e06c75',
  '#7ec699',
  '#e5c07b',
  '#7aa2f7',
  '#c678dd',
  '#66c2cd',
  '#dbdee5',
  '#636b7a',
  '#f07f88',
  '#94d6ad',
  '#f0d090',
  '#94b6ff',
  '#d594ea',
  '#80d4df',
  '#f4f6fa',
];

function color256(n: number): string | undefined {
  if (n < 0 || n > 255) return undefined;
  if (n < 16) return ANSI_16[n];
  if (n >= 232) {
    const v = 8 + (n - 232) * 10;
    return `rgb(${v}, ${v}, ${v})`;
  }
  const idx = n - 16;
  const r = Math.floor(idx / 36);
  const g = Math.floor((idx % 36) / 6);
  const b = idx % 6;
  const toVal = (c: number) => (c === 0 ? 0 : 55 + c * 40);
  return `rgb(${toVal(r)}, ${toVal(g)}, ${toVal(b)})`;
}

/**
 * 纯安全 ANSI SGR 解析（不生成 raw HTML，彻底杜绝 XSS）
 */
export function parseAnsiLines(input: string): AnsiSpan[][] {
  if (!input) return [];
  const cleaned = input
    .replace(/\r\n/g, '\n')
    .replace(/\r/g, '\n')
    // 剔除 OSC 及非 SGR 的 CSI 控制序列
    .replace(/\x1b\][^\x07\x1b]*(?:\x07|\x1b\\)/g, '')
    .replace(/\x1b\[[0-9;?]*[A-LN-Za-ln-z]/g, '');

  const lines = cleaned.split('\n');
  let fg: string | undefined;
  let bg: string | undefined;
  let bold = false;
  let dim = false;
  let underline = false;

  const sgrRegex = /\x1b\[([0-9;]*)m/g;

  return lines.map((line) => {
    const spans: AnsiSpan[] = [];
    let lastIndex = 0;
    sgrRegex.lastIndex = 0;
    let match: RegExpExecArray | null;

    while ((match = sgrRegex.exec(line)) !== null) {
      if (match.index > lastIndex) {
        spans.push({
          text: line.slice(lastIndex, match.index),
          fg,
          bg,
          bold,
          dim,
          underline,
        });
      }
      const rawParams = match[1] ? match[1].split(';').map((x) => parseInt(x || '0', 10)) : [0];
      for (let i = 0; i < rawParams.length; i++) {
        const p = rawParams[i];
        if (p === 0) {
          fg = undefined;
          bg = undefined;
          bold = false;
          dim = false;
          underline = false;
        } else if (p === 1) {
          bold = true;
        } else if (p === 2) {
          dim = true;
        } else if (p === 4) {
          underline = true;
        } else if (p === 22) {
          bold = false;
          dim = false;
        } else if (p === 24) {
          underline = false;
        } else if (p >= 30 && p <= 37) {
          fg = ANSI_16[p - 30];
        } else if (p === 39) {
          fg = undefined;
        } else if (p >= 40 && p <= 47) {
          bg = ANSI_16[p - 40];
        } else if (p === 49) {
          bg = undefined;
        } else if (p >= 90 && p <= 97) {
          fg = ANSI_16[p - 90 + 8];
        } else if (p >= 100 && p <= 107) {
          bg = ANSI_16[p - 100 + 8];
        } else if (p === 38 || p === 48) {
          const isFg = p === 38;
          const mode = rawParams[i + 1];
          if (mode === 5 && i + 2 < rawParams.length) {
            const c = color256(rawParams[i + 2]);
            if (isFg) fg = c;
            else bg = c;
            i += 2;
          } else if (mode === 2 && i + 4 < rawParams.length) {
            const c = `rgb(${rawParams[i + 2]}, ${rawParams[i + 3]}, ${rawParams[i + 4]})`;
            if (isFg) fg = c;
            else bg = c;
            i += 4;
          }
        }
      }
      lastIndex = sgrRegex.lastIndex;
    }

    if (lastIndex < line.length) {
      spans.push({
        text: line.slice(lastIndex),
        fg,
        bg,
        bold,
        dim,
        underline,
      });
    }
    return spans;
  });
}
