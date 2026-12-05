import React, { useCallback, useEffect, useRef, useState } from 'react';
import {
  ArrowLeft,
  Check,
  ChevronDown,
  ChevronRight,
  GitBranch,
  Pin,
  Plus,
  Send,
  Sparkles,
  Terminal,
  Trash2,
} from 'lucide-react';
import { api, formatRelativeTime, retryTicket, type DirectReplyDTO } from './api';
import { DiffPanel } from './DiffPanel';
import { ExplorationGraph } from './graph/ExplorationGraph';
import { MarkdownContent } from './MarkdownContent';
import type {
  ExplorationGraphPayload,
  KnowledgeDTO,
  TaskDetailResponse,
  TaskDTO,
} from './types';

interface TaskDetailProps {
  taskId: number;
  fallbackTask?: TaskDTO | null;
  allKnowledge: KnowledgeDTO[];
  onBack: () => void;
  onRefreshSnapshot: () => Promise<void>;
  onOpenAssign: (task: TaskDTO) => void;
  onOpenTerminal: (target: string) => void;
  onOpenTask: (taskId: number) => void;
  onOpenKnowledge: (kbId: number) => void;
  onDeriveFromKnowledge: (kbId: number, title: string, scope: string) => void;
  onNotify: (msg: string, isError?: boolean) => void;
}

export function TaskDetail({
  taskId,
  fallbackTask,
  allKnowledge,
  onBack,
  onRefreshSnapshot,
  onOpenAssign,
  onOpenTerminal,
  onOpenTask,
  onOpenKnowledge,
  onDeriveFromKnowledge,
  onNotify,
}: TaskDetailProps) {
  const [detail, setDetail] = useState<TaskDetailResponse | null>(null);
  const [graph, setGraph] = useState<ExplorationGraphPayload | null>(null);
  const [loading, setLoading] = useState(true);
  const [busy, setBusy] = useState(false);

  const [requestExpanded, setRequestExpanded] = useState(false);
  const [openSummaries, setOpenSummaries] = useState<Set<number>>(() => new Set());
  const [editingSummaryOrd, setEditingSummaryOrd] = useState<number | null>(null);
  const [summaryDraft, setSummaryDraft] = useState('');
  const [newItemText, setNewItemText] = useState('');
  const [showReject, setShowReject] = useState(false);
  const [rejectText, setRejectText] = useState('');
  const [rejectOrds, setRejectOrds] = useState<number[]>([]);
  const [replyTicketId, setReplyTicketId] = useState<number | null>(null);
  const [replyText, setReplyText] = useState('');
  const [showDiff, setShowDiff] = useState(false);
  const [diffTicketId, setDiffTicketId] = useState<number | null>(null);
  const [showLinkPicker, setShowLinkPicker] = useState(false);
  const [followUpText, setFollowUpText] = useState('');
  const [sendingFollowUp, setSendingFollowUp] = useState(false);
  const [followUpReply, setFollowUpReply] = useState<DirectReplyDTO | null>(null);
  const [highlightedOrd, setHighlightedOrd] = useState<number | null>(null);
  const [highlightedReportId, setHighlightedReportId] = useState<number | null>(null);
  const highlightTimerRef = useRef<number | null>(null);

  useEffect(() => {
    return () => {
      if (highlightTimerRef.current !== null) window.clearTimeout(highlightTimerRef.current);
    };
  }, []);

  const loadAll = useCallback(async () => {
    try {
      const [det, g] = await Promise.all([
        api.taskDetail(taskId),
        api.taskGraph(taskId).catch(() => null),
      ]);
      setDetail(det);
      if (g) setGraph(g);
    } catch (err) {
      onNotify(err instanceof Error ? err.message : '加载任务详情失败', true);
    } finally {
      setLoading(false);
    }
  }, [taskId, onNotify]);

  useEffect(() => {
    setLoading(true);
    setShowDiff(false);
    setDiffTicketId(null);
    setShowReject(false);
    setReplyTicketId(null);
    setFollowUpText('');
    setFollowUpReply(null);
    void loadAll();
  }, [taskId, loadAll]);

  // 与全局刷新保持同步
  useEffect(() => {
    const t = window.setInterval(() => {
      if (!document.hidden) void loadAll();
    }, 8000);
    return () => window.clearInterval(t);
  }, [loadAll]);

  const task = detail?.task ?? fallbackTask ?? null;
  if (loading && !task) {
    return (
      <section className="wb-card">
        <div className="wb-muted">正在加载任务详情…</div>
      </section>
    );
  }
  if (!task) {
    return (
      <section className="wb-card">
        <p>找不到任务 A-{taskId}，可能已删除或尚未同步。</p>
        <button type="button" className="wb-btn" onClick={onBack}>
          <ArrowLeft size={14} /> 返回我的工作
        </button>
      </section>
    );
  }

  const refreshBoth = async () => {
    await Promise.all([loadAll(), onRefreshSnapshot()]);
  };

  const handleToggleItem = async (ord: number) => {
    // 乐观更新本地状态
    setDetail((prev) => {
      if (!prev) return prev;
      const items = prev.task.items.map((it) =>
        it.ord === ord
          ? {
              ...it,
              status: it.status === 'done' ? 'todo' : 'done',
              status_label: it.status === 'done' ? '待做' : '完成',
            }
          : it,
      );
      const doneCount = items.filter((i) => i.status === 'done').length;
      return { ...prev, task: { ...prev.task, items, done_count: doneCount } };
    });
    try {
      await api.toggleTaskItem(task.id, ord);
      await refreshBoth();
    } catch (err) {
      onNotify(err instanceof Error ? err.message : '切换失败', true);
      await loadAll();
    }
  };

  const handleAddItem = async (e: React.FormEvent) => {
    e.preventDefault();
    const lines = newItemText
      .split('\n')
      .map((s) => s.trim())
      .filter(Boolean);
    if (lines.length === 0) return;
    setBusy(true);
    try {
      await api.addTaskItems(task.id, lines);
      setNewItemText('');
      onNotify(`已加入 ${lines.length} 项清单`);
      await refreshBoth();
    } catch (err) {
      onNotify(err instanceof Error ? err.message : '添加清单项失败', true);
    } finally {
      setBusy(false);
    }
  };

  const handleSaveSummary = async (ord: number) => {
    setBusy(true);
    try {
      await api.editTaskItem(task.id, ord, { summary: summaryDraft });
      setEditingSummaryOrd(null);
      onNotify('已保存执行摘要');
      await refreshBoth();
    } catch (err) {
      onNotify(err instanceof Error ? err.message : '保存摘要失败', true);
    } finally {
      setBusy(false);
    }
  };

  const handleDeleteItem = async (ord: number, text: string) => {
    if (!window.confirm(`确定删除第 ${ord} 项「${text}」？`)) return;
    try {
      await api.deleteTaskItem(task.id, ord);
      onNotify('已删除清单项');
      await refreshBoth();
    } catch (err) {
      onNotify(err instanceof Error ? err.message : '删除失败', true);
    }
  };

  const handleFocusTicketResult = (ticketId: number, preferredOrd?: number) => {
    const scheduleClearHighlight = () => {
      if (highlightTimerRef.current !== null) window.clearTimeout(highlightTimerRef.current);
      highlightTimerRef.current = window.setTimeout(() => {
        setHighlightedOrd(null);
        setHighlightedReportId(null);
      }, 1800);
    };

    const linkedItems = task.items.filter((it) => it.ticket_id === ticketId);
    const preferredItem =
      preferredOrd !== undefined ? task.items.find((it) => it.ord === preferredOrd) : undefined;

    const summaryTargets =
      preferredItem && preferredItem.summary?.trim()
        ? [preferredItem]
        : linkedItems.filter((it) => Boolean(it.summary?.trim()));

    if (summaryTargets.length > 0) {
      setOpenSummaries((prev) => {
        const next = new Set(prev);
        for (const it of summaryTargets) next.add(it.ord);
        return next;
      });
      const targetOrd = summaryTargets[0].ord;
      setHighlightedOrd(targetOrd);
      setHighlightedReportId(null);
      scheduleClearHighlight();
      window.requestAnimationFrame(() => {
        document
          .getElementById(`wb-task-item-${targetOrd}`)
          ?.scrollIntoView({ behavior: 'smooth', block: 'center' });
      });
      return;
    }

    const hasReport = task.tickets.some(
      (tk) => tk.id === ticketId && Boolean(tk.report_summary || tk.attention),
    );
    if (preferredOrd === undefined && linkedItems.length > 0) {
      const targetOrd = linkedItems[0].ord;
      setHighlightedOrd(targetOrd);
      setHighlightedReportId(null);
      scheduleClearHighlight();
      document
        .getElementById(`wb-task-item-${targetOrd}`)
        ?.scrollIntoView({ behavior: 'smooth', block: 'center' });
      return;
    }

    if (hasReport) {
      setHighlightedOrd(null);
      setHighlightedReportId(ticketId);
      scheduleClearHighlight();
      document
        .getElementById(`wb-ticket-report-${ticketId}`)
        ?.scrollIntoView({ behavior: 'smooth', block: 'center' });
      return;
    }

    if (linkedItems.length > 0) {
      const targetOrd = (preferredItem ?? linkedItems[0]).ord;
      setHighlightedOrd(targetOrd);
      setHighlightedReportId(null);
      scheduleClearHighlight();
      document
        .getElementById(`wb-task-item-${targetOrd}`)
        ?.scrollIntoView({ behavior: 'smooth', block: 'center' });
      onNotify(`工单 #${ticketId} 尚无执行摘要，如需排查可点「终端调试」`);
      return;
    }

    onNotify(`工单 #${ticketId} 暂无关联清单摘要，如需排查可点「终端调试」`);
  };

  const taskKb = detail?.task_knowledge ?? null;
  const events = detail?.events ?? [];
  const primaryNeed = task.needs_you[0] ?? null;
  const primaryNeedTicket = primaryNeed?.ticket_id
    ? task.tickets.find((tk) => tk.id === primaryNeed.ticket_id) ?? null
    : null;
  const pct = task.total_count > 0 ? Math.round((task.done_count * 100) / task.total_count) : 0;
  const isOpen = task.status === 'open';
  const relatedIds = new Set(task.related_knowledge_ids || []);

  return (
    <div className="wb-detail-stack">
      <div className="wb-crumbs">
        <button type="button" className="wb-btn quiet small" onClick={onBack}>
          <ArrowLeft size={14} /> 我的工作
        </button>
        <span className="wb-muted">/</span>
        <span className="mono wb-muted">{task.label}</span>
        {task.scope_short ? (
          <>
            <span className="wb-muted">/</span>
            <span className="wb-muted">{task.scope_short}</span>
          </>
        ) : null}
      </div>

      {/* ① 顶部标题卡 + 阶段步进条 */}
      <section className="wb-card">
        <div className="wb-card-head">
          <span className="mono wb-id">{task.label}</span>
          <h1 className="wb-detail-title">{task.title}</h1>
          <span className={`wb-tag tone-${task.state_tag.tone}`}>{task.state_tag.text}</span>
          <span className="wb-spacer" />
          <span className="wb-chip mono">
            {task.done_count}/{task.total_count}
          </span>
          {task.diff_ticket_ids.length > 0 ? (
            <button
              type="button"
              className="wb-btn small"
              onClick={() => {
                setDiffTicketId(task.diff_ticket_ids[0]);
                setShowDiff((v) => !v);
              }}
            >
              <GitBranch size={13} /> {showDiff ? '收起改动' : '查看改动'}
            </button>
          ) : null}
          {isOpen ? (
            <button type="button" className="wb-btn small" onClick={() => onOpenAssign(task)}>
              谁来做…
            </button>
          ) : null}
        </div>

        <div className="wb-chip-row" style={{ marginTop: 10 }}>
          {task.origin_badge ? (
            <span className={`wb-chip${task.origin_badge.is_online ? ' is-accent' : ''}`}>
              {task.origin_badge.text}
            </span>
          ) : null}
          {task.scope ? <span className="wb-chip mono">{task.scope_short || task.scope}</span> : null}
          <span className="wb-chip">优先级 · {task.priority_label}</span>
          {task.tickets.map((tk) => (
            <span key={tk.id} className="wb-ticket-pill-group">
              <button
                type="button"
                className="wb-chip-btn wb-ticket-pill-main"
                onClick={() => handleFocusTicketResult(tk.id)}
                title="展开并定位关联清单项摘要"
              >
                <span className={`wb-dot${tk.is_running ? ' is-online' : ''}`} />
                <span>
                  #{tk.id} {tk.role} · {tk.stage_label}
                </span>
              </button>
              <button
                type="button"
                className="wb-chip-btn wb-ticket-pill-term"
                onClick={() => onOpenTerminal(`ticket:${tk.id}`)}
                title={`在右侧抽屉打开 #${tk.id} 终端调试`}
              >
                <Terminal size={11} />
                <span>终端调试</span>
              </button>
            </span>
          ))}
        </div>

        {task.stages.length > 0 ? (
          <div className="wb-stages-wrap">
            <div className="wb-stages">
              {task.stages.map((st, idx) => (
                <React.Fragment key={st.name}>
                  {idx > 0 ? <i className="wb-stage-link" /> : null}
                  <span
                    className={`wb-stage${
                      idx === task.stage_index
                        ? ' is-current'
                        : idx < task.stage_index
                          ? ' is-passed'
                          : ''
                    }`}
                  >
                    {st.name}
                    {idx === task.stage_index ? ' · 当前' : ''}
                  </span>
                </React.Fragment>
              ))}
            </div>
          </div>
        ) : null}
      </section>

      {/* 需要你横幅 */}
      {isOpen && primaryNeed ? (
        <section
          className={`wb-needs-banner${
            primaryNeed.kind === 'failed' || primaryNeed.kind === 'delivery' ? ' is-error' : ''
          }`}
        >
          <div className="wb-needs-main">
            <strong>{primaryNeed.label}</strong>
            {primaryNeed.prompt ? (
              <div className="wb-needs-body">
                <MarkdownContent text={primaryNeed.prompt} compact />
              </div>
            ) : null}
          </div>
          <div className="wb-needs-actions">
            {primaryNeed.kind === 'review' ? (
              <>
                {task.diff_ticket_ids.length > 0 ? (
                  <button
                    type="button"
                    className="wb-btn small"
                    onClick={() => {
                      setDiffTicketId(primaryNeed.ticket_id ?? task.diff_ticket_ids[0]);
                      setShowDiff(true);
                    }}
                  >
                    看改动
                  </button>
                ) : null}
                <button
                  type="button"
                  className="wb-btn small"
                  onClick={() => {
                    if (!showReject) {
                      const latestTid = primaryNeed.ticket_id ?? task.tickets[task.tickets.length - 1]?.id;
                      const matched = latestTid
                        ? task.items.filter((it) => it.ticket_id === latestTid).map((it) => it.ord)
                        : [];
                      const fallbackDone = task.items.filter((it) => it.status === 'done').slice(-1).map((it) => it.ord);
                      setRejectOrds(matched.length > 0 ? matched : fallbackDone);
                    }
                    setShowReject((v) => !v);
                  }}
                >
                  打回…
                </button>
                <button
                  type="button"
                  className="wb-btn primary small"
                  disabled={busy}
                  onClick={async () => {
                    setBusy(true);
                    try {
                      await api.approveTask(task.id);
                      onNotify('已通过评审');
                      await refreshBoth();
                    } catch (err) {
                      onNotify(err instanceof Error ? err.message : '操作失败', true);
                    } finally {
                      setBusy(false);
                    }
                  }}
                >
                  完成任务
                </button>
              </>
            ) : primaryNeed.kind === 'answer' || primaryNeed.kind === 'blocked' ? (
              <>
                {primaryNeed.ticket_id ? (
                  <button
                    type="button"
                    className="wb-btn primary small"
                    onClick={() => setReplyTicketId(primaryNeed.ticket_id ?? null)}
                  >
                    {primaryNeed.kind === 'answer' ? '回答…' : '补充说明…'}
                  </button>
                ) : null}
                <button
                  type="button"
                  className="wb-btn small"
                  disabled={busy}
                  onClick={async () => {
                    setBusy(true);
                    try {
                      await api.retryTask(task.id);
                      onNotify('已重新派发执行');
                      await refreshBoth();
                    } catch (err) {
                      onNotify(err instanceof Error ? err.message : '重试失败', true);
                    } finally {
                      setBusy(false);
                    }
                  }}
                >
                  重试
                </button>
              </>
            ) : primaryNeed.kind === 'failed' ? (
              <>
                {primaryNeedTicket?.session ? (
                  <button
                    type="button"
                    className="wb-btn small"
                    onClick={() => onOpenTerminal(`ticket:${primaryNeedTicket.id}`)}
                  >
                    看终端
                  </button>
                ) : null}
                {primaryNeed.ticket_id ? (
                  <button
                    type="button"
                    className="wb-btn small"
                    onClick={() => setReplyTicketId(primaryNeed.ticket_id ?? null)}
                  >
                    补充…
                  </button>
                ) : null}
                <button
                  type="button"
                  className="wb-btn primary small"
                  disabled={busy}
                  onClick={async () => {
                    setBusy(true);
                    try {
                      if (primaryNeed.ticket_id) {
                        await retryTicket(primaryNeed.ticket_id);
                      } else {
                        await api.retryTask(task.id);
                      }
                      onNotify('已重试任务');
                      await refreshBoth();
                    } catch (err) {
                      onNotify(err instanceof Error ? err.message : '重试失败', true);
                    } finally {
                      setBusy(false);
                    }
                  }}
                >
                  重试
                </button>
              </>
            ) : primaryNeed.kind === 'delivery' || primaryNeed.kind === 'stalled' ? (
              <>
                {primaryNeedTicket?.session ? (
                  <button
                    type="button"
                    className="wb-btn small"
                    onClick={() => onOpenTerminal(`ticket:${primaryNeedTicket.id}`)}
                  >
                    看终端
                  </button>
                ) : null}
                {primaryNeed.kind === 'delivery' ? (
                  <>
                    {primaryNeed.ticket_id ? (
                      <button
                        type="button"
                        className="wb-btn small"
                        onClick={() => setReplyTicketId(primaryNeed.ticket_id ?? null)}
                      >
                        补充…
                      </button>
                    ) : null}
                    <button
                      type="button"
                      className="wb-btn primary small"
                      disabled={busy}
                      onClick={async () => {
                        setBusy(true);
                        try {
                          if (primaryNeed.ticket_id) {
                            await retryTicket(primaryNeed.ticket_id);
                          } else {
                            await api.retryTask(task.id);
                          }
                          onNotify('已重新派发工单');
                          await refreshBoth();
                        } catch (err) {
                          onNotify(err instanceof Error ? err.message : '重试失败', true);
                        } finally {
                          setBusy(false);
                        }
                      }}
                    >
                      重试
                    </button>
                  </>
                ) : (
                  <>
                    <button
                      type="button"
                      className="wb-btn small"
                      disabled={busy}
                      onClick={async () => {
                        setBusy(true);
                        try {
                          if (primaryNeed.ticket_id) {
                            await retryTicket(primaryNeed.ticket_id);
                          } else {
                            await api.retryTask(task.id);
                          }
                          onNotify('已重新唤醒工单');
                          await refreshBoth();
                        } catch (err) {
                          onNotify(err instanceof Error ? err.message : '重试失败', true);
                        } finally {
                          setBusy(false);
                        }
                      }}
                    >
                      重试
                    </button>
                    {primaryNeed.ticket_id ? (
                      <button
                        type="button"
                        className="wb-btn primary small"
                        onClick={() => setReplyTicketId(primaryNeed.ticket_id ?? null)}
                      >
                        补充…
                      </button>
                    ) : null}
                  </>
                )}
              </>
            ) : null}
          </div>

          {showReject ? (
            <form
              className="wb-inline-drawer"
              onSubmit={async (e) => {
                e.preventDefault();
                if (!rejectText.trim()) return;
                setBusy(true);
                try {
                  await api.rejectTask(task.id, rejectText.trim(), rejectOrds.length > 0 ? rejectOrds : undefined);
                  setShowReject(false);
                  setRejectText('');
                  onNotify('已打回');
                  await refreshBoth();
                } catch (err) {
                  onNotify(err instanceof Error ? err.message : '打回失败', true);
                } finally {
                  setBusy(false);
                }
              }}
            >
              {task.items.filter((it) => it.status === 'done').length >= 2 ? (
                <div style={{ display: 'flex', flexDirection: 'column', gap: 6, marginBottom: 8 }}>
                  <span className="wb-muted small">选择要退回重做的清单项（未勾选的项保持已完成，不会重新启动）：</span>
                  {task.items
                    .filter((it) => it.status === 'done')
                    .map((it) => (
                      <label
                        key={it.ord}
                        style={{ display: 'flex', alignItems: 'center', gap: 8, fontSize: 13, cursor: 'pointer' }}
                      >
                        <input
                          type="checkbox"
                          checked={rejectOrds.includes(it.ord)}
                          onChange={(ev) => {
                            setRejectOrds((prev) =>
                              ev.target.checked ? [...prev, it.ord].sort((a, b) => a - b) : prev.filter((x) => x !== it.ord),
                            );
                          }}
                        />
                        <span className="mono wb-muted">#{it.ord}</span>
                        <span>{it.text}</span>
                        {it.ticket_id ? <span className="mono wb-muted">（工单 #{it.ticket_id}）</span> : null}
                      </label>
                    ))}
                </div>
              ) : null}
              <textarea
                rows={2}
                required
                value={rejectText}
                onChange={(e) => setRejectText(e.target.value)}
                placeholder="填写打回意见，仅通知选中的清单项对应工单重做…"
              />
              <div className="wb-row-end">
                <button type="button" className="wb-btn quiet small" onClick={() => setShowReject(false)}>
                  取消
                </button>
                <button
                  type="submit"
                  className="wb-btn primary small"
                  disabled={busy || (task.items.filter((it) => it.status === 'done').length >= 2 && rejectOrds.length === 0)}
                >
                  确认打回
                </button>
              </div>
            </form>
          ) : null}

          {replyTicketId ? (
            <form
              className="wb-inline-drawer"
              onSubmit={async (e) => {
                e.preventDefault();
                if (!replyText.trim()) return;
                setBusy(true);
                try {
                  await api.ticketAction(replyTicketId, 'feedback', replyText.trim());
                  setReplyTicketId(null);
                  setReplyText('');
                  onNotify('已发送给执行工单');
                  await refreshBoth();
                } catch (err) {
                  onNotify(err instanceof Error ? err.message : '发送失败', true);
                } finally {
                  setBusy(false);
                }
              }}
            >
              <textarea
                rows={2}
                required
                value={replyText}
                onChange={(e) => setReplyText(e.target.value)}
                placeholder="输入回答或补充上下文…"
              />
              <div className="wb-row-end">
                <button
                  type="button"
                  className="wb-btn quiet small"
                  onClick={() => setReplyTicketId(null)}
                >
                  取消
                </button>
                <button type="submit" className="wb-btn primary small" disabled={busy}>
                  发送
                </button>
              </div>
            </form>
          ) : null}
        </section>
      ) : null}

      {/* 快捷追问条：在不返回列表的情况下围绕当前打开任务向主管补充说明或追问 */}
      {isOpen ? (
        <section className="wb-card" aria-label="向主管补充或追问本任务">
          <form
            onSubmit={async (e) => {
              e.preventDefault();
              const trimmed = followUpText.trim();
              if (!trimmed || sendingFollowUp) return;
              setSendingFollowUp(true);
              try {
                const res = await api.sendToRouter(trimmed, {
                  scope: task.scope || undefined,
                  referenced_tasks: [task.id],
                });
                setFollowUpText('');
                if (res.direct_reply) {
                  setFollowUpReply(res.direct_reply);
                }
                onNotify(res.message || `已围绕 ${task.label} 提交给主管`);
                await refreshBoth();
              } catch (err) {
                onNotify(err instanceof Error ? err.message : '发送失败，请重试', true);
              } finally {
                setSendingFollowUp(false);
              }
            }}
          >
            <div className="wb-eyebrow">向主管补充 / 追问本任务</div>
            <div className="wb-say-input-row">
              <input
                value={followUpText}
                onChange={(e) => setFollowUpText(e.target.value)}
                disabled={sendingFollowUp}
                placeholder={`围绕 ${task.label} 向主管补充上下文、追问进展或追加安排…`}
              />
              <button
                type="submit"
                className="wb-btn primary small"
                disabled={sendingFollowUp || !followUpText.trim()}
              >
                <Send size={13} /> {sendingFollowUp ? '发送中…' : '发送'}
              </button>
            </div>
          </form>
          {followUpReply ? (
            <div className="wb-direct-reply-body" style={{ marginTop: 10 }}>
              <div className="wb-card-head" style={{ marginBottom: 6 }}>
                <span className="wb-direct-reply-badge">
                  <Sparkles size={12} /> 主管回复
                </span>
                <span className="wb-spacer" />
                <button
                  type="button"
                  className="wb-btn quiet small"
                  onClick={() => setFollowUpReply(null)}
                >
                  收起
                </button>
              </div>
              <MarkdownContent text={followUpReply.answer_markdown} compact />
            </div>
          ) : null}
        </section>
      ) : null}

      {/* ② 请求原文卡 */}
      <section className="wb-card">
        <div className="wb-eyebrow">请求原文</div>
        <div className={`wb-request-text${!requestExpanded && task.request.length > 220 ? ' is-clamped' : ''}`}>
          <MarkdownContent text={task.request} />
        </div>
        {task.request.length > 220 ? (
          <button
            type="button"
            className="wb-btn quiet small"
            style={{ marginTop: 6 }}
            onClick={() => setRequestExpanded((v) => !v)}
          >
            {requestExpanded ? '收起 ▴' : '展开全部 ▾'}
          </button>
        ) : null}
        {task.result_summary ? (
          <div className="wb-result-box">
            <div className="wb-eyebrow" style={{ marginBottom: 4 }}>任务结论</div>
            <MarkdownContent text={task.result_summary} compact />
          </div>
        ) : null}
      </section>

      {/* ③ 知识沉淀卡 */}
      {taskKb ? (
        <section className="wb-card wb-kb-highlight">
          <div className="wb-card-head">
            <h2>
              <Sparkles size={14} /> 任务总结与知识沉淀
            </h2>
            <span className="mono wb-id">{taskKb.label}</span>
            {taskKb.pinned ? <span className="wb-tag tone-active">置顶常驻</span> : null}
            <span className="wb-spacer" />
            <button
              type="button"
              className="wb-btn small"
              onClick={async () => {
                await api.pinKnowledge(taskKb.id, !taskKb.pinned);
                await refreshBoth();
              }}
            >
              <Pin size={12} /> {taskKb.pinned ? '取消置顶' : '置顶常驻'}
            </button>
            <button
              type="button"
              className="wb-btn small"
              onClick={() => onOpenKnowledge(taskKb.id)}
            >
              知识库查看
            </button>
            <button
              type="button"
              className="wb-btn primary small"
              onClick={() => onDeriveFromKnowledge(taskKb.id, task.title, task.scope)}
            >
              接着做…
            </button>
          </div>
          {taskKb.tldr ? (
            <div className="wb-kb-tldr">
              <MarkdownContent text={taskKb.tldr} compact />
            </div>
          ) : null}
          {taskKb.deliverables || taskKb.pitfalls ? (
            <div className="wb-grid-2">
              {taskKb.deliverables ? (
                <div className="wb-sub-box">
                  <div className="wb-eyebrow">交付要点</div>
                  <MarkdownContent text={taskKb.deliverables} compact />
                </div>
              ) : null}
              {taskKb.pitfalls ? (
                <div className="wb-sub-box is-amber">
                  <div className="wb-eyebrow">避坑记录</div>
                  <MarkdownContent text={taskKb.pitfalls} compact />
                </div>
              ) : null}
            </div>
          ) : null}
        </section>
      ) : null}

      {/* ④ 工作清单卡（无刷新勾选 + 摘要编辑 + 加一项） */}
      <section className="wb-card">
        <div className="wb-card-head">
          <h2>
            工作清单 <span className="mono wb-muted">{task.done_count}/{task.total_count}</span>
          </h2>
          <span className="wb-spacer" />
          {isOpen ? (
            <button type="button" className="wb-btn small" onClick={() => onOpenAssign(task)}>
              定谁来做…
            </button>
          ) : null}
        </div>
        <div className="wb-progress-track">
          <div
            className={`wb-progress-fill${pct === 100 && task.total_count > 0 ? ' is-done' : ''}`}
            style={{ width: `${pct}%` }}
          />
        </div>

        <ul className="wb-items">
          {task.items.map((item) => {
            const isDone = item.status === 'done';
            const canToggle = isOpen && (item.status === 'todo' || item.status === 'done');
            const summaryOpen = openSummaries.has(item.ord);
            return (
              <li
                key={item.ord}
                id={`wb-task-item-${item.ord}`}
                className={`wb-item-wrap${highlightedOrd === item.ord ? ' is-highlighted' : ''}`}
              >
                <div className="wb-item-row">
                  <span className="mono wb-muted small wb-item-ord">{item.ord}</span>
                  {canToggle ? (
                    <button
                      type="button"
                      className={`wb-checkbox${isDone ? ' is-done' : ''}`}
                      onClick={() => void handleToggleItem(item.ord)}
                      aria-label={isDone ? '取消完成' : '标为完成'}
                    >
                      {isDone ? <Check size={13} strokeWidth={2.4} /> : null}
                    </button>
                  ) : (
                    <span className={`wb-checkbox is-readonly is-${item.status}`}>
                      {item.status === 'done' ? '✓' : item.status === 'doing' ? '◐' : '!'}
                    </span>
                  )}
                  <span className={`wb-item-text${isDone ? ' is-done' : ''}`}>{item.text}</span>
                  {item.summary ? (
                    <button
                      type="button"
                      className="wb-chip-btn"
                      onClick={() =>
                        setOpenSummaries((prev) => {
                          const next = new Set(prev);
                          if (next.has(item.ord)) next.delete(item.ord);
                          else next.add(item.ord);
                          return next;
                        })
                      }
                    >
                      {summaryOpen ? <ChevronDown size={11} /> : <ChevronRight size={11} />}
                      查看摘要
                    </button>
                  ) : null}
                  <span className={`wb-chip${item.assignee === '你' ? ' is-you' : ''}`}>
                    {item.assignee_label || '未定'}
                  </span>
                  {item.ticket_id ? (
                    <span className="wb-ticket-pill-group">
                      <button
                        type="button"
                        className="wb-chip-btn mono wb-ticket-pill-main"
                        onClick={() => handleFocusTicketResult(item.ticket_id!, item.ord)}
                        title={item.summary ? '展开并定位此项执行摘要' : '定位关联工单结果'}
                      >
                        #{item.ticket_id}
                      </button>
                      <button
                        type="button"
                        className="wb-chip-btn wb-ticket-pill-term"
                        onClick={() => onOpenTerminal(`ticket:${item.ticket_id}`)}
                        title={`在右侧抽屉打开 #${item.ticket_id} 终端调试`}
                      >
                        <Terminal size={11} />
                        <span>终端调试</span>
                      </button>
                    </span>
                  ) : null}
                  <span className="wb-item-status">{item.status_label}</span>
                  {isDone && task.status !== 'cancelled' ? (
                    <button
                      type="button"
                      className="wb-btn quiet small"
                      onClick={() => {
                        setRejectOrds([item.ord]);
                        setShowReject(true);
                        window.scrollTo({ top: 0, behavior: 'smooth' });
                      }}
                      title="仅打回此项重做，不影响其他已完成清单项"
                    >
                      打回此项…
                    </button>
                  ) : null}
                  <button
                    type="button"
                    className="wb-btn quiet small"
                    onClick={() => {
                      setEditingSummaryOrd(editingSummaryOrd === item.ord ? null : item.ord);
                      setSummaryDraft(item.summary || '');
                    }}
                  >
                    编辑摘要…
                  </button>
                  {isOpen ? (
                    <button
                      type="button"
                      className="wb-btn quiet small wb-danger-hover"
                      onClick={() => void handleDeleteItem(item.ord, item.text)}
                      aria-label="删除清单项"
                    >
                      <Trash2 size={13} />
                    </button>
                  ) : null}
                </div>

                {item.summary && summaryOpen ? (
                  <div className="wb-summary-drawer">
                    <MarkdownContent text={item.summary} compact />
                  </div>
                ) : null}

                {editingSummaryOrd === item.ord ? (
                  <div className="wb-summary-editor">
                    <textarea
                      rows={3}
                      value={summaryDraft}
                      onChange={(e) => setSummaryDraft(e.target.value)}
                      placeholder={`记录第 ${item.ord} 项关键结论或变更点（支持 Markdown 列表、代码、表格）`}
                    />
                    <div className="wb-row-end">
                      <button
                        type="button"
                        className="wb-btn quiet small"
                        onClick={() => setEditingSummaryOrd(null)}
                      >
                        取消
                      </button>
                      <button
                        type="button"
                        className="wb-btn primary small"
                        disabled={busy}
                        onClick={() => void handleSaveSummary(item.ord)}
                      >
                        保存摘要
                      </button>
                    </div>
                  </div>
                ) : null}
              </li>
            );
          })}
        </ul>

        {isOpen ? (
          <form onSubmit={(e) => void handleAddItem(e)} className="wb-add-item-bar">
            <input
              value={newItemText}
              onChange={(e) => setNewItemText(e.target.value)}
              placeholder="加一项清单，回车确认…"
            />
            <button type="submit" className="wb-btn small" disabled={busy || !newItemText.trim()}>
              <Plus size={13} /> 加入
            </button>
          </form>
        ) : null}
      </section>

      {/* ⑤ 实时因果探索图谱 */}
      {graph ? (
        <section className="wb-card">
          <div className="wb-card-head" style={{ marginBottom: 10 }}>
            <h2>探索图谱与关联脉络</h2>
            <span className="wb-spacer" />
            {allKnowledge.length > 0 ? (
              <button
                type="button"
                className="wb-btn small"
                onClick={() => setShowLinkPicker((v) => !v)}
              >
                管理关联…
              </button>
            ) : null}
          </div>

          {showLinkPicker ? (
            <div className="wb-inline-picker">
              <div className="wb-picker-list">
                {allKnowledge
                  .filter((k) => !k.archived && k.task_id !== task.id)
                  .map((k) => {
                    const checked = relatedIds.has(k.id);
                    return (
                      <label key={k.id} className="wb-picker-item">
                        <input
                          type="checkbox"
                          checked={checked}
                          onChange={async () => {
                            const next = checked
                              ? Array.from(relatedIds).filter((x) => x !== k.id)
                              : [...Array.from(relatedIds), k.id];
                            await api.setTaskKnowledgeLinks(task.id, { knowledge_ids: next });
                            await refreshBoth();
                          }}
                        />
                        <span>
                          <strong className="mono small">{k.label}</strong> {k.title}
                        </span>
                      </label>
                    );
                  })}
              </div>
            </div>
          ) : null}

          <ExplorationGraph
            taskId={task.id}
            graph={graph}
            onRefresh={refreshBoth}
            onOpenAssign={() => onOpenAssign(task)}
            onOpenTerminal={onOpenTerminal}
            onOpenDiff={(tid) => {
              setDiffTicketId(tid ?? task.diff_ticket_ids[0] ?? null);
              setShowDiff(true);
            }}
            onOpenTask={onOpenTask}
            onOpenKnowledge={onOpenKnowledge}
            onDeriveFromKnowledge={(kbId, title) =>
              onDeriveFromKnowledge(kbId, title, task.scope)
            }
          />
        </section>
      ) : null}

      {/* 内嵌代码改动 Diff 面板 */}
      {showDiff && task.diff_ticket_ids.length > 0 ? (
        <DiffPanel
          taskId={task.id}
          ticketIds={task.diff_ticket_ids}
          selectedTicketId={diffTicketId}
          onSelectTicket={(tid) => setDiffTicketId(tid)}
        />
      ) : null}

      {/* 执行工单回报 */}
      {task.tickets.some((tk) => tk.report_summary || tk.attention) ? (
        <section className="wb-card">
          <div className="wb-card-head">
            <h2>执行工单回报</h2>
            <span className="wb-muted small">
              {task.tickets.filter((tk) => tk.report_summary || tk.attention).length} 份
            </span>
          </div>
          <div className="wb-ticket-reports">
            {task.tickets
              .filter((tk) => tk.report_summary || tk.attention)
              .map((tk) => (
                <article
                  key={tk.id}
                  id={`wb-ticket-report-${tk.id}`}
                  className={`wb-ticket-report${
                    highlightedReportId === tk.id ? ' is-highlighted' : ''
                  }`}
                >
                  <div className="wb-ticket-report-head">
                    <span className="mono wb-id">#{tk.id}</span>
                    <strong>{tk.role}</strong>
                    <span className={`wb-tag tone-${tk.tone}`}>{tk.stage_label}</span>
                    {tk.branch ? <span className="wb-chip mono">{tk.branch}</span> : null}
                    <span className="wb-spacer" />
                    <button
                      type="button"
                      className="wb-btn quiet small"
                      onClick={() => onOpenTerminal(`ticket:${tk.id}`)}
                    >
                      <Terminal size={12} /> 终端调试
                    </button>
                  </div>
                  {tk.attention ? (
                    <div className="wb-ticket-attention">
                      <div className="wb-eyebrow">待你回复</div>
                      <MarkdownContent text={tk.attention} compact />
                    </div>
                  ) : null}
                  {tk.report_summary ? (
                    <MarkdownContent text={tk.report_summary} compact />
                  ) : null}
                </article>
              ))}
          </div>
        </section>
      ) : null}

      {/* ⑥ 活动时间线与底部操作 */}
      <section className="wb-card">
        <div className="wb-card-head">
          <h2>活动记录</h2>
          <span className="wb-muted small">共 {events.length} 条</span>
        </div>
        {events.length > 0 ? (
          <ul className="wb-timeline">
            {events.slice(0, 40).map((ev) => (
              <li key={ev.id}>
                <span className="mono wb-muted small">{formatRelativeTime(ev.at)}</span>
                <span className="wb-timeline-text">{ev.text}</span>
              </li>
            ))}
          </ul>
        ) : (
          <div className="wb-muted small">还没有活动记录。</div>
        )}
      </section>

      {isOpen ? (
        <div className="wb-detail-bottom">
          <button
            type="button"
            className="wb-btn quiet small wb-danger-hover"
            onClick={async () => {
              if (!window.confirm(`确定取消任务 ${task.label}？正在运行的工单也会停止。`)) return;
              await api.cancelTask(task.id);
              onNotify('任务已取消');
              await refreshBoth();
            }}
          >
            取消任务…
          </button>
          <button
            type="button"
            className="wb-btn quiet small"
            onClick={async () => {
              if (!window.confirm(`放弃任务 ${task.label}？`)) return;
              await api.dropTask(task.id);
              onNotify('任务已放弃');
              await refreshBoth();
            }}
          >
            放弃任务…
          </button>
        </div>
      ) : null}
    </div>
  );
}
