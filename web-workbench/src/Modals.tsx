import React, { useEffect, useState } from 'react';
import { Folder, Sparkles, X } from 'lucide-react';
import { api } from './api';
import type { KnowledgeDTO, RoleSummary, TaskDTO, WorkflowSummary } from './types';

interface NewTaskModalProps {
  open: boolean;
  workspaces: string[];
  workflows: WorkflowSummary[];
  knowledge: KnowledgeDTO[];
  defaultDir: string;
  initialScope?: string;
  initialRelatedKbId?: number | null;
  initialFromTitle?: string;
  onClose: () => void;
  onCreated: (taskId: number) => void;
}

export function NewTaskModal({
  open,
  workspaces,
  workflows,
  knowledge,
  defaultDir,
  initialScope,
  initialRelatedKbId,
  initialFromTitle,
  onClose,
  onCreated,
}: NewTaskModalProps) {
  const [title, setTitle] = useState('');
  const [request, setRequest] = useState('');
  const [scope, setScope] = useState('');
  const [priority, setPriority] = useState('medium');
  const [workflow, setWorkflow] = useState('default');
  const [itemsText, setItemsText] = useState('');
  const [relatedKbIds, setRelatedKbIds] = useState<number[]>([]);
  const [autoAssign, setAutoAssign] = useState(true);
  const [submitting, setSubmitting] = useState(false);
  const [suggesting, setSuggesting] = useState(false);
  const [error, setError] = useState<string | null>(null);

  useEffect(() => {
    if (!open) return;
    setTitle('');
    setRequest('');
    setScope(initialScope || defaultDir || workspaces[0] || '');
    setPriority('medium');
    setWorkflow(workflows[0]?.id || 'default');
    setItemsText('');
    setRelatedKbIds(initialRelatedKbId ? [initialRelatedKbId] : []);
    setAutoAssign(true);
    setError(null);
  }, [open, initialScope, initialRelatedKbId, defaultDir, workspaces, workflows]);

  useEffect(() => {
    if (!open) return;
    const onKey = (e: KeyboardEvent) => {
      if (e.key === 'Escape') onClose();
    };
    window.addEventListener('keydown', onKey);
    return () => window.removeEventListener('keydown', onKey);
  }, [open, onClose]);

  if (!open) return null;

  const handleInferDir = async () => {
    setSuggesting(true);
    try {
      const items = itemsText
        .split('\n')
        .map((s) => s.trim())
        .filter(Boolean);
      const res = await api.suggestTask({ title, request, items });
      const inferred = res.scope || res.directory;
      if (inferred) setScope(inferred);
    } catch {
      // 忽略
    } finally {
      setSuggesting(false);
    }
  };

  const toggleKb = (id: number) => {
    setRelatedKbIds((prev) =>
      prev.includes(id) ? prev.filter((x) => x !== id) : [...prev, id],
    );
  };

  const handleSubmit = async (e: React.FormEvent) => {
    e.preventDefault();
    if (!title.trim()) {
      setError('请填写任务标题。');
      return;
    }
    setSubmitting(true);
    setError(null);
    try {
      const items = itemsText
        .split('\n')
        .map((s) => s.trim())
        .filter(Boolean);
      const res = await api.createTask({
        title: title.trim(),
        request: request.trim() || title.trim(),
        scope: scope.trim(),
        priority,
        due: null,
        deps: [],
        workflow,
        items,
        related_knowledge_ids: relatedKbIds,
        auto_assign: autoAssign,
      });
      onCreated(res.task_id);
      onClose();
    } catch (err) {
      setError(err instanceof Error ? err.message : '任务创建失败，请重试。');
    } finally {
      setSubmitting(false);
    }
  };

  const activeKnowledge = knowledge.filter((k) => !k.archived);

  return (
    <div className="wb-modal-backdrop" onClick={(e) => e.target === e.currentTarget && onClose()}>
      <section className="wb-modal-card" role="dialog" aria-modal="true" aria-label="新建任务">
        <div className="wb-modal-head">
          <div>
            <h2>新建任务</h2>
            {initialFromTitle ? (
              <p className="wb-muted small">衍生自历史经验「{initialFromTitle}」</p>
            ) : (
              <p className="wb-muted small">写清要验证的结果，可开启智能分配直接派给合适角色。</p>
            )}
          </div>
          <button type="button" className="wb-btn quiet small" onClick={onClose} aria-label="关闭">
            <X size={16} />
          </button>
        </div>

        <form onSubmit={(e) => void handleSubmit(e)} className="wb-form-stack">
          <label className="wb-field">
            <span className="wb-field-label">标题</span>
            <input
              value={title}
              onChange={(e) => setTitle(e.target.value)}
              placeholder="例如：排查对账超时并加单元测试"
              maxLength={100}
              required
              autoFocus
            />
          </label>

          <label className="wb-field">
            <span className="wb-field-label">需求原文 / 约束条件</span>
            <textarea
              rows={3}
              value={request}
              onChange={(e) => setRequest(e.target.value)}
              placeholder="写清楚背景、边界或验收条件；留空默认使用标题"
            />
          </label>

          <div className="wb-grid-2">
            <label className="wb-field">
              <span className="wb-field-label">项目目录</span>
              <div className="wb-input-addon">
                <input
                  value={scope}
                  onChange={(e) => setScope(e.target.value)}
                  placeholder="/Users/..."
                />
                <button
                  type="button"
                  className="wb-btn small"
                  onClick={() => void handleInferDir()}
                  disabled={suggesting}
                  title="根据标题与原文自动推导目录"
                >
                  <Sparkles size={12} /> {suggesting ? '推导中' : '推导'}
                </button>
              </div>
              {workspaces.length > 0 ? (
                <div className="wb-chip-row" style={{ marginTop: 6 }}>
                  {workspaces.slice(0, 5).map((ws) => {
                    const short = ws.split('/').filter(Boolean).pop() || ws;
                    return (
                      <button
                        key={ws}
                        type="button"
                        className={`wb-chip-btn${scope === ws ? ' is-active' : ''}`}
                        onClick={() => setScope(ws)}
                        title={ws}
                      >
                        <Folder size={11} /> {short}
                      </button>
                    );
                  })}
                </div>
              ) : null}
            </label>

            <div className="wb-grid-2">
              <label className="wb-field">
                <span className="wb-field-label">优先级</span>
                <select value={priority} onChange={(e) => setPriority(e.target.value)}>
                  <option value="high">高</option>
                  <option value="medium">中</option>
                  <option value="low">低</option>
                </select>
              </label>

              <label className="wb-field">
                <span className="wb-field-label">工作流</span>
                <select value={workflow} onChange={(e) => setWorkflow(e.target.value)}>
                  {workflows.length > 0 ? (
                    workflows.map((wf) => (
                      <option key={wf.id} value={wf.id}>
                        {wf.name}
                      </option>
                    ))
                  ) : (
                    <option value="default">默认</option>
                  )}
                </select>
              </label>
            </div>
          </div>

          <label className="wb-field">
            <span className="wb-field-label">清单项（每行一条，留空则自动生成一项）</span>
            <textarea
              rows={4}
              value={itemsText}
              onChange={(e) => setItemsText(e.target.value)}
              placeholder={'复现超时场景\n改为分段加锁并补齐单测\n评审确认结论'}
            />
          </label>

          {activeKnowledge.length > 0 ? (
            <div className="wb-field">
              <span className="wb-field-label">关联历史经验卡（可选）</span>
              <div className="wb-picker-list">
                {activeKnowledge.slice(0, 20).map((k) => (
                  <label key={k.id} className="wb-picker-item">
                    <input
                      type="checkbox"
                      checked={relatedKbIds.includes(k.id)}
                      onChange={() => toggleKb(k.id)}
                    />
                    <span>
                      <strong className="mono small">{k.label}</strong> {k.title}
                      {k.tldr ? <span className="wb-muted small"> · {k.tldr.slice(0, 48)}</span> : null}
                    </span>
                  </label>
                ))}
              </div>
            </div>
          ) : null}

          <label className="wb-check-row">
            <input
              type="checkbox"
              checked={autoAssign}
              onChange={(e) => setAutoAssign(e.target.checked)}
            />
            <span>创建后立即智能分配执行角色（按内容自动识别开发 / 助理 / 你）</span>
          </label>

          {error ? <div className="wb-alert is-error">{error}</div> : null}

          <div className="wb-modal-foot">
            <button type="button" className="wb-btn quiet" onClick={onClose}>
              取消
            </button>
            <button type="submit" className="wb-btn primary" disabled={submitting}>
              {submitting ? '创建中…' : '加入清单'}
            </button>
          </div>
        </form>
      </section>
    </div>
  );
}

interface AssignModalProps {
  task: TaskDTO | null;
  roles: RoleSummary[];
  workspaces: string[];
  onClose: () => void;
  onAssigned: () => Promise<void>;
}

export function AssignModal({
  task,
  roles,
  workspaces,
  onClose,
  onAssigned,
}: AssignModalProps) {
  const [scope, setScope] = useState('');
  const [allocations, setAllocations] = useState<Record<number, string>>({});
  const [initialSuggest, setInitialSuggest] = useState<Record<number, string>>({});
  const [oneTicket, setOneTicket] = useState(true);
  const [submitting, setSubmitting] = useState(false);
  const [error, setError] = useState<string | null>(null);

  useEffect(() => {
    if (!task) return;
    setScope(task.scope || workspaces[0] || '');
    const map: Record<number, string> = {};
    for (const item of task.items) {
      map[item.ord] = item.assignee ?? '';
    }
    setAllocations(map);
    setInitialSuggest(map);
    setOneTicket(true);
    setError(null);

    // 异步拉取智能建议填充未指定项与空白目录
    const openItems = task.items.filter((i) => i.status !== 'done');
    if (openItems.length > 0) {
      void api
        .suggestTask({
          title: task.title,
          request: task.request,
          items: openItems.map((i) => i.text),
        })
        .then((res) => {
          const inferred = res.scope || res.directory;
          if (!task.scope && inferred) setScope(inferred);
          const list = res.suggestions || res.items || [];
          if (list.length > 0) {
            setAllocations((prev) => {
              const next = { ...prev };
              openItems.forEach((item, idx) => {
                if (!item.assignee && !prev[item.ord] && list[idx]?.assignee) {
                  next[item.ord] = list[idx].assignee;
                }
              });
              setInitialSuggest(next);
              return next;
            });
          }
        })
        .catch(() => {});
    }
  }, [task, workspaces]);

  useEffect(() => {
    if (!task) return;
    const onKey = (e: KeyboardEvent) => {
      if (e.key === 'Escape') onClose();
    };
    window.addEventListener('keydown', onKey);
    return () => window.removeEventListener('keydown', onKey);
  }, [task, onClose]);

  if (!task) return null;

  const openItems = task.items.filter((i) => i.status !== 'done');
  const doneCount = task.items.length - openItems.length;
  const assigneeOptions = [
    { value: '', label: '未定' },
    { value: '你', label: '你' },
    ...roles.map((r) => ({ value: `agent:${r.name}`, label: r.name })),
  ];

  const applyAll = (value: string) => {
    const next = { ...allocations };
    for (const item of openItems) next[item.ord] = value;
    setAllocations(next);
  };

  const handleConfirm = async (e: React.FormEvent) => {
    e.preventDefault();
    setSubmitting(true);
    setError(null);
    try {
      await api.assignTask(task.id, {
        scope: scope.trim(),
        allocations: openItems.map((item) => ({
          ord: item.ord,
          assignee: allocations[item.ord] ?? '',
        })),
        one_ticket: oneTicket,
      });
      await onAssigned();
      onClose();
    } catch (err) {
      setError(err instanceof Error ? err.message : '分配失败，请重试。');
    } finally {
      setSubmitting(false);
    }
  };

  return (
    <div className="wb-modal-backdrop" onClick={(e) => e.target === e.currentTarget && onClose()}>
      <section className="wb-modal-card" role="dialog" aria-modal="true" aria-label="定谁来做">
        <div className="wb-modal-head">
          <div>
            <h2>谁来做 · {task.label}</h2>
            <p className="wb-muted small">{task.title}</p>
          </div>
          <button type="button" className="wb-btn quiet small" onClick={onClose} aria-label="关闭">
            <X size={16} />
          </button>
        </div>

        <form onSubmit={(e) => void handleConfirm(e)} className="wb-form-stack">
          <label className="wb-field">
            <span className="wb-field-label">执行目录（代码工单必需）</span>
            <input
              value={scope}
              onChange={(e) => setScope(e.target.value)}
              placeholder="/Users/..."
            />
            {workspaces.length > 0 ? (
              <div className="wb-chip-row" style={{ marginTop: 6 }}>
                {workspaces.slice(0, 5).map((ws) => {
                  const short = ws.split('/').filter(Boolean).pop() || ws;
                  return (
                    <button
                      key={ws}
                      type="button"
                      className={`wb-chip-btn${scope === ws ? ' is-active' : ''}`}
                      onClick={() => setScope(ws)}
                    >
                      <Folder size={11} /> {short}
                    </button>
                  );
                })}
              </div>
            ) : null}
          </label>

          {openItems.length >= 2 ? (
            <div className="wb-batch-bar">
              <span className="wb-muted small">一键全设为：</span>
              {assigneeOptions.map((opt) => (
                <button
                  key={opt.value || '__unassigned__'}
                  type="button"
                  className="wb-chip-btn"
                  onClick={() => applyAll(opt.value)}
                >
                  {opt.label}
                </button>
              ))}
              <button
                type="button"
                className="wb-btn quiet small"
                onClick={() => setAllocations(initialSuggest)}
              >
                重置预选
              </button>
            </div>
          ) : null}

          {doneCount > 0 ? (
            <div className="wb-muted small">已有 {doneCount} 项完成，保持不变。</div>
          ) : null}

          <div className="wb-assign-list">
            {openItems.map((item) => (
              <div key={item.ord} className="wb-assign-row">
                <span className="mono wb-muted small">#{item.ord}</span>
                <span className="wb-assign-text">{item.text}</span>
                <div className="wb-segmented small">
                  {assigneeOptions.map((opt) => (
                    <button
                      key={opt.value || '__unassigned__'}
                      type="button"
                      className={(allocations[item.ord] ?? '') === opt.value ? 'is-active' : ''}
                      onClick={() =>
                        setAllocations((prev) => ({ ...prev, [item.ord]: opt.value }))
                      }
                    >
                      {opt.label}
                    </button>
                  ))}
                </div>
              </div>
            ))}
          </div>

          <label className="wb-check-row">
            <input
              type="checkbox"
              checked={oneTicket}
              onChange={(e) => setOneTicket(e.target.checked)}
            />
            <span>同一角色的清单项合并为一张工单</span>
          </label>

          {error ? <div className="wb-alert is-error">{error}</div> : null}

          <div className="wb-modal-foot">
            <button type="button" className="wb-btn quiet" onClick={onClose}>
              取消
            </button>
            <button type="submit" className="wb-btn primary" disabled={submitting}>
              {submitting ? '派发中…' : '确认分配'}
            </button>
          </div>
        </form>
      </section>
    </div>
  );
}
