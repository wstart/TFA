import React, { useMemo, useState } from 'react';
import {
  ChevronDown,
  ChevronRight,
  MessageSquare,
  Plus,
  Search,
  Send,
  Terminal,
} from 'lucide-react';
import { api, formatRelativeTime } from './api';
import { stripMarkdown } from './MarkdownContent';
import type { SnapshotDTO, TaskDTO } from './types';

interface TasksViewProps {
  snapshot: SnapshotDTO;
  onRefresh: () => Promise<void>;
  onSelectTask: (id: number) => void;
  onOpenNewTask: () => void;
  onOpenAssign: (task: TaskDTO) => void;
  onOpenTerminal: (target: string) => void;
  onNotify: (msg: string, isError?: boolean) => void;
}

export function TasksView({
  snapshot,
  onRefresh,
  onSelectTask,
  onOpenNewTask,
  onOpenAssign,
  onOpenTerminal,
  onNotify,
}: TasksViewProps) {
  const [sayText, setSayText] = useState('');
  const [sendingSay, setSendingSay] = useState(false);

  const [search, setSearch] = useState('');
  const [originFilter, setOriginFilter] = useState<'all' | 'local' | 'online'>('all');
  const [projectFilter, setProjectFilter] = useState('');
  const [timeFilter, setTimeFilter] = useState<'all' | 'today' | 'week'>('all');
  const [showDone, setShowDone] = useState(false);

  const [busyTaskId, setBusyTaskId] = useState<number | null>(null);
  const [inlinePrompt, setInlinePrompt] = useState<{
    taskId: number;
    kind: 'reject' | 'feedback';
    ticketId?: number | null;
  } | null>(null);
  const [promptText, setPromptText] = useState('');

  const handleSayToSupervisor = async (e: React.FormEvent) => {
    e.preventDefault();
    if (!sayText.trim() || sendingSay) return;
    setSendingSay(true);
    try {
      const res = await api.sendToSupervisor(sayText.trim());
      setSayText('');
      onNotify(res.message || '已发送给主管，正在处理');
      await onRefresh();
    } catch (err) {
      onNotify(err instanceof Error ? err.message : '发送失败，请重试', true);
    } finally {
      setSendingSay(false);
    }
  };

  const projects = useMemo(() => {
    const set = new Set<string>();
    for (const t of snapshot.tasks) {
      if (t.scope_short) set.add(t.scope_short);
    }
    return Array.from(set).sort();
  }, [snapshot.tasks]);

  const filtered = useMemo(() => {
    const q = search.trim().toLowerCase();
    const nowSec = Date.now() / 1000;
    const dayStart = new Date();
    dayStart.setHours(0, 0, 0, 0);
    const todaySec = dayStart.getTime() / 1000;
    const weekSec = nowSec - 7 * 86400;

    return snapshot.tasks.filter((t) => {
      if (originFilter === 'local' && t.origin_badge?.is_online) return false;
      if (originFilter === 'online' && !t.origin_badge?.is_online) return false;
      if (projectFilter && t.scope_short !== projectFilter) return false;
      if (timeFilter === 'today' && t.updated_at < todaySec) return false;
      if (timeFilter === 'week' && t.updated_at < weekSec) return false;
      if (q) {
        const hay = `${t.label} ${t.title} ${t.request} ${t.scope_short}`.toLowerCase();
        if (!hay.includes(q)) return false;
      }
      return true;
    });
  }, [snapshot.tasks, originFilter, projectFilter, timeFilter, search]);

  const groups = useMemo(() => {
    return {
      needs_you: filtered.filter((t) => t.section === 'needs_you'),
      unassigned: filtered.filter((t) => t.section === 'unassigned'),
      doing: filtered.filter((t) => t.section === 'doing'),
      claimable: filtered.filter((t) => t.section === 'claimable'),
      done: filtered.filter((t) => t.section === 'done'),
    };
  }, [filtered]);

  const hasFilters =
    Boolean(search.trim()) ||
    originFilter !== 'all' ||
    Boolean(projectFilter) ||
    timeFilter !== 'all';

  const renderTaskRow = (t: TaskDTO) => {
    const need = t.needs_you[0] ?? null;
    const pct = t.total_count > 0 ? Math.round((t.done_count * 100) / t.total_count) : 0;
    const isRowBusy = busyTaskId === t.id;
    const isPromptOpen = inlinePrompt?.taskId === t.id;

    return (
      <article
        key={t.id}
        className={`wb-task-row${
          t.section === 'needs_you'
            ? need?.kind === 'failed'
              ? ' is-failed'
              : ' is-needs'
            : t.section === 'done'
              ? ' is-done'
              : ''
        }`}
      >
        <div className="wb-task-row-top">
          <div className="wb-task-main" onClick={() => onSelectTask(t.id)} role="button" tabIndex={0} onKeyDown={(e) => e.key === 'Enter' && onSelectTask(t.id)}>
            <div className="wb-task-l1">
              <span className="mono wb-id">{t.label}</span>
              <span className="wb-task-title">{t.title}</span>
            </div>
            <div className="wb-task-l2">
              <span className="wb-mini-prog">
                <span className={`wb-mini-bar${pct === 100 && t.total_count > 0 ? ' is-done' : ''}`}>
                  <i style={{ width: `${pct}%` }} />
                </span>
                <span className="mono">
                  {t.done_count}/{t.total_count}
                </span>
              </span>
              {t.origin_badge ? (
                <span className={`wb-chip${t.origin_badge.is_online ? ' is-accent' : ''}`}>
                  {t.origin_badge.text}
                </span>
              ) : null}
              {need?.prompt ? (
                <span className="wb-task-hint">{stripMarkdown(need.prompt)}</span>
              ) : t.echo ? (
                <span className="wb-task-echo">{stripMarkdown(t.echo)}</span>
              ) : (
                <span className="wb-muted">{formatRelativeTime(t.updated_at)}</span>
              )}
            </div>
          </div>

          <div className="wb-task-side">
            <span className={`wb-tag tone-${t.state_tag.tone}`}>{t.state_tag.text}</span>
            {t.section === 'needs_you' && need ? (
              <>
                {need.kind === 'review' ? (
                  <>
                    <button
                      type="button"
                      className="wb-btn small"
                      onClick={() => {
                        setInlinePrompt({ taskId: t.id, kind: 'reject', ticketId: need.ticket_id });
                        setPromptText('');
                      }}
                    >
                      打回…
                    </button>
                    <button
                      type="button"
                      className="wb-btn primary small"
                      disabled={isRowBusy}
                      onClick={async () => {
                        setBusyTaskId(t.id);
                        try {
                          await api.approveTask(t.id);
                          onNotify(`已完成 ${t.label}`);
                          await onRefresh();
                        } catch (err) {
                          onNotify(err instanceof Error ? err.message : '操作失败', true);
                        } finally {
                          setBusyTaskId(null);
                        }
                      }}
                    >
                      通过
                    </button>
                  </>
                ) : need.kind === 'answer' || need.kind === 'blocked' ? (
                  <button
                    type="button"
                    className="wb-btn primary small"
                    onClick={() => {
                      setInlinePrompt({ taskId: t.id, kind: 'feedback', ticketId: need.ticket_id });
                      setPromptText('');
                    }}
                  >
                    {need.kind === 'answer' ? '回答…' : '补充…'}
                  </button>
                ) : need.kind === 'failed' ? (
                  <button
                    type="button"
                    className="wb-btn primary small"
                    disabled={isRowBusy}
                    onClick={async () => {
                      setBusyTaskId(t.id);
                      try {
                        await api.retryTask(t.id);
                        onNotify(`已重试 ${t.label}`);
                        await onRefresh();
                      } catch (err) {
                        onNotify(err instanceof Error ? err.message : '重试失败', true);
                      } finally {
                        setBusyTaskId(null);
                      }
                    }}
                  >
                    重试
                  </button>
                ) : null}
              </>
            ) : null}

            {t.section === 'unassigned' ? (
              <button type="button" className="wb-btn small" onClick={() => onOpenAssign(t)}>
                谁来做…
              </button>
            ) : null}

            {t.section === 'claimable' ? (
              <button
                type="button"
                className="wb-btn primary small"
                disabled={isRowBusy}
                onClick={async () => {
                  setBusyTaskId(t.id);
                  try {
                    await api.claimTask(t.id);
                    onNotify(`已领取 ${t.label}`);
                    await onRefresh();
                  } catch (err) {
                    onNotify(err instanceof Error ? err.message : '领取失败', true);
                  } finally {
                    setBusyTaskId(null);
                  }
                }}
              >
                领取
              </button>
            ) : null}
          </div>
        </div>

        {isPromptOpen ? (
          <form
            className="wb-inline-drawer"
            onSubmit={async (e) => {
              e.preventDefault();
              if (!promptText.trim()) return;
              setBusyTaskId(t.id);
              try {
                if (inlinePrompt.kind === 'reject') {
                  await api.rejectTask(t.id, promptText.trim());
                  onNotify(`已打回 ${t.label}`);
                } else if (inlinePrompt.ticketId) {
                  await api.ticketAction(inlinePrompt.ticketId, 'feedback', promptText.trim());
                  onNotify(`已发送给工单 #${inlinePrompt.ticketId}`);
                }
                setInlinePrompt(null);
                setPromptText('');
                await onRefresh();
              } catch (err) {
                onNotify(err instanceof Error ? err.message : '提交失败', true);
              } finally {
                setBusyTaskId(null);
              }
            }}
          >
            <textarea
              rows={2}
              required
              autoFocus
              value={promptText}
              onChange={(e) => setPromptText(e.target.value)}
              placeholder={
                inlinePrompt.kind === 'reject'
                  ? '填写打回意见，送回执行者修改…'
                  : '输入你的回答或补充说明…'
              }
            />
            <div className="wb-row-end">
              <button
                type="button"
                className="wb-btn quiet small"
                onClick={() => setInlinePrompt(null)}
              >
                取消
              </button>
              <button type="submit" className="wb-btn primary small" disabled={isRowBusy}>
                提交
              </button>
            </div>
          </form>
        ) : null}
      </article>
    );
  };

  return (
    <div className="wb-tasks-stack">
      {/* 顶部向主管一句话发话条 */}
      <form className="wb-say-bar" onSubmit={(e) => void handleSayToSupervisor(e)}>
        <div className="wb-say-status">
          <span className={`wb-dot${snapshot.router.is_live ? ' is-online' : ''}`} />
          <span className="wb-say-label">主管</span>
          <span className="wb-muted small wb-ellipsis">{snapshot.router.activity_line}</span>
        </div>
        <div className="wb-say-input-row">
          <MessageSquare size={15} className="wb-muted" />
          <input
            value={sayText}
            onChange={(e) => setSayText(e.target.value)}
            placeholder="对主管说一句，直接建任务或派活…"
            disabled={sendingSay}
          />
          <button
            type="submit"
            className="wb-btn primary small"
            disabled={sendingSay || !sayText.trim()}
          >
            <Send size={13} /> {sendingSay ? '发送中' : '发送'}
          </button>
          <button
            type="button"
            className="wb-btn small"
            onClick={() => onOpenTerminal('router')}
            title="打开主管实时终端"
          >
            <Terminal size={13} /> 终端
          </button>
        </div>
      </form>

      {/* 筛选与工具栏 */}
      <div className="wb-filter-bar">
        <div className="wb-search-box">
          <Search size={14} className="wb-muted" />
          <input
            type="search"
            value={search}
            onChange={(e) => setSearch(e.target.value)}
            placeholder="搜任务编号、标题或原文…"
          />
        </div>

        <div className="wb-segmented small">
          <button
            type="button"
            className={timeFilter === 'all' ? 'is-active' : ''}
            onClick={() => setTimeFilter('all')}
          >
            全部
          </button>
          <button
            type="button"
            className={timeFilter === 'today' ? 'is-active' : ''}
            onClick={() => setTimeFilter('today')}
          >
            今天
          </button>
          <button
            type="button"
            className={timeFilter === 'week' ? 'is-active' : ''}
            onClick={() => setTimeFilter('week')}
          >
            本周
          </button>
        </div>

        {snapshot.has_online_context ? (
          <div className="wb-segmented small">
            <button
              type="button"
              className={originFilter === 'all' ? 'is-active' : ''}
              onClick={() => setOriginFilter('all')}
            >
              全部来源
            </button>
            <button
              type="button"
              className={originFilter === 'local' ? 'is-active' : ''}
              onClick={() => setOriginFilter('local')}
            >
              本地
            </button>
            <button
              type="button"
              className={originFilter === 'online' ? 'is-active' : ''}
              onClick={() => setOriginFilter('online')}
            >
              线上
            </button>
          </div>
        ) : null}

        {projects.length > 1 ? (
          <select
            className="wb-filter-select"
            value={projectFilter}
            onChange={(e) => setProjectFilter(e.target.value)}
            aria-label="按项目筛选"
          >
            <option value="">全部项目</option>
            {projects.map((p) => (
              <option key={p} value={p}>
                {p}
              </option>
            ))}
          </select>
        ) : null}

        <span className="wb-spacer" />
        <button type="button" className="wb-btn primary small" onClick={onOpenNewTask}>
          <Plus size={14} /> 新任务
        </button>
      </div>

      {/* 五大分区 */}
      {filtered.length === 0 ? (
        <section className="wb-card wb-empty-card">
          <p>{hasFilters ? '这个筛选下没有任务。' : '清单是空的，对上方主管说一句或新建一个任务吧。'}</p>
          <div className="wb-row-center">
            {hasFilters ? (
              <button
                type="button"
                className="wb-btn small"
                onClick={() => {
                  setSearch('');
                  setOriginFilter('all');
                  setProjectFilter('');
                  setTimeFilter('all');
                }}
              >
                重置筛选
              </button>
            ) : (
              <button type="button" className="wb-btn primary small" onClick={onOpenNewTask}>
                + 新建任务
              </button>
            )}
          </div>
        </section>
      ) : (
        <>
          {groups.needs_you.length > 0 ? (
            <section className="wb-section">
              <h2 className="wb-section-head">
                需要你 <span className="wb-count is-attention">{groups.needs_you.length}</span>
              </h2>
              {groups.needs_you.map(renderTaskRow)}
            </section>
          ) : null}

          {groups.unassigned.length > 0 ? (
            <section className="wb-section">
              <h2 className="wb-section-head">
                待分配 <span className="wb-count">{groups.unassigned.length}</span>
              </h2>
              {groups.unassigned.map(renderTaskRow)}
            </section>
          ) : null}

          {groups.doing.length > 0 ? (
            <section className="wb-section">
              <h2 className="wb-section-head">
                进行中 <span className="wb-count">{groups.doing.length}</span>
              </h2>
              {groups.doing.map(renderTaskRow)}
            </section>
          ) : null}

          {groups.claimable.length > 0 ? (
            <section className="wb-section">
              <h2 className="wb-section-head">
                待领取 <span className="wb-count">{groups.claimable.length}</span>
              </h2>
              {groups.claimable.map(renderTaskRow)}
            </section>
          ) : null}

          {groups.done.length > 0 ? (
            <section className="wb-section">
              <button
                type="button"
                className="wb-fold-head"
                onClick={() => setShowDone((v) => !v)}
              >
                {showDone || hasFilters ? <ChevronDown size={14} /> : <ChevronRight size={14} />}
                <span>已完成</span>
                <span className="wb-count">{groups.done.length}</span>
              </button>
              {showDone || hasFilters ? groups.done.map(renderTaskRow) : null}
            </section>
          ) : null}
        </>
      )}
    </div>
  );
}
