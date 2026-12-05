import React, { useCallback, useEffect, useRef, useState } from 'react';
import {
  BookOpen,
  ClipboardList,
  LogOut,
  Monitor,
  Moon,
  Sun,
  Terminal,
  X,
} from 'lucide-react';
import { api, fetchSnapshot, setCsrfToken, setUnauthorizedHandler } from './api';
import { AuthGate } from './AuthGate';
import { KnowledgeView } from './KnowledgeView';
import { AssignModal, NewTaskModal } from './Modals';
import { TaskDetail } from './TaskDetail';
import { TasksView } from './TasksView';
import { TerminalView } from './TerminalView';
import type { SnapshotDTO, TaskDTO } from './types';

type TabKind = 'tasks' | 'knowledge';
type ThemeMode = 'light' | 'dark' | 'auto';

const THEME_KEY = 'tfa-wb-theme';

function applyThemeMode(mode: ThemeMode, animate: boolean) {
  const mql = window.matchMedia ? window.matchMedia('(prefers-color-scheme: dark)') : null;
  const effective = mode === 'auto' ? (mql?.matches ? 'dark' : 'light') : mode;
  if (animate) {
    document.documentElement.classList.add('wb-theme-switching');
    window.setTimeout(() => document.documentElement.classList.remove('wb-theme-switching'), 180);
  }
  document.documentElement.setAttribute('data-theme', effective);
}

export function App() {
  const [authChecked, setAuthChecked] = useState(false);
  const [authenticated, setAuthenticated] = useState(false);
  const [hasGate, setHasGate] = useState(true);
  const [machineName, setMachineName] = useState('本机 Mac');

  const [snapshot, setSnapshot] = useState<SnapshotDTO | null>(null);
  const [tab, setTab] = useState<TabKind>('tasks');
  const [selectedTaskId, setSelectedTaskId] = useState<number | null>(null);
  const [terminalTarget, setTerminalTarget] = useState<string>('router');
  const [terminalDrawerOpen, setTerminalDrawerOpen] = useState(false);
  const [hasOpenedTerminal, setHasOpenedTerminal] = useState(false);
  const [focusedKbId, setFocusedKbId] = useState<number | null>(null);

  const [newTaskOpen, setNewTaskOpen] = useState(false);
  const [derivePreset, setDerivePreset] = useState<{
    scope?: string;
    kbId?: number | null;
    fromTitle?: string;
  }>({});
  const [assignTask, setAssignTask] = useState<TaskDTO | null>(null);

  const [toast, setToast] = useState<{ text: string; isError?: boolean } | null>(null);
  const toastTimerRef = useRef<number | null>(null);
  const sigRef = useRef<string>('');

  const [theme, setTheme] = useState<ThemeMode>(() => {
    try {
      const saved = localStorage.getItem(THEME_KEY);
      if (saved === 'light' || saved === 'dark' || saved === 'auto') return saved;
    } catch {
      // 忽略
    }
    return 'auto';
  });

  useEffect(() => {
    applyThemeMode(theme, false);
    if (theme !== 'auto' || !window.matchMedia) return;
    const mql = window.matchMedia('(prefers-color-scheme: dark)');
    const onChange = () => applyThemeMode('auto', false);
    mql.addEventListener?.('change', onChange);
    return () => mql.removeEventListener?.('change', onChange);
  }, [theme]);

  const notify = useCallback((text: string, isError = false) => {
    setToast({ text, isError });
    if (toastTimerRef.current !== null) window.clearTimeout(toastTimerRef.current);
    toastTimerRef.current = window.setTimeout(() => setToast(null), 3200);
  }, []);

  const checkAuth = useCallback(async () => {
    try {
      const st = await api.authStatus();
      setAuthenticated(Boolean(st.authenticated));
      setHasGate(Boolean(st.has_gate));
      if (st.csrf_token) setCsrfToken(st.csrf_token);
      if (st.machine_name) setMachineName(st.machine_name);
    } catch {
      setAuthenticated(false);
    } finally {
      setAuthChecked(true);
    }
  }, []);

  useEffect(() => {
    setUnauthorizedHandler(() => {
      setAuthenticated(false);
      setSnapshot(null);
      void checkAuth();
    });
    void checkAuth();
    return () => setUnauthorizedHandler(null);
  }, [checkAuth]);

  const loadSnapshot = useCallback(async (force = false) => {
    try {
      const knownSig = !force && sigRef.current ? sigRef.current : undefined;
      const data = await fetchSnapshot(knownSig);
      if ('unchanged' in data && data.unchanged === true) return;
      if (!force && data.signature && data.signature === sigRef.current) return;
      sigRef.current = data.signature;
      setSnapshot(data);
      if (data.machine_name) setMachineName(data.machine_name);
    } catch {
      // 401 已由全局处理器切回锁屏
    }
  }, []);

  useEffect(() => {
    if (!authenticated) return;
    sigRef.current = '';
    void loadSnapshot(true);
    const timer = window.setInterval(() => {
      if (!document.hidden) void loadSnapshot(false);
    }, 3000);
    return () => window.clearInterval(timer);
  }, [authenticated, loadSnapshot]);

  const openTerminalDrawer = useCallback((tgt = 'router') => {
    setTerminalTarget(tgt);
    setHasOpenedTerminal(true);
    setTerminalDrawerOpen(true);
  }, []);

  const toggleTerminalDrawer = useCallback(() => {
    setTerminalDrawerOpen((prev) => {
      if (!prev) setHasOpenedTerminal(true);
      return !prev;
    });
  }, []);

  useEffect(() => {
    if (!terminalDrawerOpen) return;
    const onKeyDown = (e: KeyboardEvent) => {
      if (e.key === 'Escape') {
        e.preventDefault();
        e.stopPropagation();
        setTerminalDrawerOpen(false);
      }
    };
    window.addEventListener('keydown', onKeyDown, true);
    return () => window.removeEventListener('keydown', onKeyDown, true);
  }, [terminalDrawerOpen]);

  const handleLogout = async () => {
    try {
      await api.authLogout();
    } catch {
      // 忽略
    }
    setTerminalDrawerOpen(false);
    setHasOpenedTerminal(false);
    setAuthenticated(false);
    setSnapshot(null);
    void checkAuth();
  };

  const handleSwitchTheme = (next: ThemeMode) => {
    setTheme(next);
    try {
      localStorage.setItem(THEME_KEY, next);
    } catch {
      // 忽略
    }
    applyThemeMode(next, true);
  };

  if (!authChecked) {
    return (
      <div className="wb-loading-screen">
        <span>正在连接 {machineName}…</span>
      </div>
    );
  }

  if (!authenticated) {
    return (
      <AuthGate
        hasGate={hasGate}
        machineName={machineName}
        onAuthenticated={() => {
          setAuthenticated(true);
          void checkAuth();
        }}
      />
    );
  }

  const needsCount = snapshot
    ? snapshot.tasks.filter((t) => t.section === 'needs_you').length
    : 0;

  return (
    <div className="wb-shell">
      <header className="wb-topbar">
        <div className="wb-topbar-inner">
          <button
            type="button"
            className="wb-brand wb-brand-btn"
            onClick={() => {
              setTab('tasks');
              setSelectedTaskId(null);
            }}
            title="回到我的工作"
          >
            <span className="wb-brand-mark">T</span>
            <div className="wb-brand-text">
              <strong>远程工作台</strong>
              <span className="wb-muted small">{machineName}</span>
            </div>
          </button>

          <nav className="wb-segmented" role="tablist" aria-label="主工作区导航">
            <button
              type="button"
              role="tab"
              aria-selected={tab === 'tasks'}
              className={tab === 'tasks' ? 'is-active' : ''}
              onClick={() => {
                setTab('tasks');
                setSelectedTaskId(null);
              }}
            >
              <ClipboardList size={14} />
              <span>我的工作</span>
              {needsCount > 0 ? <span className="wb-nav-dot">{needsCount}</span> : null}
            </button>
            <button
              type="button"
              role="tab"
              aria-selected={tab === 'knowledge'}
              className={tab === 'knowledge' ? 'is-active' : ''}
              onClick={() => setTab('knowledge')}
            >
              <BookOpen size={14} />
              <span>知识库</span>
            </button>
          </nav>

          <div className="wb-top-right">
            <button
              type="button"
              className={`wb-btn quiet small wb-top-term-btn${terminalDrawerOpen ? ' is-open' : ''}`}
              onClick={toggleTerminalDrawer}
              aria-expanded={terminalDrawerOpen}
              title="展开或收起后台终端抽屉"
            >
              <Terminal size={14} />
              <span className="wb-top-term-label">后台终端</span>
              {snapshot?.router.is_busy ? <span className="wb-busy-dot" title="运行中" /> : null}
            </button>
            <div className="wb-theme-toggle" role="group" aria-label="主题切换">
              <button
                type="button"
                className={theme === 'light' ? 'is-active' : ''}
                onClick={() => handleSwitchTheme('light')}
                title="浅色纸面"
              >
                <Sun size={13} />
              </button>
              <button
                type="button"
                className={theme === 'dark' ? 'is-active' : ''}
                onClick={() => handleSwitchTheme('dark')}
                title="深色静谧"
              >
                <Moon size={13} />
              </button>
              <button
                type="button"
                className={theme === 'auto' ? 'is-active' : ''}
                onClick={() => handleSwitchTheme('auto')}
                title="跟随系统"
              >
                <Monitor size={13} />
              </button>
            </div>
            <button
              type="button"
              className="wb-btn quiet small"
              onClick={() => void handleLogout()}
              title="锁定并退出远程会话"
            >
              <LogOut size={14} />
            </button>
          </div>
        </div>
      </header>

      <main className={`wb-main${tab === 'tasks' && selectedTaskId !== null ? ' is-wide' : ''}`}>
        {!snapshot ? (
          <section className="wb-card">
            <div className="wb-muted">正在同步工作清单…</div>
          </section>
        ) : tab === 'tasks' ? (
          selectedTaskId !== null ? (
            <TaskDetail
              taskId={selectedTaskId}
              fallbackTask={snapshot.tasks.find((t) => t.id === selectedTaskId) ?? null}
              allKnowledge={snapshot.knowledge}
              onBack={() => setSelectedTaskId(null)}
              onRefreshSnapshot={() => loadSnapshot(true)}
              onOpenAssign={(t) => setAssignTask(t)}
              onOpenTerminal={(tgt) => openTerminalDrawer(tgt)}
              onOpenTask={(id) => setSelectedTaskId(id)}
              onOpenKnowledge={(kbId) => {
                setFocusedKbId(kbId);
                setTab('knowledge');
              }}
              onDeriveFromKnowledge={(kbId, fromTitle, scope) => {
                setDerivePreset({ kbId, fromTitle, scope });
                setNewTaskOpen(true);
              }}
              onNotify={notify}
            />
          ) : (
            <TasksView
              snapshot={snapshot}
              onRefresh={() => loadSnapshot(true)}
              onSelectTask={(id) => setSelectedTaskId(id)}
              onOpenNewTask={() => {
                setDerivePreset({});
                setNewTaskOpen(true);
              }}
              onOpenAssign={(t) => setAssignTask(t)}
              onOpenTerminal={(tgt) => openTerminalDrawer(tgt)}
              onNotify={notify}
            />
          )
        ) : (
          <KnowledgeView
            snapshot={snapshot}
            focusedKbId={focusedKbId}
            onClearFocus={() => setFocusedKbId(null)}
            onRefresh={() => loadSnapshot(true)}
            onOpenTask={(id) => {
              setSelectedTaskId(id);
              setTab('tasks');
            }}
            onDeriveFromKnowledge={(kbId, fromTitle, scope) => {
              setDerivePreset({ kbId, fromTitle, scope });
              setNewTaskOpen(true);
            }}
            onNotify={notify}
          />
        )}
      </main>

      {/* 原位右侧/底部滑出终端窥视抽屉（不销毁或跳离当前工作页） */}
      <div
        className={`wb-term-drawer-backdrop${terminalDrawerOpen ? ' is-open' : ''}`}
        aria-hidden="true"
        onClick={() => setTerminalDrawerOpen(false)}
      />
      <aside
        className={`wb-term-drawer${terminalDrawerOpen ? ' is-open' : ''}`}
        role="dialog"
        aria-modal="true"
        aria-hidden={!terminalDrawerOpen}
        aria-label="后台终端"
      >
        <div className="wb-term-drawer-head">
          <div className="wb-term-drawer-title">
            <Terminal size={15} />
            <strong>后台终端</strong>
            <span className="wb-muted small wb-term-drawer-sub">原位查看与辅助排障，关闭不影响当前工作</span>
          </div>
          <div className="wb-term-drawer-actions">
            <kbd className="wb-kbd">Esc</kbd>
            <button
              type="button"
              className="wb-btn quiet small"
              onClick={() => setTerminalDrawerOpen(false)}
              title="收起终端抽屉 (Esc)"
            >
              <X size={15} />
              <span>收起</span>
            </button>
          </div>
        </div>
        <div className="wb-term-drawer-body">
          {hasOpenedTerminal ? (
            <TerminalView
              initialTarget={terminalTarget}
              active={terminalDrawerOpen}
              onTargetChange={(tgt) => setTerminalTarget(tgt)}
              onNotify={notify}
            />
          ) : null}
        </div>
      </aside>

      {snapshot ? (
        <>
          <NewTaskModal
            open={newTaskOpen}
            workspaces={snapshot.workspaces}
            workflows={snapshot.workflows}
            knowledge={snapshot.knowledge}
            defaultDir={snapshot.router.default_dir}
            initialScope={derivePreset.scope}
            initialRelatedKbId={derivePreset.kbId}
            initialFromTitle={derivePreset.fromTitle}
            onClose={() => setNewTaskOpen(false)}
            onCreated={(id) => {
              notify(`已创建任务 A-${id}`);
              void loadSnapshot(true);
              setSelectedTaskId(id);
              setTab('tasks');
            }}
          />
          <AssignModal
            task={assignTask}
            roles={snapshot.roles}
            workspaces={snapshot.workspaces}
            onClose={() => setAssignTask(null)}
            onAssigned={async () => {
              notify('已完成任务分配');
              await loadSnapshot(true);
            }}
          />
        </>
      ) : null}

      {toast ? (
        <div className={`wb-toast${toast.isError ? ' is-error' : ''}`} role="status">
          {toast.text}
        </div>
      ) : null}
    </div>
  );
}
