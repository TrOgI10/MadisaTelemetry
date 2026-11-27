import type { ChangeLogEntry, RecentReportEntry, TerminalTelemetry } from '../types/telemetry';
import { getEffectiveContactMs, parseTimestampMs } from './telemetryEvaluation';

export type RecentLimit = 10 | 25 | 50;
export const RECENT_LIMIT_OPTIONS: readonly RecentLimit[] = [10, 25, 50] as const;
export const DEFAULT_RECENT_LIMIT: RecentLimit = 10;

function formatStatusName(t: TerminalTelemetry): string {
  if (t.isOffline) return 'Offline';
  if (t.status === 'red') return 'Crítico';
  if (t.status === 'amber') return 'Revisión';
  return 'Óptimo';
}

export function detectSessionChanges(
  prev: TerminalTelemetry | undefined,
  next: TerminalTelemetry,
  nowIso: string = new Date().toISOString()
): ChangeLogEntry[] {
  if (!prev) return [];
  const changes: ChangeLogEntry[] = [];

  if (prev.terminal_id && next.terminal_id && prev.terminal_id !== next.terminal_id) {
    changes.push({
      timestamp: nowIso,
      field: 'terminal_id',
      summary: `Hostname: ${prev.terminal_id} -> ${next.terminal_id}`,
      from: prev.terminal_id,
      to: next.terminal_id
    });
  }

  if (prev.client_name && next.client_name && prev.client_name !== next.client_name) {
    changes.push({
      timestamp: nowIso,
      field: 'client_name',
      summary: `Nombre interno: ${prev.client_name} -> ${next.client_name}`,
      from: prev.client_name,
      to: next.client_name
    });
  }

  if (prev.delegation && next.delegation && prev.delegation !== next.delegation) {
    changes.push({
      timestamp: nowIso,
      field: 'delegation',
      summary: `Delegación: ${prev.delegation} -> ${next.delegation}`,
      from: String(prev.delegation),
      to: String(next.delegation)
    });
  }

  const prevLabel = formatStatusName(prev);
  const nextLabel = formatStatusName(next);
  if (prevLabel !== nextLabel) {
    changes.push({
      timestamp: nowIso,
      field: 'status',
      summary: `Estado: ${prevLabel} -> ${nextLabel}`,
      from: prevLabel,
      to: nextLabel
    });
  }

  if (Boolean(prev.hasClockSkew) !== Boolean(next.hasClockSkew)) {
    changes.push({
      timestamp: nowIso,
      field: 'clock_skew',
      summary: next.hasClockSkew ? 'Detectado desfase horario' : 'Hora sincronizada'
    });
  }

  const prevSql = prev.system?.sql_service_status;
  const nextSql = next.system?.sql_service_status;
  if (prevSql && nextSql && prevSql !== nextSql) {
    changes.push({
      timestamp: nowIso,
      field: 'sql_service_status',
      summary: `SQL Server: ${prevSql} -> ${nextSql}`,
      from: prevSql,
      to: nextSql
    });
  }

  const prevShut = prev.system?.last_shutdown?.occurred_at ?? '';
  const nextShut = next.system?.last_shutdown?.occurred_at ?? '';
  if (nextShut && nextShut !== prevShut && next.system?.last_shutdown?.label) {
    changes.push({
      timestamp: nowIso,
      field: 'last_shutdown',
      summary: `Último apagado: ${next.system.last_shutdown.label}`,
      to: next.system.last_shutdown.label
    });
  }

  return changes;
}

export function buildRecentReportEntries(
  terminals: TerminalTelemetry[],
  limit: RecentLimit,
  sessionChangesMap: Map<string, ChangeLogEntry[]>
): RecentReportEntry[] {
  const sorted = [...terminals].sort((a, b) => {
    const msA = getEffectiveContactMs(a) ?? -1;
    const msB = getEffectiveContactMs(b) ?? -1;
    if (msB !== msA) return msB - msA;
    return (a.client_id || '').localeCompare(b.client_id || '');
  });

  return sorted.slice(0, limit).map((terminal) => {
    const key = terminal.id || `${terminal.client_id}_${terminal.terminal_id}`;
    const sessionChanges = sessionChangesMap.get(key) ?? [];
    const docChanges = Array.isArray(terminal.last_changes) ? terminal.last_changes : [];

    // Deduplicar cambios por field + summary conservando los más recientes primero
    // (evita duplicados cuando Cloud Function y sesión local registran el mismo evento con segundos de diferencia)
    const seenByKey = new Map<string, number | null>();
    const merged: ChangeLogEntry[] = [];
    for (const item of [...sessionChanges, ...docChanges]) {
      if (!item || !item.summary) continue;
      const sig = `${item.field || ''}|${item.summary}`;
      const itemMs = parseTimestampMs(item.timestamp);
      if (seenByKey.has(sig)) {
        const prevMs = seenByKey.get(sig) ?? null;
        if (itemMs === null || prevMs === null || Math.abs(prevMs - itemMs) <= 120_000) {
          continue;
        }
      }
      seenByKey.set(sig, itemMs);
      merged.push(item);
    }

    return {
      terminal,
      reportMs: getEffectiveContactMs(terminal),
      changes: merged.slice(0, 5)
    };
  });
}
