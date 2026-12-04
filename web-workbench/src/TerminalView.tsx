import React, { useCallback, useEffect, useMemo, useRef, useState } from 'react';
import { FitAddon } from '@xterm/addon-fit';
import { Terminal as XTerm } from '@xterm/xterm';
import {
  ArrowDown,
  MessageSquare,
  RefreshCw,
  RotateCcw,
  Send,
  Terminal,
} from 'lucide-react';
import { parseAnsiLines } from './ansi';
import { api } from './api';
import type { TerminalScreenResponse, TerminalSessionDTO } from './types';

interface TerminalViewProps {
  initialTarget: string;
  active?: boolean;
  onTargetChange: (target: string) => void;
  onNotify: (msg: string, isError?: boolean) => void;
}

const TOUCH_KEYS: Array<{ label: string; key: string }> = [
  { label: 'Esc', key: 'Escape' },
  { label: 'Tab', key: 'Tab' },
  { label: 'Ctrl+C', key: 'C-c' },
  { label: 'Ctrl+D', key: 'C-d' },
  { label: 'Ctrl+L', key: 'C-l' },
  { label: '↑', key: 'Up' },
  { label: '↓', key: 'Down' },
  { label: '←', key: 'Left' },
  { label: '→', key: 'Right' },
  { label: 'Enter', key: 'Enter' },
];

export function TerminalView({
  initialTarget,
  active = true,
  onTargetChange,
  onNotify,
}: TerminalViewProps) {
  const [sessions, setSessions] = useState<TerminalSessionDTO[]>([]);
  const [target, setTarget] = useState<string>(initialTarget || 'router');
  const [mode, setMode] = useState<'chat' | 'xterm'>('chat');
  const [screen, setScreen] = useState<TerminalScreenResponse | null>(null);
  const [inputText, setInputText] = useState('');
  const [sending, setSending] = useState(false);
  const [restarting, setRestarting] = useState(false);
  const [autoFollow, setAutoFollow] = useState(true);

  const chatScrollRef = useRef<HTMLDivElement | null>(null);
  const xtermHostRef = useRef<HTMLDivElement | null>(null);
  const xtermRef = useRef<XTerm | null>(null);
  const fitRef = useRef<FitAddon | null>(null);
  const lastAnsiRef = useRef<string>('');
  const rawBufferRef = useRef<string>('');
  const rawTimerRef = useRef<number | null>(null);

  useEffect(() => {
    if (initialTarget && initialTarget !== target) {
      setTarget(initialTarget);
    }
  }, [initialTarget]);

  const loadSessions = useCallback(async () => {
    try {
      const res = await api.listTerminals();
      setSessions(res.sessions || []);
    } catch {
      // 忽略静默轮询失败
    }
  }, []);

  const loadScreen = useCallback(async (t: string) => {
    try {
      const res = await api.terminalScreen(t);
      setScreen(res);
    } catch {
      // 忽略
    }
  }, []);

  useEffect(() => {
    if (!active) return;
    void loadSessions();
    const timer = window.setInterval(() => {
      if (!document.hidden) void loadSessions();
    }, 6000);
    return () => window.clearInterval(timer);
  }, [active, loadSessions]);

  useEffect(() => {
    if (!active) return;
    lastAnsiRef.current = '';
    setScreen(null);
    void loadScreen(target);
    const interval = mode === 'xterm' ? 1200 : 1600;
    const timer = window.setInterval(() => {
      if (!document.hidden) void loadScreen(target);
    }, interval);
    return () => window.clearInterval(timer);
  }, [active, target, mode, loadScreen]);

  useEffect(() => {
    if (!active || mode !== 'xterm') return;
    const t = window.setTimeout(() => {
      try {
        fitRef.current?.fit();
      } catch {
        // 忽略隐藏容器尺寸异常
      }
    }, 250);
    return () => window.clearTimeout(t);
  }, [active, mode]);

  // 对话看屏自动滚动到底部
  useEffect(() => {
    if (mode !== 'chat' || !autoFollow) return;
    const el = chatScrollRef.current;
    if (el) el.scrollTop = el.scrollHeight;
  }, [screen?.ansi, mode, autoFollow]);

  // 真实终端 xterm.js 生命周期
  useEffect(() => {
    if (mode !== 'xterm') return;
    const host = xtermHostRef.current;
    if (!host) return;

    const term = new XTerm({
      cursorBlink: true,
      fontFamily: '"SF Mono", Menlo, ui-monospace, monospace',
      fontSize: 13,
      lineHeight: 1.35,
      convertEol: true,
      theme: {
        background: '#1d2026',
        foreground: '#dbdee5',
        cursor: '#ccdbe8',
        selectionBackground: 'rgba(204, 219, 232, 0.25)',
      },
    });
    const fitAddon = new FitAddon();
    term.loadAddon(fitAddon);
    term.open(host);
    fitAddon.fit();

    xtermRef.current = term;
    fitRef.current = fitAddon;
    lastAnsiRef.current = '';

    const flushRaw = () => {
      const chunk = rawBufferRef.current;
      rawBufferRef.current = '';
      rawTimerRef.current = null;
      if (!chunk) return;
      void api
        .terminalInput({ target, raw: chunk })
        .then(() => window.setTimeout(() => void loadScreen(target), 220))
        .catch(() => {});
    };

    const disp = term.onData((data) => {
      rawBufferRef.current += data;
      if (rawTimerRef.current !== null) window.clearTimeout(rawTimerRef.current);
      rawTimerRef.current = window.setTimeout(flushRaw, 18);
    });

    const onResize = () => {
      try {
        fitAddon.fit();
      } catch {
        // 忽略隐藏容器尺寸异常
      }
    };
    window.addEventListener('resize', onResize);

    return () => {
      if (rawTimerRef.current !== null) window.clearTimeout(rawTimerRef.current);
      rawBufferRef.current = '';
      window.removeEventListener('resize', onResize);
      disp.dispose();
      term.dispose();
      xtermRef.current = null;
      fitRef.current = null;
    };
  }, [mode, target, loadScreen]);

  // 同步远端屏幕至 xterm.js
  useEffect(() => {
    if (mode !== 'xterm' || !xtermRef.current) return;
    const content = screen?.ansi ?? screen?.plain ?? '';
    if (content === lastAnsiRef.current) return;
    lastAnsiRef.current = content;
    const term = xtermRef.current;
    term.reset();
    if (content) {
      term.write(content.replace(/\r?\n/g, '\r\n'));
    }
  }, [mode, screen?.ansi, screen?.plain]);

  const parsedLines = useMemo(
    () => parseAnsiLines(screen?.ansi || screen?.plain || ''),
    [screen?.ansi, screen?.plain],
  );

  const handleSelectTarget = (nextTarget: string) => {
    setTarget(nextTarget);
    onTargetChange(nextTarget);
  };

  const handleChatSend = async (e: React.FormEvent) => {
    e.preventDefault();
    const text = inputText.trim();
    if (!text || sending) return;
    setSending(true);
    try {
      if (target === 'router') {
        await api.sendToSupervisor(text);
      } else {
        await api.terminalInput({ target, literal: text });
        await api.terminalInput({ target, key: 'Enter' });
      }
      setInputText('');
      setAutoFollow(true);
      window.setTimeout(() => void loadScreen(target), 260);
    } catch (err) {
      onNotify(err instanceof Error ? err.message : '发送失败', true);
    } finally {
      setSending(false);
    }
  };

  const handleTouchKey = async (keyName: string) => {
    try {
      await api.terminalInput({ target, key: keyName });
      window.setTimeout(() => void loadScreen(target), 220);
      xtermRef.current?.focus();
    } catch (err) {
      onNotify(err instanceof Error ? err.message : '按键发送失败', true);
    }
  };

  const handleRestartSupervisor = async () => {
    if (!window.confirm('确认重启主管终端？正在运行的工单不会中断。')) return;
    setRestarting(true);
    try {
      await api.restartSupervisor();
      onNotify('已触发重启主管');
      window.setTimeout(() => {
        void loadSessions();
        void loadScreen(target);
      }, 600);
    } catch (err) {
      onNotify(err instanceof Error ? err.message : '重启失败', true);
    } finally {
      setRestarting(false);
    }
  };

  const displaySessions = useMemo<TerminalSessionDTO[]>(() => {
    const base: TerminalSessionDTO[] =
      sessions.length > 0
        ? sessions
        : [
            {
              id: 'router',
              name: '主管',
              kind: 'router',
              label: '主管',
              subtitle: '',
              is_live: Boolean(screen?.is_live),
              is_busy: Boolean(screen?.is_busy),
            },
          ];
    if (target && !base.some((s) => s.id === target)) {
      const fallbackLabel = target.startsWith('ticket:')
        ? `工单 #${target.slice(7)}`
        : target === 'router'
          ? '主管'
          : target;
      return [
        ...base,
        {
          id: target,
          name: fallbackLabel,
          kind: target.startsWith('ticket:') ? 'ticket' : 'router',
          label: fallbackLabel,
          subtitle: '',
          is_live: Boolean(screen?.is_live),
          is_busy: Boolean(screen?.is_busy),
        },
      ];
    }
    return base;
  }, [sessions, target, screen?.is_live, screen?.is_busy]);

  const currentSession = displaySessions.find((s) => s.id === target);

  return (
    <div className="wb-term-layout">
      {/* 顶部会话切换器与模式控制 */}
      <div className="wb-term-header">
        <div className="wb-term-sessions" role="tablist" aria-label="终端会话">
          {displaySessions.map((s) => (
            <button
              key={s.id}
              type="button"
              role="tab"
              aria-selected={s.id === target}
              className={`wb-session-pill${s.id === target ? ' is-active' : ''}`}
              onClick={() => handleSelectTarget(s.id)}
            >
              <span className={`wb-dot${s.is_live ? ' is-online' : ''}`} />
              <span>{s.label || s.name}</span>
              {s.is_busy ? <span className="wb-busy-dot" title="输出中" /> : null}
            </button>
          ))}
        </div>

        <div className="wb-term-controls">
          <div className="wb-segmented small" role="group" aria-label="终端交互模式">
            <button
              type="button"
              className={mode === 'chat' ? 'is-active' : ''}
              onClick={() => setMode('chat')}
            >
              <MessageSquare size={12} /> 对话看屏
            </button>
            <button
              type="button"
              className={mode === 'xterm' ? 'is-active' : ''}
              onClick={() => setMode('xterm')}
            >
              <Terminal size={12} /> 真实终端
            </button>
          </div>
          <button
            type="button"
            className="wb-btn small"
            onClick={() => void loadScreen(target)}
            title="立即刷新屏幕"
          >
            <RefreshCw size={12} />
          </button>
          {target === 'router' ? (
            <button
              type="button"
              className="wb-btn small"
              disabled={restarting}
              onClick={() => void handleRestartSupervisor()}
            >
              <RotateCcw size={12} /> {restarting ? '重启中' : '重启主管'}
            </button>
          ) : null}
        </div>
      </div>

      {/* 暗色终端屏（严格遵循 DESIGN.md：终端窗固定暗色 #1D2026） */}
      <div className="wb-term-frame">
        <div className="wb-term-subbar">
          <span className={`wb-dot${screen?.is_live ? ' is-online' : ''}`} />
          <span className="mono small">
            {currentSession?.label || (target === 'router' ? '主管' : screen?.session_name) || '主管'}
          </span>
          <span className="wb-term-activity">
            {screen?.activity_line || currentSession?.subtitle || '实时连接中'}
          </span>
        </div>

        {mode === 'chat' ? (
          <div className="wb-ansi-wrap">
            <div
              ref={chatScrollRef}
              className="wb-ansi-screen"
              onScroll={(e) => {
                const el = e.currentTarget;
                const nearBottom = el.scrollHeight - el.scrollTop - el.clientHeight < 48;
                setAutoFollow(nearBottom);
              }}
            >
              {parsedLines.length === 0 ? (
                <div className="wb-ansi-empty">
                  {screen?.is_live === false
                    ? '当前会话未启动，在下方输入一句话即可自动唤醒。'
                    : '等待终端输出…'}
                </div>
              ) : (
                parsedLines.map((spans, lineIdx) => (
                  <div key={lineIdx} className="wb-ansi-line">
                    {spans.length === 0 ? (
                      '\u00A0'
                    ) : (
                      spans.map((sp, i) => (
                        <span
                          key={i}
                          style={{
                            color: sp.fg,
                            backgroundColor: sp.bg,
                            fontWeight: sp.bold ? 600 : undefined,
                            opacity: sp.dim ? 0.65 : undefined,
                            textDecoration: sp.underline ? 'underline' : undefined,
                          }}
                        >
                          {sp.text}
                        </span>
                      ))
                    )}
                  </div>
                ))
              )}
            </div>
            {!autoFollow ? (
              <button
                type="button"
                className="wb-scroll-bottom-btn"
                onClick={() => {
                  setAutoFollow(true);
                  const el = chatScrollRef.current;
                  if (el) el.scrollTop = el.scrollHeight;
                }}
              >
                <ArrowDown size={13} /> 回到底部
              </button>
            ) : null}
          </div>
        ) : (
          <div className="wb-xterm-host" ref={xtermHostRef} />
        )}

        {/* 触控快捷按键栏（真实终端模式 & 移动端直接操控 TUI） */}
        {mode === 'xterm' ? (
          <div className="wb-touch-keys" role="toolbar" aria-label="快捷终端按键">
            {TOUCH_KEYS.map((k) => (
              <button
                key={k.key}
                type="button"
                className="wb-touch-key"
                onClick={() => void handleTouchKey(k.key)}
              >
                {k.label}
              </button>
            ))}
          </div>
        ) : (
          <form className="wb-term-chat-input" onSubmit={(e) => void handleChatSend(e)}>
            <textarea
              rows={2}
              value={inputText}
              onChange={(e) => setInputText(e.target.value)}
              onKeyDown={(e) => {
                if (e.key === 'Enter' && !e.shiftKey && !e.nativeEvent.isComposing) {
                  e.preventDefault();
                  void handleChatSend(e);
                }
              }}
              placeholder={
                target === 'router'
                  ? '给主管发消息（Enter 发送，Shift+Enter 换行，断线自动唤醒）…'
                  : '向当前工单终端发送指令（Enter 发送）…'
              }
            />
            <button
              type="submit"
              className="wb-btn primary"
              disabled={sending || !inputText.trim()}
            >
              <Send size={14} /> {sending ? '发送中' : '发送'}
            </button>
          </form>
        )}
      </div>
    </div>
  );
}
