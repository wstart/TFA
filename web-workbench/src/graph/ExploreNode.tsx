import React from 'react';
import { Handle, Position, type Node, type NodeProps } from '@xyflow/react';
import {
  Award,
  CheckCircle2,
  Circle,
  CircleDot,
  CornerDownRight,
  FileText,
  Flag,
  GitBranch,
  Hammer,
  Hand,
  Layers,
  MessageSquare,
  RotateCcw,
  SearchCheck,
  Sparkles,
  Undo2,
} from 'lucide-react';
import { stripMarkdown } from '../MarkdownContent';
import type { ExplorationNodePayload, ExploreFlowNodeData } from '../types';

export type ExploreFlowNode = Node<ExploreFlowNodeData, 'explore'>;

function renderIcon(node: ExplorationNodePayload) {
  const props = { size: 13, strokeWidth: 1.8, 'aria-hidden': true as const };
  switch (node.kind) {
    case 'origin':
      return <Flag {...props} />;
    case 'goal':
      if (node.tone === 'positive' || node.meta?.item_done) return <CheckCircle2 {...props} />;
      if (node.tone === 'attention' || node.tone === 'error') return <Hand {...props} />;
      if (node.is_running || node.tone === 'active') return <CircleDot {...props} />;
      return <Circle {...props} />;
    case 'intent':
      if (node.sub_badge.includes('打回') || node.title.includes('打回')) return <RotateCcw {...props} />;
      if (node.sub_badge.includes('评审') || node.status_text.includes('评审')) return <SearchCheck {...props} />;
      return <Hammer {...props} />;
    case 'fact':
      if (node.meta?.branch || node.sub_badge.includes('代码')) return <GitBranch {...props} />;
      if (node.sub_badge.includes('留言') || node.sub_badge.includes('提问')) return <MessageSquare {...props} />;
      return <FileText {...props} />;
    case 'finding':
      return node.meta?.knowledge_id ? <Sparkles {...props} /> : <Award {...props} />;
    case 'inherited':
      if (node.sub_badge.includes('退回')) return <Undo2 {...props} />;
      if (node.sub_badge.includes('经验')) return <Sparkles {...props} />;
      return <CornerDownRight {...props} />;
    case 'digest':
      return <Layers {...props} />;
    default:
      return <FileText {...props} />;
  }
}

function ExploreNodeInner({ data, selected }: NodeProps<ExploreFlowNode>) {
  const { payload, dimmed, highlighted, dragging, coveredCount } = data;
  const isSelected = Boolean(selected || data.selected);

  const classes = [
    'eg-node',
    `eg-kind-${payload.kind}`,
    `eg-tone-${payload.tone}`,
    payload.is_running ? 'is-running' : '',
    payload.kind === 'goal' && (payload.tone === 'positive' || payload.meta?.item_done)
      ? 'is-goal-done'
      : '',
    payload.kind === 'intent' && !payload.is_running && payload.tone === 'neutral'
      ? 'is-intent-ended'
      : '',
    payload.kind === 'finding' && payload.meta?.knowledge_id ? 'is-kb' : '',
    isSelected ? 'is-selected' : '',
    highlighted ? 'is-highlighted' : '',
    dimmed ? 'is-dimmed' : '',
    dragging ? 'is-dragging' : '',
  ]
    .filter(Boolean)
    .join(' ');

  const footText = (() => {
    if (payload.kind === 'origin') return payload.timestamp || payload.meta?.scope_name || '';
    if (payload.kind === 'goal') return payload.meta?.assignee_label || payload.sub_badge || '';
    if (payload.kind === 'intent') return payload.timestamp || payload.sub_badge || '';
    if (payload.kind === 'fact') {
      return payload.meta?.branch
        ? `${payload.meta.branch}${payload.timestamp ? ` · ${payload.timestamp}` : ''}`
        : payload.timestamp;
    }
    if (payload.kind === 'finding') {
      const parts: string[] = [];
      if (payload.meta?.deliverables) parts.push('含交付要点');
      if (payload.meta?.pitfalls) parts.push('含避坑记录');
      return parts.join(' · ') || payload.timestamp || '';
    }
    if (payload.kind === 'digest') {
      return coveredCount > 0 ? `查看成员（${coveredCount}）/ 展开` : '查看成员 / 展开';
    }
    return payload.status_text || payload.timestamp || '';
  })();

  return (
    <div className={classes}>
      <Handle type="target" position={Position.Left} className="eg-handle" />
      <div className="eg-node-head">
        <span className="eg-badge">
          <span className="eg-icon">{renderIcon(payload)}</span>
          <span>{payload.badge}</span>
        </span>
        {payload.sub_badge ? (
          <span className="eg-sub-badge" title={payload.sub_badge}>
            {payload.sub_badge}
          </span>
        ) : null}
        <span className="wb-spacer" />
        {payload.is_running ? (
          <span className="eg-live-dot" title="执行中" />
        ) : payload.is_readonly ? (
          <span className="eg-ro-tag">只读</span>
        ) : payload.status_text ? (
          <span className={`wb-tag tone-${payload.tone}`}>{payload.status_text}</span>
        ) : null}
      </div>

      <div className="eg-node-title" title={payload.title}>
        {payload.title}
      </div>

      {payload.summary ? (
        <div className="eg-node-summary" title={stripMarkdown(payload.summary)}>
          {stripMarkdown(payload.summary)}
        </div>
      ) : null}

      {footText ? (
        <div className="eg-node-foot">
          <span className="eg-foot-text">{footText}</span>
          {payload.kind === 'digest' ? <span className="eg-digest-link">详情 ›</span> : null}
        </div>
      ) : null}
      <Handle type="source" position={Position.Right} className="eg-handle" />
    </div>
  );
}

export const ExploreNode = React.memo(ExploreNodeInner);
