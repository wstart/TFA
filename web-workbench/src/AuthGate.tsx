import React, { useEffect, useRef, useState } from 'react';
import { KeyRound, Lock, ShieldCheck } from 'lucide-react';
import { api, ApiError, setCsrfToken } from './api';

interface AuthGateProps {
  hasGate: boolean;
  machineName: string;
  onAuthenticated: () => void;
}

export function AuthGate({ hasGate, machineName, onAuthenticated }: AuthGateProps) {
  const [digits, setDigits] = useState<string[]>(['', '', '', '', '', '']);
  const [gateToken, setGateToken] = useState('');
  const [trustDevice, setTrustDevice] = useState(true);
  const [submitting, setSubmitting] = useState(false);
  const [error, setError] = useState<string | null>(null);
  const [lockSeconds, setLockSeconds] = useState(0);

  const inputsRef = useRef<Array<HTMLInputElement | null>>([]);

  useEffect(() => {
    if (hasGate) {
      inputsRef.current[0]?.focus();
    }
  }, [hasGate]);

  useEffect(() => {
    if (lockSeconds <= 0) return;
    const t = window.setInterval(() => {
      setLockSeconds((s) => (s <= 1 ? 0 : s - 1));
    }, 1000);
    return () => window.clearInterval(t);
  }, [lockSeconds]);

  const submitCode = async (codeStr: string) => {
    if (submitting || lockSeconds > 0) return;
    if (!hasGate && !gateToken.trim()) {
      setError('请先填写访问密钥，或扫描 TFA 弹窗中的带密钥二维码。');
      return;
    }
    if (codeStr.length !== 6) {
      setError('请输入完整的 6 位动态验证码。');
      return;
    }
    setSubmitting(true);
    setError(null);
    try {
      const res = await api.authVerify({
        gate_token: hasGate ? undefined : gateToken.trim(),
        code: codeStr,
        trust_device: trustDevice,
      });
      if (res.csrf_token) setCsrfToken(res.csrf_token);
      onAuthenticated();
    } catch (err) {
      if (err instanceof ApiError) {
        if (err.retryAfter && err.retryAfter > 0) {
          setLockSeconds(err.retryAfter);
        }
        setError(err.message);
      } else {
        setError('验证失败，请核对 6 位动态验证码后重试。');
      }
      setDigits(['', '', '', '', '', '']);
      requestAnimationFrame(() => inputsRef.current[0]?.focus());
    } finally {
      setSubmitting(false);
    }
  };

  const handleDigitChange = (index: number, raw: string) => {
    const clean = raw.replace(/\D/g, '');
    if (!clean) {
      const next = [...digits];
      next[index] = '';
      setDigits(next);
      return;
    }
    // 支持整串粘贴或自动填充 6 位码
    if (clean.length > 1) {
      const next = [...digits];
      for (let i = 0; i < 6 && i < clean.length; i++) {
        next[i] = clean[i];
      }
      setDigits(next);
      const focusIdx = Math.min(5, clean.length);
      inputsRef.current[focusIdx]?.focus();
      if (clean.length >= 6 && (hasGate || gateToken.trim())) {
        void submitCode(next.join(''));
      }
      return;
    }
    const next = [...digits];
    next[index] = clean[0];
    setDigits(next);
    if (index < 5) {
      inputsRef.current[index + 1]?.focus();
    }
    const joined = next.join('');
    if (joined.length === 6 && (hasGate || gateToken.trim())) {
      void submitCode(joined);
    }
  };

  const handleKeyDown = (index: number, e: React.KeyboardEvent<HTMLInputElement>) => {
    if (e.key === 'Backspace' && !digits[index] && index > 0) {
      e.preventDefault();
      const next = [...digits];
      next[index - 1] = '';
      setDigits(next);
      inputsRef.current[index - 1]?.focus();
    } else if (e.key === 'ArrowLeft' && index > 0) {
      inputsRef.current[index - 1]?.focus();
    } else if (e.key === 'ArrowRight' && index < 5) {
      inputsRef.current[index + 1]?.focus();
    }
  };

  const handlePaste = (e: React.ClipboardEvent<HTMLInputElement>) => {
    const pasted = e.clipboardData.getData('text').replace(/\D/g, '');
    if (pasted.length >= 4) {
      e.preventDefault();
      handleDigitChange(0, pasted.slice(0, 6));
    }
  };

  return (
    <div className="wb-auth-shell">
      <section className="wb-auth-card" aria-label="双因素动态码验证">
        <div className="wb-auth-brand">
          <span className="wb-brand-mark">T</span>
          <div>
            <div className="wb-auth-title">TFA 远程工作台</div>
            <div className="wb-auth-sub">{machineName || '本机 Mac'} · 双重身份验证</div>
          </div>
        </div>

        <p className="wb-auth-desc">
          请输入 Mac 端 TFA 远程工作台弹窗或验证器 App 中的 <strong>6 位动态验证码</strong>。
        </p>

        <form
          onSubmit={(e) => {
            e.preventDefault();
            void submitCode(digits.join(''));
          }}
        >
          {!hasGate ? (
            <label className="wb-field">
              <span className="wb-field-label">
                <KeyRound size={13} /> 访问密钥（Entry Token）
              </span>
              <input
                type="password"
                value={gateToken}
                onChange={(e) => setGateToken(e.target.value)}
                placeholder="粘贴 TFA 远程链接中的访问密钥"
                autoComplete="off"
                required
              />
            </label>
          ) : (
            <div className="wb-gate-ok">
              <ShieldCheck size={14} /> 已通过安全访问链接门禁
            </div>
          )}

          <div className="wb-otp-label">
            <Lock size={13} /> 6 位动态码（TOTP）
          </div>
          <div className="wb-otp-grid" role="group" aria-label="6 位验证码输入框">
            {digits.map((d, i) => (
              <input
                key={i}
                ref={(el) => {
                  inputsRef.current[i] = el;
                }}
                type="text"
                inputMode="numeric"
                pattern="[0-9]*"
                autoComplete={i === 0 ? 'one-time-code' : 'off'}
                maxLength={6}
                className="wb-otp-cell"
                aria-label={`第 ${i + 1} 位验证码`}
                value={d}
                disabled={submitting || lockSeconds > 0}
                onChange={(e) => handleDigitChange(i, e.target.value)}
                onKeyDown={(e) => handleKeyDown(i, e)}
                onPaste={handlePaste}
              />
            ))}
          </div>

          <label className="wb-check-row">
            <input
              type="checkbox"
              checked={trustDevice}
              onChange={(e) => setTrustDevice(e.target.checked)}
            />
            <span>信任此设备 7 天（期间免重复输入动态码）</span>
          </label>

          {error ? <div className="wb-alert is-error">{error}</div> : null}
          {lockSeconds > 0 ? (
            <div className="wb-alert is-attention">
              验证尝试过于频繁，请 {lockSeconds} 秒后再试。
            </div>
          ) : null}

          <button
            type="submit"
            className="wb-btn primary wb-btn-full"
            disabled={submitting || lockSeconds > 0 || digits.join('').length < 6}
          >
            {submitting ? '验证中…' : '验证并进入我的工作'}
          </button>
        </form>
      </section>
    </div>
  );
}
