import React, { useEffect, useMemo, useRef, useState } from 'react';
import {
  Check,
  CheckCircle2,
  ChevronDown,
  ChevronRight,
  Copy,
  FileText,
  Image as ImageIcon,
  ListPlus,
  MessageSquare,
  Plus,
  Search,
  Send,
  Sparkles,
  Square,
  Terminal,
  X,
} from 'lucide-react';
import {
  api,
  cancelRouterInput,
  extractSnapshotDirectReply,
  fetchRouterLive,
  formatByteSize,
  formatRelativeTime,
  retryTicket,
  type DirectReplyDTO,
  type InputAttachmentDTO,
  type InputRouteMode,
  type InputSpeedProfile,
} from './api';
import { MarkdownContent, stripMarkdown } from './MarkdownContent';
import type { SnapshotDTO, TaskDTO } from './types';

const AUTO_ASSIGN_STORAGE_KEY = 'tfa.wb.autoAssignSplit.v1';
const SPEED_PROFILE_STORAGE_KEY = 'tfa.wb.speedProfile.v1';

const ROUTE_MODE_OPTIONS: Array<{ value: InputRouteMode; label: string }> = [
  { value: 'smart', label: '智能分流' },
  { value: 'quickAnswer', label: '仅快速回答' },
  { value: 'splitTask', label: '拆成任务' },
  { value: 'terminal', label: '发往主管终端' },
];

const SPEED_PROFILE_OPTIONS: Array<{ value: InputSpeedProfile; label: string }> = [
  { value: 'fastAgy', label: '⚡ 预热极速' },
  { value: 'localAxis', label: '🖥 本机 Axis' },
  { value: 'globalModel', label: '⚙️ 全局模型' },
];

function readStoredSpeedProfile(): InputSpeedProfile {
  try {
    const raw = window.localStorage.getItem(SPEED_PROFILE_STORAGE_KEY);
    if (raw === 'fastAgy' || raw === 'localAxis' || raw === 'globalModel') {
      return raw;
    }
  } catch {
    // 忽略无痕/受限存储异常
  }
  return 'fastAgy';
}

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
  const [attachments, setAttachments] = useState<InputAttachmentDTO[]>([]);
  const [uploadingCount, setUploadingCount] = useState(0);
  const [isDragOver, setIsDragOver] = useState(false);
  const [routeMode, setRouteMode] = useState<InputRouteMode>('smart');
  const [speedProfile, setSpeedProfile] = useState<InputSpeedProfile>(readStoredSpeedProfile);
  const [autoAssignSplit, setAutoAssignSplit] = useState<boolean>(() => {
    try {
      return window.localStorage.getItem(AUTO_ASSIGN_STORAGE_KEY) === '1';
    } catch {
      return false;
    }
  });
  const [localDirectReply, setLocalDirectReply] = useState<DirectReplyDTO | null>(null);
  const [dismissedReplyId, setDismissedReplyId] = useState<string | null>(null);
  const [replyCopied, setReplyCopied] = useState(false);
  const [promotingReply, setPromotingReply] = useState(false);
  const [dismissingReply, setDismissingReply] = useState(false);
  const [liveSending, setLiveSending] = useState(false);
  const [liveIsBusy, setLiveIsBusy] = useState<boolean | null>(null);
  const [liveActivityLine, setLiveActivityLine] = useState<string | null>(null);
  const [cancellingSay, setCancellingSay] = useState(false);

  const [sayScopeOverride, setSayScopeOverride] = useState<string | null>(null);
  const [referencedTaskIds, setReferencedTaskIds] = useState<number[]>([]);
  const [autoDispatchBanner, setAutoDispatchBanner] = useState<{
    taskId: number;
    taskIds: number[];
    message?: string;
  } | null>(null);
  const [undoingDispatch, setUndoingDispatch] = useState(false);

  const sayTextareaRef = useRef<HTMLTextAreaElement | null>(null);
  const fileInputRef = useRef<HTMLInputElement | null>(null);
  const dragDepthRef = useRef(0);
  const lastSubmittedDraftRef = useRef<{
    text: string;
    attachments: InputAttachmentDTO[];
    referencedTasks: number[];
  } | null>(null);
  const cancelledByUserRef = useRef(false);
  const sayStateRef = useRef<{
    text: string;
    attachments: InputAttachmentDTO[];
    referencedTasks: number[];
  }>({
    text: '',
    attachments: [],
    referencedTasks: [],
  });
  sayStateRef.current = { text: sayText, attachments, referencedTasks: referencedTaskIds };

  const [search, setSearch] = useState('');
  const [focusFilter, setFocusFilter] = useState<'needs_you' | 'active' | 'done'>('active');
  const [originFilter, setOriginFilter] = useState<'all' | 'local' | 'online'>('all');
  const [projectFilter, setProjectFilter] = useState('');
  const [timeFilter, setTimeFilter] = useState<'all' | 'today' | 'week'>('all');
  const [showDone, setShowDone] = useState(false);

  useEffect(() => {
    setSayScopeOverride(null);
  }, [projectFilter]);

  const workspaceChoices = useMemo(() => {
    const list: string[] = [];
    for (const ws of snapshot.workspaces) {
      if (ws && !list.includes(ws)) list.push(ws);
    }
    for (const t of snapshot.tasks) {
      if (t.scope && !list.includes(t.scope)) list.push(t.scope);
    }
    return list;
  }, [snapshot.workspaces, snapshot.tasks]);

  const defaultComposerScope = useMemo(() => {
    if (!projectFilter) return '';
    return (
      workspaceChoices.find((ws) => (ws.split('/').filter(Boolean).pop() || ws) === projectFilter) ||
      snapshot.tasks.find((t) => t.scope_short === projectFilter && t.scope)?.scope ||
      ''
    );
  }, [projectFilter, workspaceChoices, snapshot.tasks]);

  const effectiveSayScope =
    sayScopeOverride !== null ? sayScopeOverride : defaultComposerScope;

  const [busyTaskId, setBusyTaskId] = useState<number | null>(null);
  const [inlinePrompt, setInlinePrompt] = useState<{
    taskId: number;
    kind: 'reject' | 'feedback';
    ticketId?: number | null;
  } | null>(null);
  const [promptText, setPromptText] = useState('');

  const snapshotDirectReply = useMemo(
    () => extractSnapshotDirectReply(snapshot),
    [snapshot],
  );

  const snapshotSending = Boolean(
    (snapshot.router as SnapshotDTO['router'] & { sending?: boolean }).sending,
  );

  useEffect(() => {
    if (snapshotSending) {
      setLiveSending(true);
    } else if (!sendingSay) {
      setLiveActivityLine(null);
      setLiveIsBusy(null);
    }
  }, [snapshot.signature, snapshotSending, sendingSay]);

  useEffect(() => {
    if (snapshotDirectReply && snapshotDirectReply.id !== dismissedReplyId) {
      setLocalDirectReply((prev) => {
        if (prev && prev.id === snapshotDirectReply.id) {
          if (prev.is_streaming === false && snapshotDirectReply.is_streaming === true) {
            return prev;
          }
          if (
            prev.is_streaming &&
            snapshotDirectReply.is_streaming &&
            prev.answer_markdown.length > snapshotDirectReply.answer_markdown.length
          ) {
            return prev;
          }
        }
        return snapshotDirectReply;
      });
    } else if (!snapshotDirectReply && localDirectReply && localDirectReply.id === dismissedReplyId) {
      setLocalDirectReply(null);
    }
  }, [snapshotDirectReply, dismissedReplyId, localDirectReply]);

  const activeDirectReply = useMemo(() => {
    const candidate = localDirectReply ?? snapshotDirectReply;
    if (!candidate) return null;
    if (dismissedReplyId && candidate.id === dismissedReplyId && !candidate.is_streaming) {
      return null;
    }
    return candidate;
  }, [localDirectReply, snapshotDirectReply, dismissedReplyId]);

  const routerSending = sendingSay || liveSending;
  const shouldPollRouterLive = routerSending || Boolean(activeDirectReply?.is_streaming);

  // 流式推理期间启动 120ms 轻量轮询同步 direct_reply 与 activity_line，流式结束后自动停止
  useEffect(() => {
    if (!shouldPollRouterLive) {
      return;
    }
    let cancelled = false;
    let inFlight = false;

    const pollOnce = async () => {
      if (cancelled || inFlight) return;
      inFlight = true;
      try {
        const live = await fetchRouterLive();
        if (cancelled) return;
        setLiveActivityLine(live.activity_line);
        setLiveIsBusy(live.is_busy);
        setLiveSending(live.sending);
        if (live.direct_reply) {
          if (live.direct_reply.is_streaming) {
            setDismissedReplyId((prev) =>
              prev === live.direct_reply?.id ? null : prev,
            );
          }
          setLocalDirectReply(live.direct_reply);
        } else if (!live.sending) {
          setLocalDirectReply((prev) => (prev?.is_streaming ? null : prev));
        }
      } catch {
        // 偶发轮询抖动静默忽略，等下一拍重试
      } finally {
        inFlight = false;
      }
    };

    void pollOnce();
    const timer = window.setInterval(() => {
      void pollOnce();
    }, 120);

    return () => {
      cancelled = true;
      window.clearInterval(timer);
    };
  }, [shouldPollRouterLive]);

  // 自适应多行文本框高度（保留换行，最高展开至 180px）
  useEffect(() => {
    const el = sayTextareaRef.current;
    if (!el) return;
    el.style.height = 'auto';
    const nextHeight = Math.min(Math.max(el.scrollHeight, 38), 180);
    el.style.height = `${nextHeight}px`;
  }, [sayText]);

  const handleSpeedProfileChange = (next: InputSpeedProfile) => {
    setSpeedProfile(next);
    try {
      window.localStorage.setItem(SPEED_PROFILE_STORAGE_KEY, next);
    } catch {
      // 忽略无痕/受限存储异常
    }
  };

  const toggleAutoAssignSplit = () => {
    setAutoAssignSplit((prev) => {
      const next = !prev;
      try {
        window.localStorage.setItem(AUTO_ASSIGN_STORAGE_KEY, next ? '1' : '0');
      } catch {
        // 忽略无痕/受限存储异常
      }
      return next;
    });
  };

  const uploadFiles = async (files: File[]) => {
    if (files.length === 0) return;
    setUploadingCount((c) => c + files.length);
    try {
      const uploaded: InputAttachmentDTO[] = [];
      for (const file of files) {
        try {
          const res = await api.uploadInputAttachment(file);
          if (res.attachment) {
            uploaded.push(res.attachment);
          }
        } catch (err) {
          onNotify(
            err instanceof Error ? err.message : `上传附件「${file.name || '文件'}」失败`,
            true,
          );
        }
      }
      if (uploaded.length > 0) {
        setAttachments((prev) => [...prev, ...uploaded]);
      }
    } finally {
      setUploadingCount((c) => Math.max(0, c - files.length));
    }
  };

  const removeAttachment = (id: string) => {
    setAttachments((prev) => prev.filter((item) => item.id !== id));
  };

  const hasSayContent = sayText.trim().length > 0 || attachments.length > 0;
  const effectiveActivityLine = liveActivityLine ?? snapshot.router.activity_line;
  const effectiveRouterBusy = routerSending || (liveIsBusy ?? snapshot.router.is_busy);

  const handleCancelSay = async () => {
    if (cancellingSay) return;
    cancelledByUserRef.current = true;
    setCancellingSay(true);
    const draft = lastSubmittedDraftRef.current;
    if (
      draft &&
      sayStateRef.current.text.trim().length === 0 &&
      sayStateRef.current.attachments.length === 0
    ) {
      setSayText(draft.text);
      setAttachments(draft.attachments);
      setReferencedTaskIds(draft.referencedTasks);
    }
    lastSubmittedDraftRef.current = null;
    try {
      await cancelRouterInput();
      setLiveSending(false);
      setLiveIsBusy(false);
      setLiveActivityLine('已停止生成 · 可继续追问或转为清单任务');
      setLocalDirectReply((prev) => {
        if (!prev || !prev.is_streaming) return prev;
        if (prev.answer_markdown.trim().length === 0) return null;
        return { ...prev, is_streaming: false };
      });
      await onRefresh();
    } catch (err) {
      onNotify(err instanceof Error ? err.message : '停止失败，请重试', true);
    } finally {
      setCancellingSay(false);
    }
  };

  const submitSayToSupervisor = async () => {
    if (!hasSayContent || routerSending || uploadingCount > 0) return;
    const submittedText = sayText;
    const submittedAttachments = attachments;
    const submittedRefs = referencedTaskIds;

    const validIds = new Set(snapshot.tasks.map((t) => t.id));
    const mergedRefTasks: number[] = [];
    for (const tid of submittedRefs) {
      if (validIds.has(tid) && !mergedRefTasks.includes(tid)) {
        mergedRefTasks.push(tid);
      }
    }
    const mentionRe = /\bA-(\d+)\b/gi;
    let match: RegExpExecArray | null = null;
    while ((match = mentionRe.exec(submittedText)) !== null) {
      const parsed = Number(match[1]);
      if (Number.isInteger(parsed) && validIds.has(parsed) && !mergedRefTasks.includes(parsed)) {
        mergedRefTasks.push(parsed);
      }
    }

    cancelledByUserRef.current = false;
    lastSubmittedDraftRef.current = {
      text: submittedText,
      attachments: submittedAttachments,
      referencedTasks: submittedRefs,
    };
    setSayText('');
    setAttachments([]);
    setReferencedTaskIds([]);
    setSendingSay(true);
    setLiveSending(true);
    try {
      const res = await api.sendToRouter({
        text: submittedText,
        scope: effectiveSayScope || undefined,
        auto_assign: autoAssignSplit,
        mode: routeMode,
        speed_profile: speedProfile,
        referenced_tasks: mergedRefTasks.length > 0 ? mergedRefTasks : undefined,
        attachments: submittedAttachments.length > 0 ? submittedAttachments : undefined,
      });
      lastSubmittedDraftRef.current = null;
      if (res.direct_reply) {
        setDismissedReplyId(null);
        setLocalDirectReply(res.direct_reply);
      }
      const primaryCreatedId = res.task_id ?? res.task_ids?.[0] ?? null;
      if (res.auto_assigned && primaryCreatedId) {
        setAutoDispatchBanner({
          taskId: primaryCreatedId,
          taskIds: res.task_ids && res.task_ids.length > 0 ? res.task_ids : [primaryCreatedId],
          message: res.message,
        });
      } else {
        setAutoDispatchBanner(null);
      }
      onNotify(res.message || '已提交给主管处理');
      await onRefresh();
    } catch (err) {
      if (!cancelledByUserRef.current) {
        const draft = lastSubmittedDraftRef.current;
        if (
          draft &&
          sayStateRef.current.text.trim().length === 0 &&
          sayStateRef.current.attachments.length === 0
        ) {
          setSayText(draft.text);
          setAttachments(draft.attachments);
          setReferencedTaskIds(draft.referencedTasks);
        }
        lastSubmittedDraftRef.current = null;
        onNotify(err instanceof Error ? err.message : '发送失败，请重试', true);
      }
    } finally {
      setSendingSay(false);
      setLiveSending(false);
    }
  };

  const handleUndoAutoDispatch = async () => {
    if (!autoDispatchBanner || undoingDispatch) return;
    const targetId = autoDispatchBanner.taskId;
    setUndoingDispatch(true);
    try {
      const currentTask =
        snapshot.tasks.find((t) => t.id === targetId) ??
        (await api.taskDetail(targetId)).task;
      const openItems = currentTask.items.filter((it) => it.status !== 'done');
      if (openItems.length > 0) {
        const unassignedAllocations = openItems.map((it) => ({
          ord: it.ord,
          assignee: '',
        }));
        await api.assignTask(targetId, unassignedAllocations);
      }
      await onRefresh();
      const refreshed = await api.taskDetail(targetId).catch(() => null);
      setAutoDispatchBanner(null);
      onOpenAssign(
        refreshed?.task ?? {
          ...currentTask,
          items: currentTask.items.map((it) =>
            it.status !== 'done'
              ? { ...it, assignee: '', assignee_label: '未定', ticket_id: null }
              : it,
          ),
        },
      );
      onNotify(`已撤回 A-${targetId} 的自动派单，请重新指定执行人`);
    } catch (err) {
      onNotify(err instanceof Error ? err.message : '撤回改派失败，请重试', true);
    } finally {
      setUndoingDispatch(false);
    }
  };

  const handleSayToSupervisor = (e: React.FormEvent) => {
    e.preventDefault();
    void submitSayToSupervisor();
  };

  const handleSayKeyDown = (e: React.KeyboardEvent<HTMLTextAreaElement>) => {
    if (e.key === 'Enter' && !e.shiftKey) {
      if (e.nativeEvent.isComposing || e.keyCode === 229) return;
      e.preventDefault();
      void submitSayToSupervisor();
    }
  };

  const handleSayPaste = (e: React.ClipboardEvent<HTMLTextAreaElement>) => {
    const dt = e.clipboardData;
    if (!dt) return;
    const imageFiles: File[] = [];
    if (dt.files && dt.files.length > 0) {
      for (const f of Array.from(dt.files)) {
        if (f.type.startsWith('image/')) {
          imageFiles.push(f);
        }
      }
    }
    if (imageFiles.length === 0 && dt.items) {
      for (const item of Array.from(dt.items)) {
        if (item.kind === 'file' && item.type.startsWith('image/')) {
          const f = item.getAsFile();
          if (f) imageFiles.push(f);
        }
      }
    }
    if (imageFiles.length > 0) {
      const plainText = dt.getData('text/plain');
      if (!plainText) {
        e.preventDefault();
      }
      const normalized = imageFiles.map((file, idx) => {
        if (file.name && file.name !== 'image.png') return file;
        const ext = file.type.split('/')[1]?.replace(/[^a-z0-9]/gi, '') || 'png';
        const stamp = new Date().toISOString().replace(/[:.]/g, '-').slice(11, 19);
        return new File([file], `截图-${stamp}${idx > 0 ? `-${idx + 1}` : ''}.${ext}`, {
          type: file.type || 'image/png',
        });
      });
      void uploadFiles(normalized);
    }
  };

  const handleDragEnter = (e: React.DragEvent<HTMLFormElement>) => {
    if (!Array.from(e.dataTransfer.types).includes('Files')) return;
    e.preventDefault();
    dragDepthRef.current += 1;
    setIsDragOver(true);
  };

  const handleDragOver = (e: React.DragEvent<HTMLFormElement>) => {
    if (!Array.from(e.dataTransfer.types).includes('Files')) return;
    e.preventDefault();
    e.dataTransfer.dropEffect = 'copy';
    if (!isDragOver) setIsDragOver(true);
  };

  const handleDragLeave = (e: React.DragEvent<HTMLFormElement>) => {
    if (!Array.from(e.dataTransfer.types).includes('Files')) return;
    e.preventDefault();
    dragDepthRef.current = Math.max(0, dragDepthRef.current - 1);
    if (dragDepthRef.current === 0) {
      setIsDragOver(false);
    }
  };

  const handleDrop = (e: React.DragEvent<HTMLFormElement>) => {
    if (!Array.from(e.dataTransfer.types).includes('Files')) return;
    e.preventDefault();
    dragDepthRef.current = 0;
    setIsDragOver(false);
    const dropped = Array.from(e.dataTransfer.files ?? []);
    if (dropped.length > 0) {
      void uploadFiles(dropped);
    }
  };

  const handleCopyReply = async (markdown: string) => {
    try {
      await navigator.clipboard.writeText(markdown);
    } catch {
      const ta = document.createElement('textarea');
      ta.value = markdown;
      ta.style.position = 'fixed';
      ta.style.top = '-9999px';
      document.body.appendChild(ta);
      ta.select();
      document.execCommand('copy');
      document.body.removeChild(ta);
    }
    setReplyCopied(true);
    window.setTimeout(() => setReplyCopied(false), 1600);
  };

  const handlePromoteReply = async () => {
    if (!activeDirectReply || promotingReply) return;
    const replyId = activeDirectReply.id;
    setPromotingReply(true);
    try {
      const res = await api.promoteDirectReply({ auto_assign: autoAssignSplit });
      setDismissedReplyId(replyId);
      setLocalDirectReply(null);
      await onRefresh();
      if (res.task_id) {
        onNotify(`已转为清单任务 A-${res.task_id}`);
        onSelectTask(res.task_id);
      } else {
        onNotify('已转为清单任务');
      }
    } catch (err) {
      onNotify(err instanceof Error ? err.message : '转为清单任务失败', true);
    } finally {
      setPromotingReply(false);
    }
  };

  const handleDismissReply = async () => {
    if (!activeDirectReply || dismissingReply) return;
    const replyId = activeDirectReply.id;
    setDismissingReply(true);
    setDismissedReplyId(replyId);
    setLocalDirectReply(null);
    try {
      await api.dismissDirectReply();
      await onRefresh();
    } catch (err) {
      onNotify(err instanceof Error ? err.message : '收起失败', true);
    } finally {
      setDismissingReply(false);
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

  const activeCount =
    groups.needs_you.length +
    groups.unassigned.length +
    groups.doing.length +
    groups.claimable.length;
  const otherActiveCount =
    groups.unassigned.length + groups.doing.length + groups.claimable.length;

  const resetSecondaryFilters = () => {
    setSearch('');
    setOriginFilter('all');
    setProjectFilter('');
    setTimeFilter('all');
  };

  const renderTaskRow = (t: TaskDTO) => {
    const need = t.needs_you[0] ?? null;
    const needTicket = need?.ticket_id
      ? t.tickets.find((tk) => tk.id === need.ticket_id) ?? null
      : null;
    const pct = t.total_count > 0 ? Math.round((t.done_count * 100) / t.total_count) : 0;
    const isRowBusy = busyTaskId === t.id;
    const isPromptOpen = inlinePrompt?.taskId === t.id;

    return (
      <article
        key={t.id}
        className={`wb-task-row${
          t.section === 'needs_you'
            ? need?.kind === 'failed' || need?.kind === 'delivery'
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
                  <>
                    {needTicket?.session ? (
                      <button
                        type="button"
                        className="wb-btn small"
                        onClick={() => onOpenTerminal(`ticket:${needTicket.id}`)}
                      >
                        看终端
                      </button>
                    ) : null}
                    {need.ticket_id ? (
                      <button
                        type="button"
                        className="wb-btn small"
                        onClick={() => {
                          setInlinePrompt({ taskId: t.id, kind: 'feedback', ticketId: need.ticket_id });
                          setPromptText('');
                        }}
                      >
                        补充…
                      </button>
                    ) : null}
                    <button
                      type="button"
                      className="wb-btn primary small"
                      disabled={isRowBusy}
                      onClick={async () => {
                        setBusyTaskId(t.id);
                        try {
                          if (need.ticket_id) {
                            await retryTicket(need.ticket_id);
                          } else {
                            await api.retryTask(t.id);
                          }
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
                  </>
                ) : need.kind === 'delivery' || need.kind === 'stalled' ? (
                  <>
                    {needTicket?.session ? (
                      <button
                        type="button"
                        className="wb-btn small"
                        onClick={() => onOpenTerminal(`ticket:${needTicket.id}`)}
                      >
                        看终端
                      </button>
                    ) : null}
                    {need.kind === 'delivery' ? (
                      <>
                        {need.ticket_id ? (
                          <button
                            type="button"
                            className="wb-btn small"
                            onClick={() => {
                              setInlinePrompt({
                                taskId: t.id,
                                kind: 'feedback',
                                ticketId: need.ticket_id,
                              });
                              setPromptText('');
                            }}
                          >
                            补充…
                          </button>
                        ) : null}
                        <button
                          type="button"
                          className="wb-btn primary small"
                          disabled={isRowBusy}
                          onClick={async () => {
                            setBusyTaskId(t.id);
                            try {
                              if (need.ticket_id) {
                                await retryTicket(need.ticket_id);
                              } else {
                                await api.retryTask(t.id);
                              }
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
                      </>
                    ) : (
                      <>
                        <button
                          type="button"
                          className="wb-btn small"
                          disabled={isRowBusy}
                          onClick={async () => {
                            setBusyTaskId(t.id);
                            try {
                              if (need.ticket_id) {
                                await retryTicket(need.ticket_id);
                              } else {
                                await api.retryTask(t.id);
                              }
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
                        {need.ticket_id ? (
                          <button
                            type="button"
                            className="wb-btn primary small"
                            onClick={() => {
                              setInlinePrompt({
                                taskId: t.id,
                                kind: 'feedback',
                                ticketId: need.ticket_id,
                              });
                              setPromptText('');
                            }}
                          >
                            补充…
                          </button>
                        ) : null}
                      </>
                    )}
                  </>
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
      {/* 顶部主管多模态输入舱 */}
      <form
        className={`wb-say-bar${isDragOver ? ' is-dragover' : ''}`}
        onSubmit={handleSayToSupervisor}
        onDragEnter={handleDragEnter}
        onDragOver={handleDragOver}
        onDragLeave={handleDragLeave}
        onDrop={handleDrop}
      >
        <div className="wb-say-head">
          <div className="wb-say-status">
            <span
              className={`wb-dot${
                effectiveRouterBusy
                  ? ' is-busy'
                  : snapshot.router.is_live
                    ? ' is-online'
                    : ''
              }`}
            />
            <span className="wb-say-label">主管</span>
            <span className="wb-muted small wb-ellipsis">{effectiveActivityLine}</span>
          </div>

          <div className="wb-say-controls">
            {workspaceChoices.length > 0 ? (
              <select
                className="wb-route-mode-select"
                value={effectiveSayScope}
                onChange={(e) => setSayScopeOverride(e.target.value)}
                aria-label="选择目标项目"
                disabled={routerSending}
                title={effectiveSayScope ? `目标项目目录：${effectiveSayScope}` : '默认自动识别项目目录'}
              >
                <option value="">@项目 · 自动</option>
                {workspaceChoices.map((ws) => {
                  const short = ws.split('/').filter(Boolean).pop() || ws;
                  return (
                    <option key={ws} value={ws}>
                      @{short}
                    </option>
                  );
                })}
              </select>
            ) : null}

            <button
              type="button"
              role="switch"
              aria-checked={autoAssignSplit}
              className={`wb-chip-btn wb-auto-assign-pill${autoAssignSplit ? ' is-active' : ''}`}
              onClick={toggleAutoAssignSplit}
              disabled={routerSending}
              title="默认由主管智能判断（把握 ≥90% 自动敲定推进人直接执行，拿不准才留待确认）；开启此项则忽略把握度一律直接派单"
            >
              <span className={`wb-pill-check${autoAssignSplit ? ' is-on' : ''}`} aria-hidden="true">
                {autoAssignSplit ? '✓' : ''}
              </span>
              <span>拆完直接派单</span>
            </button>

            <select
              className="wb-route-mode-select"
              value={routeMode}
              onChange={(e) => setRouteMode(e.target.value as InputRouteMode)}
              aria-label="选择主管分流模式"
              disabled={routerSending}
            >
              {ROUTE_MODE_OPTIONS.map((opt) => (
                <option key={opt.value} value={opt.value}>
                  {opt.label}
                </option>
              ))}
            </select>

            <select
              className="wb-speed-profile-select"
              value={speedProfile}
              onChange={(e) => handleSpeedProfileChange(e.target.value as InputSpeedProfile)}
              aria-label="选择输入分流与速答速度档位"
              disabled={routerSending}
              title="选择输入舱分流与速答引擎档位：默认「预热极速」"
            >
              {SPEED_PROFILE_OPTIONS.map((opt) => (
                <option key={opt.value} value={opt.value}>
                  {opt.label}
                </option>
              ))}
            </select>
          </div>
        </div>

        <div className="wb-say-composer">
          <MessageSquare size={15} className="wb-muted wb-say-icon" />
          <textarea
            ref={sayTextareaRef}
            rows={1}
            className="wb-say-textarea"
            value={sayText}
            onChange={(e) => setSayText(e.target.value)}
            onKeyDown={handleSayKeyDown}
            onPaste={handleSayPaste}
            placeholder="问个简单问题秒回，或交代复杂需求自动拆成任务（Enter 发送，Shift+Enter 换行，支持直接粘贴截图或拖入文件）…"
          />
        </div>

        {attachments.length > 0 || uploadingCount > 0 || referencedTaskIds.length > 0 ? (
          <div className="wb-say-attachments" aria-label="已添加的附件与关联任务">
            {referencedTaskIds.map((tid) => {
              const refTask = snapshot.tasks.find((x) => x.id === tid);
              const label = refTask ? `${refTask.label} ${refTask.title}` : `A-${tid}`;
              return (
                <span key={`ref-task-${tid}`} className="wb-att-pill" title={label}>
                  <span className="mono small">#{refTask?.label ?? `A-${tid}`}</span>
                  {refTask?.title ? <span className="wb-att-name">{refTask.title}</span> : null}
                  <button
                    type="button"
                    className="wb-att-remove"
                    onClick={() =>
                      setReferencedTaskIds((prev) => prev.filter((id) => id !== tid))
                    }
                    aria-label={`移除关联任务 A-${tid}`}
                    disabled={routerSending}
                  >
                    <X size={11} />
                  </button>
                </span>
              );
            })}
            {attachments.map((att) => {
              const sizeLabel = formatByteSize(att.byte_count);
              return (
                <span key={att.id} className="wb-att-pill" title={att.name}>
                  {att.kind === 'image' ? <ImageIcon size={12} /> : <FileText size={12} />}
                  <span className="wb-att-name">{att.name}</span>
                  {sizeLabel ? <span className="wb-att-size mono">{sizeLabel}</span> : null}
                  <button
                    type="button"
                    className="wb-att-remove"
                    onClick={() => removeAttachment(att.id)}
                    aria-label={`移除附件 ${att.name}`}
                    disabled={routerSending}
                  >
                    <X size={11} />
                  </button>
                </span>
              );
            })}
            {uploadingCount > 0 ? (
              <span className="wb-chip muted">正在上传 {uploadingCount} 个附件…</span>
            ) : null}
          </div>
        ) : null}

        <div className="wb-say-foot">
          <div className="wb-say-foot-left">
            <input
              ref={fileInputRef}
              type="file"
              multiple
              className="wb-sr-only-file"
              onChange={(e) => {
                const picked = Array.from(e.target.files ?? []);
                e.target.value = '';
                if (picked.length > 0) {
                  void uploadFiles(picked);
                }
              }}
            />
            <button
              type="button"
              className="wb-btn quiet small"
              disabled={routerSending}
              onClick={() => fileInputRef.current?.click()}
              title="选择图片或工程文件作为上下文附件"
            >
              📎 附件
            </button>
            {snapshot.tasks.length > 0 ? (
              <select
                className="wb-route-mode-select"
                value=""
                disabled={routerSending}
                aria-label="关联现有任务"
                onChange={(e) => {
                  const picked = Number(e.target.value);
                  if (Number.isInteger(picked) && picked > 0) {
                    setReferencedTaskIds((prev) =>
                      prev.includes(picked) ? prev : [...prev, picked],
                    );
                  }
                }}
              >
                <option value="">#关联任务…</option>
                {snapshot.tasks.slice(0, 30).map((t) => (
                  <option key={t.id} value={t.id}>
                    {t.label} · {t.title.slice(0, 28)}
                  </option>
                ))}
              </select>
            ) : null}
            <span className="wb-say-hint wb-muted small">
              Enter 发送 · Shift+Enter 换行 · 支持粘贴截图与拖拽文件
            </span>
          </div>

          <div className="wb-say-foot-right">
            <button
              type="button"
              className="wb-btn quiet small"
              onClick={() => onOpenTerminal('router')}
              title="在侧边抽屉打开主管终端"
            >
              <Terminal size={13} /> 后台终端
            </button>
            {routerSending || activeDirectReply?.is_streaming ? (
              <button
                type="button"
                className="wb-btn stop-btn small"
                disabled={cancellingSay}
                onClick={() => void handleCancelSay()}
                title="立即停止当前生成"
              >
                <Square size={11} fill="currentColor" /> 停止
              </button>
            ) : (
              <button
                type="submit"
                className="wb-btn primary small"
                disabled={uploadingCount > 0 || !hasSayContent}
              >
                <Send size={13} /> 发送
              </button>
            )}
          </div>
        </div>
      </form>

      {/* 自动拆单派发即时回显横幅：一键查看任务或撤回改派 */}
      {autoDispatchBanner ? (
        <div className="wb-banner" role="status">
          <span>
            <strong>已自动派单 A-{autoDispatchBanner.taskId}</strong>
            {(() => {
              const matched = snapshot.tasks.find((t) => t.id === autoDispatchBanner.taskId);
              if (matched?.title) return ` · ${matched.title}`;
              if (autoDispatchBanner.message) return ` · ${autoDispatchBanner.message}`;
              return '';
            })()}
          </span>
          <div className="wb-chip-row">
            <button
              type="button"
              className="wb-btn small"
              onClick={() => {
                const id = autoDispatchBanner.taskId;
                setAutoDispatchBanner(null);
                onSelectTask(id);
              }}
            >
              查看任务
            </button>
            <button
              type="button"
              className="wb-btn primary small"
              disabled={undoingDispatch}
              onClick={() => void handleUndoAutoDispatch()}
            >
              {undoingDispatch ? '撤回中…' : '撤回改派'}
            </button>
            <button
              type="button"
              className="wb-btn quiet small"
              onClick={() => setAutoDispatchBanner(null)}
              aria-label="关闭提示"
            >
              <X size={13} />
            </button>
          </div>
        </div>
      ) : null}

      {/* 原位渲染：主管速答卡（支持实时流式与暖纸风） */}
      {activeDirectReply ? (
        <section className="wb-direct-reply-card" aria-label="主管速答">
          <header className="wb-direct-reply-head">
            <div className="wb-direct-reply-title-group">
              {activeDirectReply.is_streaming ? (
                <span className="wb-direct-reply-badge is-streaming">
                  <span className="wb-stream-dot" aria-hidden="true" /> 主管正在回答…
                </span>
              ) : (
                <span className="wb-direct-reply-badge">
                  <Sparkles size={12} /> 主管速答
                </span>
              )}
              {activeDirectReply.question ? (
                <span className="wb-direct-reply-q wb-ellipsis" title={activeDirectReply.question}>
                  {stripMarkdown(activeDirectReply.question)}
                </span>
              ) : null}
              {!activeDirectReply.is_streaming && activeDirectReply.created_at ? (
                <span className="wb-muted small">
                  {formatRelativeTime(activeDirectReply.created_at)}
                </span>
              ) : null}
            </div>

            <div className="wb-direct-reply-actions">
              {activeDirectReply.is_streaming ? (
                <button
                  type="button"
                  className="wb-btn stop-btn small"
                  disabled={cancellingSay}
                  onClick={() => void handleCancelSay()}
                  title="立即停止主管流式回答"
                >
                  <Square size={11} fill="currentColor" />
                  <span>停止</span>
                </button>
              ) : (
                <>
                  <button
                    type="button"
                    className={`wb-btn small${replyCopied ? ' is-copied' : ''}`}
                    onClick={() => void handleCopyReply(activeDirectReply.answer_markdown)}
                  >
                    {replyCopied ? <Check size={12} /> : <Copy size={12} />}
                    <span>{replyCopied ? '已复制' : '复制'}</span>
                  </button>
                  <button
                    type="button"
                    className="wb-btn primary small"
                    disabled={promotingReply}
                    onClick={() => void handlePromoteReply()}
                  >
                    <ListPlus size={13} />
                    <span>{promotingReply ? '创建中…' : '转为清单任务'}</span>
                  </button>
                  <button
                    type="button"
                    className="wb-btn quiet small"
                    disabled={dismissingReply}
                    onClick={() => void handleDismissReply()}
                  >
                    <X size={13} />
                    <span>收起</span>
                  </button>
                </>
              )}
            </div>
          </header>

          <div className="wb-direct-reply-body">
            {activeDirectReply.is_streaming &&
            activeDirectReply.answer_markdown.trim().length === 0 ? (
              <div className="wb-direct-reply-placeholder">正在思考并流式组织回答…</div>
            ) : (
              <MarkdownContent text={activeDirectReply.answer_markdown} />
            )}
          </div>

          {!activeDirectReply.is_streaming &&
          activeDirectReply.suggested_items &&
          activeDirectReply.suggested_items.length > 0 ? (
            <footer className="wb-direct-reply-foot">
              <span className="wb-muted small">建议清单项：</span>
              <div className="wb-chip-row">
                {activeDirectReply.suggested_items.map((item, idx) => (
                  <span key={`${activeDirectReply.id}-si-${idx}`} className="wb-chip">
                    {idx + 1}. {item}
                  </span>
                ))}
              </div>
            </footer>
          ) : null}
        </section>
      ) : null}

      {/* 筛选与快捷聚焦栏 */}
      <div className="wb-filter-bar">
        <div className="wb-segmented small wb-focus-tabs" role="tablist" aria-label="我的工作聚焦筛选">
          <button
            type="button"
            role="tab"
            aria-selected={focusFilter === 'needs_you'}
            className={`${focusFilter === 'needs_you' ? 'is-active' : ''}${
              groups.needs_you.length > 0 ? ' has-needs' : ''
            }`}
            onClick={() => setFocusFilter('needs_you')}
          >
            <span>需要你 ({groups.needs_you.length})</span>
          </button>
          <button
            type="button"
            role="tab"
            aria-selected={focusFilter === 'active'}
            className={focusFilter === 'active' ? 'is-active' : ''}
            onClick={() => setFocusFilter('active')}
          >
            <span>全部进行中</span>
          </button>
          <button
            type="button"
            role="tab"
            aria-selected={focusFilter === 'done'}
            className={focusFilter === 'done' ? 'is-active' : ''}
            onClick={() => setFocusFilter('done')}
          >
            <span>已完成</span>
          </button>
        </div>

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

      {/* 按聚焦模式呈现工作分区 */}
      {focusFilter === 'needs_you' ? (
        groups.needs_you.length === 0 ? (
          <section className="wb-card wb-empty-card wb-inbox-zero">
            <div className="wb-inbox-zero-badge">
              <CheckCircle2 size={22} />
            </div>
            <strong className="wb-inbox-zero-title">收件箱已清空，暂时没有需要你拍板的事项</strong>
            <p className="wb-muted small wb-inbox-zero-desc">
              {hasFilters
                ? '当前筛选条件下没有待你处理的事项。'
                : otherActiveCount > 0
                  ? `其余 ${otherActiveCount} 项任务正在稳步推进，有进展或需要你决策时会第一时间出现在这里。`
                  : '所有待决事项均已处理完毕，你可以休息片刻，或随时对上方主管交代新任务。'}
            </p>
            <div className="wb-row-center">
              {hasFilters ? (
                <button type="button" className="wb-btn small" onClick={resetSecondaryFilters}>
                  重置筛选
                </button>
              ) : null}
              {otherActiveCount > 0 ? (
                <button
                  type="button"
                  className="wb-btn small"
                  onClick={() => setFocusFilter('active')}
                >
                  查看全部进行中 ({otherActiveCount})
                </button>
              ) : !hasFilters ? (
                <button type="button" className="wb-btn primary small" onClick={onOpenNewTask}>
                  + 新建任务
                </button>
              ) : null}
            </div>
          </section>
        ) : (
          <section className="wb-section">
            <h2 className="wb-section-head">
              需要你 <span className="wb-count is-attention">{groups.needs_you.length}</span>
            </h2>
            {groups.needs_you.map(renderTaskRow)}
          </section>
        )
      ) : focusFilter === 'done' ? (
        groups.done.length === 0 ? (
          <section className="wb-card wb-empty-card">
            <p>{hasFilters ? '这个筛选下没有已完成的任务。' : '还没有已完成的任务。'}</p>
            <div className="wb-row-center">
              {hasFilters ? (
                <button type="button" className="wb-btn small" onClick={resetSecondaryFilters}>
                  重置筛选
                </button>
              ) : null}
              <button
                type="button"
                className="wb-btn small"
                onClick={() => setFocusFilter('active')}
              >
                返回全部进行中
              </button>
            </div>
          </section>
        ) : (
          <section className="wb-section">
            <h2 className="wb-section-head">
              已完成 <span className="wb-count">{groups.done.length}</span>
            </h2>
            {groups.done.map(renderTaskRow)}
          </section>
        )
      ) : filtered.length === 0 ? (
        <section className="wb-card wb-empty-card">
          <p>{hasFilters ? '这个筛选下没有任务。' : '清单是空的，对上方主管说一句或新建一个任务吧。'}</p>
          <div className="wb-row-center">
            {hasFilters ? (
              <button type="button" className="wb-btn small" onClick={resetSecondaryFilters}>
                重置筛选
              </button>
            ) : (
              <button type="button" className="wb-btn primary small" onClick={onOpenNewTask}>
                + 新建任务
              </button>
            )}
          </div>
        </section>
      ) : activeCount === 0 ? (
        <section className="wb-card wb-empty-card">
          <p>当前没有进行中的任务，共 {groups.done.length} 项已完成。</p>
          <div className="wb-row-center">
            <button
              type="button"
              className="wb-btn small"
              onClick={() => setFocusFilter('done')}
            >
              查看已完成 ({groups.done.length})
            </button>
            <button type="button" className="wb-btn primary small" onClick={onOpenNewTask}>
              + 新建任务
            </button>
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
