import type {
  AuthStatusResponse,
  AuthVerifyResponse,
  ExplorationGraphPayload,
  SnapshotDTO,
  SuggestResponse,
  TaskDetailResponse,
  TaskDiffResponse,
  TerminalScreenResponse,
  TerminalSessionDTO,
} from './types';

export type InputAttachmentKind = 'image' | 'file' | 'directory' | 'snippet';

export interface InputAttachmentDTO {
  id: string;
  name: string;
  path: string;
  kind: InputAttachmentKind;
  byte_count: number;
}

export type InputRouteMode = 'smart' | 'quickAnswer' | 'splitTask' | 'terminal';

export type InputSpeedProfile = 'fastAgy' | 'localAxis' | 'globalModel';

export interface DirectReplyDTO {
  id: string;
  question: string;
  answer_markdown: string;
  suggested_title: string;
  suggested_items: string[];
  scope: string;
  created_at: number;
  is_streaming?: boolean;
}

export interface RouterLiveResponse {
  ok: boolean;
  is_busy: boolean;
  sending: boolean;
  activity_line: string;
  direct_reply: DirectReplyDTO | null;
}

export interface SendToRouterPayload {
  text: string;
  scope?: string;
  auto_assign?: boolean;
  mode?: InputRouteMode;
  speed_profile?: InputSpeedProfile;
  referenced_tasks?: number[];
  attachments?: InputAttachmentDTO[];
}

export interface SendToRouterResponse {
  ok: boolean;
  message?: string;
  kind?:
    | 'org_joined'
    | 'quick_answer'
    | 'tasks_created'
    | 'attached_ticket'
    | 'sent_to_terminal'
    | 'failed';
  direct_reply?: DirectReplyDTO | null;
  task_id?: number | null;
  task_ids?: number[];
  auto_assigned?: boolean;
  ticket_id?: number;
}

export interface SnapshotUnchangedResponse {
  unchanged: true;
  signature: string;
}

export type SnapshotFetchResponse =
  | (SnapshotDTO & { unchanged?: false })
  | SnapshotUnchangedResponse;

const MAX_ATTACHMENT_BYTES = 15 * 1024 * 1024;

function readFileAsBase64(file: Blob): Promise<string> {
  return new Promise((resolve, reject) => {
    const reader = new FileReader();
    reader.onload = () => {
      const result = typeof reader.result === 'string' ? reader.result : '';
      const comma = result.indexOf(',');
      resolve(comma >= 0 ? result.slice(comma + 1) : result);
    };
    reader.onerror = () => reject(new Error('读取本地附件失败'));
    reader.readAsDataURL(file);
  });
}

function inferAttachmentKind(name: string, mimeType?: string): InputAttachmentKind {
  if (mimeType && mimeType.toLowerCase().startsWith('image/')) return 'image';
  const ext = name.split('.').pop()?.toLowerCase() ?? '';
  if (['png', 'jpg', 'jpeg', 'gif', 'webp', 'heic', 'tiff', 'bmp', 'svg'].includes(ext)) {
    return 'image';
  }
  return 'file';
}

export async function uploadInputAttachment(
  input:
    | File
    | {
        name: string;
        kind?: InputAttachmentKind;
        data_base64: string;
      },
): Promise<{ ok: boolean; attachment: InputAttachmentDTO }> {
  if (input instanceof File) {
    if (input.size > MAX_ATTACHMENT_BYTES) {
      throw new ApiError('单个附件大小不能超过 15 MB', 413, 'payload_too_large');
    }
    const base64 = await readFileAsBase64(input);
    const fallbackName = input.type.startsWith('image/') ? 'paste.png' : 'upload.dat';
    const fileName = input.name?.trim() || fallbackName;
    const kind = inferAttachmentKind(fileName, input.type);
    return requestJSON<{ ok: boolean; attachment: InputAttachmentDTO }>('/api/input/upload', {
      method: 'POST',
      body: {
        name: fileName,
        kind,
        data_base64: base64,
      },
    });
  }
  return requestJSON<{ ok: boolean; attachment: InputAttachmentDTO }>('/api/input/upload', {
    method: 'POST',
    body: {
      name: input.name,
      kind: input.kind ?? inferAttachmentKind(input.name),
      data_base64: input.data_base64,
    },
  });
}

export function sendToRouter(
  payload: string | SendToRouterPayload,
  options?: Omit<SendToRouterPayload, 'text'>,
): Promise<SendToRouterResponse> {
  const body: SendToRouterPayload =
    typeof payload === 'string'
      ? { ...options, text: payload }
      : { ...options, ...payload };
  return requestJSON<SendToRouterResponse>('/api/router/send', {
    method: 'POST',
    body,
  });
}

export function fetchSnapshot(): Promise<SnapshotDTO>;
export function fetchSnapshot(knownSig?: string): Promise<SnapshotFetchResponse>;
export function fetchSnapshot(knownSig?: string): Promise<SnapshotFetchResponse> {
  const sig = knownSig?.trim();
  const path = sig ? `/api/snapshot?sig=${encodeURIComponent(sig)}` : '/api/snapshot';
  return requestJSON<SnapshotFetchResponse>(path);
}

export function retryTicket(ticketId: number): Promise<{ ok: boolean }> {
  return requestJSON<{ ok: boolean }>(`/api/tickets/${ticketId}/action`, {
    method: 'POST',
    body: { action: 'retry', text: '' },
  });
}

export function fetchRouterLive(): Promise<RouterLiveResponse> {
  return requestJSON<RouterLiveResponse>('/api/router/live');
}

export function cancelRouterInput(): Promise<{ ok: boolean }> {
  return requestJSON<{ ok: boolean }>('/api/router/cancel', {
    method: 'POST',
  });
}

export function dismissDirectReply(): Promise<{ ok: boolean }> {
  return requestJSON<{ ok: boolean }>('/api/router/dismiss-reply', {
    method: 'POST',
  });
}

export function promoteDirectReply(payload?: {
  auto_assign?: boolean;
}): Promise<{ ok: boolean; task_id: number | null }> {
  return requestJSON<{ ok: boolean; task_id: number | null }>('/api/router/promote-reply', {
    method: 'POST',
    body: payload ?? {},
  });
}

export function extractSnapshotDirectReply(snapshot: SnapshotDTO): DirectReplyDTO | null {
  const routerExt = snapshot.router as SnapshotDTO['router'] & {
    direct_reply?: DirectReplyDTO | null;
  };
  if (routerExt?.direct_reply) return routerExt.direct_reply;
  const topExt = snapshot as SnapshotDTO & {
    direct_reply?: DirectReplyDTO | null;
  };
  return topExt.direct_reply ?? null;
}

export function formatByteSize(bytes?: number | null): string {
  if (!bytes || bytes <= 0) return '';
  if (bytes < 1024) return `${bytes} B`;
  const kb = bytes / 1024;
  if (kb < 1024) return `${kb.toFixed(1)} KB`;
  return `${(kb / 1024).toFixed(1)} MB`;
}

let csrfToken = '';
let onUnauthorizedCb: (() => void) | null = null;

export function setCsrfToken(token: string) {
  csrfToken = token || '';
}

export function setUnauthorizedHandler(cb: (() => void) | null) {
  onUnauthorizedCb = cb;
}

export class ApiError extends Error {
  status: number;
  code?: string;
  retryAfter?: number;

  constructor(message: string, status: number, code?: string, retryAfter?: number) {
    super(message);
    this.status = status;
    this.code = code;
    this.retryAfter = retryAfter;
  }
}

async function requestJSON<T>(
  path: string,
  options: {
    method?: 'GET' | 'POST';
    body?: unknown;
    skipAuthRedirect?: boolean;
  } = {},
): Promise<T> {
  const method = options.method ?? 'GET';
  const headers: Record<string, string> = {
    Accept: 'application/json',
  };
  if (method === 'POST') {
    headers['Content-Type'] = 'application/json';
    if (csrfToken) headers['X-TFA-CSRF'] = csrfToken;
  }
  const res = await fetch(path, {
    method,
    credentials: 'same-origin',
    headers,
    body: method === 'POST' ? JSON.stringify(options.body ?? {}) : undefined,
  });

  const data = await res.json().catch(() => ({}));

  if (res.status === 401 && !options.skipAuthRedirect) {
    onUnauthorizedCb?.();
  }

  if (!res.ok || data?.ok === false) {
    throw new ApiError(
      data?.message || data?.error || `请求失败（${res.status}）`,
      res.status,
      data?.error,
      data?.retry_after,
    );
  }
  return data as T;
}

export const api = {
  authStatus: () =>
    requestJSON<AuthStatusResponse>('/api/auth/status', { skipAuthRedirect: true }),

  authVerify: (payload: { gate_token?: string; code: string; trust_device: boolean }) =>
    requestJSON<AuthVerifyResponse>('/api/auth/verify', {
      method: 'POST',
      body: payload,
      skipAuthRedirect: true,
    }),

  authLogout: () => requestJSON<{ ok: boolean }>('/api/auth/logout', { method: 'POST' }),

  snapshot: fetchSnapshot,

  fetchSnapshot,

  taskDetail: (id: number) => requestJSON<TaskDetailResponse>(`/api/tasks/${id}`),

  taskGraph: (id: number) =>
    requestJSON<ExplorationGraphPayload>(`/api/tasks/${id}/exploration-graph`),

  taskDiff: (id: number, ticketId?: number | null) =>
    requestJSON<TaskDiffResponse>(
      `/api/tasks/${id}/diff${ticketId ? `?ticket=${ticketId}` : ''}`,
    ),

  suggestTask: (payload: { title: string; request: string; items: string[] }) =>
    requestJSON<SuggestResponse>('/api/tasks/suggest', { method: 'POST', body: payload }),

  createTask: (payload: {
    title: string;
    request: string;
    scope: string;
    priority: string;
    due: string | null;
    deps: number[];
    workflow: string;
    items: string[];
    related_knowledge_ids: number[];
    auto_assign: boolean;
  }) =>
    requestJSON<{ ok: boolean; task_id: number }>('/api/tasks', {
      method: 'POST',
      body: payload,
    }),

  updateTask: (id: number, payload: Record<string, unknown>) =>
    requestJSON<{ ok: boolean }>(`/api/tasks/${id}/update`, { method: 'POST', body: payload }),

  assignTask: (
    id: number,
    payload:
      | Array<{ ord: number; assignee: string }>
      | {
          scope?: string;
          allocations: Array<{ ord: number; assignee: string }>;
          one_ticket?: boolean;
        },
  ) =>
    requestJSON<{ ok: boolean }>(`/api/tasks/${id}/assign`, {
      method: 'POST',
      body: Array.isArray(payload)
        ? { allocations: payload, one_ticket: true }
        : { one_ticket: true, ...payload },
    }),

  addTaskItems: (id: number, texts: string[]) =>
    requestJSON<{ ok: boolean }>(`/api/tasks/${id}/items`, {
      method: 'POST',
      body: { texts, items: texts, text: texts.join('\n') },
    }),

  toggleTaskItem: (id: number, ord: number) =>
    requestJSON<{ ok: boolean; status?: string; done_count?: number; total_count?: number }>(
      `/api/tasks/${id}/items/${ord}/toggle`,
      { method: 'POST' },
    ),

  editTaskItem: (id: number, ord: number, payload: { text?: string; summary?: string }) =>
    requestJSON<{ ok: boolean }>(`/api/tasks/${id}/items/${ord}/edit`, {
      method: 'POST',
      body: payload,
    }),

  deleteTaskItem: (id: number, ord: number) =>
    requestJSON<{ ok: boolean }>(`/api/tasks/${id}/items/${ord}/delete`, { method: 'POST' }),

  approveTask: (id: number) =>
    requestJSON<{ ok: boolean }>(`/api/tasks/${id}/approve`, { method: 'POST' }),

  claimTask: (id: number) =>
    requestJSON<{ ok: boolean }>(`/api/tasks/${id}/claim`, { method: 'POST' }),

  rejectTask: (id: number, text: string, itemOrds?: number[]) =>
    requestJSON<{ ok: boolean }>(`/api/tasks/${id}/reject`, {
      method: 'POST',
      body: itemOrds && itemOrds.length > 0 ? { text, reason: text, item_ords: itemOrds } : { text, reason: text },
    }),

  cancelTask: (id: number) =>
    requestJSON<{ ok: boolean }>(`/api/tasks/${id}/cancel`, { method: 'POST' }),

  dropTask: (id: number) =>
    requestJSON<{ ok: boolean }>(`/api/tasks/${id}/drop`, { method: 'POST' }),

  retryTask: (id: number, text?: string) =>
    requestJSON<{ ok: boolean }>(`/api/tasks/${id}/retry`, {
      method: 'POST',
      body: text ? { text } : {},
    }),

  setTaskKnowledgeLinks: (
    id: number,
    payload: { knowledge_ids?: number[]; unlink_id?: number },
  ) =>
    requestJSON<{ ok: boolean }>(`/api/tasks/${id}/knowledge-links`, {
      method: 'POST',
      body: payload,
    }),

  retryTicket,

  ticketAction: (
    ticketId: number,
    action: 'approve' | 'feedback' | 'retry' | 'stop',
    text?: string,
  ) =>
    requestJSON<{ ok: boolean }>(`/api/tickets/${ticketId}/action`, {
      method: 'POST',
      body: { action, text: text ?? '' },
    }),

  listTerminals: () => requestJSON<{ sessions: TerminalSessionDTO[] }>('/api/terminals'),

  terminalScreen: (target: string) =>
    requestJSON<TerminalScreenResponse>(
      `/api/terminals/screen?target=${encodeURIComponent(target)}`,
    ),

  uploadInputAttachment,

  sendToRouter,

  fetchRouterLive,

  cancelRouterInput,

  dismissDirectReply,

  promoteDirectReply,

  sendToSupervisor: (text: string) => sendToRouter({ text }),

  restartSupervisor: () =>
    requestJSON<{ ok: boolean }>('/api/router/restart', { method: 'POST' }),

  terminalInput: (payload: {
    target: string;
    literal?: string;
    key?: string;
    raw?: string;
  }) =>
    requestJSON<{ ok: boolean }>('/api/terminals/input', {
      method: 'POST',
      body: payload,
    }),

  saveKnowledge: (payload: {
    id?: number | null;
    scope: string;
    title: string;
    tldr: string;
    deliverables: string;
    pitfalls: string;
    key_files: string;
    tags: string[];
    pinned?: boolean;
  }) =>
    requestJSON<{ ok: boolean; id?: number }>('/api/knowledge', {
      method: 'POST',
      body: payload,
    }),

  pinKnowledge: (id: number, pinned: boolean) =>
    requestJSON<{ ok: boolean }>(`/api/knowledge/${id}/pin`, {
      method: 'POST',
      body: { pinned },
    }),

  archiveKnowledge: (id: number, archived: boolean) =>
    requestJSON<{ ok: boolean }>(`/api/knowledge/${id}/archive`, {
      method: 'POST',
      body: { archived },
    }),

  refineKnowledge: (id: number) =>
    requestJSON<{ ok: boolean }>(`/api/knowledge/${id}/refine`, { method: 'POST' }),

  backfillKnowledge: () =>
    requestJSON<{ ok: boolean; count?: number }>('/api/knowledge/backfill', {
      method: 'POST',
    }),
};

export function formatRelativeTime(epochSeconds?: number | null): string {
  if (!epochSeconds) return '';
  const ms = epochSeconds > 1e12 ? epochSeconds : epochSeconds * 1000;
  const diff = Math.floor((Date.now() - ms) / 1000);
  if (diff < 60) return '刚刚';
  if (diff < 3600) return `${Math.floor(diff / 60)} 分钟前`;
  if (diff < 86400) return `${Math.floor(diff / 3600)} 小时前`;
  const d = new Date(ms);
  const mm = String(d.getMonth() + 1).padStart(2, '0');
  const dd = String(d.getDate()).padStart(2, '0');
  const hh = String(d.getHours()).padStart(2, '0');
  const mi = String(d.getMinutes()).padStart(2, '0');
  return `${mm}-${dd} ${hh}:${mi}`;
}
