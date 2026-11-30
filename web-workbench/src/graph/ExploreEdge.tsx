import React from 'react';
import {
  BaseEdge,
  EdgeLabelRenderer,
  getBezierPath,
  type Edge,
  type EdgeProps,
} from '@xyflow/react';
import type { ExploreFlowEdgeData } from '../types';

export type ExploreFlowEdge = Edge<ExploreFlowEdgeData, 'explore'>;

function strokeOf(data: ExploreFlowEdgeData | undefined): string {
  if (!data) return 'var(--cool-stone)';
  if (data.isRunning) return 'var(--charcoal)';
  if (data.relation === 'proves') return 'var(--sage)';
  if (data.relation === 'derived_from') {
    if (data.isCrossTask) return 'var(--dust-blue-strong)';
    if (data.isRework) return 'var(--amber)';
    return 'var(--slate)';
  }
  if (data.relation === 'yields') return 'var(--slate)';
  if (data.highlighted) return 'var(--charcoal)';
  return 'var(--cool-stone)';
}

function ExploreEdgeInner({
  id,
  sourceX,
  sourceY,
  targetX,
  targetY,
  sourcePosition,
  targetPosition,
  data,
}: EdgeProps<ExploreFlowEdge>) {
  const [edgePath, labelX, labelY] = getBezierPath({
    sourceX,
    sourceY,
    sourcePosition,
    targetX,
    targetY,
    targetPosition,
    curvature: 0.34,
  });

  const relation = data?.relation ?? 'spawns';
  const isRunning = Boolean(data?.isRunning && relation === 'spawns');
  const isRework = Boolean(data?.isRework);
  const highlighted = Boolean(data?.highlighted);
  const dimmed = Boolean(data?.dimmed);
  const reducedMotion = Boolean(data?.reducedMotion);
  const label = data?.label || (isRework ? '打回' : '');

  const stroke = strokeOf(data);
  const strokeWidth = highlighted
    ? 2
    : isRunning
      ? 1.8
      : relation === 'proves'
        ? 1.6
        : relation === 'spawns'
          ? 1.5
          : 1.4;
  const dashArray = isRunning
    ? '6 4'
    : relation === 'derived_from'
      ? '5 3.5'
      : relation === 'covers'
        ? '3 3'
        : undefined;
  const opacity = dimmed ? 0.18 : 1;
  const arrowPoints = `${targetX},${targetY} ${targetX - 5.5},${targetY - 2.8} ${targetX - 4.4},${targetY} ${targetX - 5.5},${targetY + 2.8}`;

  return (
    <g className="eg-edge-group" style={{ opacity }}>
      <BaseEdge
        id={id}
        path={edgePath}
        className={`eg-edge-path${isRunning && !reducedMotion ? ' is-flowing' : ''}`}
        style={{ stroke, strokeWidth, strokeDasharray: dashArray, fill: 'none' }}
      />
      <circle cx={sourceX} cy={sourceY} r={2.25} fill={stroke} />
      <polygon points={arrowPoints} fill={stroke} />
      {label ? (
        <EdgeLabelRenderer>
          <div
            className={`eg-edge-label${isRework ? ' is-rework' : ''}`}
            style={{
              transform: `translate(-50%, -50%) translate(${labelX}px, ${labelY}px)`,
              opacity,
            }}
          >
            {label}
          </div>
        </EdgeLabelRenderer>
      ) : null}
    </g>
  );
}

export const ExploreEdge = React.memo(ExploreEdgeInner);
