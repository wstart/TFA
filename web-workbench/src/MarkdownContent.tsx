import React, { useMemo, useState } from 'react';
import { Check, Copy } from 'lucide-react';

export interface MarkdownContentProps {
  text: string;
  compact?: boolean;
  className?: string;
}

type TableAlign = 'left' | 'center' | 'right';

interface ListItemNode {
  content: string;
  checked: boolean | null;
  children: MdBlock[];
}

type MdBlock =
  | { type: 'heading'; level: 1 | 2 | 3 | 4; text: string }
  | { type: 'paragraph'; text: string }
  | { type: 'code'; lang: string; code: string }
  | { type: 'blockquote'; blocks: MdBlock[] }
  | { type: 'list'; ordered: boolean; start: number; items: ListItemNode[] }
  | { type: 'table'; headers: string[]; aligns: TableAlign[]; rows: string[][] }
  | { type: 'hr' };

const FENCE_RE = /^[ ]{0,3}(`{3,}|~{3,})([^\n]*)$/;
const HR_RE = /^[ ]{0,3}(?:(?:\*[ ]*){3,}|(?:-[ ]*){3,}|(?:_[ ]*){3,})$/;
const HEADING_RE = /^[ ]{0,3}(#{1,6})[ \t]+(.+?)(?:[ \t]+#+[ \t]*)?$/;
const UL_RE = /^([ ]*)([-*+])[ \t]+(.*)$/;
const OL_RE = /^([ ]*)(\d+)[.)][ \t]+(.*)$/;
const TASK_RE = /^\[([ xX])\][ \t]+(.*)$/;
const BLOCKQUOTE_RE = /^[ ]{0,3}>[ ]?(.*)$/;

function isSafeHref(rawUrl: string): string | null {
  const url = rawUrl.trim();
  if (!url) return null;
  // 允许站内相对路径（排除协议相对 //）
  if (url.startsWith('/') && !url.startsWith('//')) return url;
  if (url.startsWith('#')) return url;
  const lower = url.toLowerCase();
  if (lower.startsWith('https://') || lower.startsWith('http://') || lower.startsWith('mailto:')) {
    return url;
  }
  return null;
}

function splitTableCells(line: string): string[] {
  let s = line.trim();
  if (s.startsWith('|')) s = s.slice(1);
  if (s.endsWith('|') && !s.endsWith('\\|')) s = s.slice(0, -1);

  const cells: string[] = [];
  let cur = '';
  let inCode = false;
  for (let i = 0; i < s.length; i += 1) {
    const ch = s[i];
    if (ch === '\\' && i + 1 < s.length && s[i + 1] === '|') {
      cur += '|';
      i += 1;
      continue;
    }
    if (ch === '`') {
      inCode = !inCode;
      cur += ch;
      continue;
    }
    if (ch === '|' && !inCode) {
      cells.push(cur.trim());
      cur = '';
      continue;
    }
    cur += ch;
  }
  cells.push(cur.trim());
  return cells;
}

function parseTableSeparator(line: string): TableAlign[] | null {
  if (!line.includes('|')) return null;
  const cells = splitTableCells(line);
  if (cells.length === 0) return null;
  const aligns: TableAlign[] = [];
  for (const raw of cells) {
    const c = raw.trim();
    if (!/^:?-+:?$/.test(c)) return null;
    if (c.startsWith(':') && c.endsWith(':')) aligns.push('center');
    else if (c.endsWith(':')) aligns.push('right');
    else aligns.push('left');
  }
  return aligns;
}

function isTableStart(lines: string[], idx: number): boolean {
  if (idx + 1 >= lines.length) return false;
  const head = lines[idx];
  const sep = lines[idx + 1];
  if (!head.includes('|')) return false;
  const aligns = parseTableSeparator(sep);
  if (!aligns) return false;
  const headCells = splitTableCells(head);
  return headCells.length === aligns.length;
}

function isBlockBoundary(lines: string[], idx: number): boolean {
  const line = lines[idx];
  if (!line.trim()) return true;
  if (FENCE_RE.test(line)) return true;
  if (HEADING_RE.test(line)) return true;
  if (HR_RE.test(line)) return true;
  if (BLOCKQUOTE_RE.test(line)) return true;
  if (UL_RE.test(line) || OL_RE.test(line)) return true;
  if (isTableStart(lines, idx)) return true;
  return false;
}

function parseList(
  lines: string[],
  startIdx: number,
): { block: MdBlock; nextIdx: number } {
  const firstLine = lines[startIdx];
  const ulFirst = UL_RE.exec(firstLine);
  const olFirst = OL_RE.exec(firstLine);
  const ordered = Boolean(olFirst && !ulFirst);
  const baseIndent = (ordered ? olFirst![1] : ulFirst![1]).length;
  const startNum = ordered ? Math.max(1, parseInt(olFirst![2], 10) || 1) : 1;

  const items: ListItemNode[] = [];
  let i = startIdx;

  while (i < lines.length) {
    const line = lines[i];
    if (!line.trim()) {
      // 允许列表项之间空一行，只要下一非空行仍是同级列表项
      let look = i + 1;
      while (look < lines.length && !lines[look].trim()) look += 1;
      if (look >= lines.length) break;
      const nextMatch = ordered ? OL_RE.exec(lines[look]) : UL_RE.exec(lines[look]);
      if (nextMatch && nextMatch[1].length === baseIndent) {
        i = look;
        continue;
      }
      break;
    }

    const match = ordered ? OL_RE.exec(line) : UL_RE.exec(line);
    if (!match || match[1].length !== baseIndent) {
      break;
    }

    let rawContent = match[3];
    let checked: boolean | null = null;
    if (!ordered) {
      const taskMatch = TASK_RE.exec(rawContent);
      if (taskMatch) {
        checked = taskMatch[1].toLowerCase() === 'x';
        rawContent = taskMatch[2];
      }
    }

    const contentLines: string[] = [rawContent];
    const nestedLines: string[] = [];
    i += 1;

    while (i < lines.length) {
      const next = lines[i];
      if (!next.trim()) {
        if (nestedLines.length > 0) {
          let look = i + 1;
          while (look < lines.length && !lines[look].trim()) look += 1;
          if (look < lines.length) {
            const leadSpaces = nextLeadSpaces(lines[look]);
            if (leadSpaces > baseIndent) {
              nestedLines.push('');
              i += 1;
              continue;
            }
          }
        }
        break;
      }

      const lead = nextLeadSpaces(next);
      // 下一条同级或更外层的列表项 -> 结束当前 item
      const sameUl = UL_RE.exec(next);
      const sameOl = OL_RE.exec(next);
      if ((sameUl && sameUl[1].length <= baseIndent) || (sameOl && sameOl[1].length <= baseIndent)) {
        break;
      }

      // 更深缩进的子列表或嵌套块
      if (lead > baseIndent) {
        const subMatch = UL_RE.exec(next) || OL_RE.exec(next);
        if (subMatch || nestedLines.length > 0 || FENCE_RE.test(next.trimStart()) || BLOCKQUOTE_RE.test(next.trimStart())) {
          nestedLines.push(next.slice(Math.min(lead, baseIndent + 2)));
        } else {
          contentLines.push(next.trim());
        }
        i += 1;
        continue;
      }

      // 碰到其它顶层块结构 -> 结束列表
      if (isBlockBoundary(lines, i)) {
        break;
      }

      // 普通软换行续行
      contentLines.push(next.trim());
      i += 1;
    }

    items.push({
      content: contentLines.join('\n'),
      checked,
      children: nestedLines.length > 0 ? parseBlocks(nestedLines.join('\n')) : [],
    });
  }

  return {
    block: { type: 'list', ordered, start: startNum, items },
    nextIdx: i,
  };
}

function nextLeadSpaces(line: string): number {
  let count = 0;
  for (let i = 0; i < line.length; i += 1) {
    if (line[i] === ' ') count += 1;
    else if (line[i] === '\t') count += 2;
    else break;
  }
  return count;
}

function parseBlocks(raw: string): MdBlock[] {
  const normalized = raw.replace(/\r\n?/g, '\n');
  const lines = normalized.split('\n');
  const blocks: MdBlock[] = [];
  let i = 0;

  while (i < lines.length) {
    const line = lines[i];

    if (!line.trim()) {
      i += 1;
      continue;
    }

    // 1. 围栏代码块
    const fence = FENCE_RE.exec(line);
    if (fence) {
      const markerChar = fence[1][0];
      const markerLen = fence[1].length;
      const lang = fence[2].trim().split(/\s+/)[0] || '';
      const codeLines: string[] = [];
      i += 1;
      const closeRe = new RegExp(`^[ ]{0,3}${markerChar}{${markerLen},}[ \\t]*$`);
      while (i < lines.length && !closeRe.test(lines[i])) {
        codeLines.push(lines[i]);
        i += 1;
      }
      if (i < lines.length) i += 1; // 跳过结束围栏
      blocks.push({ type: 'code', lang, code: codeLines.join('\n') });
      continue;
    }

    // 2. 分割线
    if (HR_RE.test(line)) {
      blocks.push({ type: 'hr' });
      i += 1;
      continue;
    }

    // 3. 标题 # ~ ####
    const heading = HEADING_RE.exec(line);
    if (heading) {
      const lvl = Math.min(4, heading[1].length) as 1 | 2 | 3 | 4;
      blocks.push({ type: 'heading', level: lvl, text: heading[2].trim() });
      i += 1;
      continue;
    }

    // 4. 引用块 >
    if (BLOCKQUOTE_RE.test(line)) {
      const quoteLines: string[] = [];
      while (i < lines.length) {
        const qm = BLOCKQUOTE_RE.exec(lines[i]);
        if (!qm) break;
        quoteLines.push(qm[1]);
        i += 1;
      }
      blocks.push({ type: 'blockquote', blocks: parseBlocks(quoteLines.join('\n')) });
      continue;
    }

    // 5. GFM 表格
    if (isTableStart(lines, i)) {
      const headers = splitTableCells(lines[i]);
      const aligns = parseTableSeparator(lines[i + 1])!;
      const rows: string[][] = [];
      i += 2;
      while (i < lines.length && lines[i].trim() && lines[i].includes('|')) {
        if (FENCE_RE.test(lines[i]) || HEADING_RE.test(lines[i])) break;
        const row = splitTableCells(lines[i]);
        while (row.length < headers.length) row.push('');
        rows.push(row.slice(0, headers.length));
        i += 1;
      }
      blocks.push({ type: 'table', headers, aligns, rows });
      continue;
    }

    // 6. 无序 / 有序 / 任务列表
    if (UL_RE.test(line) || OL_RE.test(line)) {
      const { block, nextIdx } = parseList(lines, i);
      blocks.push(block);
      i = nextIdx;
      continue;
    }

    // 7. 普通段落（合并连续非空普通行）
    const paraLines: string[] = [line];
    i += 1;
    while (i < lines.length && !isBlockBoundary(lines, i)) {
      paraLines.push(lines[i]);
      i += 1;
    }
    blocks.push({ type: 'paragraph', text: paraLines.join('\n') });
  }

  return blocks;
}

function findMatchingDelimiter(text: string, from: number, delim: string): number {
  let idx = from;
  while (idx < text.length) {
    const pos = text.indexOf(delim, idx);
    if (pos === -1) return -1;
    if (pos > 0 && text[pos - 1] === '\\') {
      idx = pos + 1;
      continue;
    }
    if (pos === from) return -1;
    return pos;
  }
  return -1;
}

function renderInlineSegment(text: string, keyPrefix: string): React.ReactNode[] {
  const out: React.ReactNode[] = [];
  let buf = '';
  let i = 0;
  let seq = 0;

  const flush = () => {
    if (buf) {
      out.push(buf);
      buf = '';
    }
  };

  while (i < text.length) {
    const ch = text[i];

    // 转义符
    if (ch === '\\' && i + 1 < text.length && /[\\`*_{}[\]()#+\-.!~|]/.test(text[i + 1])) {
      buf += text[i + 1];
      i += 2;
      continue;
    }

    // 行内代码 `...` 或 ``...``
    if (ch === '`') {
      let ticks = 1;
      while (i + ticks < text.length && text[i + ticks] === '`') ticks += 1;
      const delim = '`'.repeat(ticks);
      const end = text.indexOf(delim, i + ticks);
      if (end !== -1) {
        flush();
        let codeStr = text.slice(i + ticks, end);
        if (ticks > 1 && codeStr.startsWith(' ') && codeStr.endsWith(' ') && codeStr.trim()) {
          codeStr = codeStr.slice(1, -1);
        }
        out.push(
          <code key={`${keyPrefix}-c-${seq++}`} className="tfa-md-code-inline">
            {codeStr}
          </code>,
        );
        i = end + ticks;
        continue;
      }
    }

    // GFM 表格与段落常用的 <br> / <br/> / <br /> 换行
    if (ch === '<') {
      const brMatch = /^<br\s*\/?>/i.exec(text.slice(i));
      if (brMatch) {
        flush();
        out.push(<br key={`${keyPrefix}-hbr-${seq++}`} />);
        i += brMatch[0].length;
        continue;
      }
    }

    // 链接 [label](url)
    if (ch === '[') {
      const closeBracket = findClosingBracket(text, i);
      if (closeBracket !== -1 && text[closeBracket + 1] === '(') {
        const closeParen = findClosingParen(text, closeBracket + 1);
        if (closeParen !== -1) {
          const label = text.slice(i + 1, closeBracket);
          const rawUrl = text.slice(closeBracket + 2, closeParen).trim();
          const urlPart = rawUrl.split(/\s+/)[0] || '';
          const safe = isSafeHref(urlPart);
          flush();
          if (safe) {
            const external = /^https?:\/\//i.test(safe);
            out.push(
              <a
                key={`${keyPrefix}-a-${seq++}`}
                href={safe}
                className="tfa-md-link"
                target={external ? '_blank' : undefined}
                rel={external ? 'noopener noreferrer' : undefined}
              >
                {renderInlineSegment(label, `${keyPrefix}-al-${seq}`)}
              </a>,
            );
          } else {
            out.push(
              <React.Fragment key={`${keyPrefix}-at-${seq++}`}>
                {renderInlineSegment(label, `${keyPrefix}-atl-${seq}`)}
              </React.Fragment>,
            );
          }
          i = closeParen + 1;
          continue;
        }
      }
    }

    // 加粗斜体 ***...***
    if (text.startsWith('***', i) && text[i + 3] && !/\s/.test(text[i + 3])) {
      const end = findMatchingDelimiter(text, i + 3, '***');
      if (end !== -1 && !/\s/.test(text[end - 1])) {
        flush();
        out.push(
          <strong key={`${keyPrefix}-bi-${seq++}`}>
            <em>{renderInlineSegment(text.slice(i + 3, end), `${keyPrefix}-bi-${seq}`)}</em>
          </strong>,
        );
        i = end + 3;
        continue;
      }
    }

    // 加粗 **...**
    if (text.startsWith('**', i) && text[i + 2] && !/\s/.test(text[i + 2])) {
      const end = findMatchingDelimiter(text, i + 2, '**');
      if (end !== -1 && !/\s/.test(text[end - 1])) {
        flush();
        out.push(
          <strong key={`${keyPrefix}-b-${seq++}`}>
            {renderInlineSegment(text.slice(i + 2, end), `${keyPrefix}-b-${seq}`)}
          </strong>,
        );
        i = end + 2;
        continue;
      }
    }

    // 加粗 __...__（仅词边界，不误伤 snake_case）
    if (
      text.startsWith('__', i) &&
      (i === 0 || !/[A-Za-z0-9_]/.test(text[i - 1])) &&
      text[i + 2] &&
      !/\s/.test(text[i + 2])
    ) {
      const end = findMatchingDelimiter(text, i + 2, '__');
      if (
        end !== -1 &&
        !/\s/.test(text[end - 1]) &&
        (end + 2 >= text.length || !/[A-Za-z0-9_]/.test(text[end + 2]))
      ) {
        flush();
        out.push(
          <strong key={`${keyPrefix}-bu-${seq++}`}>
            {renderInlineSegment(text.slice(i + 2, end), `${keyPrefix}-bu-${seq}`)}
          </strong>,
        );
        i = end + 2;
        continue;
      }
    }

    // 删除线 ~~...~~
    if (text.startsWith('~~', i) && text[i + 2] && !/\s/.test(text[i + 2])) {
      const end = findMatchingDelimiter(text, i + 2, '~~');
      if (end !== -1 && !/\s/.test(text[end - 1])) {
        flush();
        out.push(
          <del key={`${keyPrefix}-s-${seq++}`}>
            {renderInlineSegment(text.slice(i + 2, end), `${keyPrefix}-s-${seq}`)}
          </del>,
        );
        i = end + 2;
        continue;
      }
    }

    // 斜体 *...*
    if (ch === '*' && text[i + 1] && text[i + 1] !== '*' && !/\s/.test(text[i + 1])) {
      const end = findSingleStarClose(text, i + 1);
      if (end !== -1 && !/\s/.test(text[end - 1])) {
        flush();
        out.push(
          <em key={`${keyPrefix}-i-${seq++}`}>
            {renderInlineSegment(text.slice(i + 1, end), `${keyPrefix}-i-${seq}`)}
          </em>,
        );
        i = end + 1;
        continue;
      }
    }

    // 斜体 _..._（严格词边界，保护 snake_case 变量名）
    if (
      ch === '_' &&
      (i === 0 || !/[A-Za-z0-9_]/.test(text[i - 1])) &&
      text[i + 1] &&
      text[i + 1] !== '_' &&
      !/\s/.test(text[i + 1])
    ) {
      const end = findSingleUnderscoreClose(text, i + 1);
      if (end !== -1 && !/\s/.test(text[end - 1])) {
        flush();
        out.push(
          <em key={`${keyPrefix}-iu-${seq++}`}>
            {renderInlineSegment(text.slice(i + 1, end), `${keyPrefix}-iu-${seq}`)}
          </em>,
        );
        i = end + 1;
        continue;
      }
    }

    // 裸 http(s):// 自动外链
    if (
      (text.startsWith('https://', i) || text.startsWith('http://', i)) &&
      (i === 0 || /[\s(（【「《,，、:：]/.test(text[i - 1]))
    ) {
      let end = i;
      while (end < text.length && !/[\s<>「」【】（）()'"`\]）]/.test(text[end])) {
        end += 1;
      }
      while (end > i && /[.,;:!?，。；：！？]/.test(text[end - 1])) {
        end -= 1;
      }
      const raw = text.slice(i, end);
      const safe = isSafeHref(raw);
      if (safe && raw.length > 8) {
        flush();
        out.push(
          <a
            key={`${keyPrefix}-auto-${seq++}`}
            href={safe}
            className="tfa-md-link"
            target="_blank"
            rel="noopener noreferrer"
          >
            {raw}
          </a>,
        );
        i = end;
        continue;
      }
    }

    buf += ch;
    i += 1;
  }

  flush();
  return out;
}

function findClosingBracket(text: string, openIdx: number): number {
  let depth = 0;
  let inCode = false;
  for (let i = openIdx; i < text.length; i += 1) {
    const ch = text[i];
    if (ch === '\\') {
      i += 1;
      continue;
    }
    if (ch === '`') {
      inCode = !inCode;
      continue;
    }
    if (inCode) continue;
    if (ch === '[') depth += 1;
    else if (ch === ']') {
      depth -= 1;
      if (depth === 0) return i;
    }
  }
  return -1;
}

function findClosingParen(text: string, openIdx: number): number {
  let depth = 0;
  for (let i = openIdx; i < text.length; i += 1) {
    const ch = text[i];
    if (ch === '\\') {
      i += 1;
      continue;
    }
    if (ch === '(') depth += 1;
    else if (ch === ')') {
      depth -= 1;
      if (depth === 0) return i;
    }
  }
  return -1;
}

function findSingleStarClose(text: string, from: number): number {
  for (let i = from; i < text.length; i += 1) {
    if (text[i] === '\\') {
      i += 1;
      continue;
    }
    if (text[i] === '`') {
      const end = text.indexOf('`', i + 1);
      if (end !== -1) {
        i = end;
        continue;
      }
    }
    if (text[i] === '*') {
      if (text[i + 1] === '*') {
        i += 1;
        continue;
      }
      return i;
    }
  }
  return -1;
}

function findSingleUnderscoreClose(text: string, from: number): number {
  for (let i = from; i < text.length; i += 1) {
    if (text[i] === '\\') {
      i += 1;
      continue;
    }
    if (text[i] === '`') {
      const end = text.indexOf('`', i + 1);
      if (end !== -1) {
        i = end;
        continue;
      }
    }
    if (text[i] === '_') {
      if (text[i + 1] === '_') {
        i += 1;
        continue;
      }
      if (i + 1 >= text.length || !/[A-Za-z0-9_]/.test(text[i + 1])) {
        return i;
      }
    }
  }
  return -1;
}

function renderMultilineInline(text: string, keyPrefix: string): React.ReactNode[] {
  const lines = text.split('\n');
  const nodes: React.ReactNode[] = [];
  lines.forEach((line, idx) => {
    if (idx > 0) nodes.push(<br key={`${keyPrefix}-br-${idx}`} />);
    nodes.push(...renderInlineSegment(line, `${keyPrefix}-l${idx}`));
  });
  return nodes;
}

function CodeBlock({ lang, code }: { lang: string; code: string }) {
  const [copied, setCopied] = useState(false);

  const handleCopy = async () => {
    try {
      await navigator.clipboard.writeText(code);
    } catch {
      const ta = document.createElement('textarea');
      ta.value = code;
      ta.style.position = 'fixed';
      ta.style.top = '-9999px';
      document.body.appendChild(ta);
      ta.select();
      document.execCommand('copy');
      document.body.removeChild(ta);
    }
    setCopied(true);
    window.setTimeout(() => setCopied(false), 1600);
  };

  return (
    <div className="tfa-md-codeblock">
      <div className="tfa-md-codeblock-head">
        <span className="tfa-md-codeblock-lang">{lang || '代码'}</span>
        <button
          type="button"
          className="tfa-md-copy-btn"
          onClick={() => void handleCopy()}
          aria-label="复制代码"
        >
          {copied ? <Check size={12} /> : <Copy size={12} />}
          <span>{copied ? '已复制' : '复制'}</span>
        </button>
      </div>
      <pre className="tfa-md-pre">
        <code>{code}</code>
      </pre>
    </div>
  );
}

function renderBlocks(blocks: MdBlock[], keyPrefix: string): React.ReactNode[] {
  return blocks.map((block, idx) => {
    const k = `${keyPrefix}-${idx}`;
    switch (block.type) {
      case 'heading': {
        const inner = renderInlineSegment(block.text, k);
        if (block.level === 1) return <h1 key={k} className="tfa-md-h1">{inner}</h1>;
        if (block.level === 2) return <h2 key={k} className="tfa-md-h2">{inner}</h2>;
        if (block.level === 3) return <h3 key={k} className="tfa-md-h3">{inner}</h3>;
        return <h4 key={k} className="tfa-md-h4">{inner}</h4>;
      }
      case 'paragraph':
        return (
          <p key={k} className="tfa-md-p">
            {renderMultilineInline(block.text, k)}
          </p>
        );
      case 'code':
        return <CodeBlock key={k} lang={block.lang} code={block.code} />;
      case 'blockquote':
        return (
          <blockquote key={k} className="tfa-md-quote">
            {renderBlocks(block.blocks, `${k}-q`)}
          </blockquote>
        );
      case 'hr':
        return <hr key={k} className="tfa-md-hr" />;
      case 'list': {
        const Tag = block.ordered ? 'ol' : 'ul';
        const hasTask = block.items.some((it) => it.checked !== null);
        return (
          <Tag
            key={k}
            start={block.ordered && block.start !== 1 ? block.start : undefined}
            className={`tfa-md-list${block.ordered ? ' is-ordered' : ''}${hasTask ? ' is-task' : ''}`}
          >
            {block.items.map((item, itemIdx) => (
              <li
                key={`${k}-li-${itemIdx}`}
                className={item.checked !== null ? 'tfa-md-task-item' : undefined}
              >
                {item.checked !== null ? (
                  <span
                    className={`tfa-md-task-box${item.checked ? ' is-checked' : ''}`}
                    aria-hidden="true"
                  >
                    {item.checked ? '✓' : ''}
                  </span>
                ) : null}
                <span className={item.checked ? 'tfa-md-task-done' : undefined}>
                  {renderMultilineInline(item.content, `${k}-li-${itemIdx}`)}
                </span>
                {item.children.length > 0 ? renderBlocks(item.children, `${k}-sub-${itemIdx}`) : null}
              </li>
            ))}
          </Tag>
        );
      }
      case 'table':
        return (
          <div key={k} className="tfa-md-table-wrap">
            <table className="tfa-md-table">
              <thead>
                <tr>
                  {block.headers.map((h, ci) => (
                    <th key={`${k}-th-${ci}`} style={{ textAlign: block.aligns[ci] || 'left' }}>
                      {renderInlineSegment(h, `${k}-th-${ci}`)}
                    </th>
                  ))}
                </tr>
              </thead>
              <tbody>
                {block.rows.map((row, ri) => (
                  <tr key={`${k}-tr-${ri}`}>
                    {row.map((cell, ci) => (
                      <td key={`${k}-td-${ri}-${ci}`} style={{ textAlign: block.aligns[ci] || 'left' }}>
                        {renderInlineSegment(cell, `${k}-td-${ri}-${ci}`)}
                      </td>
                    ))}
                  </tr>
                ))}
              </tbody>
            </table>
          </div>
        );
      default:
        return null;
    }
  });
}

export const MarkdownContent = React.memo(function MarkdownContent({
  text,
  compact = false,
  className = '',
}: MarkdownContentProps) {
  const blocks = useMemo(() => (text ? parseBlocks(text) : []), [text]);
  if (!text || blocks.length === 0) return null;

  const classes = ['tfa-md', compact ? 'is-compact' : '', className]
    .filter(Boolean)
    .join(' ');

  return <div className={classes}>{renderBlocks(blocks, 'md')}</div>;
});

/**
 * 剥离 Markdown 语法符号，保留干净可读纯文本，用于 1~2 行列表与小卡片预览。
 */
export function stripMarkdown(text: string): string {
  if (!text) return '';
  const lines = text.replace(/\r\n?/g, '\n').split('\n');
  const out: string[] = [];
  let inFence = false;

  for (const rawLine of lines) {
    const line = rawLine.trim();
    if (FENCE_RE.test(rawLine)) {
      inFence = !inFence;
      continue;
    }
    if (!line) continue;
    if (inFence) {
      out.push(line);
      continue;
    }
    if (HR_RE.test(rawLine)) continue;
    if (parseTableSeparator(line)) continue;

    let cleaned = line
      .replace(/^#{1,6}\s+/, '')
      .replace(/^>\s?/, '')
      .replace(/^[-*+]\s+\[[ xX]\]\s+/, '')
      .replace(/^[-*+]\s+/, '')
      .replace(/^\d+[.)]\s+/, '');

    // 表格行把竖线转成清爽分隔点
    if (cleaned.includes('|')) {
      const cells = splitTableCells(cleaned).filter(Boolean);
      if (cells.length >= 2) {
        cleaned = cells.join(' · ');
      }
    }

    // 链接 [text](url) -> text；图片 ![alt](url) -> alt（兼容 url 内含括号）
    cleaned = cleaned.replace(/!?\[([^\]]+)\]\((?:[^()]+|\([^()]*\))*\)/g, '$1');
    // 行内代码 `code` -> code
    cleaned = cleaned.replace(/`+([^`]+)`+/g, '$1');
    // GFM 单元格 <br> -> 空格
    cleaned = cleaned.replace(/<br\s*\/?>/gi, ' ');
    // 加粗 / 斜体 / 删除线（保护 snake_case 下划线）
    cleaned = cleaned
      .replace(/\*\*\*([^*]+)\*\*\*/g, '$1')
      .replace(/\*\*([^*]+)\*\*/g, '$1')
      .replace(/(^|[^\w])__([^_]+)__(?=[^\w]|$)/g, '$1$2')
      .replace(/~~([^~]+)~~/g, '$1')
      .replace(/(^|[^*])\*([^*]+)\*(?=[^*]|$)/g, '$1$2')
      .replace(/(^|[^\w])_([^_]+)_(?=[^\w]|$)/g, '$1$2')
      .replace(/\\([\\`*_{}[\]()#+\-.!~|])/g, '$1');

    if (cleaned.trim()) out.push(cleaned.trim());
  }

  return out.join(' ').replace(/\s+/g, ' ').trim();
}
