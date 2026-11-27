// frontend/src/types/telemetry.ts

export type HealthStatus = 'green' | 'amber' | 'red';

export type Delegation = 'BCN' | 'PMI' | 'IBZ' | 'MAD' | 'MAH';

export type UserRole = 'ADMIN' | 'USER';

export interface UserProfile {
  uid: string;
  email: string;
  display_name?: string;
  role: UserRole;
  disabled?: boolean;
  updated_at?: any;
  updated_by?: string;
}

export interface ChangeLogEntry {
  timestamp: string;
  field: string;
  summary: string;
  from?: string;
  to?: string;
}

export interface ProcessMetric {
  name: string;
  ram_mb?: number;
  cpu_seconds?: number;
}

export interface SystemMetrics {
  ip_private?: string;
  ip_public?: string;
  cpu_usage_percent: number;
  ram_used_gb: number;
  ram_total_gb: number;
  ram_usage_percent?: number;
  disk_c_total_gb?: number;
  disk_c_free_gb?: number;
  disk_c_used_gb?: number;
  disk_c_percent_free: number;
  sql_service_status: string;
  print_spooler_jobs?: number;
  uptime_hours?: number;
  uptime_human?: string;
  uptime_formatted?: string;
  last_shutdown?: LastShutdownInfo | null;
  top_ram_processes?: ProcessMetric[];
  top_cpu_processes?: ProcessMetric[];
}

export interface DatabaseMetrics {
  connected?: boolean;
  last_trans_datetime?: string;
  blocked_processes?: number;
}

export interface TerminalTelemetry {
  id?: string;
  device_id?: string;
  machine_guid?: string | null;
  agent_version?: string;
  client_id: string;
  client_name: string;
  delegation: Delegation | string;
  zone?: string | number;
  terminal_id: string;
  timestamp?: string | number | any;
  last_seen?: string | number | any;
  server_timestamp?: string | number | any;
  received_at?: string | number | any;
  last_changes?: ChangeLogEntry[];
  system: SystemMetrics;
  database?: DatabaseMetrics;
  status?: HealthStatus;
  isOffline?: boolean;
  hasClockSkew?: boolean;
}

export interface LastShutdownInfo {
  event_id?: number | null;
  category?: 'power_loss' | 'manual_user' | 'system_update' | 'software_planned' | 'clean_shutdown' | 'unknown';
  label: string;
  detail?: string;
  occurred_at?: string | null;
}

export interface RecentReportEntry {
  terminal: TerminalTelemetry;
  reportMs: number | null;
  changes: ChangeLogEntry[];
}
