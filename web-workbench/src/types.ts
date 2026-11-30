export type Tone = 'positive' | 'attention' | 'error' | 'active' | 'neutral';

export type TaskSection = 'needs_you' | 'unassigned' | 'doing' | 'claimable' | 'done';

export interface AuthStatusResponse {
  authenticated: boolean;
  has_gate: boolean;
  csrf_token: string;
  machine_name: string;
}

export interface AuthVerifyResponse {
  ok: boolean;
  csrf_token?: string;
  error?: string;
  message?: string;
  retry_after?: number;
}

export interface RoleSummary {
  name: string;
  summary: string;
}

export interface WorkflowStage {
  name: string;
  kind: string;
}

export interface WorkflowSummary {
  id: string;
  name: string;
  stages: WorkflowStage[];
}

export interface SupervisorStatus {
  session: string;
  is_live: boolean;
  is_busy: boolean;
  activity_line: string;
  default_dir: string;
}

export interface TaskNeedsItem {
  kind: string;
  label: string;
  ticket_id?: number | null;
  prompt: string;
}

export interface TaskItemDTO {
  id: number;
  ord: number;
  text: string;
  assignee: string;
  assignee_label: string;
  status: string;
  status_label: string;
  ticket_id?: number | null;
  summary: string;
}

export interface TaskTicketDTO {
  id: number;
  role: string;
  stage_label: string;
  tone: Tone;
  is_open: boolean;
  is_running: boolean;
  session: string;
  branch?: string | null;
  ack?: string | null;
  report_summary?: string | null;
  attention?: string | null;
}

export interface TaskDTO {
  id: number;
  label: string;
  title: string;
  request: string;
  status: string;
  stage: string;
  stage_index: number;
  stages: WorkflowStage[];
  priority: string;
  priority_label: string;
  scope: string;
  scope_short: string;
  origin?: string | null;
  origin_id?: string | null;
  origin_badge?: { text: string; is_online: boolean } | null;
  due?: number | string | null;
  deps: number[];
  result_summary: string;
  created_at: number;
  updated_at: number;
  state_tag: { text: string; tone: Tone };
  section: TaskSection;
  needs_you: TaskNeedsItem[];
  done_count: number;
  total_count: number;
  unassigned_count: number;
  can_one_click_finish: boolean;
  diff_ticket_ids: number[];
  echo?: string | null;
  error?: string | null;
  items: TaskItemDTO[];
  tickets: TaskTicketDTO[];
  knowledge_id?: number | null;
  related_knowledge_ids: number[];
}

export interface KnowledgeDTO {
  id: number;
  label: string;
  task_id?: number | null;
  task_label?: string | null;
  scope: string;
  scope_short: string;
  title: string;
  tldr: string;
  deliverables: string;
  pitfalls: string;
  key_files: string;
  tags: string[];
  pinned: boolean;
  archived: boolean;
  updated_at: number;
}

export interface SnapshotDTO {
  signature: string;
  machine_name: string;
  has_online_context: boolean;
  interruptions_today: number;
  unindexed_done_count: number;
  knowledge_refining: boolean;
  router: SupervisorStatus;
  roles: RoleSummary[];
  workflows: WorkflowSummary[];
  workspaces: string[];
  tasks: TaskDTO[];
  knowledge: KnowledgeDTO[];
}

export interface TaskEventDTO {
  id: number;
  at: number;
  kind: string;
  text: string;
}

export interface TaskDetailResponse {
  task: TaskDTO;
  events: TaskEventDTO[];
  task_knowledge: KnowledgeDTO | null;
  related_knowledge: KnowledgeDTO[];
}

export interface DiffLineDTO {
  kind: 'context' | 'added' | 'removed' | 'hunk' | 'meta';
  text: string;
  old_no?: number | null;
  new_no?: number | null;
}

export interface DiffFileDTO {
  path: string;
  old_path?: string | null;
  change: string;
  added: number;
  removed: number;
  truncated: boolean;
  lines: DiffLineDTO[];
}

export interface TaskDiffResponse {
  base: string;
  branch: string;
  merged: boolean;
  uncommitted: number;
  added: number;
  removed: number;
  truncated: boolean;
  error?: string | null;
  files: DiffFileDTO[];
}

export interface TerminalSessionDTO {
  id: string;
  name: string;
  kind: string;
  label: string;
  subtitle: string;
  is_live: boolean;
  is_busy: boolean;
  ticket_id?: number | null;
}

export interface TerminalScreenResponse {
  ok: boolean;
  ansi: string;
  plain: string;
  is_live: boolean;
  is_busy: boolean;
  session_name: string;
  activity_line: string;
  updated_at: number;
  error?: string;
}

export interface SuggestResponse {
  scope?: string;
  directory?: string;
  suggestions?: Array<{ ord?: number; text?: string; assignee: string }>;
  items?: Array<{ ord?: number; text?: string; assignee: string }>;
}

// ---- Exploration Graph DTO（与 TFA-Org 同构） ----
export type ExplorationNodeKind =
  | 'origin'
  | 'goal'
  | 'intent'
  | 'fact'
  | 'finding'
  | 'inherited'
  | 'digest';

export type ExplorationEdgeRelation =
  | 'spawns'
  | 'derived_from'
  | 'yields'
  | 'proves'
  | 'covers';

export interface ExplorationNodeMeta {
  scope_name?: string | null;
  owner?: string | null;
  priority?: string | null;
  due?: string | null;
  item_ord?: number | null;
  item_done?: boolean | null;
  item_toggle_url?: string | null;
  item_summary_url?: string | null;
  assignee_label?: string | null;
  branch?: string | null;
  href?: string | null;
  ticket_id?: number | null;
  related_task_id?: number | null;
  knowledge_id?: number | null;
  can_unlink_kb_id?: number | null;
  pinned?: boolean | null;
  deliverables?: string | null;
  pitfalls?: string | null;
  key_files?: string | null;
  digest_status?: string | null;
  covered_count?: number | null;
  covered_ids?: string[] | null;
  needs_kind?: string | null;
  needs_text?: string | null;
  diff_stats?: string | null;
  parent_intent_id?: string | null;
}

export interface ExplorationNodePayload {
  id: string;
  kind: ExplorationNodeKind;
  badge: string;
  sub_badge: string;
  title: string;
  summary: string;
  detail: string;
  status_text: string;
  tone: Tone;
  is_running: boolean;
  is_readonly: boolean;
  timestamp: string;
  meta: ExplorationNodeMeta;
}

export interface ExplorationEdgePayload {
  id: string;
  source: string;
  target: string;
  relation: ExplorationEdgeRelation;
  label: string;
  is_running: boolean;
  is_rework: boolean;
  is_cross_task: boolean;
}

export interface ExplorationGraphPayload {
  task_id: number;
  task_label: string;
  task_title: string;
  signature: string;
  should_default_expand: boolean;
  compact_hint: string;
  stats_text: string;
  cold_digest_count: number;
  permissions?: {
    can_manage?: boolean;
    can_edit_summary?: boolean;
    can_claim?: boolean;
    can_comment?: boolean;
  };
  urls?: {
    graph_json?: string;
    approve?: string;
    reject?: string;
    knowledge_links?: string;
  };
  nodes: ExplorationNodePayload[];
  edges: ExplorationEdgePayload[];
}

export interface ExploreFlowNodeData extends Record<string, unknown> {
  payload: ExplorationNodePayload;
  dimmed: boolean;
  highlighted: boolean;
  selected: boolean;
  dragging: boolean;
  coveredCount: number;
}

export interface ExploreFlowEdgeData extends Record<string, unknown> {
  relation: ExplorationEdgeRelation;
  label: string;
  isRunning: boolean;
  isRework: boolean;
  isCrossTask: boolean;
  dimmed: boolean;
  highlighted: boolean;
  reducedMotion: boolean;
}
