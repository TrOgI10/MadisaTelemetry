import type { HealthStatus, LastShutdownInfo, SystemMetrics, TerminalTelemetry } from '../types/telemetry';
import { normalizeDelegation } from './delegations';

export const CLOCK_SKEW_THRESHOLD_MS = 10 * 60 * 1000; // 10 minutos
export const OFFLINE_THRESHOLD_MINUTES = 15;

const utf8Decoder = new TextDecoder('utf-8', { fatal: true });
const WIN1252_EXTRA_BYTES: Record<string, number> = {
  '€': 0x80, '‚': 0x82, 'ƒ': 0x83, '„': 0x84, '…': 0x85, '†': 0x86, '‡': 0x87,
  'ˆ': 0x88, '‰': 0x89, 'Š': 0x8a, '‹': 0x8b, 'Œ': 0x8c, 'Ž': 0x8e, '‘': 0x91,
  '’': 0x92, '“': 0x93, '”': 0x94, '•': 0x95, '–': 0x96, '—': 0x97, '˜': 0x98,
  '™': 0x99, 'š': 0x9a, '›': 0x9b, 'œ': 0x9c, 'ž': 0x9e, 'Ÿ': 0x9f
};
const MOJIBAKE_SEQ_RE =
  /[\u00C2-\u00DF][\u0080-\u00BF€‚ƒ„…†‡ˆ‰Š‹ŒŽ‘’“”•–—˜™š›œžŸ]|[\u00E0-\u00EF][\u0080-\u00BF€‚ƒ„…†‡ˆ‰Š‹ŒŽ‘’“”•–—˜™š›œžŸ]{2}|[\u00F0-\u00F4][\u0080-\u00BF€‚ƒ„…†‡ˆ‰Š‹ŒŽ‘’“”•–—˜™š›œžŸ]{3}/g;

export function fixMojibake(raw: string | null | undefined): string {
  if (!raw) return '';
  return String(raw).replace(MOJIBAKE_SEQ_RE, (seq) => {
    try {
      const bytes = Uint8Array.from(seq, (ch) => WIN1252_EXTRA_BYTES[ch] ?? ch.charCodeAt(0));
      return utf8Decoder.decode(bytes);
    } catch {
      return seq;
    }
  });
}

export function formatShutdownDetail(rawDetail: string | null | undefined, maxLength: number = 95): string {
  let clean = fixMojibake(rawDetail).replace(/\s+/g, ' ').trim();
  if (!clean) return '';

  // Extraer solo el nombre del ejecutable/archivo cuando llega una ruta Windows o UNC larga
  clean = clean.replace(/[A-Za-z]:\\(?:[^\\/:*?"<>|\r\n()]+\\)+([^\\/:*?"<>|\r\n()]+)/g, '$1');
  clean = clean.replace(/\\\\[^\\/\r\n()]+\\(?:[^\\/:*?"<>|\r\n()]+\\)*([^\\/:*?"<>|\r\n()]+)/g, '$1');

  // Quitar sufijo redundante de hostname dentro de paréntesis anidados, ej. (App.exe (HOST)) -> (App.exe)
  clean = clean.replace(/\(([^()]+?)\s+\([A-Z0-9_-]{2,}\)\)/gi, '($1)');

  // Resumir textos repetitivos del visor de eventos de Windows
  clean = clean
    .replace(/^Iniciado por proceso del sistema o aplicaci[oó]n\s*\(([^)]+)\)\.?$/i, 'Proceso o app: $1')
    .replace(/^Mantenimiento o actualizaciones de Windows\s*\(([^)]+)\)\.?$/i, 'Actualizaciones Windows: $1')
    .replace(/^Iniciado manualmente\s*\(([^)]+)\)\.?$/i, 'Manual: $1')
    .replace(/\s+/g, ' ')
    .trim();

  if (clean.length > maxLength) {
    return `${clean.slice(0, maxLength - 1).trimEnd()}…`;
  }
  return clean;
}

export function parseTimestampMs(rawTimestamp: any): number | null {
  if (!rawTimestamp) return null;
  if (typeof rawTimestamp === 'number') {
    return Number.isFinite(rawTimestamp) ? rawTimestamp : null;
  }
  if (typeof rawTimestamp?.toMillis === 'function') {
    const ms = rawTimestamp.toMillis();
    return Number.isFinite(ms) ? ms : null;
  }
  if (typeof rawTimestamp === 'object' && typeof rawTimestamp.seconds === 'number') {
    return rawTimestamp.seconds * 1000;
  }
  if (typeof rawTimestamp === 'string') {
    const parsed = Date.parse(rawTimestamp);
    return Number.isNaN(parsed) ? null : parsed;
  }
  return null;
}

export function getReferenceNowMs(data: any, fallbackNowMs: number = Date.now()): number {
  const serverRaw = data?.server_timestamp ?? data?.received_at;
  const serverMs = parseTimestampMs(serverRaw);
  return serverMs !== null ? serverMs : fallbackNowMs;
}

export function getTerminalTimestampMs(terminal: Pick<TerminalTelemetry, 'timestamp' | 'last_seen'>): number | null {
  return parseTimestampMs(terminal.timestamp) ?? parseTimestampMs(terminal.last_seen);
}

export function getEffectiveContactMs(
  terminal: Pick<TerminalTelemetry, 'server_timestamp' | 'received_at' | 'timestamp' | 'last_seen'>
): number | null {
  return (
    parseTimestampMs(terminal.server_timestamp) ??
    parseTimestampMs(terminal.received_at) ??
    getTerminalTimestampMs(terminal)
  );
}

export function detectClientClockSkew(rawTimestamp: any, referenceNowMs: number): boolean {
  const reportMs = parseTimestampMs(rawTimestamp);
  if (reportMs === null) return false;
  return Math.abs(reportMs - referenceNowMs) > CLOCK_SKEW_THRESHOLD_MS;
}

export function formatReportTime(rawTimestamp: any): string {
  const ms = parseTimestampMs(rawTimestamp);
  return ms !== null ? new Date(ms).toLocaleTimeString([], { hour: '2-digit', minute: '2-digit' }) : 'N/A';
}

export function formatReportDateTime(rawTimestamp: any): string {
  const ms = parseTimestampMs(rawTimestamp);
  return ms !== null
    ? new Date(ms).toLocaleString([], { day: '2-digit', month: '2-digit', hour: '2-digit', minute: '2-digit' })
    : 'N/A';
}

export function formatRelativeTime(rawTimestamp: any, nowMs: number = Date.now()): string {
  const ms = parseTimestampMs(rawTimestamp);
  if (ms === null) return 'Sin fecha';
  const diffSec = Math.round((nowMs - ms) / 1000);
  if (diffSec < 0) return 'Reloj adelantado';
  if (diffSec < 60) return 'Hace instantes';
  const diffMin = Math.floor(diffSec / 60);
  if (diffMin < 60) return `Hace ${diffMin} min`;
  const diffHours = Math.floor(diffMin / 60);
  if (diffHours < 24) return `Hace ${diffHours} h`;
  const diffDays = Math.floor(diffHours / 24);
  return `Hace ${diffDays} d`;
}

export function formatShutdownDate(rawTimestamp: any): string {
  const ms = parseTimestampMs(rawTimestamp);
  return ms !== null
    ? new Date(ms).toLocaleString([], { day: '2-digit', month: '2-digit', hour: '2-digit', minute: '2-digit' })
    : '';
}

export function normalizeLastShutdown(system: any): LastShutdownInfo | null {
  const raw = system?.last_shutdown;
  if (!raw || typeof raw !== 'object' || !raw.label || raw.category === 'unknown') {
    return null;
  }
  return {
    event_id: raw.event_id ?? null,
    category: raw.category ?? 'unknown',
    label: fixMojibake(String(raw.label)).trim(),
    detail: raw.detail ? formatShutdownDetail(String(raw.detail)) : '',
    occurred_at: raw.occurred_at ?? null
  };
}

export function evaluateStatus(
  system: Partial<SystemMetrics> | any,
  rawTimestamp?: any,
  referenceNowMs: number = Date.now()
): { status: HealthStatus; isOffline: boolean; lastUpdateMs: number | null } {
  const lastUpdateMs = parseTimestampMs(rawTimestamp);

  if (lastUpdateMs !== null) {
    const diffMinutes = (referenceNowMs - lastUpdateMs) / (1000 * 60);
    if (diffMinutes > OFFLINE_THRESHOLD_MINUTES) {
      return { status: 'red', isOffline: true, lastUpdateMs };
    }
  }

  if (!system) return { status: 'red', isOffline: false, lastUpdateMs };
  if (system.sql_service_status !== 'Running' && system.sql_service_status !== 'NotInstalled') {
    return { status: 'red', isOffline: false, lastUpdateMs };
  }
  if (system.disk_c_percent_free < 5) return { status: 'red', isOffline: false, lastUpdateMs };
  if (system.disk_c_percent_free <= 15 || system.cpu_usage_percent > 85) {
    return { status: 'amber', isOffline: false, lastUpdateMs };
  }

  return { status: 'green', isOffline: false, lastUpdateMs };
}

export function applyTerminalEvaluation(
  terminal: TerminalTelemetry,
  nowMs: number = Date.now()
): TerminalTelemetry {
  const agentRawTs = terminal.timestamp ?? terminal.last_seen;
  const contactRef = terminal.server_timestamp ?? terminal.received_at ?? agentRawTs;
  const clockRefMs = getReferenceNowMs(terminal, nowMs);

  const evaluation = evaluateStatus(terminal.system, contactRef, nowMs);
  const hasClockSkew = detectClientClockSkew(agentRawTs, clockRefMs);
  return {
    ...terminal,
    delegation: normalizeDelegation(terminal.delegation),
    status: evaluation.status,
    isOffline: evaluation.isOffline,
    hasClockSkew
  };
}

export function hasGlobalClientClockSkew(list: TerminalTelemetry[]): boolean {
  if (list.length < 2) return false;
  if (!list.every((t) => t.isOffline)) return false;

  const timestamps = list
    .map((t) => getEffectiveContactMs(t))
    .filter((ms): ms is number => ms !== null);

  if (timestamps.length < 2) return false;
  const newest = Math.max(...timestamps);
  const oldest = Math.min(...timestamps);
  const spreadMinutes = (newest - oldest) / (1000 * 60);
  return spreadMinutes <= 20;
}
