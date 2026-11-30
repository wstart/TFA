import React, { useEffect, useState } from 'react';
import {
  ArrowLeft,
  Check,
  Copy,
  ExternalLink,
  GitBranch,
  Layers,
  Pin,
  Terminal,
  Unlink,
  X,
} from 'lucide-react';
import { api } from '../api';
import { MarkdownContent, stripMarkdown } from '../MarkdownContent';
import type { ExplorationGraphPayload, ExplorationNodePayload } from '../types';

interface NodeDrawerProps {
  taskId: number;
  graph: ExplorationGraphPayload;
  node: ExplorationNodePayload | null;
  coveredMembers: ExplorationNodePayload[];
  isDigestExpanded: boolean;
  breadcrumbDigest: ExplorationNodePayload | null;
  onClose: () => void;
  onSelectNode: (nodeId: string, fromDigest?: ExplorationNodePayload | null) => void;
  onBackToDigest: () => void;
  onToggleDigestExpand: (digestId: string) => void;
  onRefresh: () => Promise<void>;
  onOpenAssign: () => void;
  onOpenTerminal: (target: string) => void;
  onOpenDiff: (ticketId?: number | null) => void;
  onOpenTask: (taskId: number) => void;
  onOpenKnowledge: (kbId: number) => void;
  onDeriveFromKnowledge: (kbId: number, title: string) => void;
}

export function NodeDrawer({
  taskId,
  graph,
  node,
  coveredMembers,
  isDigestExpanded,
  breadcrumbDigest,
  onClose,
  onSelectNode,
  onBackToDigest,
  onToggleDigestExpand,
  onRefresh,
  onOpenAssign,
  onOpenTerminal,
  onOpenDiff,
  onOpenTask,
  onOpenKnowledge,
  onDeriveFromKnowledge,
}: NodeDrawerProps) {
  const [busy, setBusy] = useState(false);
  const [notice, setNotice] = useState<{ text: string; isError?: boolean } | null>(null);
  const [copied, setCopied] = useState(false);
  const [showSummary, setShowSummary] = useState(false);
  const [summaryDraft, setSummaryDraft] = useState('');
  const [showFeedback, setShowFeedback] = useState<'reject' | 'feedback' | null>(null);
  const [feedbackText, setFeedbackText] = useState('');

  useEffect(() => {
    setNotice(null);
    setCopied(false);
    setShowSummary(false);
    setShowFeedback(null);
    setFeedbackText('');
    setSummaryDraft(node?.detail || node?.summary || '');
  }, [node?.id]);

  useEffect(() => {
    if (!node) return;
    const onKey = (e: KeyboardEvent) => {
      if (e.key === 'Escape') {
        e.stopPropagation();
        onClose();
      }
    };
    window.addEventListener('keydown', onKey);
    return () => window.removeEventListener('keydown', onKey);
  }, [node, onClose]);

  if (!node) return null;

  const meta = node.meta || {};
  const ticketId = meta.ticket_id ?? parseIntFromId(node.id, 'ticket:');
  const itemOrd = meta.item_ord ?? parseIntFromId(node.id, `goal:${taskId}:`);
  const relatedTaskId = meta.related_task_id ?? parseIntFromId(node.id, 'task:');
  const knowledgeId = meta.knowledge_id ?? parseIntFromId(node.id, 'kb:');
  const isGoalDone = Boolean(meta.item_done || node.tone === 'positive');

  const runAction = async (fn: () => Promise<unknown>, okMsg: string) => {
    setBusy(true);
    setNotice(null);
    try {
      await fn();
      setNotice({ text: okMsg });
      await onRefresh();
    } catch (err) {
      setNotice({
        text: err instanceof Error ? err.message : '操作失败，请稍后重试。',
        isError: true,
      });
    } finally {
      setBusy(false);
    }
  };

  const handleCopy = async () => {
    const text = node.detail || node.summary || node.title;
    try {
      await navigator.clipboard.writeText(text);
    } catch {
      const ta = document.createElement('textarea');
      ta.value = text;
      ta.style.position = 'fixed';
      ta.style.top = '-9999px';
      document.body.appendChild(ta);
      ta.select();
      document.execCommand('copy');
      document.body.removeChild(ta);
    }
    setCopied(true);
    setTimeout(() => setCopied(false), 1800);
  };

  return (
    <aside className="eg-drawer" role="dialog" aria-label={`${node.badge} 详情`}>
      <div className="eg-drawer-head">
        <div className="eg-drawer-head-left">
          {breadcrumbDigest ? (
            <button type="button" className="wb-btn quiet small" onClick={onBackToDigest}>
              <ArrowLeft size={13} /> 返回历史摘要
            </button>
          ) : null}
          <div className="eg-drawer-badges">
            <span className="eg-badge">{node.badge}</span>
            {node.sub_badge ? <span className="eg-sub-badge">{node.sub_badge}</span> : null}
            {node.is_readonly ? <span className="eg-ro-tag">只读溯源</span> : null}
            {node.status_text ? (
              <span className={`wb-tag tone-${node.tone}`}>{node.status_text}</span>
            ) : null}
          </div>
          <h3 className="eg-drawer-title">{node.title}</h3>
        </div>
        <button type="button" className="wb-btn quiet small" onClick={onClose} aria-label="关闭">
          <X size={15} />
        </button>
      </div>

      <div className="eg-drawer-body">
        {notice ? (
          <div className={`wb-alert${notice.isError ? ' is-error' : ' is-positive'}`}>
            {notice.text}
          </div>
        ) : null}

        <div className="wb-chip-row">
          {meta.scope_name ? <span className="wb-chip">目录 · {meta.scope_name}</span> : null}
          {meta.assignee_label ? <span className="wb-chip">执行 · {meta.assignee_label}</span> : null}
          {meta.branch ? <span className="wb-chip mono">{meta.branch}</span> : null}
          {meta.diff_stats ? <span className="wb-chip mono">{meta.diff_stats}</span> : null}
          {node.timestamp ? <span className="wb-chip muted mono">{node.timestamp}</span> : null}
        </div>

        {node.detail || node.summary ? (
          <div className="eg-drawer-sec">
            <div className="eg-drawer-lbl">
              {node.kind === 'origin'
                ? '请求原文'
                : node.kind === 'finding'
                  ? '一句话结论'
                  : '详情'}
            </div>
            <div className="eg-drawer-text">
              <MarkdownContent text={node.detail || node.summary} compact />
            </div>
          </div>
        ) : null}

        {node.kind === 'finding' && meta.deliverables ? (
          <div className="eg-drawer-sec">
            <div className="eg-drawer-lbl">交付要点</div>
            <div className="eg-drawer-box">
              <MarkdownContent text={meta.deliverables} compact />
            </div>
          </div>
        ) : null}
        {node.kind === 'finding' && meta.pitfalls ? (
          <div className="eg-drawer-sec">
            <div className="eg-drawer-lbl">避坑记录</div>
            <div className="eg-drawer-box is-amber">
              <MarkdownContent text={meta.pitfalls} compact />
            </div>
          </div>
        ) : null}
        {node.kind === 'finding' && meta.key_files ? (
          <div className="eg-drawer-sec">
            <div className="eg-drawer-lbl">涉及文件</div>
            <div className="eg-drawer-box mono small">{meta.key_files}</div>
          </div>
        ) : null}

        {node.kind === 'digest' ? (
          <div className="eg-drawer-sec">
            <div className="eg-drawer-lbl">已折叠成员（{coveredMembers.length} 项）</div>
            <ul className="eg-member-list">
              {coveredMembers.map((m) => (
                <li key={m.id}>
                  <button
                    type="button"
                    className="eg-member-item"
                    onClick={() => onSelectNode(m.id, node)}
                  >
                    <span className="eg-member-top">
                      <span className="eg-badge">{m.badge}</span>
                      {m.status_text ? (
                        <span className={`wb-tag tone-${m.tone}`}>{m.status_text}</span>
                      ) : null}
                      <span className="eg-member-time">{m.timestamp}</span>
                    </span>
                    <span className="eg-member-title">{m.title}</span>
                    {m.summary ? (
                      <span className="eg-member-summary">{stripMarkdown(m.summary)}</span>
                    ) : null}
                  </button>
                </li>
              ))}
            </ul>
          </div>
        ) : null}

        {node.kind === 'goal' && showSummary && itemOrd ? (
          <form
            className="eg-inline-form"
            onSubmit={(e) => {
              e.preventDefault();
              void runAction(
                () => api.editTaskItem(taskId, itemOrd, { summary: summaryDraft }),
                '已保存执行摘要',
              ).then(() => setShowSummary(false));
            }}
          >
            <label className="wb-field">
              <span className="wb-field-label">第 {itemOrd} 项执行摘要</span>
              <textarea
                rows={4}
                value={summaryDraft}
                onChange={(e) => setSummaryDraft(e.target.value)}
                placeholder="填写关键结果或验证说明"
              />
            </label>
            <div className="wb-row-end">
              <button type="button" className="wb-btn quiet small" onClick={() => setShowSummary(false)}>
                取消
              </button>
              <button type="submit" className="wb-btn primary small" disabled={busy}>
                保存摘要
              </button>
            </div>
          </form>
        ) : null}

        {showFeedback ? (
          <form
            className="eg-inline-form"
            onSubmit={(e) => {
              e.preventDefault();
              if (!feedbackText.trim()) return;
              if (showFeedback === 'reject') {
                void runAction(
                  () => api.rejectTask(taskId, feedbackText.trim()),
                  '已打回任务',
                ).then(() => setShowFeedback(null));
              } else if (ticketId) {
                void runAction(
                  () => api.ticketAction(ticketId, 'feedback', feedbackText.trim()),
                  '已发送补充说明',
                ).then(() => setShowFeedback(null));
              }
            }}
          >
            <label className="wb-field">
              <span className="wb-field-label">
                {showFeedback === 'reject' ? '打回意见' : '回答或补充说明'}
              </span>
              <textarea
                rows={3}
                required
                value={feedbackText}
                onChange={(e) => setFeedbackText(e.target.value)}
                placeholder="输入具体要求，执行者将立即收到"
              />
            </label>
            <div className="wb-row-end">
              <button type="button" className="wb-btn quiet small" onClick={() => setShowFeedback(null)}>
                取消
              </button>
              <button type="submit" className="wb-btn primary small" disabled={busy}>
                发送
              </button>
            </div>
          </form>
        ) : null}
      </div>

      <div className="eg-drawer-foot">
        {node.kind === 'origin' ? (
          <button
            type="button"
            className={`wb-btn small${copied ? ' is-copied' : ''}`}
            onClick={() => void handleCopy()}
          >
            {copied ? <Check size={13} /> : <Copy size={13} />}
            {copied ? '已复制' : '复制原文'}
          </button>
        ) : null}

        {node.kind === 'goal' && itemOrd ? (
          <>
            {!meta.assignee_label || meta.assignee_label === '未定' ? (
              <button type="button" className="wb-btn small" onClick={onOpenAssign}>
                定谁来做…
              </button>
            ) : null}
            <button type="button" className="wb-btn small" onClick={() => setShowSummary((v) => !v)}>
              编辑摘要…
            </button>
            <button
              type="button"
              className="wb-btn primary small"
              disabled={busy}
              onClick={() =>
                void runAction(
                  () => api.toggleTaskItem(taskId, itemOrd),
                  isGoalDone ? '已标回待做' : '已标为完成',
                )
              }
            >
              {isGoalDone ? '标回待做' : '标为完成'}
            </button>
          </>
        ) : null}

        {node.kind === 'intent' ? (
          <>
            {ticketId ? (
              <button
                type="button"
                className="wb-btn small"
                onClick={() => onOpenDiff(ticketId)}
              >
                <GitBranch size={13} /> 看改动
              </button>
            ) : null}
            {ticketId ? (
              <button
                type="button"
                className="wb-btn small"
                onClick={() => onOpenTerminal(`ticket:${ticketId}`)}
              >
                <Terminal size={13} /> 打开工单终端
              </button>
            ) : null}
            {ticketId && (node.tone === 'attention' || node.tone === 'error') ? (
              <button
                type="button"
                className="wb-btn small"
                onClick={() => setShowFeedback('feedback')}
              >
                补充 / 回答…
              </button>
            ) : null}
            {node.status_text.includes('评审') ? (
              <>
                <button
                  type="button"
                  className="wb-btn small"
                  onClick={() => setShowFeedback('reject')}
                >
                  打回…
                </button>
                <button
                  type="button"
                  className="wb-btn primary small"
                  disabled={busy}
                  onClick={() =>
                    void runAction(
                      () => (ticketId ? api.ticketAction(ticketId, 'approve') : api.approveTask(taskId)),
                      '已通过评审',
                    )
                  }
                >
                  通过
                </button>
              </>
            ) : null}
            {ticketId && node.tone === 'error' ? (
              <button
                type="button"
                className="wb-btn primary small"
                disabled={busy}
                onClick={() => void runAction(() => api.ticketAction(ticketId, 'retry'), '已重新派发重试')}
              >
                重试
              </button>
            ) : null}
          </>
        ) : null}

        {node.kind === 'fact' ? (
          <>
            {meta.branch || ticketId ? (
              <button type="button" className="wb-btn small" onClick={() => onOpenDiff(ticketId)}>
                <GitBranch size={13} /> 查看代码改动
              </button>
            ) : null}
            {meta.parent_intent_id ? (
              <button
                type="button"
                className="wb-btn small"
                onClick={() => onSelectNode(meta.parent_intent_id!, null)}
              >
                定位所属轮次
              </button>
            ) : null}
          </>
        ) : null}

        {node.kind === 'finding' ? (
          <>
            {knowledgeId ? (
              <>
                <button
                  type="button"
                  className="wb-btn small"
                  disabled={busy}
                  onClick={() =>
                    void runAction(
                      () => api.pinKnowledge(knowledgeId, !meta.pinned),
                      meta.pinned ? '已取消置顶' : '已置顶常驻',
                    )
                  }
                >
                  <Pin size={12} /> {meta.pinned ? '取消置顶' : '置顶常驻'}
                </button>
                <button
                  type="button"
                  className="wb-btn small"
                  onClick={() => onOpenKnowledge(knowledgeId)}
                >
                  在知识库查看 <ExternalLink size={12} />
                </button>
                <button
                  type="button"
                  className="wb-btn primary small"
                  onClick={() => onDeriveFromKnowledge(knowledgeId, graph.task_title)}
                >
                  接着做…
                </button>
              </>
            ) : null}
          </>
        ) : null}

        {node.kind === 'inherited' ? (
          <>
            {meta.can_unlink_kb_id ? (
              <button
                type="button"
                className="wb-btn quiet small eg-danger-btn"
                disabled={busy}
                onClick={() => {
                  if (!window.confirm(`确定解除与「${node.title}」的关联？`)) return;
                  void runAction(
                    () => api.setTaskKnowledgeLinks(taskId, { unlink_id: meta.can_unlink_kb_id! }),
                    '已解除关联',
                  ).then(() => onClose());
                }}
              >
                <Unlink size={12} /> 解除关联
              </button>
            ) : null}
            {knowledgeId ? (
              <button
                type="button"
                className="wb-btn primary small"
                onClick={() => onOpenKnowledge(knowledgeId)}
              >
                查看知识卡 <ExternalLink size={12} />
              </button>
            ) : relatedTaskId ? (
              <button
                type="button"
                className="wb-btn primary small"
                onClick={() => onOpenTask(relatedTaskId)}
              >
                打开任务 <ExternalLink size={12} />
              </button>
            ) : null}
          </>
        ) : null}

        {node.kind === 'digest' ? (
          <button
            type="button"
            className="wb-btn primary small"
            onClick={() => onToggleDigestExpand(node.id)}
          >
            <Layers size={13} /> {isDigestExpanded ? '重新收起此组' : '在画布中展开此组'}
          </button>
        ) : null}
      </div>
    </aside>
  );
}

function parseIntFromId(id: string, prefix: string): number | null {
  if (!id.startsWith(prefix)) return null;
  const n = parseInt(id.slice(prefix.length), 10);
  return Number.isFinite(n) ? n : null;
}
