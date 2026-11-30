import React, { useCallback, useEffect, useMemo, useRef, useState } from 'react';
import {
  Background,
  BackgroundVariant,
  Controls,
  MiniMap,
  ReactFlow,
  ReactFlowProvider,
  useEdgesState,
  useNodesState,
  useReactFlow,
  type EdgeTypes,
  type NodeTypes,
} from '@xyflow/react';
import {
  ChevronDown,
  ChevronRight,
  Layers,
  Maximize2,
  Minimize2,
  RotateCcw,
  Scan,
} from 'lucide-react';
import type {
  ExplorationGraphPayload,
  ExplorationNodePayload,
  ExploreFlowNodeData,
} from '../types';
import { ExploreEdge, type ExploreFlowEdge } from './ExploreEdge';
import { ExploreNode, type ExploreFlowNode } from './ExploreNode';
import { collapseDigestGraph, computeLayout, NODE_WIDTH } from './layout';
import { NodeDrawer } from './NodeDrawer';

const nodeTypes: NodeTypes = { explore: ExploreNode };
const edgeTypes: EdgeTypes = { explore: ExploreEdge };

interface ExplorationGraphProps {
  taskId: number;
  graph: ExplorationGraphPayload;
  onRefresh: () => Promise<void>;
  onOpenAssign: () => void;
  onOpenTerminal: (target: string) => void;
  onOpenDiff: (ticketId?: number | null) => void;
  onOpenTask: (taskId: number) => void;
  onOpenKnowledge: (kbId: number) => void;
  onDeriveFromKnowledge: (kbId: number, title: string) => void;
}

function ExplorationGraphInner({
  taskId,
  graph,
  onRefresh,
  onOpenAssign,
  onOpenTerminal,
  onOpenDiff,
  onOpenTask,
  onOpenKnowledge,
  onDeriveFromKnowledge,
}: ExplorationGraphProps) {
  const { fitView } = useReactFlow();
  const [reducedMotion, setReducedMotion] = useState<boolean>(() =>
    typeof window !== 'undefined' && window.matchMedia
      ? window.matchMedia('(prefers-reduced-motion: reduce)').matches
      : false,
  );
  const [expanded, setExpanded] = useState<boolean>(Boolean(graph.should_default_expand));
  const [expandColdAll, setExpandColdAll] = useState<boolean>(false);
  const [expandedDigestIds, setExpandedDigestIds] = useState<Set<string>>(() => new Set());
  const [fullscreen, setFullscreen] = useState<boolean>(false);
  const [hoveredNodeId, setHoveredNodeId] = useState<string | null>(null);
  const [draggingNodeId, setDraggingNodeId] = useState<string | null>(null);
  const [selectedNodeId, setSelectedNodeId] = useState<string | null>(null);
  const [breadcrumbDigest, setBreadcrumbDigest] = useState<ExplorationNodePayload | null>(null);

  const [nodes, setNodes, onNodesChange] = useNodesState<ExploreFlowNode>([]);
  const [edges, setEdges, onEdgesChange] = useEdgesState<ExploreFlowEdge>([]);

  const prevPosRef = useRef<Map<string, { x: number; y: number }>>(new Map());
  const needFitRef = useRef<boolean>(true);
  const initializedTaskRef = useRef<number>(taskId);

  useEffect(() => {
    if (initializedTaskRef.current !== taskId) {
      initializedTaskRef.current = taskId;
      prevPosRef.current = new Map();
      needFitRef.current = true;
      setExpanded(Boolean(graph.should_default_expand));
      setSelectedNodeId(null);
      setBreadcrumbDigest(null);
      setExpandColdAll(false);
      setExpandedDigestIds(new Set());
    }
  }, [taskId, graph.should_default_expand]);

  useEffect(() => {
    if (!window.matchMedia) return;
    const mql = window.matchMedia('(prefers-reduced-motion: reduce)');
    const onChange = () => setReducedMotion(mql.matches);
    mql.addEventListener?.('change', onChange);
    return () => mql.removeEventListener?.('change', onChange);
  }, []);

  const collapsed = useMemo(
    () => collapseDigestGraph(graph.nodes, graph.edges, expandColdAll, expandedDigestIds),
    [graph.nodes, graph.edges, expandColdAll, expandedDigestIds],
  );

  const adjacency = useMemo(() => {
    const map = new Map<string, Set<string>>();
    for (const e of collapsed.edges) {
      if (!map.has(e.source)) map.set(e.source, new Set());
      if (!map.has(e.target)) map.set(e.target, new Set());
      map.get(e.source)!.add(e.target);
      map.get(e.target)!.add(e.source);
    }
    return map;
  }, [collapsed.edges]);

  useEffect(() => {
    if (!expanded) return;
    const layoutPos = computeLayout(collapsed.nodes, collapsed.edges);
    const nextPositions = new Map<string, { x: number; y: number }>();

    setNodes(
      collapsed.nodes.map((n) => {
        const pos = prevPosRef.current.get(n.id) ?? layoutPos.get(n.id) ?? { x: 40, y: 40 };
        nextPositions.set(n.id, pos);
        const coveredCount =
          collapsed.coveredMembersByDigest[n.id]?.length ?? n.meta?.covered_count ?? 0;
        return {
          id: n.id,
          type: 'explore',
          position: pos,
          width: NODE_WIDTH,
          data: {
            payload: n,
            dimmed: false,
            highlighted: false,
            selected: n.id === selectedNodeId,
            dragging: false,
            coveredCount,
          },
        };
      }),
    );
    prevPosRef.current = nextPositions;

    setEdges(
      collapsed.edges.map((e) => ({
        id: e.id,
        source: e.source,
        target: e.target,
        type: 'explore',
        data: {
          relation: e.relation,
          label: e.label,
          isRunning: e.is_running,
          isRework: e.is_rework,
          isCrossTask: e.is_cross_task,
          dimmed: false,
          highlighted: false,
          reducedMotion,
        },
      })),
    );

    if (needFitRef.current) {
      needFitRef.current = false;
      requestAnimationFrame(() => {
        fitView({ padding: 0.16, duration: reducedMotion ? 0 : 240, maxZoom: 1.15 });
      });
    }
  }, [collapsed, expanded, fitView, reducedMotion, setEdges, setNodes]);

  useEffect(() => {
    const activeHover = draggingNodeId ? null : hoveredNodeId;
    const neighbors = activeHover ? adjacency.get(activeHover) : undefined;
    setNodes((prev) =>
      prev.map((n) => {
        const isHl = Boolean(activeHover && (n.id === activeHover || neighbors?.has(n.id)));
        const isDim = Boolean(activeHover && !isHl);
        const isSel = n.id === selectedNodeId;
        const isDrag = n.id === draggingNodeId;
        if (
          n.data.highlighted === isHl &&
          n.data.dimmed === isDim &&
          n.data.selected === isSel &&
          n.data.dragging === isDrag
        ) {
          return n;
        }
        return {
          ...n,
          data: { ...n.data, highlighted: isHl, dimmed: isDim, selected: isSel, dragging: isDrag },
        };
      }),
    );
    setEdges((prev) =>
      prev.map((e) => {
        const isHl = Boolean(activeHover && (e.source === activeHover || e.target === activeHover));
        const isDim = Boolean(activeHover && !isHl);
        if (
          e.data?.highlighted === isHl &&
          e.data?.dimmed === isDim &&
          e.data?.reducedMotion === reducedMotion
        ) {
          return e;
        }
        return {
          ...e,
          data: { ...e.data!, highlighted: isHl, dimmed: isDim, reducedMotion },
        };
      }),
    );
  }, [adjacency, draggingNodeId, hoveredNodeId, reducedMotion, selectedNodeId, setEdges, setNodes]);

  useEffect(() => {
    if (!fullscreen) return;
    const prev = document.body.style.overflow;
    document.body.style.overflow = 'hidden';
    const onKey = (e: KeyboardEvent) => {
      if (e.key === 'Escape' && !selectedNodeId) setFullscreen(false);
    };
    window.addEventListener('keydown', onKey);
    requestAnimationFrame(() =>
      fitView({ padding: 0.16, duration: reducedMotion ? 0 : 240, maxZoom: 1.15 }),
    );
    return () => {
      document.body.style.overflow = prev;
      window.removeEventListener('keydown', onKey);
    };
  }, [fitView, fullscreen, reducedMotion, selectedNodeId]);

  const handleFitView = useCallback(() => {
    fitView({ padding: 0.16, duration: reducedMotion ? 0 : 240, maxZoom: 1.15 });
  }, [fitView, reducedMotion]);

  const handleResetLayout = useCallback(() => {
    prevPosRef.current = new Map();
    const layoutPos = computeLayout(collapsed.nodes, collapsed.edges);
    setNodes((prev) =>
      prev.map((n) => {
        const pos = layoutPos.get(n.id) ?? n.position;
        prevPosRef.current.set(n.id, pos);
        return { ...n, position: pos };
      }),
    );
    requestAnimationFrame(() =>
      fitView({ padding: 0.16, duration: reducedMotion ? 0 : 240, maxZoom: 1.15 }),
    );
  }, [collapsed.edges, collapsed.nodes, fitView, reducedMotion, setNodes]);

  const allNodeMap = useMemo(() => {
    const m = new Map<string, ExplorationNodePayload>();
    for (const n of graph.nodes) m.set(n.id, n);
    return m;
  }, [graph.nodes]);

  const selectedNode = selectedNodeId ? allNodeMap.get(selectedNodeId) ?? null : null;
  const hasColdDigests = graph.cold_digest_count > 0 || collapsed.activeDigestIds.length > 0;
  const showMiniMap = collapsed.nodes.length > 4;

  if (!expanded) {
    return (
      <button
        type="button"
        className="eg-expand-bar"
        onClick={() => {
          needFitRef.current = true;
          setExpanded(true);
        }}
      >
        <ChevronRight size={15} />
        <span className="eg-bar-title">探索图谱</span>
        <span className="eg-bar-hint">{graph.compact_hint || graph.stats_text}</span>
        <span className="eg-bar-cta">展开画布</span>
      </button>
    );
  }

  return (
    <div className={`eg-shell${fullscreen ? ' is-fullscreen' : ''}`}>
      <div className="eg-toolbar">
        <div className="eg-toolbar-group">
          <button
            type="button"
            className="wb-btn quiet small"
            onClick={() => {
              setFullscreen(false);
              setSelectedNodeId(null);
              setExpanded(false);
            }}
          >
            <ChevronDown size={14} /> 探索图谱
          </button>
          {graph.stats_text ? <span className="wb-chip">{graph.stats_text}</span> : null}
        </div>

        <div className="eg-toolbar-group">
          {hasColdDigests ? (
            <button
              type="button"
              className="wb-btn small"
              onClick={() => {
                needFitRef.current = true;
                setExpandedDigestIds(new Set());
                setExpandColdAll((v) => !v);
              }}
            >
              <Layers size={13} />
              {expandColdAll
                ? '收起冷分支'
                : `展开冷分支（${graph.cold_digest_count || collapsed.activeDigestIds.length}）`}
            </button>
          ) : null}
          <button type="button" className="wb-btn small" onClick={handleFitView}>
            <Scan size={13} /> 适配视图
          </button>
          <button type="button" className="wb-btn small" onClick={handleResetLayout}>
            <RotateCcw size={13} /> 重置排版
          </button>
          <button
            type="button"
            className="wb-btn small"
            onClick={() => setFullscreen((v) => !v)}
          >
            {fullscreen ? <Minimize2 size={13} /> : <Maximize2 size={13} />}
            {fullscreen ? '退出全屏' : '全屏'}
          </button>
        </div>
      </div>

      <div className="eg-stage">
        <ReactFlow
          nodes={nodes}
          edges={edges}
          nodeTypes={nodeTypes}
          edgeTypes={edgeTypes}
          onNodesChange={onNodesChange}
          onEdgesChange={onEdgesChange}
          minZoom={0.35}
          maxZoom={1.65}
          nodesConnectable={false}
          elementsSelectable
          proOptions={{ hideAttribution: true }}
          onNodeMouseEnter={(_, node) => setHoveredNodeId(node.id)}
          onNodeMouseLeave={() => setHoveredNodeId(null)}
          onNodeDragStart={(_, node) => {
            setDraggingNodeId(node.id);
            setHoveredNodeId(null);
          }}
          onNodeDragStop={(_, node) => {
            setDraggingNodeId(null);
            prevPosRef.current.set(node.id, { x: node.position.x, y: node.position.y });
          }}
          onNodeClick={(_, node) => {
            setBreadcrumbDigest(null);
            setSelectedNodeId(node.id);
          }}
          onPaneClick={() => {
            setSelectedNodeId(null);
            setBreadcrumbDigest(null);
          }}
        >
          <Background variant={BackgroundVariant.Dots} gap={18} size={1.2} color="var(--dot-grid)" />
          <Controls showInteractive={false} position="bottom-left" />
          {showMiniMap ? (
            <MiniMap
              pannable
              zoomable
              position="bottom-right"
              className="eg-minimap"
              maskColor="var(--backdrop)"
              nodeStrokeWidth={1}
              nodeColor={(n) => {
                const p = (n.data as ExploreFlowNodeData | undefined)?.payload;
                if (!p) return 'var(--mist)';
                if (p.is_running || p.tone === 'active') return 'var(--charcoal)';
                if (p.tone === 'attention' || p.tone === 'error') return 'var(--amber)';
                if (p.tone === 'positive' || p.kind === 'finding') return 'var(--sage)';
                return 'var(--mist)';
              }}
            />
          ) : null}
        </ReactFlow>

        {selectedNode ? (
          <NodeDrawer
            taskId={taskId}
            graph={graph}
            node={selectedNode}
            coveredMembers={collapsed.coveredMembersByDigest[selectedNode.id] ?? []}
            isDigestExpanded={expandColdAll || expandedDigestIds.has(selectedNode.id)}
            breadcrumbDigest={breadcrumbDigest}
            onClose={() => {
              setSelectedNodeId(null);
              setBreadcrumbDigest(null);
            }}
            onSelectNode={(nextId, fromDigest) => {
              if (fromDigest) setBreadcrumbDigest(fromDigest);
              setSelectedNodeId(nextId);
            }}
            onBackToDigest={() => {
              if (breadcrumbDigest) {
                setSelectedNodeId(breadcrumbDigest.id);
                setBreadcrumbDigest(null);
              }
            }}
            onToggleDigestExpand={(digestId) => {
              needFitRef.current = true;
              setExpandColdAll(false);
              setExpandedDigestIds((prev) => {
                const next = new Set(prev);
                if (next.has(digestId)) next.delete(digestId);
                else next.add(digestId);
                return next;
              });
              setSelectedNodeId(null);
              setBreadcrumbDigest(null);
            }}
            onRefresh={onRefresh}
            onOpenAssign={onOpenAssign}
            onOpenTerminal={onOpenTerminal}
            onOpenDiff={onOpenDiff}
            onOpenTask={onOpenTask}
            onOpenKnowledge={onOpenKnowledge}
            onDeriveFromKnowledge={onDeriveFromKnowledge}
          />
        ) : null}
      </div>
    </div>
  );
}

export function ExplorationGraph(props: ExplorationGraphProps) {
  return (
    <ReactFlowProvider>
      <ExplorationGraphInner {...props} />
    </ReactFlowProvider>
  );
}
