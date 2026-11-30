import type {
  ExplorationEdgePayload,
  ExplorationNodeKind,
  ExplorationNodePayload,
} from '../types';

export const NODE_WIDTH = 236;
const COL_GAP = 84;
const ROW_GAP = 24;
const PAD_X = 36;
const PAD_Y = 36;

const KIND_ORDER: Record<ExplorationNodeKind, number> = {
  inherited: 0,
  origin: 1,
  goal: 2,
  digest: 3,
  intent: 4,
  fact: 5,
  finding: 6,
};

export function estimateNodeHeight(node: ExplorationNodePayload): number {
  switch (node.kind) {
    case 'origin':
      return 112;
    case 'goal':
      return 104;
    case 'intent':
      return 114;
    case 'fact':
      return 108;
    case 'finding':
      return 116;
    case 'inherited':
      return 98;
    case 'digest':
      return 102;
    default:
      return 106;
  }
}

export interface CollapsedGraphResult {
  nodes: ExplorationNodePayload[];
  edges: ExplorationEdgePayload[];
  coveredMembersByDigest: Record<string, ExplorationNodePayload[]>;
  activeDigestIds: string[];
}

export function collapseDigestGraph(
  rawNodes: ExplorationNodePayload[],
  rawEdges: ExplorationEdgePayload[],
  expandAll: boolean,
  expandedDigestIds: Set<string>,
): CollapsedGraphResult {
  const nodeById = new Map<string, ExplorationNodePayload>();
  for (const n of rawNodes) nodeById.set(n.id, n);

  const coversByDigest = new Map<string, string[]>();
  for (const e of rawEdges) {
    if (e.relation === 'covers') {
      const list = coversByDigest.get(e.source) ?? [];
      if (!list.includes(e.target) && nodeById.has(e.target)) list.push(e.target);
      coversByDigest.set(e.source, list);
    }
  }
  for (const n of rawNodes) {
    if (n.kind === 'digest' && Array.isArray(n.meta?.covered_ids)) {
      const list = coversByDigest.get(n.id) ?? [];
      for (const cid of n.meta.covered_ids) {
        if (!list.includes(cid) && nodeById.has(cid)) list.push(cid);
      }
      coversByDigest.set(n.id, list);
    }
  }

  const coveredMembersByDigest: Record<string, ExplorationNodePayload[]> = {};
  const activeDigestIds: string[] = [];

  for (const n of rawNodes) {
    if (n.kind !== 'digest') continue;
    const memberIds = coversByDigest.get(n.id) ?? [];
    const members = memberIds
      .map((id) => nodeById.get(id))
      .filter((x): x is ExplorationNodePayload => Boolean(x));
    coveredMembersByDigest[n.id] = members;
    if (members.length > 0 && (n.meta?.digest_status ?? 'active') !== 'dismissed') {
      activeDigestIds.push(n.id);
    }
  }

  const hiddenToDigest = new Map<string, string>();
  const hiddenDigests = new Set<string>();

  for (const n of rawNodes) {
    if (n.kind !== 'digest') continue;
    const members = coveredMembersByDigest[n.id] ?? [];
    const shouldCollapse =
      !expandAll &&
      !expandedDigestIds.has(n.id) &&
      members.length > 0 &&
      (n.meta?.digest_status ?? 'active') !== 'dismissed';

    if (shouldCollapse) {
      for (const m of members) hiddenToDigest.set(m.id, n.id);
    } else {
      hiddenDigests.add(n.id);
    }
  }

  const visibleNodes = rawNodes.filter((n) =>
    n.kind === 'digest' ? !hiddenDigests.has(n.id) : !hiddenToDigest.has(n.id),
  );
  const visibleSet = new Set(visibleNodes.map((n) => n.id));

  const seenEdgeKey = new Set<string>();
  const visibleEdges: ExplorationEdgePayload[] = [];

  for (const e of rawEdges) {
    if (e.relation === 'covers') continue;
    const src = hiddenToDigest.get(e.source) ?? e.source;
    const tgt = hiddenToDigest.get(e.target) ?? e.target;
    if (src === tgt || !visibleSet.has(src) || !visibleSet.has(tgt)) continue;
    const key = `${src}->${tgt}:${e.relation}:${e.label || ''}`;
    if (seenEdgeKey.has(key)) continue;
    seenEdgeKey.add(key);
    visibleEdges.push({
      ...e,
      id: src === e.source && tgt === e.target ? e.id : `rewired:${key}`,
      source: src,
      target: tgt,
    });
  }

  return {
    nodes: visibleNodes,
    edges: visibleEdges,
    coveredMembersByDigest,
    activeDigestIds,
  };
}

export function computeLayout(
  nodes: ExplorationNodePayload[],
  edges: ExplorationEdgePayload[],
): Map<string, { x: number; y: number }> {
  const positions = new Map<string, { x: number; y: number }>();
  if (nodes.length === 0) return positions;

  const nodeMap = new Map<string, ExplorationNodePayload>();
  const orderedIds: string[] = [];
  for (const n of nodes) {
    nodeMap.set(n.id, n);
    orderedIds.push(n.id);
  }

  const rawAdj = new Map<string, ExplorationEdgePayload[]>();
  for (const id of orderedIds) rawAdj.set(id, []);
  for (const e of edges) {
    if (nodeMap.has(e.source) && nodeMap.has(e.target) && e.source !== e.target) {
      rawAdj.get(e.source)!.push(e);
    }
  }

  const color = new Map<string, number>();
  const backEdgeIds = new Set<string>();
  for (const startId of orderedIds) {
    if ((color.get(startId) ?? 0) !== 0) continue;
    const stack: Array<{ id: string; idx: number }> = [{ id: startId, idx: 0 }];
    color.set(startId, 1);
    while (stack.length > 0) {
      const top = stack[stack.length - 1];
      const outEdges = rawAdj.get(top.id) ?? [];
      if (top.idx >= outEdges.length) {
        color.set(top.id, 2);
        stack.pop();
        continue;
      }
      const edge = outEdges[top.idx++];
      const tgtColor = color.get(edge.target) ?? 0;
      if (tgtColor === 1) backEdgeIds.add(edge.id);
      else if (tgtColor === 0) {
        color.set(edge.target, 1);
        stack.push({ id: edge.target, idx: 0 });
      }
    }
  }

  const dagEdges = edges.filter(
    (e) =>
      nodeMap.has(e.source) &&
      nodeMap.has(e.target) &&
      e.source !== e.target &&
      !backEdgeIds.has(e.id),
  );

  const inDegree = new Map<string, number>();
  const outMap = new Map<string, string[]>();
  const inMap = new Map<string, string[]>();
  for (const id of orderedIds) {
    inDegree.set(id, 0);
    outMap.set(id, []);
    inMap.set(id, []);
  }
  for (const e of dagEdges) {
    outMap.get(e.source)!.push(e.target);
    inMap.get(e.target)!.push(e.source);
    inDegree.set(e.target, (inDegree.get(e.target) ?? 0) + 1);
  }

  const queue: string[] = [];
  for (const id of orderedIds) {
    if ((inDegree.get(id) ?? 0) === 0) queue.push(id);
  }

  const colOf = new Map<string, number>();
  let qIdx = 0;
  while (qIdx < queue.length) {
    const u = queue[qIdx++];
    const preds = inMap.get(u) ?? [];
    let col = 0;
    for (const p of preds) col = Math.max(col, (colOf.get(p) ?? 0) + 1);
    colOf.set(u, col);
    for (const v of outMap.get(u) ?? []) {
      const nextDeg = (inDegree.get(v) ?? 1) - 1;
      inDegree.set(v, nextDeg);
      if (nextDeg === 0) queue.push(v);
    }
  }
  for (const id of orderedIds) {
    if (!colOf.has(id)) colOf.set(id, 0);
  }

  const maxCol = Math.max(0, ...Array.from(colOf.values()));
  const columns: string[][] = Array.from({ length: maxCol + 1 }, () => []);
  for (const id of orderedIds) columns[colOf.get(id) ?? 0].push(id);

  const baseCompare = (a: string, b: string): number => {
    const na = nodeMap.get(a)!;
    const nb = nodeMap.get(b)!;
    const ka = KIND_ORDER[na.kind] ?? 9;
    const kb = KIND_ORDER[nb.kind] ?? 9;
    if (ka !== kb) return ka - kb;
    const oa = na.meta?.item_ord ?? 9999;
    const ob = nb.meta?.item_ord ?? 9999;
    if (oa !== ob) return oa - ob;
    return a.localeCompare(b);
  };
  for (const col of columns) col.sort(baseCompare);

  const rankOf = new Map<string, number>();
  const refreshRanks = () => {
    for (const col of columns) col.forEach((id, idx) => rankOf.set(id, idx));
  };
  refreshRanks();

  for (let pass = 0; pass < 4; pass++) {
    const forward = pass % 2 === 0;
    const start = forward ? 1 : maxCol - 1;
    const end = forward ? maxCol : 0;
    const step = forward ? 1 : -1;
    for (let c = start; forward ? c <= end : c >= end; c += step) {
      const col = columns[c];
      if (!col || col.length <= 1) continue;
      const scores = new Map<string, number>();
      for (const id of col) {
        const neighbors = forward ? inMap.get(id) ?? [] : outMap.get(id) ?? [];
        const valid = neighbors
          .map((nid) => rankOf.get(nid))
          .filter((r): r is number => typeof r === 'number');
        scores.set(
          id,
          valid.length > 0 ? valid.reduce((s, r) => s + r, 0) / valid.length : rankOf.get(id) ?? 0,
        );
      }
      col.sort((a, b) => {
        const diff = (scores.get(a) ?? 0) - (scores.get(b) ?? 0);
        return Math.abs(diff) > 1e-4 ? diff : baseCompare(a, b);
      });
      refreshRanks();
    }
  }

  const colHeights = columns.map((col) => {
    let total = 0;
    col.forEach((id, idx) => {
      total += estimateNodeHeight(nodeMap.get(id)!);
      if (idx > 0) total += ROW_GAP;
    });
    return total;
  });
  const maxHeight = Math.max(240, ...colHeights);

  columns.forEach((col, cIdx) => {
    const x = PAD_X + cIdx * (NODE_WIDTH + COL_GAP);
    let y = PAD_Y + Math.max(0, Math.round((maxHeight - colHeights[cIdx]) / 2));
    for (const id of col) {
      positions.set(id, { x, y });
      y += estimateNodeHeight(nodeMap.get(id)!) + ROW_GAP;
    }
  });

  return positions;
}
