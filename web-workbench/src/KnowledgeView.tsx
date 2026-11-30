import React, { useMemo, useState } from 'react';
import {
  Archive,
  Edit3,
  Pin,
  Plus,
  Search,
  Sparkles,
  Wand2,
  X,
} from 'lucide-react';
import { api, formatRelativeTime } from './api';
import { MarkdownContent } from './MarkdownContent';
import type { KnowledgeDTO, SnapshotDTO } from './types';

interface KnowledgeViewProps {
  snapshot: SnapshotDTO;
  focusedKbId: number | null;
  onClearFocus: () => void;
  onRefresh: () => Promise<void>;
  onOpenTask: (taskId: number) => void;
  onDeriveFromKnowledge: (kbId: number, title: string, scope: string) => void;
  onNotify: (msg: string, isError?: boolean) => void;
}

export function KnowledgeView({
  snapshot,
  focusedKbId,
  onClearFocus,
  onRefresh,
  onOpenTask,
  onDeriveFromKnowledge,
  onNotify,
}: KnowledgeViewProps) {
  const [search, setSearch] = useState('');
  const [selectedTag, setSelectedTag] = useState('');
  const [selectedScope, setSelectedScope] = useState('');
  const [pinnedOnly, setPinnedOnly] = useState(false);

  const [editing, setEditing] = useState<KnowledgeDTO | 'new' | null>(null);
  const [title, setTitle] = useState('');
  const [scope, setScope] = useState('');
  const [tldr, setTldr] = useState('');
  const [deliverables, setDeliverables] = useState('');
  const [pitfalls, setPitfalls] = useState('');
  const [keyFiles, setKeyFiles] = useState('');
  const [tagsText, setTagsText] = useState('');
  const [pinned, setPinned] = useState(false);
  const [busy, setBusy] = useState(false);

  // 5s 可撤销归档 Toast
  const [undoArchive, setUndoArchive] = useState<{
    id: number;
    label: string;
    title: string;
    timer: number;
  } | null>(null);

  const activeEntries = useMemo(
    () => snapshot.knowledge.filter((k) => !k.archived),
    [snapshot.knowledge],
  );

  const allTags = useMemo(() => {
    const s = new Set<string>();
    for (const k of activeEntries) {
      for (const t of k.tags || []) s.add(t);
    }
    return Array.from(s).sort();
  }, [activeEntries]);

  const allScopes = useMemo(() => {
    const s = new Set<string>();
    for (const k of activeEntries) {
      if (k.scope_short) s.add(k.scope_short);
    }
    return Array.from(s).sort();
  }, [activeEntries]);

  const filtered = useMemo(() => {
    const q = search.trim().toLowerCase();
    return activeEntries.filter((k) => {
      if (pinnedOnly && !k.pinned) return false;
      if (selectedTag && !(k.tags || []).includes(selectedTag)) return false;
      if (selectedScope && k.scope_short !== selectedScope) return false;
      if (q) {
        const hay = `${k.label} ${k.title} ${k.tldr} ${k.deliverables} ${k.pitfalls} ${(k.tags || []).join(' ')}`.toLowerCase();
        if (!hay.includes(q)) return false;
      }
      return true;
    });
  }, [activeEntries, pinnedOnly, selectedTag, selectedScope, search]);

  const focusedEntry = useMemo(
    () => (focusedKbId ? activeEntries.find((k) => k.id === focusedKbId) ?? null : null),
    [activeEntries, focusedKbId],
  );

  const openEditor = (entry: KnowledgeDTO | 'new') => {
    setEditing(entry);
    if (entry === 'new') {
      setTitle('');
      setScope(snapshot.router.default_dir || snapshot.workspaces[0] || '');
      setTldr('');
      setDeliverables('');
      setPitfalls('');
      setKeyFiles('');
      setTagsText('');
      setPinned(false);
    } else {
      setTitle(entry.title);
      setScope(entry.scope || '');
      setTldr(entry.tldr || '');
      setDeliverables(entry.deliverables || '');
      setPitfalls(entry.pitfalls || '');
      setKeyFiles(entry.key_files || '');
      setTagsText((entry.tags || []).join(', '));
      setPinned(entry.pinned);
    }
  };

  const handleSave = async (e: React.FormEvent) => {
    e.preventDefault();
    if (!title.trim()) return;
    setBusy(true);
    try {
      const tags = tagsText
        .replace(/[，；;]/g, ',')
        .split(',')
        .map((s) => s.trim().replace(/^#/, ''))
        .filter(Boolean);
      await api.saveKnowledge({
        id: editing && editing !== 'new' ? editing.id : null,
        scope: scope.trim(),
        title: title.trim(),
        tldr: tldr.trim(),
        deliverables: deliverables.trim(),
        pitfalls: pitfalls.trim(),
        key_files: keyFiles.trim(),
        tags,
        pinned,
      });
      setEditing(null);
      onNotify(editing === 'new' ? '已记录新经验卡' : '已更新经验卡');
      await onRefresh();
    } catch (err) {
      onNotify(err instanceof Error ? err.message : '保存失败', true);
    } finally {
      setBusy(false);
    }
  };

  const handleArchive = async (k: KnowledgeDTO) => {
    try {
      await api.archiveKnowledge(k.id, true);
      if (undoArchive) window.clearTimeout(undoArchive.timer);
      const timer = window.setTimeout(() => setUndoArchive(null), 5000);
      setUndoArchive({ id: k.id, label: k.label, title: k.title, timer });
      await onRefresh();
    } catch (err) {
      onNotify(err instanceof Error ? err.message : '归档失败', true);
    }
  };

  const handleUndoArchive = async () => {
    if (!undoArchive) return;
    window.clearTimeout(undoArchive.timer);
    const id = undoArchive.id;
    setUndoArchive(null);
    try {
      await api.archiveKnowledge(id, false);
      onNotify('已撤销归档');
      await onRefresh();
    } catch (err) {
      onNotify(err instanceof Error ? err.message : '撤销失败', true);
    }
  };

  const handleBackfill = async () => {
    setBusy(true);
    try {
      const res = await api.backfillKnowledge();
      onNotify(
        res.count && res.count > 0
          ? `已补齐 ${res.count} 条历史任务总结`
          : '所有已完成任务均已沉淀总结',
      );
      await onRefresh();
    } catch (err) {
      onNotify(err instanceof Error ? err.message : '补齐失败', true);
    } finally {
      setBusy(false);
    }
  };

  const pinnedList = filtered.filter((k) => k.pinned);
  const regularList = filtered.filter((k) => !k.pinned);

  const renderCard = (k: KnowledgeDTO) => (
    <article
      key={k.id}
      className={`wb-kb-card${k.pinned ? ' is-pinned' : ''}${focusedKbId === k.id ? ' is-focused' : ''}`}
    >
      <div className="wb-kb-top">
        <span className="mono wb-id">{k.label}</span>
        {k.pinned ? <span className="wb-tag tone-active">置顶</span> : null}
        {k.scope_short ? <span className="wb-chip muted">{k.scope_short}</span> : null}
        {k.task_id ? (
          <button
            type="button"
            className="wb-chip-btn mono"
            onClick={() => onOpenTask(k.task_id!)}
          >
            {k.task_label || `A-${k.task_id}`}
          </button>
        ) : null}
        <span className="wb-spacer" />
        <span className="wb-muted small">{formatRelativeTime(k.updated_at)}</span>
      </div>

      <h3 className="wb-kb-title">{k.title}</h3>
      {k.tldr ? (
        <div className="wb-kb-tldr">
          <MarkdownContent text={k.tldr} compact />
        </div>
      ) : null}
      {k.deliverables ? (
        <div className="wb-kb-detail">
          <div className="wb-eyebrow">交付要点</div>
          <MarkdownContent text={k.deliverables} compact />
        </div>
      ) : null}
      {k.pitfalls ? (
        <div className="wb-kb-detail is-amber">
          <div className="wb-eyebrow">避坑记录</div>
          <MarkdownContent text={k.pitfalls} compact />
        </div>
      ) : null}
      {k.tags && k.tags.length > 0 ? (
        <div className="wb-chip-row">
          {k.tags.map((t) => (
            <button
              key={t}
              type="button"
              className={`wb-tag-pill${selectedTag === t ? ' is-active' : ''}`}
              onClick={() => setSelectedTag(selectedTag === t ? '' : t)}
            >
              #{t}
            </button>
          ))}
        </div>
      ) : null}

      <div className="wb-kb-foot">
        <button
          type="button"
          className="wb-btn primary small"
          onClick={() => onDeriveFromKnowledge(k.id, k.title, k.scope)}
        >
          接着做…
        </button>
        <button
          type="button"
          className="wb-btn small"
          onClick={async () => {
            await api.pinKnowledge(k.id, !k.pinned);
            await onRefresh();
          }}
        >
          <Pin size={12} /> {k.pinned ? '取消置顶' : '置顶'}
        </button>
        <button type="button" className="wb-btn small" onClick={() => openEditor(k)}>
          <Edit3 size={12} /> 编辑
        </button>
        <button
          type="button"
          className="wb-btn quiet small"
          disabled={snapshot.knowledge_refining}
          onClick={async () => {
            try {
              await api.refineKnowledge(k.id);
              onNotify(`已触发精炼 ${k.label}`);
              await onRefresh();
            } catch (err) {
              onNotify(err instanceof Error ? err.message : '精炼失败', true);
            }
          }}
          title="由 AI 提炼整理此经验卡"
        >
          <Wand2 size={12} /> 精炼
        </button>
        <span className="wb-spacer" />
        <button
          type="button"
          className="wb-btn quiet small wb-danger-hover"
          onClick={() => void handleArchive(k)}
        >
          <Archive size={12} /> 归档
        </button>
      </div>
    </article>
  );

  return (
    <div className="wb-kb-stack">
      <div className="wb-filter-bar">
        <div className="wb-search-box">
          <Search size={14} className="wb-muted" />
          <input
            type="search"
            value={search}
            onChange={(e) => setSearch(e.target.value)}
            placeholder="搜经验标题、结论、避坑记录…"
          />
        </div>

        {allScopes.length > 1 ? (
          <select
            className="wb-filter-select"
            value={selectedScope}
            onChange={(e) => setSelectedScope(e.target.value)}
            aria-label="按目录筛选"
          >
            <option value="">全部项目</option>
            {allScopes.map((s) => (
              <option key={s} value={s}>
                {s}
              </option>
            ))}
          </select>
        ) : null}

        <label className="wb-check-row" style={{ margin: 0 }}>
          <input
            type="checkbox"
            checked={pinnedOnly}
            onChange={(e) => setPinnedOnly(e.target.checked)}
          />
          <span className="small">仅置顶</span>
        </label>

        <span className="wb-spacer" />

        {snapshot.unindexed_done_count > 0 ? (
          <button
            type="button"
            className="wb-btn small"
            disabled={busy}
            onClick={() => void handleBackfill()}
          >
            <Sparkles size={13} /> 补齐历史总结（{snapshot.unindexed_done_count}）
          </button>
        ) : (
          <button
            type="button"
            className="wb-btn small"
            disabled={busy}
            onClick={() => void handleBackfill()}
          >
            补齐历史总结
          </button>
        )}

        <button
          type="button"
          className="wb-btn primary small"
          onClick={() => openEditor('new')}
        >
          <Plus size={14} /> 记经验
        </button>
      </div>

      {allTags.length > 0 ? (
        <div className="wb-chip-row">
          <button
            type="button"
            className={`wb-tag-pill${!selectedTag ? ' is-active' : ''}`}
            onClick={() => setSelectedTag('')}
          >
            全部标签
          </button>
          {allTags.map((tag) => (
            <button
              key={tag}
              type="button"
              className={`wb-tag-pill${selectedTag === tag ? ' is-active' : ''}`}
              onClick={() => setSelectedTag(selectedTag === tag ? '' : tag)}
            >
              #{tag}
            </button>
          ))}
        </div>
      ) : null}

      {focusedEntry ? (
        <div className="wb-banner">
          <span>
            正在查看经验卡 <strong>{focusedEntry.label}</strong>「{focusedEntry.title}」
          </span>
          <button type="button" className="wb-btn quiet small" onClick={onClearFocus}>
            取消聚焦
          </button>
        </div>
      ) : null}

      {pinnedList.length > 0 ? (
        <section className="wb-section">
          <h2 className="wb-section-head">
            置顶常驻 <span className="wb-count">{pinnedList.length}</span>
          </h2>
          <div className="wb-kb-grid">{pinnedList.map(renderCard)}</div>
        </section>
      ) : null}

      <section className="wb-section">
        <h2 className="wb-section-head">
          {pinnedOnly ? '置顶经验列表' : '全部经验'}{' '}
          <span className="wb-count">{(pinnedOnly ? filtered : regularList).length}</span>
        </h2>
        {(pinnedOnly ? filtered : regularList).length > 0 ? (
          <div className="wb-kb-grid">{(pinnedOnly ? filtered : regularList).map(renderCard)}</div>
        ) : pinnedList.length === 0 ? (
          <div className="wb-empty">
            暂无知识卡。点右上角「记经验」手动沉淀，或点击「补齐历史总结」自动提炼。
          </div>
        ) : null}
      </section>

      {/* 5 秒可撤销归档 Toast */}
      {undoArchive ? (
        <div className="wb-undo-toast" role="status">
          <span>
            已归档 {undoArchive.label}「{undoArchive.title}」
          </span>
          <button type="button" className="wb-btn primary small" onClick={() => void handleUndoArchive()}>
            撤销
          </button>
        </div>
      ) : null}

      {/* 新建 / 编辑经验弹窗 */}
      {editing ? (
        <div className="wb-modal-backdrop" onClick={(e) => e.target === e.currentTarget && setEditing(null)}>
          <section className="wb-modal-card" role="dialog" aria-modal="true" aria-label="编辑知识卡">
            <div className="wb-modal-head">
              <h2>{editing === 'new' ? '记录新经验' : `编辑 ${editing.label}`}</h2>
              <button
                type="button"
                className="wb-btn quiet small"
                onClick={() => setEditing(null)}
                aria-label="关闭"
              >
                <X size={16} />
              </button>
            </div>
            <form onSubmit={(e) => void handleSave(e)} className="wb-form-stack">
              <label className="wb-field">
                <span className="wb-field-label">标题</span>
                <input
                  value={title}
                  onChange={(e) => setTitle(e.target.value)}
                  required
                  maxLength={120}
                  autoFocus
                />
              </label>
              <label className="wb-field">
                <span className="wb-field-label">所属目录（留空为全局）</span>
                <input value={scope} onChange={(e) => setScope(e.target.value)} placeholder="/Users/..." />
              </label>
              <label className="wb-field">
                <span className="wb-field-label">一句话结论</span>
                <textarea rows={2} value={tldr} onChange={(e) => setTldr(e.target.value)} />
              </label>
              <div className="wb-grid-2">
                <label className="wb-field">
                  <span className="wb-field-label">交付要点</span>
                  <textarea
                    rows={3}
                    value={deliverables}
                    onChange={(e) => setDeliverables(e.target.value)}
                  />
                </label>
                <label className="wb-field">
                  <span className="wb-field-label">避坑记录</span>
                  <textarea rows={3} value={pitfalls} onChange={(e) => setPitfalls(e.target.value)} />
                </label>
              </div>
              <div className="wb-grid-2">
                <label className="wb-field">
                  <span className="wb-field-label">涉及文件</span>
                  <input value={keyFiles} onChange={(e) => setKeyFiles(e.target.value)} />
                </label>
                <label className="wb-field">
                  <span className="wb-field-label">标签（逗号分隔）</span>
                  <input value={tagsText} onChange={(e) => setTagsText(e.target.value)} placeholder="并发, 规范" />
                </label>
              </div>
              <label className="wb-check-row">
                <input
                  type="checkbox"
                  checked={pinned}
                  onChange={(e) => setPinned(e.target.checked)}
                />
                <span>置顶为常驻规范</span>
              </label>
              <div className="wb-modal-foot">
                <button type="button" className="wb-btn quiet" onClick={() => setEditing(null)}>
                  取消
                </button>
                <button type="submit" className="wb-btn primary" disabled={busy}>
                  {busy ? '保存中…' : '保存经验'}
                </button>
              </div>
            </form>
          </section>
        </div>
      ) : null}
    </div>
  );
}
