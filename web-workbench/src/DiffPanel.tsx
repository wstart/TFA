import React, { useEffect, useState } from 'react';
import { ChevronDown, ChevronRight, FileCode2, GitBranch, RefreshCw } from 'lucide-react';
import { api } from './api';
import type { TaskDiffResponse } from './types';

interface DiffPanelProps {
  taskId: number;
  ticketIds: number[];
  selectedTicketId?: number | null;
  onSelectTicket: (tid: number) => void;
}

export function DiffPanel({
  taskId,
  ticketIds,
  selectedTicketId,
  onSelectTicket,
}: DiffPanelProps) {
  const activeTid = selectedTicketId || ticketIds[0] || null;
  const [diff, setDiff] = useState<TaskDiffResponse | null>(null);
  const [loading, setLoading] = useState(false);
  const [error, setError] = useState<string | null>(null);
  const [collapsedFiles, setCollapsedFiles] = useState<Set<string>>(() => new Set());

  const load = async (tid: number | null) => {
    setLoading(true);
    setError(null);
    try {
      const res = await api.taskDiff(taskId, tid);
      setDiff(res);
    } catch (err) {
      setError(err instanceof Error ? err.message : '读取代码改动失败');
    } finally {
      setLoading(false);
    }
  };

  useEffect(() => {
    if (activeTid !== null) {
      void load(activeTid);
    }
  }, [taskId, activeTid]);

  const toggleFile = (path: string) => {
    setCollapsedFiles((prev) => {
      const next = new Set(prev);
      if (next.has(path)) next.delete(path);
      else next.add(path);
      return next;
    });
  };

  return (
    <section className="wb-card">
      <div className="wb-card-head">
        <h2>
          <GitBranch size={15} /> 代码改动
        </h2>
        {ticketIds.length > 1 ? (
          <div className="wb-segmented small">
            {ticketIds.map((tid) => (
              <button
                key={tid}
                type="button"
                className={tid === activeTid ? 'is-active' : ''}
                onClick={() => onSelectTicket(tid)}
              >
                工单 #{tid}
              </button>
            ))}
          </div>
        ) : activeTid ? (
          <span className="wb-chip mono">工单 #{activeTid}</span>
        ) : null}
        <span className="wb-spacer" />
        {diff ? (
          <span className="wb-chip mono">
            {diff.branch || '当前分支'} · <span className="diff-add">+{diff.added}</span>{' '}
            <span className="diff-del">−{diff.removed}</span>
          </span>
        ) : null}
        <button
          type="button"
          className="wb-btn small"
          onClick={() => void load(activeTid)}
          disabled={loading}
        >
          <RefreshCw size={12} /> {loading ? '读取中…' : '刷新'}
        </button>
      </div>

      {error || diff?.error ? (
        <div className="wb-alert is-error">{error || diff?.error}</div>
      ) : loading && !diff ? (
        <div className="wb-muted small">正在加载分支代码改动…</div>
      ) : diff && diff.files.length === 0 ? (
        <div className="wb-empty small">
          {diff.merged ? '该分支改动已合并至目标分支。' : '当前工单分支暂无代码改动。'}
        </div>
      ) : diff ? (
        <div className="wb-diff-files">
          {diff.files.map((file) => {
            const isCollapsed = collapsedFiles.has(file.path);
            return (
              <div key={file.path} className="wb-diff-file">
                <button
                  type="button"
                  className="wb-diff-file-head"
                  onClick={() => toggleFile(file.path)}
                >
                  {isCollapsed ? <ChevronRight size={14} /> : <ChevronDown size={14} />}
                  <FileCode2 size={13} />
                  <span className="wb-diff-path mono">{file.path}</span>
                  <span className="wb-chip">{file.change}</span>
                  <span className="wb-spacer" />
                  <span className="mono small diff-add">+{file.added}</span>
                  <span className="mono small diff-del">−{file.removed}</span>
                </button>
                {!isCollapsed ? (
                  <div className="wb-diff-code">
                    {file.lines.map((line, idx) => (
                      <div key={idx} className={`wb-diff-line is-${line.kind}`}>
                        <span className="wb-diff-no">{line.old_no ?? ''}</span>
                        <span className="wb-diff-no">{line.new_no ?? ''}</span>
                        <span className="wb-diff-text">{line.text}</span>
                      </div>
                    ))}
                    {file.truncated ? (
                      <div className="wb-diff-trunc">内容较长，已截断显示</div>
                    ) : null}
                  </div>
                ) : null}
              </div>
            );
          })}
        </div>
      ) : null}
    </section>
  );
}
